import SwiftUI
import Photos
import PhotoCore

@MainActor final class AppModel: ObservableObject {
    typealias MediaPreparer = @MainActor (LocalAsset, Bool) async throws -> LocalAsset
    typealias ImageLoader = @MainActor (LocalAsset, Int, Bool) async throws -> UIImage
    typealias ImageAnalyzer = @MainActor (UIImage, [LibraryTag], AIConfiguration, String) async throws -> PhotoAnalysis
    typealias AnalysisReadiness = @MainActor (AIConfiguration, String) -> Bool

    @Published private(set) var state: LocalLibraryState
    @Published var error: String? {
        didSet { if oldValue != error { alertTitle = "提示" } }
    }
    @Published var alertTitle = "提示"
    @Published var progress = ""
    @Published var busy = false
    @Published var focusedID: String?
    @Published var aiConfig: AIConfiguration
    @Published var hasAnalysisService = false
    @Published var allowCloudDownload = false
    @Published var groups: [[String]] = []
    let library: LocalLibrary
    let media: MediaStore
    let intelligence: Intelligence
    let imageGeneration: ImageGeneration
    /// Shared hinge posture so every screen reacts to the same fold.
    let hinge = HingeState()
    let artworkCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 6
        return cache
    }()
    private(set) lazy var assetByID = Dictionary(state.assets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    private let prepareAsset: MediaPreparer
    private let loadImage: ImageLoader
    private let analyzeImage: ImageAnalyzer
    private let analysisReadiness: AnalysisReadiness
    private var analysisRunner: Task<Void, Never>?
    private var analysisRunnerID: UUID?
    private var focalMetadataRequests = Set<String>()
    private var focalMetadataAttempted = Set<String>()
    private var focalMetadataRetryAfterFlight = Set<String>()
    private var copying = false
    private var copyQueue: [String] = []
    private var offlinePhotoCopies = Set<String>()
    private var mediaRunner: Task<Void, Never>?
    private var mediaPreparationRerun = false
    let root: URL
    init(root: URL, prepareAsset: MediaPreparer? = nil, loadImage: ImageLoader? = nil, analyzeImage: ImageAnalyzer? = nil, photoProvider: PhotoKitImageProviding = PhotosImageProvider(), analysisReadiness: AnalysisReadiness? = nil) throws {
        self.root = root
        let library = try LocalLibrary(url: root.appendingPathComponent("library.sqlite"))
        let media = try MediaStore(root: root, photoProvider: photoProvider)
        let intelligence = Intelligence()
        let imageGeneration = ImageGeneration()
        self.library = library; state = library.state; self.media = media; self.intelligence = intelligence; self.imageGeneration = imageGeneration
        aiConfig = UserDefaults.standard.data(forKey: "ai.config").flatMap { try? JSONDecoder().decode(AIConfiguration.self, from: $0) } ?? AIConfiguration()
        self.prepareAsset = prepareAsset ?? { asset, allowNetwork in try await media.prepare(asset, allowNetwork: allowNetwork) }
        self.loadImage = loadImage ?? { asset, maxSize, allowNetwork in try await media.image(asset, maxSize: maxSize, allowNetwork: allowNetwork) }
        self.analyzeImage = analyzeImage ?? { image, tags, config, key in try await intelligence.analyze(image, tags: tags, config: config, key: key) }
        self.analysisReadiness = analysisReadiness ?? { config, key in
            config.remoteEnabled
                && !config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !config.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !key.isEmpty
        }
        refreshAnalysisReadiness()
    }
    func refreshAnalysisReadiness() { hasAnalysisService = analysisReadiness(aiConfig, Keychain.load()) }
    func change(_ action: (inout LocalLibraryState) throws -> Void) throws {
        try library.transaction(action)
        let updated = library.state
        if updated.assets != state.assets {
            assetByID = Dictionary(updated.assets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
        state = updated
    }
    func perform(_ action: () throws -> Void) { do { try action() } catch { self.error = error.localizedDescription } }
    /// Reports an outcome the user should read but that must not look like a failure.
    func notify(_ message: String, title: String = "提示") { error = message; alertTitle = title }
    func startImport() throws -> String {
        if let empty = state.batches.last, empty.photos.isEmpty { return empty.id }
        let date = Date().formatted(.dateTime.month().day().hour().minute().locale(Locale(identifier: "zh_CN")))
        return try createBatch(date)
    }
    func createBatch(_ name: String) throws -> String {
        let batch = ImportBatch(name: name.isEmpty ? "新导入" : name); try change { $0.batches.append(batch) }; return batch.id
    }
    func saveConfig(_ configuration: AIConfiguration, key: String? = nil, imageKey: String? = nil) throws {
        var config = configuration
        config.remoteEnabled = true
        if let key { try Keychain.save(key) }
        if let imageKey { try Keychain.saveImage(imageKey) }
        UserDefaults.standard.set(try JSONEncoder().encode(config), forKey: "ai.config"); aiConfig = config
        refreshAnalysisReadiness()
        runAnalysis()
    }
    func importPhotos(start: Date, end: Date, albumID: String?, batchID: String, selectedIDs: Set<String>? = nil) async {
        busy = true; defer { busy = false; progress = "" }
        do {
            let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            guard status == .authorized || status == .limited else { throw PhotoError.message("请在系统设置中允许照片访问") }
            let request = PhotoRangeRequest(start: start, end: end, albumID: albumID)
            var imported = 0
            let chunks = request.references(selectedIDs: selectedIDs)
            for try await chunk in chunks {
                try Task.checkCancellation()
                try register(chunk, batchID: batchID)
                imported += chunk.count
                progress = "已连接 \(imported) 张照片"
                await Task.yield()
            }
            if imported == 0 { throw PhotoError.message("这个范围内没有可导入的照片") }
            startMediaPreparation()
        } catch { self.error = error.localizedDescription }
    }

    /// Loads only missing camera metadata when the coarse filter is opened.
    /// Requests are bounded to two at once and are deduplicated while in flight.
    /// PhotoKit requests use its local-only rendition; iCloud-only assets remain
    /// unknown rather than downloading an original in the background.
    func loadFocalMetadata(assetIDs: [String]) async {
        let ids = Array(Set(assetIDs)).filter { id in
            guard !focalMetadataRequests.contains(id), !focalMetadataAttempted.contains(id),
                  let asset = assetByID[id] else { return false }
            return asset.equivalentFocalLength == nil
        }
        guard !ids.isEmpty else { return }
        focalMetadataRequests.formUnion(ids)
        focalMetadataAttempted.formUnion(ids)
        defer {
            focalMetadataRequests.subtract(ids)
            let retryIDs = focalMetadataRetryAfterFlight.intersection(ids)
            focalMetadataRetryAfterFlight.subtract(retryIDs)
            if !retryIDs.isEmpty { Task { await self.loadFocalMetadata(assetIDs: Array(retryIDs)) } }
        }

        var next = ids.makeIterator()
        var pending: [String: FocalMetadata] = [:]
        await withTaskGroup(of: (String, FocalMetadata?).self) { group in
            for _ in 0..<min(2, ids.count) {
                guard let id = next.next(), let asset = assetByID[id] else { continue }
                let media = self.media
                group.addTask { (id, try? await media.focalMetadata(asset)) }
            }
            while let (id, metadata) = await group.next() {
                // Dimensions are already supplied by PhotoKit. Persist only
                // useful EXIF and avoid writing the full library for empty reads.
                if let metadata, metadata.focalLength != nil || metadata.equivalentFocalLength != nil {
                    pending[id] = metadata
                    if pending.count >= 32 {
                        persistFocalMetadata(pending)
                        pending.removeAll(keepingCapacity: true)
                    }
                }
                if let id = next.next(), let asset = assetByID[id] {
                    let media = self.media
                    group.addTask { (id, try? await media.focalMetadata(asset)) }
                }
            }
        }
        persistFocalMetadata(pending)
    }

    /// Explicit retry is separate from opening the filter: missing EXIF and
    /// iCloud-only assets are attempted once per app session to avoid repeated
    /// full-size local reads. A user can retry after making the source available.
    func retryFocalMetadata(assetIDs: [String]) async {
        let ids = Set(assetIDs)
        let active = ids.intersection(focalMetadataRequests)
        focalMetadataRetryAfterFlight.formUnion(active)
        focalMetadataAttempted.subtract(ids)
        await loadFocalMetadata(assetIDs: Array(ids.subtracting(active)))
    }

    private func persistFocalMetadata(_ metadataByID: [String: FocalMetadata]) {
        let updates = metadataByID.filter { id, metadata in
            guard let asset = assetByID[id] else { return false }
            return (asset.focalLength == nil && metadata.focalLength != nil)
                || (asset.equivalentFocalLength == nil && metadata.equivalentFocalLength != nil)
        }
        guard !updates.isEmpty else { return }
        try? change { state in
            for (id, metadata) in updates {
                guard let index = state.assets.firstIndex(where: { $0.id == id }) else { continue }
                if state.assets[index].focalLength == nil { state.assets[index].focalLength = metadata.focalLength }
                if state.assets[index].equivalentFocalLength == nil { state.assets[index].equivalentFocalLength = metadata.equivalentFocalLength }
            }
        }
    }
    func importFiles(_ urls: [URL], batchID: String) async {
        busy = true; defer { busy = false; progress = "" }
        do {
            var imported = 0
            var failures = [String]()
            var pending = [LocalAsset]()
            func flush() throws {
                guard !pending.isEmpty else { return }
                try register(pending, batchID: batchID)
                imported += pending.count
                pending.removeAll(keepingCapacity: true)
                progress = "已登记 \(imported) 张"
            }
            for url in urls {
                var iterator = await media.externalBatches(url).makeAsyncIterator()
                while !Task.isCancelled {
                    let slice: [LocalAsset]
                    do {
                        guard let next = try await iterator.next() else { break }
                        slice = next
                    } catch is CancellationError { break }
                    catch { failures.append(url.lastPathComponent); break }
                    pending += slice
                    if pending.count >= 100 || imported == 0 { try flush(); await Task.yield() }
                }
                if Task.isCancelled { break }
            }
            try flush()
            guard imported > 0 else { throw PhotoError.message(failures.isEmpty ? "没有找到可导入的照片" : "无法读取所选来源，请重新连接后重试") }
            startMediaPreparation()
            if !failures.isEmpty { notify("已登记 \(imported) 张。请重新连接后重试：\(failures.prefix(3).joined(separator: "、"))", title: "部分来源不可用") }
        } catch { self.error = error.localizedDescription }
    }
    func reconnect(_ folder: URL, batchID: String) async {
        busy = true; defer { busy = false; progress = "" }
        do {
            let candidates = try await media.externalAssets(folder)
            let ids = Set(state.batches.first { $0.id == batchID }?.photos.map(\.assetID) ?? [])
            var matched = 0
            for old in state.assets where ids.contains(old.id) && old.source == .external && old.ownedPath == nil {
                guard let expected = old.digest, let candidate = candidates.first(where: { $0.sourceID == old.sourceID && $0.name == old.name }) else { continue }
                progress = "核验来源：\(old.name)"
                guard try await media.sourceDigest(candidate) == expected else { continue }
                try change { s in if let i = s.assets.firstIndex(where: { $0.id == old.id }) { s.assets[i].bookmark = candidate.bookmark } }; matched += 1
            }
            if matched == 0 { throw PhotoError.message("没有找到摘要匹配的文件，请选择原来的来源目录；尚无摘要的失败文件需重新导入") }
            startMediaPreparation(); await copySelected(Array(ids.filter { state.isFinalist($0) })); error = "已重新连接 \(matched) 张照片"
        } catch { self.error = error.localizedDescription }
    }
    func register(_ assets: [LocalAsset], batchID: String) throws {
        try change { s in
            guard let b = s.batches.firstIndex(where: { $0.id == batchID }) else { return }
            func key(_ asset: LocalAsset) -> AssetSourceKey {
                AssetSourceKey(kind: asset.source.rawValue, identifier: asset.sourceID,
                               bookmark: asset.source == .external ? asset.bookmark : nil)
            }
            var sources: [AssetSourceKey: String] = [:]
            for existing in s.assets where sources[key(existing)] == nil { sources[key(existing)] = existing.id }
            var included = Set(s.batches[b].photos.map(\.assetID))
            for asset in assets {
                let sourceKey = key(asset)
                let id: String
                if let existing = sources[sourceKey] { id = existing }
                else { id = asset.id; sources[sourceKey] = id; s.assets.append(asset) }
                if included.insert(id).inserted { s.batches[b].photos.append(BatchPhoto(id)) }
            }
        }
    }
    static func needsMediaPreparation(_ asset: LocalAsset) -> Bool {
        // PhotoKit owns the display cache. A hash, not an app-owned JPEG, marks
        // completed lightweight similarity enrichment across launches.
        asset.source == .photos ? asset.perceptualHash == nil : asset.previewPath == nil
    }
    func startMediaPreparation() {
        startMediaPreparation(previouslyAttempted: [])
    }

    private func startMediaPreparation(previouslyAttempted: Set<String>) {
        guard mediaRunner == nil else { mediaPreparationRerun = true; return }
        mediaPreparationRerun = false
        mediaRunner = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            var attempted = previouslyAttempted
            defer {
                let rerun = self.mediaPreparationRerun
                self.mediaPreparationRerun = false
                self.mediaRunner = nil
                self.progress = ""
                // An import can arrive after the final rescan but before this
                // runner releases its slot. Preserve that request across the
                // handoff so new assets are never stranded without previews.
                // Carry the drain's attempted set too: a failed asset must not
                // be retried simply because a later import arrived at handoff.
                if rerun { self.startMediaPreparation(previouslyAttempted: attempted) }
            }
            var pending: [String: LocalAsset] = [:]
            var sinceGrouping = 0
            // Recomputing the expired set walks the whole library. It only
            // changes when the library changes, so it is refreshed on demand
            // instead of once per photo.
            var expired = Set(self.state.cleanupCandidates(now: Date()))
            var knownAssetCount = self.state.assets.count
            var remaining = ArraySlice<LocalAsset>()
            while !Task.isCancelled {
                if self.state.assets.count != knownAssetCount {
                    expired = Set(self.state.cleanupCandidates(now: Date()))
                    knownAssetCount = self.state.assets.count
                }
                if remaining.isEmpty {
                    remaining = self.state.assets.filter { Self.needsMediaPreparation($0) && !expired.contains($0.id) && !attempted.contains($0.id) }[...]
                }
                guard !remaining.isEmpty else {
                    pending = self.flushPrepared(pending)
                    self.groups = await self.groupSnapshot()
                    if Task.isCancelled { break }
                    // Imports can arrive while grouping is suspended. Re-scan before
                    // exiting so the importing caller cannot miss this runner.
                    if self.state.assets.count != knownAssetCount {
                        expired = Set(self.state.cleanupCandidates(now: Date()))
                        knownAssetCount = self.state.assets.count
                    }
                    if self.state.assets.contains(where: { Self.needsMediaPreparation($0) && !expired.contains($0.id) && !attempted.contains($0.id) }) { continue }
                    break
                }
                let window = remaining.prefix(ImportPolicy.previewConcurrency).compactMap { self.assetByID[$0.id] }
                remaining = remaining.dropFirst(ImportPolicy.previewConcurrency)
                for asset in window { attempted.insert(asset.id) }
                if !self.busy && window.contains(where: { $0.source != .photos }) { self.progress = "生成预览 \(attempted.count)" }
                await withTaskGroup(of: (LocalAsset?, String?).self) { group in
                    for asset in window {
                        group.addTask { [weak self] in
                            guard let self else { return (nil, nil) }
                            do {
                                let prepared = try await self.prepareAsset(asset, asset.source == .photos ? false : self.allowCloudDownload)
                                return (prepared, nil)
                            } catch is CancellationError {
                                return (nil, nil)
                            } catch {
                                return (nil, asset.source == .photos ? nil : "\(asset.name)：\(error.localizedDescription)")
                            }
                        }
                    }
                    for await (prepared, failure) in group {
                        if let prepared { pending[prepared.id] = prepared }
                        if let failure { self.error = failure }
                    }
                }
                if pending.count >= ImportPolicy.previewWriteBatch {
                    sinceGrouping += pending.count
                    pending = self.flushPrepared(pending)
                    if sinceGrouping >= max(100, self.state.assets.count / 10) {
                        self.groups = await self.groupSnapshot()
                        sinceGrouping = 0
                    }
                }
                await Task.yield()
            }
            pending = self.flushPrepared(pending)
            if !Task.isCancelled { self.runAnalysis() }
        }
    }
    private func groupSnapshot() async -> [[String]] {
        let assets = state.assets
        let media = self.media
        return await Task.detached(priority: .utility) { media.groups(assets) }.value
    }
    /// Writes prepared previews back to the library.
    ///
    /// The library is one encoded document, so writing after every photo
    /// rewrites the whole library again and again. Prepared photos are
    /// collected and flushed in batches instead.
    private func flushPrepared(_ pending: [String: LocalAsset]) -> [String: LocalAsset] {
        guard !pending.isEmpty else { return pending }
        try? change { s in
            for i in s.assets.indices {
                guard let prepared = pending[s.assets[i].id] else { continue }
                Self.mergePreparedMedia(prepared, into: &s.assets[i])
            }
        }
        return [:]
    }

    /// Preparation results can be older snapshots than an EXIF read completed
    /// in parallel. Merge only available values so a stale nil never erases data.
    static func mergePreparedMedia(_ prepared: LocalAsset, into current: inout LocalAsset) {
        if let value = prepared.previewPath { current.previewPath = value }
        if let value = prepared.feature { current.feature = value }
        if let value = prepared.perceptualHash { current.perceptualHash = value }
        if current.digest == nil, let value = prepared.digest { current.digest = value }
        if current.focalLength == nil, let value = prepared.focalLength { current.focalLength = value }
        if current.equivalentFocalLength == nil, let value = prepared.equivalentFocalLength { current.equivalentFocalLength = value }
        if current.camera == nil, let value = prepared.camera { current.camera = value }
        if current.width == 0 { current.width = prepared.width }
        if current.height == 0 { current.height = prepared.height }
    }
    func decide(batchID: String, ids: [String], round: SelectionRound, decision: Decision, next: String?) -> Bool {
        do {
            try change { try $0.decide(batchID: batchID, ids: ids, round: round, decision: decision, focusID: focusedID) }
            focusedID = next; runAnalysis()
            if round == .fine && decision == .keep { Task { await self.copySelected(ids) } }
            return true
        } catch { self.error = error.localizedDescription; return false }
    }
    func undo() { perform { var focus: String?; try change { focus = try $0.undoDecision() }; focusedID = focus }; runAnalysis() }
    func copySelected(_ ids: [String], includePhotos: Bool = false) async {
        if includePhotos { offlinePhotoCopies.formUnion(ids) }
        for id in ids where !copyQueue.contains(id) { copyQueue.append(id) }
        guard !copying else { return }; copying = true; defer { copying = false }
        while !copyQueue.isEmpty {
            let id = copyQueue.removeFirst()
            defer { offlinePhotoCopies.remove(id) }
            guard let asset = assetByID[id], asset.ownedPath == nil, asset.source == .external || offlinePhotoCopies.contains(id) else { continue }
            do {
                progress = "保存原片：\(asset.name)"
                let copied = try await media.copyOriginal(asset, allowNetwork: allowCloudDownload)
                try change { s in if let i = s.assets.firstIndex(where: { $0.id == id }) { s.assets[i].ownedPath = copied.ownedPath; s.assets[i].digest = copied.digest } }
            } catch { self.error = "原片尚未保存：\(error.localizedDescription)。请重新连接来源后重试。" }
        }
        progress = ""
    }
    func runAnalysis() {
        guard analysisRunner == nil, state.tasks.contains(where: { $0.status == .waiting }) else { return }
        let config = aiConfig
        let key = Keychain.load()
        // Keep queued work waiting until the user has configured a remote
        // multimodal endpoint. There is no automatic on-device fallback.
        guard analysisReadiness(config, key) else { return }
        let runnerID = UUID()
        analysisRunnerID = runnerID
        analysisRunner = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.analysisRunnerID == runnerID {
                    self.analysisRunner = nil
                    self.analysisRunnerID = nil
                }
            }
            while !Task.isCancelled {
                guard !ProcessInfo.processInfo.isLowPowerModeEnabled, ProcessInfo.processInfo.thermalState != .serious, ProcessInfo.processInfo.thermalState != .critical else { break }
                let config = self.aiConfig; let key = Keychain.load()
                guard self.analysisReadiness(config, key) else { break }
                guard let task = self.state.tasks.first(where: { $0.status == .waiting }), let asset = self.assetByID[task.assetID] else { break }
                var readingPhoto = false
                do {
                    try self.change { s in if let i = s.tasks.firstIndex(where: { $0.id == task.id }) { s.tasks[i].status = .running; s.tasks[i].model = config.model } }
                    try Task.checkCancellation()
                    guard self.isCurrentAnalysisTask(task, runnerID: runnerID) else { continue }
                    readingPhoto = true
                    let image = try await self.loadImage(asset, 1080, self.allowCloudDownload)
                    readingPhoto = false
                    try Task.checkCancellation()
                    // Photo loading may suspend while the user pauses/cancels the queue
                    // or changes this task's generation. Never dispatch stale work to AI.
                    guard self.isCurrentAnalysisTask(task, runnerID: runnerID) else { continue }
                    let result = try await self.analyzeImage(image, task.tags, config, key)
                    try Task.checkCancellation()
                    guard self.isCurrentAnalysisTask(task, runnerID: runnerID) else { continue }
                    try self.change { try $0.finishAnalysis(result, assetID: asset.id, generation: task.generation) }
                } catch {
                    guard !Task.isCancelled, self.analysisRunnerID == runnerID else { break }
                    guard self.isCurrentAnalysisTask(task, runnerID: runnerID) else { continue }
                    self.perform { try self.change { s in if let i = s.tasks.firstIndex(where: { $0.id == task.id }), s.tasks[i].generation == task.generation, s.tasks[i].status == .running { s.tasks[i].status = .paused; s.tasks[i].message = error.localizedDescription } } }
                    // An unavailable SD card or cloud photo must not block local photos.
                    if readingPhoto { await Task.yield(); continue }
                    // Missing service/authorization pauses dispatch, rather than exhausting the library.
                    break
                }
                await Task.yield()
            }
        }
    }
    private func isCurrentAnalysisTask(_ task: AnalysisTask, runnerID: UUID) -> Bool {
        guard analysisRunnerID == runnerID,
              let current = state.tasks.first(where: { $0.id == task.id }) else { return false }
        return current.generation == task.generation && current.status == .running && state.isAdmitted(task.assetID)
    }
    private func cancelAnalysisRunner() {
        analysisRunner?.cancel()
        analysisRunner = nil
        analysisRunnerID = nil
    }
    func setTasks(_ status: TaskStatus) {
        do {
            try change { s in for i in s.tasks.indices where s.tasks[i].status != .complete {
                s.tasks[i].status = s.isAdmitted(s.tasks[i].assetID) ? status : .cancelled
                s.tasks[i].statusBeforeRemoval = nil
                s.tasks[i].generation = UUID().uuidString
            } }
            cancelAnalysisRunner()
            if status == .waiting { runAnalysis() }
        } catch { self.error = error.localizedDescription }
    }
    func cleanupExpired() async {
            for id in state.cleanupCandidates(now: Date()) where assetByID[id]?.previewPath != nil {
                guard let asset = assetByID[id] else { continue }
                do { try await media.removePreview(asset); try change { s in if let i = s.assets.firstIndex(where: { $0.id == id }) { s.assets[i].previewPath = nil } } } catch { self.error = error.localizedDescription }
            }
    }
    func resumed() {
        Task {
            await cleanupExpired()
            startMediaPreparation()
            groups = await groupSnapshot(); runAnalysis()
            let finalists = Set(state.batches.flatMap { $0.photos.filter(\.finalist).map(\.assetID) })
            await copySelected(state.assets.filter { $0.source == .external && $0.ownedPath == nil && finalists.contains($0.id) }.map(\.id))
        }
    }
}

private struct AssetSourceKey: Hashable {
    let kind: String
    let identifier: String
    let bookmark: Data?
}

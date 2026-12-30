import SwiftUI
import Photos
import UniformTypeIdentifiers
import PhotoCore

struct BatchListView: View {
    @EnvironmentObject var model: AppModel
    @State private var destination: String?
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                Button { model.perform { destination = try model.startImport() } } label: {
                    HStack(spacing: 14) {
                        Image(systemName: "plus").font(.title2.weight(.medium))
                            .frame(width: 46, height: 46).background(.white.opacity(0.18), in: Circle())
                        VStack(alignment: .leading, spacing: 4) {
                            Text("导入照片").font(.headline)
                            Text("从相册、文件或存储卡开始").font(.subheadline).opacity(0.85)
                        }
                        Spacer()
                    }.padding(18).foregroundStyle(PhotoPalette.onAccent)
                        .background(PhotoPalette.accent.gradient, in: RoundedRectangle(cornerRadius: 24))
                }.buttonStyle(.plain)
                if !model.state.batches.isEmpty {
                    Text("最近的拍摄").font(.headline).padding(.top, 8)
                }
                ForEach(model.state.batches.reversed()) { batch in
                    NavigationLink { BatchView(batchID: batch.id) } label: {
                        BatchResumeCard(batch: batch)
                    }.buttonStyle(.plain)
                }
            }.padding(16).frame(maxWidth: 760).frame(maxWidth: .infinity)
        }.photoBackdrop().navigationTitle("导入与选片")
            .navigationDestination(item: $destination) { BatchView(batchID: $0) }
    }
}

private struct BatchResumeCard: View {
    @EnvironmentObject var model: AppModel
    let batch: ImportBatch
    var body: some View {
        let journey = SelectionJourney(batch: batch, portfolios: model.state.portfolios)
        let total = batch.photos.count
        let eligible = journey.eligible
        let cover = batch.photos.first(where: { $0.coarse != .reject }) ?? batch.photos.first
        HStack(spacing: 16) {
            Group {
                if let cover, let photo = model.assetByID[cover.assetID] {
                    AssetImage(asset: photo, size: 320, fill: true, aspect: 1)
                } else {
                    Image(systemName: "photo.stack").font(.title2).foregroundStyle(PhotoPalette.accent)
                }
            }.frame(width: 78, height: 78).background(.quaternary).clipShape(RoundedRectangle(cornerRadius: 14))
            VStack(alignment: .leading, spacing: 7) {
                Text(batch.name).font(.headline).lineLimit(1)
                Text(journey.nextTitle)
                    .font(.subheadline).foregroundStyle(.secondary)
                if total > 0 {
                    ProgressView(value: Double(total + eligible - journey.coarseLeft - journey.fineLeft), total: Double(total + eligible))
                        .tint(PhotoPalette.accent)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
        }.padding(12).photoGlass(cornerRadius: 22)
    }
}

struct BatchView: View {
    @EnvironmentObject var model: AppModel
    let batchID: String
    @State private var round = SelectionRound.coarse
    @State private var reviewed = false
    @State private var query = ""
    @State private var tags: Set<String> = []
    @State private var focalClasses: Set<String> = []
    @State private var orientations: Set<PhotoOrientation> = []
    @State private var any = false
    @State private var selected = Set<String>()
    @State private var multi = false
    @State private var immersive: LocalAsset?
    @State private var importSheet = false
    @State private var fileImporter = false
    @State private var reconnecting = false
    @State private var showFilters = false
    @State private var collapsed = true
    @State private var restoredStage = false
    @State private var filing = false
    @State private var addingSource = false
    @State private var collage: Portfolio?
    @State private var portfolioID: String?
    @State private var choosePortfolio = false
    @State private var advanceAfterDismiss = false
    private var journey: SelectionJourney {
        SelectionJourney(batch: batch ?? ImportBatch(name: ""), portfolios: model.state.portfolios)
    }
    @AppStorage("selection.dense") private var dense = false
    var batch: ImportBatch? { model.state.batches.first { $0.id == batchID } }
    private var stagePhotos: [LocalAsset] {
        (batch?.photos ?? []).compactMap { row in
            let visible = round == .coarse ? (reviewed ? row.coarse != .unseen : row.coarse == .unseen)
                : (row.admitted && (reviewed ? row.fine != .unseen : row.fine == .unseen))
            return visible ? model.assetByID[row.assetID] : nil
        }
    }
    var photos: [LocalAsset] {
        SelectionFilters.filter(
            stagePhotos,
            mode: round == .coarse ? .coarse : .fine,
            query: query,
            selectedTags: tags,
            matchesAny: any,
            selectedFocalClasses: focalClasses,
            selectedOrientations: orientations
        ).sorted { ($0.takenAt ?? $0.importedAt) < ($1.takenAt ?? $1.importedAt) }
    }
    /// Similar photos are adjacent in the immersive queue even when their capture
    /// timestamps would otherwise interleave them with unrelated frames.
    private var immersiveIDs: [String] {
        SelectionPresentation.immersiveOrder(photos.map(\.id), groups: model.groups)
    }
    private var hasActiveFilters: Bool {
        round == .coarse ? (!focalClasses.isEmpty || !orientations.isEmpty) : (!query.isEmpty || !tags.isEmpty)
    }
    private var filterCount: Int {
        round == .coarse ? focalClasses.count + orientations.count : tags.count + (query.isEmpty ? 0 : 1)
    }
    private var emptyStateTitle: String {
        hasActiveFilters ? "没有匹配的照片" : "当前范围已完成"
    }
    private var emptyStateSymbol: String {
        hasActiveFilters ? "magnifyingglass" : "checkmark.seal"
    }
    var body: some View {
        mainContent
            .photoBackdrop()
            .navigationTitle(batch?.name ?? "选片")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                guard !restoredStage, batch != nil else { return }
                restoredStage = true
                if journey.step == .fine || journey.step == .library || journey.step == .collage { round = .fine }
                filing = journey.step == .library || journey.step == .collage
            }
            .navigationDestination(item: $portfolioID) { PortfolioDetailView(collectionID: $0) }
            .fullScreenCover(item: $collage) { album in
                NavigationStack { CollageEditor(collectionID: album.id) }
            }
            .confirmationDialog("从哪个作品集拼图？", isPresented: $choosePortfolio) {
                ForEach(journey.destinations) { album in Button(album.name) { collage = album } }
            }
            .confirmationDialog("继续导入", isPresented: $addingSource) {
                Button("从相册读取") { importSheet = true }
                Button("存储卡／文件夹") { reconnecting = false; fileImporter = true }
            }
            .onChange(of: batch?.photos.count) { old, new in
                if (new ?? 0) > (old ?? 0), journey.coarseLeft > 0 { go(.coarse) }
            }
            .toolbar {
                if !filing, batch?.photos.isEmpty == false {
                    ToolbarItem(placement: .primaryAction) { batchMenu }
                }
            }
            .onChange(of: query) { _, _ in selected.removeAll() }.onChange(of: round) { _, _ in selected.removeAll(); multi = false; reviewed = false }
            .onChange(of: tags) { _, _ in selected.removeAll() }.onChange(of: any) { _, _ in selected.removeAll() }
            .onChange(of: focalClasses) { _, _ in selected.removeAll() }.onChange(of: orientations) { _, _ in selected.removeAll() }
            .onChange(of: collapsed) { _, _ in selected.removeAll() }
            .sheet(isPresented: $importSheet) { NavigationStack { AlbumImportView(batchID: batchID) } }
            .sheet(isPresented: $showFilters) { selectionFilterSheet }
            .fileImporter(isPresented: $fileImporter, allowedContentTypes: [.folder, .jpeg, .png, .heic, .heif], allowsMultipleSelection: true) { result in
                handleFileImport(result)
            }
            .fullScreenCover(item: $immersive, onDismiss: {
                if advanceAfterDismiss {
                    advanceAfterDismiss = false
                    advance()
                }
            }) { asset in
                ImmersiveView(ids: immersiveIDs, initialID: asset.id, batchID: batchID, round: round, reviewed: reviewed,
                              onComplete: { advanceAfterDismiss = true }, completionTitle: nextAction)
            }
    }

    private var nextAction: String {
        if reviewed || hasActiveFilters { return "返回列表" }
        if journey.coarseLeft > 0 { return "继续初筛" }
        if journey.fineLeft > 0 { return "进入精筛" }
        return journey.finalists.isEmpty ? "回看照片" : "去入库"
    }

    private func advance() {
        if reviewed || hasActiveFilters { return }
        if journey.coarseLeft > 0 { go(.coarse) }
        else if journey.fineLeft > 0 { go(.fine) }
        else if !journey.finalists.isEmpty { go(.library) }
        else { reviewed = true }
    }

    private func go(_ step: SelectionJourney.Step) {
        switch step {
        case .source: addingSource = true
        case .coarse, .fine:
            round = step == .fine ? .fine : .coarse
            filing = false; reviewed = false; multi = false; selected.removeAll()
        case .library:
            filing = true; selected.removeAll(); multi = false
        case .collage:
            if journey.destinations.count == 1 { collage = journey.destinations.first }
            else { choosePortfolio = true }
        }
    }

    @ViewBuilder private var mainContent: some View {
        if filing, let batch {
            VStack(spacing: 4) {
                phasePicker
                BatchLibraryView(batch: batch, journey: journey, openCollage: { id in
                    collage = model.state.portfolios.first { $0.id == id }
                }, openPortfolio: { portfolioID = $0 })
            }
        } else {
            selectionContent
        }
    }

    private var selectionContent: some View {
        let items = photos
        let groups = SelectionPresentation.scopedGroups(items.map(\.id), groups: model.groups)
        let hidden = collapsed ? Set(groups.flatMap { $0.dropFirst() }) : []
        let visible = items.filter { !hidden.contains($0.id) }
        return GeometryReader { geometry in
            if geometry.duoPanes != nil, batch?.photos.isEmpty == false {
                DuoWorkspace {
                    gridContents(items, groups: groups, visible: visible)
                } secondary: {
                    VStack(spacing: 6) {
                        phasePicker
                        selectionToolbar
                        if let first = visible.first {
                            let focus = visible.first { $0.id == model.focusedID } ?? first
                            Button { handlePhotoTap(focus) } label: {
                                AssetImage(asset: focus, size: 900)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("打开当前照片")
                            Text(focus.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        batchDecisionDock
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .photoGlass(cornerRadius: 24).padding(8)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("duo-grid-tools")
                }
            } else {
                VStack(spacing: 0) {
                    if batch?.photos.isEmpty == false {
                        phasePicker
                        selectionToolbar
                    }
                    gridContents(items, groups: groups, visible: visible)
                    batchDecisionDock
                }
            }
        }
        .onChange(of: visible.map(\.id)) { _, ids in
            if !selected.isEmpty { selected.formIntersection(ids) }
        }
    }

    private func gridContents(_ items: [LocalAsset], groups: [[String]], visible: [LocalAsset]) -> some View {
        ScrollView {
            importPrompt
            if !items.isEmpty {
                HStack {
                    Text(multi ? "已选 \(selected.count) 张" : "\(items.count) 张" + (groups.isEmpty ? "" : " · \(groups.count) 组相似"))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Spacer()
                    if multi {
                        Button(selected.count == visible.count ? "取消全选" : "全选可见") {
                            selected = selected.count == visible.count ? [] : Set(visible.map(\.id))
                        }
                    } else if let first = items.first {
                        Button { handlePhotoTap(first) } label: {
                            Label(reviewed ? "回看" : round == .coarse ? "开始初筛" : "开始精筛", systemImage: "play.fill")
                        }
                    }
                }.font(.subheadline.weight(.semibold)).padding(.horizontal, 14).frame(minHeight: 40)
                photoGrid(visible, groups: groups)
            } else if batch?.photos.isEmpty == false {
                filteredEmptyState
            }
        }
    }

    private var phasePicker: some View {
        JourneySteps(active: filing ? .library : round == .coarse ? .coarse : .fine,
                     journey: journey, choose: go)
    }

    private var selectionToolbar: some View {
        HStack {
            Button(reviewed ? "待处理" : "已处理") {
                reviewed.toggle()
                selected.removeAll()
            }
            Button(filterButtonTitle, systemImage: "line.3.horizontal.decrease") { showFilters = true }
                .accessibilityIdentifier("selection-filter-button")
            Spacer()
            Button(multi ? "完成选择" : "选择") {
                multi.toggle()
                selected.removeAll()
            }
        }
        .font(.subheadline.weight(.medium))
        .buttonStyle(.borderless)
        .tint(PhotoPalette.accent)
        .frame(minHeight: 40).padding(.horizontal, 16)
    }

    private var filterButtonTitle: String {
        filterCount == 0 ? "筛选" : "筛选 · \(filterCount)"
    }

    @ViewBuilder private var importPrompt: some View {
        if batch?.photos.isEmpty == true {
            VStack(spacing: 14) {
                Image(systemName: "rectangle.stack.badge.plus")
                    .font(.system(size: 42, weight: .light)).foregroundStyle(PhotoPalette.accent)
                    .frame(height: 64)
                Text("选择照片来源").font(.title2.bold())
                Text("导入  ›  初筛  ›  精筛  ›  入库  ›  拼图")
                    .font(.subheadline.weight(.medium)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
                Button { importSheet = true } label: {
                    Label("从相册读取", systemImage: "photo.on.rectangle")
                        .frame(maxWidth: .infinity, minHeight: 52)
                }
                .buttonStyle(.borderedProminent)
                .foregroundStyle(PhotoPalette.onAccent)
                Button {
                    reconnecting = false
                    fileImporter = true
                } label: {
                    Label("存储卡／文件夹", systemImage: "folder")
                        .frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(.bordered)
            }
            .tint(PhotoPalette.accent)
            .padding(20).frame(maxWidth: 480)
        }
    }

    private func photoGrid(_ items: [LocalAsset], groups: [[String]]) -> some View {
        let labels = SelectionPresentation.badges(groups: groups, lookup: model.assetByID)
        let decisions = Dictionary((batch?.photos ?? []).map { ($0.assetID, round == .coarse ? $0.coarse : $0.fine) }, uniquingKeysWith: { first, _ in first })
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: dense ? 96 : 148), spacing: 5)], spacing: 6) {
            ForEach(items) { asset in
                SelectionPhotoCard(asset: asset, similarityLabel: labels[asset.id],
                    decision: decisions[asset.id] ?? .unseen, showLabels: round == .fine && !dense,
                    isSelected: selected.contains(asset.id), choosing: multi,
                    onTap: { handlePhotoTap(asset) }, onLongPress: { handlePhotoLongPress(asset) })
            }
        }.padding(.horizontal, 6).padding(.bottom)
    }

    private var filteredEmptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: emptyStateSymbol).font(.largeTitle).foregroundStyle(PhotoPalette.accent)
            Text(hasActiveFilters ? emptyStateTitle : reviewed ? "还没有已处理的照片" : emptyStateTitle).font(.headline)
            if hasActiveFilters {
                Button("清除筛选条件") { tags.removeAll(); query = ""; focalClasses.removeAll(); orientations.removeAll() }
            } else if reviewed {
                Button("返回待处理") { reviewed = false }
            } else {
                Button(nextAction, action: advance)
                    .buttonStyle(.borderedProminent).foregroundStyle(PhotoPalette.onAccent)
            }
        }.padding(32).frame(maxWidth: .infinity).buttonStyle(.bordered)
    }

    @ViewBuilder private var batchDecisionDock: some View {
        if !selected.isEmpty {
            DecisionButtons(round: round) { decision in
                if model.decide(batchID: batchID, ids: Array(selected), round: round, decision: decision, next: nil) {
                    selected.removeAll()
                }
            }
            .padding()
        }
    }

    private var batchMenu: some View {
        Menu {
            Button("从相册读取", systemImage: "photo.on.rectangle") { importSheet = true }
            Button("存储卡／文件夹", systemImage: "folder") { reconnecting = false; fileImporter = true }
            Button(dense ? "大图网格" : "紧凑网格", systemImage: dense ? "square.grid.2x2" : "square.grid.3x3") { dense.toggle() }
            Button(collapsed ? "全部展开" : "全部叠放") { collapsed.toggle() }
            if model.state.undo.last?.batchID == batchID {
                Button("撤销上次决定", systemImage: "arrow.uturn.backward") {
                    model.undo()
                    go(journey.coarseLeft > 0 ? .coarse : .fine)
                }
            }
            Button("重新连接来源文件夹") { reconnecting = true; fileImporter = true }
            Button("保存当前范围的离线原片") { Task { await model.copySelected(photos.map(\.id), includePhotos: true) } }
            Button("重新生成缺失预览") { model.startMediaPreparation() }
            Button("继续复制入选原片") { Task { await model.copySelected((batch?.photos ?? []).filter(\.finalist).map(\.assetID)) } }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityIdentifier("selection-grid-menu")
    }

    private var selectionFilterSheet: some View {
        NavigationStack {
            ScrollView {
                SelectionFilterContent(
                    mode: round == .coarse ? .coarse : .fine,
                    assets: stagePhotos,
                    tagLibrary: model.state.tags,
                    query: query,
                    selectedTags: tags,
                    selectedFocalClasses: focalClasses,
                    selectedOrientations: orientations,
                    matchesAny: any,
                    onSearchChange: { query = $0 },
                    onTagsChange: { tags = $0 },
                    onFocalClassesChange: { focalClasses = $0 },
                    onOrientationsChange: { orientations = $0 },
                    onMatchesAnyChange: { any = $0 },
                    onRequestFocalMetadata: { ids in Task { await model.loadFocalMetadata(assetIDs: ids) } },
                    onRetryFocalMetadata: { ids in Task { await model.retryFocalMetadata(assetIDs: ids) } }
                )
            }
            .scrollIndicators(.hidden)
            .navigationTitle(round == .coarse ? "焦段与方向" : "搜索与标签")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { showFilters = false } } }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func handlePhotoTap(_ asset: LocalAsset) {
        if multi {
            if !selected.insert(asset.id).inserted { selected.remove(asset.id) }
        } else {
            model.focusedID = asset.id
            immersive = asset
        }
    }

    private func handlePhotoLongPress(_ asset: LocalAsset) {
        multi = true
        selected.insert(asset.id)
    }

    private func handleFileImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            Task {
                if reconnecting, let folder = urls.first {
                    await model.reconnect(folder, batchID: batchID)
                } else {
                    await model.importFiles(urls, batchID: batchID)
                }
            }
        case .failure(let error):
            model.error = error.localizedDescription
        }
    }

}

private struct SelectionPhotoCard: View {
    let asset: LocalAsset
    let similarityLabel: String?
    let decision: Decision
    let showLabels: Bool
    let isSelected: Bool
    let choosing: Bool
    let onTap: () -> Void
    let onLongPress: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            AssetImage(asset: asset, size: 480, fill: true, aspect: 1)
                .overlay(alignment: .bottomLeading) {
                    if let similarityLabel {
                        Label(similarityLabel, systemImage: "square.stack.fill")
                            .font(.caption2.bold()).padding(.horizontal, 8).padding(.vertical, 5)
                            .foregroundStyle(.white).background(.black.opacity(0.56), in: Capsule())
                            .padding(6).accessibilityIdentifier("similarity-label-\(asset.id)")
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if choosing || decision != .unseen {
                        Image(systemName: choosing ? (isSelected ? "checkmark.circle.fill" : "circle") :
                            decision == .keep ? "checkmark" : decision == .reject ? "xmark" : "bookmark.fill")
                            .font(.subheadline.bold()).foregroundStyle(.white).frame(width: 30, height: 30)
                            .background(isSelected ? PhotoPalette.accent : Color.black.opacity(0.48), in: Circle()).padding(6)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(isSelected ? PhotoPalette.accent : .clear, lineWidth: 3) }
            if showLabels, let analysis = asset.analysis {
                Text(analysis.labels.joined(separator: " · ")).font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4).padding(.bottom, 5)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel([asset.name, similarityLabel].compactMap { $0 }.joined(separator: "，"))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("photo-card-" + asset.id)
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .onLongPressGesture(perform: onLongPress)
    }
}

struct AlbumImportView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    let batchID: String
    @State private var start = Calendar.current.date(byAdding: .month, value: -1, to: Date())!
    @State private var end = Date()
    @State private var albums: [(String, String)] = []
    @State private var album = ""
    @State private var count: Int?
    @State private var status: PHAuthorizationStatus = .notDetermined
    @State private var rangePicker = false
    @State private var rangePhotos: [LocalAsset] = []
    @State private var notice = ""
    private var request: PhotoRangeRequest {
        PhotoRangeRequest(start: Calendar.current.startOfDay(for: start), end: endExclusive, albumID: album.isEmpty ? nil : album)
    }
    private var endExclusive: Date { Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: max(start, end)))! }
    private var authorized: Bool { status == .authorized || status == .limited }
    var body: some View {
        Form {
            if authorized {
                Section {
                    Picker("相册", selection: $album) { Text("全部已授权照片").tag(""); ForEach(albums, id: \.0) { Text($0.1).tag($0.0) } }
                    HStack {
                        ForEach([1, 7, 30], id: \.self) { days in
                            Button(days == 1 ? "今天" : "近 \(days) 天") {
                                end = Date()
                                start = Calendar.current.date(byAdding: .day, value: 1 - days, to: end)!
                            }.buttonStyle(.bordered).frame(maxWidth: .infinity)
                        }
                    }
                    DatePicker("开始", selection: $start, in: ...Date(), displayedComponents: .date)
                    DatePicker("结束", selection: $end, in: Calendar.current.startOfDay(for: start)..., displayedComponents: .date)
                }
                Section {
                    Button {
                        importRange(nil)
                    } label: {
                        Label(count.map { "读取全部 \($0) 张" } ?? "正在统计", systemImage: "photo.stack")
                            .frame(maxWidth: .infinity, minHeight: 36)
                    }.buttonStyle(.borderedProminent).foregroundStyle(PhotoPalette.onAccent)
                    Button("预览并选择范围内的照片") { rangePicker = true }
                } footer: {
                    Text("只连接相册。iCloud 照片优先显示缩略图。")
                }.disabled(model.busy || (count ?? 0) == 0)
                Toggle("允许从 iCloud 下载原片", isOn: $model.allowCloudDownload)
                if !notice.isEmpty { Text(notice).foregroundStyle(.secondary) }
            }
            if status == .limited || status == .denied || status == .restricted {
                Section {
                    Text(status == .limited ? "目前只能使用部分照片" : "请允许访问照片，或返回后从文件导入")
                    Button("打开系统设置") { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }
                }
            }
        }
        .scrollContentBackground(.hidden).photoBackdrop()
        .navigationTitle("从相册读取").toolbar { Button("取消") { dismiss() } }
        .sheet(isPresented: $rangePicker) {
            NavigationStack {
                PhotoRangePicker(assets: rangePhotos) { ids in importRange(ids) }
                    .overlay { if rangePhotos.isEmpty { ProgressView() } }
                    .task {
                        rangePhotos = []
                        do {
                            for try await chunk in request.references(preview: true) {
                                try Task.checkCancellation()
                                rangePhotos += chunk
                            }
                            if rangePhotos.isEmpty && !Task.isCancelled { rangePicker = false; notice = "没有可用照片" }
                        } catch {
                            if !Task.isCancelled { notice = error.localizedDescription; rangePicker = false }
                        }
                    }
            }
        }
        .task {
            status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            guard authorized else { return }
            let fetched = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
            fetched.enumerateObjects { value, _, _ in albums.append((value.localIdentifier, value.localizedTitle ?? "相册")) }
        }
        .onChange(of: start) { if start > end { end = start } }
        .task(id: requestKey) {
            guard authorized else { return }
            count = nil; notice = ""
            do {
                let total = try await request.count()
                try Task.checkCancellation()
                count = total
            } catch { if !Task.isCancelled { notice = error.localizedDescription } }
        }
    }
    private var requestKey: String { "\(status.rawValue)-\(album)-\(start.timeIntervalSince1970)-\(end.timeIntervalSince1970)" }
    private func importRange(_ ids: Set<String>?) {
        let range = request
        rangePicker = false
        dismiss()
        Task { await model.importPhotos(start: range.start, end: range.end, albumID: range.albumID, batchID: batchID, selectedIDs: ids) }
    }
}
/// Small, pure presentation rules for similar-photo selection. Keeping the
/// ordering and duplicate wording separate makes the multi-photo behavior
/// testable without launching a gallery or loading image data.
enum SelectionPresentation {
    static func activeGroup(for assetID: String, in photoIDs: [String], groups: [[String]]) -> [String] {
        guard let group = groups.first(where: { $0.contains(assetID) && $0.count > 1 }) else { return [] }
        let members = Set(group)
        return photoIDs.filter { members.contains($0) }
    }

    static func scopedGroups(_ photoIDs: [String], groups: [[String]]) -> [[String]] {
        let positions = Dictionary(photoIDs.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        return groups.compactMap { group in
            guard group.count > 1 else { return nil }
            let members = group.compactMap { positions[$0] }.sorted().map { photoIDs[$0] }
            return members.count > 1 ? members : nil
        }
    }

    static func badges(groups: [[String]], lookup: [String: LocalAsset]) -> [String: String] {
        var labels: [String: String] = [:]
        for group in groups {
            let counts = Dictionary(group.compactMap { lookup[$0]?.digest }.map { ($0, 1) }, uniquingKeysWith: +)
            for id in group {
                let count = lookup[id]?.digest.flatMap { counts[$0] } ?? 0
                labels[id] = count > 1 ? "重复 \(count)" : "相似 \(group.count)"
            }
        }
        return labels
    }

    static func immersiveOrder(_ photoIDs: [String], groups: [[String]]) -> [String] {
        let scoped = scopedGroups(photoIDs, groups: groups)
        let byFirst = Dictionary(scoped.map { ($0[0], $0) }, uniquingKeysWith: { first, _ in first })
        var visited = Set<String>()
        var result = [String]()
        for id in photoIDs where !visited.contains(id) {
            for member in byFirst[id] ?? [id] where visited.insert(member).inserted { result.append(member) }
        }
        return result
    }

    static func comparisonWindow(_ group: [String], currentID: String, limit: Int = 3) -> [String] {
        guard limit > 0, let currentIndex = group.firstIndex(of: currentID) else { return [] }
        let start = max(0, currentIndex - limit / 2)
        let end = min(group.count, start + limit)
        let adjustedStart = max(0, end - limit)
        return Array(group[adjustedStart..<end])
    }

    static func nextUnresolvedID(in photoIDs: [String], after currentID: String, unresolved: Set<String>) -> String? {
        guard photoIDs.count > 1, let currentIndex = photoIDs.firstIndex(of: currentID) else { return nil }
        for offset in 1..<photoIDs.count {
            let id = photoIDs[(currentIndex + offset) % photoIDs.count]
            if unresolved.contains(id) { return id }
        }
        return nil
    }

    static func nextUnvisitedID(in photoIDs: [String], after currentID: String, visited: Set<String>) -> String? {
        guard photoIDs.count > 1, let currentIndex = photoIDs.firstIndex(of: currentID) else { return nil }
        for offset in 1..<photoIDs.count {
            let id = photoIDs[(currentIndex + offset) % photoIDs.count]
            if !visited.contains(id) { return id }
        }
        return nil
    }

    static func badge(for assetID: String, groups: [[String]], assets: [LocalAsset]) -> String? {
        guard let group = groups.first(where: { $0.contains(assetID) && $0.count > 1 }),
              let asset = assets.first(where: { $0.id == assetID }) else { return nil }
        if let digest = asset.digest {
            let duplicateCount = group.filter { id in assets.first(where: { $0.id == id })?.digest == digest }.count
            if duplicateCount > 1 { return "重复 \(duplicateCount)" }
        }
        return "相似 \(group.count)"
    }

    static func notice(for assetID: String, in photoIDs: [String], groups: [[String]], assets: [LocalAsset]) -> String? {
        let members = activeGroup(for: assetID, in: photoIDs, groups: groups)
        guard members.count > 1 else { return nil }
        if let digest = assets.first(where: { $0.id == assetID })?.digest {
            let duplicateCount = members.filter { id in assets.first(where: { $0.id == id })?.digest == digest }.count
            if duplicateCount > 1 { return "完全重复 · \(duplicateCount) 张" }
        }
        return "相似照片 · \(members.count) 张"
    }
}

extension TagDomain {
    var title: String {
        switch self {
        case .subject: "主体"
        case .distance: "景别"
        case .environment: "环境"
        case .style: "风格"
        case .other: "其他"
        }
    }
}

/// Compatibility filter used by a portfolio detail view. The caller passes
/// only that portfolio's assets so labels from unrelated collections are not
/// suggested here.
struct TagFilterView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    var assets: [LocalAsset]? = nil
    @Binding var selected: Set<String>
    @Binding var any: Bool

    init(assets: [LocalAsset]? = nil, selected: Binding<Set<String>>, any: Binding<Bool>) {
        self.assets = assets
        self._selected = selected
        self._any = any
    }

    private var availableTags: [LibraryTag] {
        let labels = Set((assets ?? model.state.assets).flatMap { $0.analysis?.labels ?? [] })
        let known = model.state.tags.filter { labels.contains($0.name) }
        let knownNames = Set(known.map(\.name))
        return known + labels.subtracting(knownNames).sorted().map { LibraryTag($0, .other) }
    }

    var body: some View {
        Form {
            Toggle("满足任一标签", isOn: $any)
            ForEach(TagDomain.allCases, id: \.self) { domain in
                let tags = availableTags.filter { $0.domain == domain }
                if !tags.isEmpty {
                    DisclosureGroup {
                        ForEach(tags) { tag in
                            Button {
                                if !selected.insert(tag.name).inserted { selected.remove(tag.name) }
                            } label: {
                                HStack {
                                    Text(tag.name)
                                    Spacer()
                                    if selected.contains(tag.name) {
                                        Image(systemName: "checkmark.circle.fill").foregroundStyle(PhotoPalette.accent)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    } label: {
                        HStack {
                            Text(domain.title)
                            let count = tags.filter { selected.contains($0.name) }.count
                            if count > 0 { Text("\(count)").font(.caption).foregroundStyle(PhotoPalette.accent) }
                        }
                    }
                }
            }
            if availableTags.isEmpty {
                Text("当前作品集还没有 AI 标签").font(.caption).foregroundStyle(.secondary)
            }
            Button("清除已选标签") { selected.removeAll() }
        }
        .scrollContentBackground(.hidden)
        .photoBackdrop()
        .navigationTitle("标签筛选")
        .toolbar { Button("完成") { dismiss() } }
    }
}

struct DecisionButtons: View {
    let round: SelectionRound
    let action: (Decision) -> Void
    var body: some View {
        HStack(spacing: 0) {
            if round == .coarse {
                decision("待定", .pending, "bookmark")
                divider
            }
            decision("保留", .keep, "checkmark")
            divider
            decision("不要", .reject, "xmark")
        }
        .frame(maxWidth: round == .coarse ? 306 : 216)
        .photoGlass(cornerRadius: 32)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("immersive-decision-dock")
    }

    private var divider: some View {
        Rectangle().fill(.primary.opacity(0.16)).frame(width: 1, height: 19).accessibilityHidden(true)
    }

    private func decision(_ name: String, _ value: Decision, _ symbol: String) -> some View {
        let identifier = value == .keep ? "keep" : value == .reject ? "reject" : "pending"
        return Button { action(value) } label: {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(value == .keep ? PhotoPalette.accent : Color.primary)
                Text(name).font(.subheadline.weight(.medium)).lineLimit(1).minimumScaleFactor(0.75)
            }
            .frame(minWidth: 56, maxWidth: .infinity, minHeight: 58)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityIdentifier("immersive-decision-\(identifier)")
    }
}
private struct ImmersiveControlLayer: View {
    @Environment(\.photoToolbarEdge) private var toolbarEdge
    let groupNotice: String?
    let round: SelectionRound?
    let finished: Bool
    let onClose: () -> Void
    let onFinish: () -> Void
    let completionTitle: String
    let onDecision: (Decision) -> Void
    let strip: [LocalAsset]
    let focusID: String?
    let onFocus: (String) -> Void

    var body: some View {
        GeometryReader { proxy in
            let region = controlRegion(in: proxy)
            let insets = reservedInsets(in: proxy, within: region)
            ZStack {
                Color.clear
                    .allowsHitTesting(false)
                    .frame(width: region.width, height: region.height)
                    .overlay {
                        if proxy.duoPanes != nil, !finished {
                            previewStrip(in: region.size)
                                .padding(.leading, toolbarEdge == nil ? 72 : 12)
                                .padding(.trailing, 12)
                                .padding(.bottom, region.height > 350 ? 48 : 26)
                        }
                    }
                    .overlay(alignment: .topLeading) {
                        if toolbarEdge == nil { backControl.padding(.leading, 12).padding(.top, insets.top + 6) }
                    }
                    .overlay(alignment: .bottom) {
                        if finished || round != nil || groupNotice != nil {
                            VStack(spacing: 8) {
                                if let groupNotice {
                                    Label(groupNotice, systemImage: "square.stack.3d.up")
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 12).padding(.vertical, 8)
                                        .photoGlass(cornerRadius: 18)
                                        .accessibilityIdentifier("immersive-group-notice")
                                }
                                if finished {
                                    HStack(spacing: 12) {
                                        Label("已完成", systemImage: "checkmark.circle.fill")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                        Button(action: onFinish) {
                                            Text(completionTitle)
                                                .font(.subheadline.weight(.semibold))
                                                .frame(minWidth: 76, minHeight: 56)
                                                .background(PhotoPalette.accent, in: Capsule())
                                                .foregroundStyle(PhotoPalette.onAccent)
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityIdentifier("immersive-finish")
                                    }
                                    .padding(.horizontal, 10).padding(.vertical, 5)
                                    .photoGlass(cornerRadius: 28)
                                } else {
                                    if let round {
                                        DecisionButtons(round: round, action: onDecision)
                                    }
                                }
                            }
                            .padding(.bottom, insets.bottom + 10)
                            .frame(maxWidth: min(480, max(0, region.width - 24)))
                            .frame(maxWidth: .infinity)
                        }
                    }
                    .position(x: region.midX, y: region.midY)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .toolbar {
            if toolbarEdge != nil {
                ToolbarItem(placement: .topBarLeading) {
                    Button("返回", systemImage: "chevron.backward", action: onClose)
                        .frame(minWidth: 56, minHeight: 56)
                        .accessibilityIdentifier("immersive-back")
                }
            }
        }
    }

    @ViewBuilder private func previewStrip(in size: CGSize) -> some View {
        let short = size.height < 350
        if size.height >= 265 {
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                HStack(spacing: 8) {
                    ForEach(strip) { asset in
                        Button { onFocus(asset.id) } label: {
                            Color.clear.overlay {
                                AssetImage(asset: asset, size: 480, fill: true)
                                    .allowsHitTesting(false)
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12)
                                .strokeBorder(asset.id == focusID ? PhotoPalette.accent : .white.opacity(0.2),
                                              lineWidth: asset.id == focusID ? 3 : 1))
                            .opacity(asset.id == focusID ? 1 : 0.76)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("切换到" + asset.name)
                        .accessibilityAddTraits(asset.id == focusID ? .isSelected : [])
                    }
                }
                .frame(maxWidth: min(470, CGFloat(strip.count) * 142), maxHeight: min(148, size.height * (short ? 0.20 : 0.26)))
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("duo-selection-strip")
        }
    }

    private var backControl: some View {
        Button(action: onClose) {
            Image(systemName: "chevron.backward")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 46, height: 46)
                .contentShape(Circle())
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.14), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("返回")
        .accessibilityIdentifier("immersive-back")
    }

    private func controlRegion(in proxy: GeometryProxy) -> CGRect {
        proxy.duoPanes?.tools ?? CGRect(origin: .zero, size: proxy.size)
    }

    private func reservedInsets(in proxy: GeometryProxy, within region: CGRect) -> (top: CGFloat, bottom: CGFloat) {
        #if compiler(>=6.4)
        if #available(iOS 27.1, *) {
            let regions = proxy.reservedRegions(kind: .occlusion).filter(\.isActive)
            let topBand = CGRect(x: region.minX, y: region.minY, width: region.width, height: min(96, region.height))
            let bottomBand = CGRect(x: region.minX, y: max(region.minY, region.maxY - 96), width: region.width, height: min(96, region.height))
            let top = regions
                .filter { $0.frame.intersects(topBand) }
                .map { max(0, $0.frame.maxY - region.minY) + 8 }
                .max() ?? 0
            let bottom = regions
                .filter { $0.frame.intersects(bottomBand) }
                .map { max(0, region.maxY - $0.frame.minY) + 8 }
                .max() ?? 0
            return (top, bottom)
        }
        #endif
        return (0, 0)
    }
}
struct ImmersiveView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var ids: [String]
    let initialID: String
    let batchID: String?
    let round: SelectionRound
    @State private var index = 0
    @GestureState private var swipe: CGFloat = 0
    @State private var magnifying = false
    @State private var scale: CGFloat = 1
    @State private var scaleBase: CGFloat = 1
    @State private var offset = CGSize.zero
    @State private var baseOffset = CGSize.zero
    @State private var finished = false
    @State private var visitedReviewIDs = Set<String>()
    @State private var showOriginal = false
    @State private var exported: URL?
    @State private var exportError: String?
    @State private var exporting = false
    let reviewed: Bool
    let onComplete: (() -> Void)?
    let completionTitle: String?
    init(ids: [String], initialID: String, batchID: String?, round: SelectionRound, reviewed: Bool = false,
         onComplete: (() -> Void)? = nil, completionTitle: String? = nil) {
        _ids = State(initialValue: ids)
        _index = State(initialValue: ids.firstIndex(of: initialID) ?? 0)
        self.initialID = initialID; self.batchID = batchID; self.round = round; self.reviewed = reviewed
        self.onComplete = onComplete; self.completionTitle = completionTitle
    }
    var current: LocalAsset? { ids.indices.contains(index) ? model.assetByID[ids[index]] : nil }
    /// Share of the canvas reserved for the neighbouring photos.
    private let neighbourShare: CGFloat = 0.052
    private var hasPrevious: Bool { index > 0 }
    private var hasNext: Bool { index < ids.count - 1 }
    private var currentAspect: CGFloat { current.map { assetAspect($0) } ?? 1 }
    private var activeGroup: [String] {
        guard let id = current?.id else { return [] }
        return SelectionPresentation.activeGroup(for: id, in: ids, groups: model.groups)
    }
    private var groupNotice: String? {
        guard batchID != nil, let id = current?.id else { return nil }
        return SelectionPresentation.notice(for: id, in: ids, groups: model.groups, assets: model.state.assets)
    }
    private var stripAssets: [LocalAsset] {
        guard let id = current?.id else { return [] }
        let members = activeGroup
        return SelectionPresentation.comparisonWindow(members.count > 1 ? members : ids, currentID: id)
            .compactMap { model.assetByID[$0] }
    }
    @Environment(\.photoToolbarEdge) private var toolbarEdge
    var body: some View {
        NavigationStack {
            workspace
                .overlay(alignment: .topTrailing) {
                    if batchID == nil, let current {
                        galleryActions(for: current).padding(12)
                    }
                }
                .navigationBarTitleDisplayMode(.inline)
                .toolbarVisibility(toolbarEdge == nil ? .hidden : .visible, for: .navigationBar)
                .toolbarBackground(.hidden, for: .navigationBar)
        }
        .preferredColorScheme(.dark)
        .photoStudioChrome()
    }

    private func galleryActions(for asset: LocalAsset) -> some View {
        Menu {
            Button(showOriginal ? "查看预览" : "查看原图", systemImage: "viewfinder") {
                showOriginal.toggle()
            }
            Button("分享原片", systemImage: "square.and.arrow.up") {
                exporting = true
                Task {
                    defer { exporting = false }
                    do {
                        let url = try await model.media.exportOriginal(asset, allowNetwork: model.allowCloudDownload)
                        if asset.id == current?.id { exported = url }
                    } catch { exportError = error.localizedDescription }
                }
            }
        } label: {
            Image(systemName: "ellipsis").frame(width: 46, height: 46)
                .background(.ultraThinMaterial, in: Circle())
        }
        .disabled(exporting)
        .accessibilityLabel("照片操作")
        .accessibilityIdentifier("gallery-actions")
        .sheet(isPresented: Binding(get: { exported != nil }, set: { if !$0 { exported = nil } })) {
            if let exported { ShareSheet(items: [exported]) }
        }
        .alert("未能分享原片", isPresented: Binding(get: { exportError != nil }, set: { if !$0 { exportError = nil } })) {
            Button("好") { exportError = nil }
        } message: { Text(exportError ?? "") }
    }

    private var workspace: some View {
        DuoLayout(hinge: model.hinge, style: .immersive) {
            ImmersiveControlLayer(
                groupNotice: groupNotice,
                round: batchID == nil ? nil : round,
                finished: finished,
                onClose: { dismiss() },
                onFinish: {
                    onComplete?()
                    dismiss()
                },
                completionTitle: completionTitle ?? "完成",
                onDecision: { decision in
                    guard let batchID, let current, !finished else { return }
                    let next = nextPhoto(after: current.id)
                    if model.decide(batchID: batchID, ids: [current.id], round: round, decision: decision, next: next) {
                        if reviewed { visitedReviewIDs.insert(current.id) }
                        if let next { move(to: next) } else { finished = true }
                    }
                },
                strip: stripAssets, focusID: current?.id, onFocus: move(to:)
            )
        } secondary: {
            GeometryReader { geometry in
                let region = geometry.duoPanes?.photo ?? CGRect(origin: .zero, size: geometry.size)
                canvas(size: region.size, divided: geometry.duoPanes != nil)
                    .offset(x: swipe)
                    .animation(.snappy(duration: 0.18), value: swipe == 0)
                    .accessibilityElement(children: .contain).accessibilityIdentifier("immersive-canvas")
                    .contentShape(Rectangle())
                    .gesture(MagnifyGesture().onChanged { magnifying = true; scale = min(8, max(1, scaleBase * $0.magnification)) }.onEnded { _ in magnifying = false; scaleBase = scale; if scale <= 1 { offset = .zero; baseOffset = .zero } })
                    .simultaneousGesture(DragGesture().updating($swipe) { value, state, _ in
                        guard !magnifying, scale <= 1.05, !finished, abs(value.translation.width) > abs(value.translation.height) * 1.5 else { return }
                        state = max(-70, min(70, value.translation.width * 0.35))
                    }.onChanged { value in if scale > 1.05 { offset = CGSize(width: baseOffset.width + value.translation.width, height: baseOffset.height + value.translation.height) } }.onEnded { value in
                        if scale > 1.05 { baseOffset = offset }
                        else if !magnifying && !finished && abs(value.translation.width) > 28 && abs(value.predictedEndTranslation.width) > 65 && abs(value.translation.width) > abs(value.translation.height) * 1.5 { move(value.translation.width < 0 ? 1 : -1) }
                    })
                    .onTapGesture(count: 2) { scale = scale > 1 ? 1 : 2; scaleBase = scale; offset = .zero; baseOffset = .zero }
                    .position(x: region.midX, y: region.midY)
                    .onChange(of: region.size) { _, _ in resetZoom() }
            }
            // Let the photo extend behind the Duo status rail while keeping
            // touch controls in the system-provided safe region.
            .ignoresSafeArea(.container, edges: .horizontal)
        }
        .background {
            GeometryReader { proxy in
                blurredBackdrop.frame(width: proxy.size.width, height: proxy.size.height).clipped()
            }.ignoresSafeArea()
        }
        .photoStudioChrome()
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled()
        .onAppear {
            index = ids.firstIndex(of: initialID) ?? 0
            model.focusedID = initialID
            visitedReviewIDs.removeAll()
        }
    }
    @ViewBuilder
    private func canvas(size: CGSize, divided: Bool) -> some View {
        let landscapeOrExpanded = size.width > size.height || size.width >= 610
        if batchID != nil && !divided && activeGroup.count > 1 && landscapeOrExpanded {
            comparisonCanvas(size: size)
        } else {
            singlePhotoCanvas(size: size, divided: divided)
        }
    }

    /// In wide layouts, compare the selected image with at most one group
    /// member on either side. Tapping a comparison frame changes the active
    /// decision target; decisions are still saved for exactly one photo.
    private func comparisonCanvas(size: CGSize) -> some View {
        let visibleIDs = SelectionPresentation.comparisonWindow(activeGroup, currentID: current?.id ?? "")
        return ZStack {
            HStack(spacing: size.width > 900 ? 16 : 10) {
                ForEach(visibleIDs, id: \.self) { id in
                    if let asset = model.assetByID[id] {
                        let selected = id == current?.id
                        if selected {
                            comparisonCard(asset, selected: true)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel(asset.name)
                                .accessibilityAddTraits(.isSelected)
                                .accessibilityIdentifier("current-photo")
                                .allowsHitTesting(false)
                        } else {
                            Button {
                                if let nextIndex = ids.firstIndex(of: id) { index = nextIndex; resetZoom() }
                            } label: {
                                comparisonCard(asset, selected: false)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(asset.name + ", 相似照片")
                            .accessibilityIdentifier("similar-comparison-photo-\(id)")
                        }
                    }
                }
            }
            .padding(.horizontal, size.width > 900 ? 54 : 44)
            .padding(.vertical, 20)
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }

    private func comparisonCard(_ asset: LocalAsset, selected: Bool) -> some View {
        AssetImage(asset: asset, size: 1600)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .scaleEffect(selected ? scale : 1)
            .offset(x: selected ? offset.width : 0, y: selected ? offset.height : 0)
            .allowsHitTesting(false)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(selected ? PhotoPalette.lightSky : Color.white.opacity(0.34), lineWidth: selected ? 3 : 1)
            }
            .shadow(color: selected ? PhotoPalette.lightSky.opacity(0.20) : .black.opacity(0.16), radius: selected ? 18 : 8, y: 5)
    }

    /// Single-frame mode preserves the whole photograph and uses a softened
    /// copy behind it so portrait images do not leave empty black side bands.
    private func singlePhotoCanvas(size: CGSize, divided: Bool) -> some View {
        let strip = divided ? 0 : size.width * neighbourShare
        let band = size.width - (ids.count > 1 ? 2 * strip : 0)
        let bandCenter = size.width / 2
        var photoWidth = band
        var photoHeight = photoWidth / currentAspect
        if photoHeight > size.height { photoHeight = size.height; photoWidth = photoHeight * currentAspect }
        return ZStack {
            if !divided && hasPrevious { neighbour(delta: -1, width: strip, height: size.height).offset(x: strip / 2 - size.width / 2) }
            if !divided && hasNext { neighbour(delta: 1, width: strip, height: size.height).offset(x: size.width - strip / 2 - size.width / 2) }
            if let current {
                AssetImage(asset: current, size: showOriginal ? 6000 : 1600, original: showOriginal)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(current.name)
                    .accessibilityIdentifier("current-photo")
                    .frame(width: photoWidth, height: photoHeight)
                    .scaleEffect(scale)
                    .offset(x: bandCenter - size.width / 2 + offset.width, y: offset.height)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }

    @ViewBuilder
    private var blurredBackdrop: some View {
        if let current {
            AssetImage(asset: current, size: 240, fill: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .scaleEffect(1.12)
                .blur(radius: 30)
                .overlay(Color.black.opacity(0.28))
        } else {
            Color(white: 0.035)
        }
    }
    @ViewBuilder
    private func neighbour(delta: Int, width: CGFloat, height: CGFloat) -> some View {
        let position = index + delta
        if ids.indices.contains(position), let asset = model.assetByID[ids[position]] {
            // Photos from the same group stay sharp, the rest stay blurred.
            let similar = model.groups.contains { $0.contains(ids[index]) && $0.contains(asset.id) }
            AssetImage(asset: asset, size: 480, fill: true)
                .frame(width: width, height: height)
                .clipped()
                .blur(radius: similar ? 0 : 10)
                .opacity(similar ? 1 : 0.6)
                .allowsHitTesting(false)
        } else {
            Color.clear.frame(width: width, height: height)
        }
    }
    private func nextPhoto(after currentID: String) -> String? {
        if reviewed {
            return SelectionPresentation.nextUnvisitedID(in: ids, after: currentID, visited: visitedReviewIDs)
        }
        guard let batchID,
              let batch = model.state.batches.first(where: { $0.id == batchID }) else { return nil }
        let unresolved = Set(batch.photos.compactMap { photo -> String? in
            let decision = round == .coarse ? photo.coarse : photo.fine
            return decision == .unseen ? photo.assetID : nil
        })
        return SelectionPresentation.nextUnresolvedID(in: ids, after: currentID, unresolved: unresolved)
    }
    private func move(to id: String) {
        guard let nextIndex = ids.firstIndex(of: id) else { return }
        index = nextIndex
        resetZoom()
    }
    func move(_ delta: Int) { index = min(max(0, index + delta), max(0, ids.count - 1)); resetZoom() }
    private func resetZoom() { scale = 1; scaleBase = 1; offset = .zero; baseOffset = .zero; showOriginal = false; model.focusedID = current?.id }
}
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: items, applicationActivities: nil) }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

private struct RangeFrames: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) { value.merge(nextValue(), uniquingKeysWith: { _, new in new }) }
}
struct PhotoRangePicker: View {
    @Environment(\.dismiss) var dismiss
    let assets: [LocalAsset]
    let importSelection: (Set<String>) -> Void
    @State private var selected = Set<String>()
    @State private var selectingRange = false
    @State private var anchor: String?
    @State private var baseline = Set<String>()
    @State private var frames: [String: CGRect] = [:]
    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 100))]) {
                ForEach(assets) { asset in
                    AssetImage(asset: asset, size: 320, fill: true, aspect: 1).overlay(alignment: .topTrailing) { Image(systemName: selected.contains(asset.id) ? "checkmark.circle.fill" : "circle").foregroundStyle(selected.contains(asset.id) ? .orange : .white).padding(4) }
                        .background(GeometryReader { geometry in Color.clear.preference(key: RangeFrames.self, value: [asset.id: geometry.frame(in: .named("range"))]) })
                        .onTapGesture { if selectingRange { if anchor == nil { anchor = asset.id; baseline = selected }; selectThrough(asset.id) } else { toggle(asset.id) } }
                        .onLongPressGesture { selectingRange = true; anchor = asset.id; baseline = selected; if !selected.contains(asset.id) { toggle(asset.id) } }
                }
            }.padding(8)
        }.coordinateSpace(name: "range").onPreferenceChange(RangeFrames.self) { frames = $0 }
            .scrollDisabled(selectingRange)
            .simultaneousGesture(DragGesture(minimumDistance: 10).onChanged { value in
                guard selectingRange else { return }
                if anchor == nil, let first = frames.first(where: { $0.value.contains(value.startLocation) }) { anchor = first.key; baseline = selected }
                if let current = frames.first(where: { $0.value.contains(value.location) }) { selectThrough(current.key) }
            }.onEnded { _ in anchor = nil })
            .navigationTitle("已选 \(selected.count) 张")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("导入") { importSelection(selected) }.disabled(selected.isEmpty) }
                ToolbarItemGroup(placement: .bottomBar) {
                    Button("全选") { selected = Set(assets.map(\.id)) }
                    Button("清空") { selected = []; anchor = nil }
                    Button(selectingRange ? "完成范围选择" : "连续选择") { selectingRange.toggle(); anchor = nil; baseline = selected }
                }
            }
    }
    /// Toggles an individual photo without changing any other selected range.
    private func toggle(_ id: String) {
        if !selected.insert(id).inserted { selected.remove(id) }
    }
    func selectThrough(_ id: String) {
        guard let anchor, let start = assets.firstIndex(where: { $0.id == anchor }), let end = assets.firstIndex(where: { $0.id == id }) else { return }
        let range = assets[min(start, end)...max(start, end)].map(\.id)
        selected = baseline.union(range)
    }
}

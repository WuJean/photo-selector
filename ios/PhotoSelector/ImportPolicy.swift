import Foundation
import Photos
import PhotoCore

enum ImportPolicy {
    static let previewConcurrency = 4
    static let previewWriteBatch = 64
}

/// A vanished album must never silently broaden an import to the whole library.
struct PhotoRangeRequest: Sendable {
    let start: Date
    let end: Date
    let albumID: String?

    private func fetch() throws -> PHFetchResult<PHAsset> {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "mediaType == %d AND creationDate >= %@ AND creationDate < %@", PHAssetMediaType.image.rawValue, start as NSDate, end as NSDate)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        guard let albumID else { return PHAsset.fetchAssets(with: options) }
        guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumID], options: nil).firstObject else {
            throw PhotoError.message("相册已不可用，请重新选择")
        }
        return PHAsset.fetchAssets(in: album, options: options)
    }

    func count() async throws -> Int {
        try await Task.detached { try fetch().count }.value
    }

    func references(selectedIDs: Set<String>? = nil, preview: Bool = false) -> AsyncThrowingStream<[LocalAsset], Error> {
        AsyncThrowingStream { stream in
            let work = Task.detached(priority: .userInitiated) {
                do {
                    let result = try fetch()
                    var chunk = [LocalAsset]()
                    for index in 0..<result.count {
                        try Task.checkCancellation()
                        let photo = result.object(at: index)
                        if let selectedIDs, !selectedIDs.contains(photo.localIdentifier) { continue }
                        let name = preview ? "照片" : (PHAssetResource.assetResources(for: photo).first?.originalFilename ?? "照片.heic")
                        var asset = LocalAsset(source: .photos, sourceID: photo.localIdentifier, name: name)
                        if preview { asset.id = photo.localIdentifier }
                        asset.width = photo.pixelWidth; asset.height = photo.pixelHeight; asset.takenAt = photo.creationDate
                        chunk.append(asset)
                        if chunk.count == 100 { stream.yield(chunk); chunk.removeAll(keepingCapacity: true) }
                    }
                    if !chunk.isEmpty { stream.yield(chunk) }
                    stream.finish()
                } catch { stream.finish(throwing: error) }
            }
            stream.onTermination = { _ in work.cancel() }
        }
    }
}

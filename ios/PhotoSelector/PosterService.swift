import Foundation
import PhotoCore
import UIKit

/// Local poster production for portfolio photographs.
///
/// Every photograph is processed on its own: one artwork, one poster, one
/// file. Nothing is ever combined into a collage.
extension AppModel {
    /// True when an image-generation model is configured and ready.
    var imageModelReady: Bool {
        ImageGeneration.isConfigured(config: aiConfig, key: Keychain.loadImage())
    }

    /// Slideshow and poster previews are always offline artwork. A paid image
    /// request only starts from the explicit portfolio creation screen.
    func artwork(for asset: LocalAsset, photo: UIImage) async -> UIImage {
        if let cached = artworkCache.object(forKey: asset.id as NSString) { return cached }
        let result = await Task.detached(priority: .userInitiated) { LocalArtwork.make(from: photo) }.value
        artworkCache.setObject(result, forKey: asset.id as NSString)
        return result
    }

    /// The editorial poster for one photograph: the Duo canvas split into two
    /// equal halves, photograph on top, artwork and typography underneath.
    func poster(for asset: LocalAsset, portfolio: Portfolio?, index: Int, total: Int) async throws -> UIImage {
        let photo = try await media.image(asset, maxSize: 2000, allowNetwork: allowCloudDownload)
        let artwork = await artwork(for: asset, photo: photo)
        let meta = PosterMeta(
            series: "EDITORIAL POSTER",
            title: portfolio?.name ?? "未命名作品集",
            caption: asset.analysis?.description ?? asset.name,
            location: portfolio?.location ?? "",
            date: asset.takenAt ?? portfolio?.date ?? Date(),
            index: index,
            total: total
        )
        return await Task.detached(priority: .userInitiated) { PosterRenderer.render(photo: photo, artwork: artwork, meta: meta) }.value
    }

    /// Creates one independent poster per photograph in the portfolio and
    /// records each of them as a creation.
    func generatePosters(portfolioID: String) async {
        guard let portfolio = state.portfolios.first(where: { $0.id == portfolioID }) else { return }
        let assets = portfolio.assetIDs.compactMap { assetByID[$0] }
        guard !assets.isEmpty else { notify("这个作品集还没有照片。", title: "无法生成海报"); return }
        busy = true
        defer { busy = false; progress = "" }
        var created = 0
        for (offset, asset) in assets.enumerated() {
            progress = "生成海报 \(offset + 1)/\(assets.count)"
            do {
                let image = try await poster(for: asset, portfolio: portfolio, index: offset + 1, total: assets.count)
                let relative = "posters/\(portfolio.id)/\(asset.id).jpg"
                let url = try media.url(relative)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard let data = image.jpegData(compressionQuality: 0.92) else { throw PhotoError.message("海报编码失败") }
                try data.write(to: url, options: .atomic)
                let creation = Creation(collectionID: portfolio.id, kind: "poster", title: "\(portfolio.name) · \(asset.name)", text: "\(PosterSpec.canvasSize.width) × \(PosterSpec.canvasSize.height) px · 上下各占一半", path: relative, sourceIDs: [asset.id])
                try change { s in
                    s.creations.removeAll { $0.kind == "poster" && $0.collectionID == portfolio.id && $0.sourceIDs == [asset.id] }
                    s.creations.append(creation)
                }
                created += 1
            } catch {
                self.error = "海报保存失败：\(error.localizedDescription)"
            }
        }
        notify("已保存 \(created) / \(assets.count) 张海报。" + (created < assets.count ? "请检查未完成照片的来源和存储空间。" : ""), title: created == assets.count ? "海报已生成" : "部分海报未完成")
    }
}

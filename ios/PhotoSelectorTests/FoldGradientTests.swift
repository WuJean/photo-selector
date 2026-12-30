import XCTest
import PhotoCore
import SwiftUI
import UIKit
@testable import PhotoSelector

/// Pins the crease gradient that appears when the device folds.
@MainActor
final class FoldGradientTests: XCTestCase {
    /// Renders the overlay over a white page and reads pixels back.
    private func render(bands: [CGRect], intensity: Double) -> UIImage? {
        let view = FoldGradientOverlay(bands: bands, intensity: intensity)
            .frame(width: 100, height: 100)
            .background(Color.white)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        return renderer.uiImage
    }

    private func brightness(_ image: UIImage, x: Int, y: Int) -> Double? {
        guard let cgImage = image.cgImage, cgImage.width > x, cgImage.height > y else { return nil }
        var value = [UInt8](repeating: 0, count: 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let bitmap = CGContext(data: &value, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        bitmap.interpolationQuality = .none
        bitmap.draw(cgImage, in: CGRect(x: -x, y: -y, width: cgImage.width, height: cgImage.height))
        return (Double(value[0]) + Double(value[1]) + Double(value[2])) / 3 / 255
    }

    /// The crease is veiled with a gradient, so the middle of the band is
    /// darker than the untouched page.
    func testCreaseIsVeiledWithAGradient() throws {
        let image = try XCTUnwrap(render(bands: [CGRect(x: 40, y: 40, width: 20, height: 20)], intensity: 1))
        let inside = try XCTUnwrap(brightness(image, x: 50, y: 50))
        let outside = try XCTUnwrap(brightness(image, x: 10, y: 10))
        XCTAssertLessThan(inside, outside - 0.05, "折痕处应当被渐变压暗")
    }

    /// The veil is a gradient, not a flat plate: it fades towards the edges of
    /// the band.
    ///
    /// A band that is taller than it is wide is a vertical crease, so the
    /// gradient runs across the band and has to be sampled along x.
    func testCreaseFadesTowardsTheBandEdges() throws {
        let image = try XCTUnwrap(render(bands: [CGRect(x: 40, y: 20, width: 20, height: 60)], intensity: 1))
        let centre = try XCTUnwrap(brightness(image, x: 50, y: 50))
        let edge = try XCTUnwrap(brightness(image, x: 41, y: 50))
        XCTAssertLessThan(centre, edge, "折痕中心应当比边缘更暗")
    }

    /// A flat device shows no crease at all.
    func testFlatDeviceShowsNoCrease() throws {
        let image = try XCTUnwrap(render(bands: [CGRect(x: 40, y: 40, width: 20, height: 20)], intensity: 0))
        let inside = try XCTUnwrap(brightness(image, x: 50, y: 50))
        let outside = try XCTUnwrap(brightness(image, x: 10, y: 10))
        XCTAssertEqual(inside, outside, accuracy: 0.01)
    }

    /// The intensity follows the hinge posture.
    func testPanesTrackAsymmetricAndRotatedDivisions() throws {
        let size = CGSize(width: 847, height: 633)
        for band in [CGRect(x: 366, y: -8, width: 22, height: 690),
                     CGRect(x: -15, y: 297, width: 880, height: 19)] {
            let panes = try XCTUnwrap(DuoPanes(size: size, division: band))
            XCTAssertEqual(panes.sideBySide, band.width < band.height)
            XCTAssertFalse(panes.photo.intersects(band))
            XCTAssertFalse(panes.tools.intersects(band))
            XCTAssertEqual(panes.tools.maxX, size.width)
            XCTAssertEqual(panes.tools.maxY, size.height)
        }
        XCTAssertNil(DuoPanes(size: size, division: .zero))
        XCTAssertNil(DuoPanes(size: size, division: CGRect(x: 1, y: 0, width: 20, height: 633)))
    }

    func testFoldIntensityFollowsTheHingePosture() {
        XCTAssertEqual(HingePosture.fullyOpen.foldIntensity, 0)
        XCTAssertEqual(HingePosture.unknown.foldIntensity, 0)
        XCTAssertGreaterThan(HingePosture.partiallyOpen.foldIntensity, 0)
        XCTAssertEqual(HingePosture.closed.foldIntensity, 1)
    }
}

#if DEBUG
extension FoldGradientTests {
    /// Host the real views on the device display, using an isolated fixture
    /// library. Capture only the fixture view, never the app's original window.
    func testHostedSelectionAndCollageOnActiveDisplay() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = try AppModel(root: directory)
        try UITestFixtures.seed(model)
        let batch = try XCTUnwrap(model.state.batches.first)
        let portfolio = try XCTUnwrap(model.state.portfolios.first)
        var draft = CollageDraft(collectionID: portfolio.id)
        draft.cells = portfolio.assetIDs.prefix(3).map { CollageCell($0) }
        try model.change { $0.drafts = [draft] }
        let ids = model.state.assets.prefix(6).map(\.id)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; window.rootViewController = nil }
        let pages: [(String, AnyView)] = [
            ("粗筛", AnyView(ImmersiveView(ids: ids, initialID: ids[0], batchID: batch.id, round: .coarse))),
            ("拼图", AnyView(NavigationStack { CollageEditor(collectionID: portfolio.id) }))
        ]
        for (name, page) in pages {
            let host = UIHostingController(rootView: page.environmentObject(model))
            window.rootViewController = host
            window.isHidden = false
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(550))
            let bounds = host.view.bounds
            print("Hosted", name, bounds, host.view.safeAreaInsets)
            XCTAssertEqual(bounds.size, window.bounds.size)
            let renderer = UIGraphicsImageRenderer(bounds: bounds)
            let image = renderer.image { _ in
                XCTAssertTrue(host.view.drawHierarchy(in: bounds, afterScreenUpdates: true))
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
            let bitmap = try XCTUnwrap(image.cgImage)
            var samples = [Double]()
            for x in 1...15 {
                for y in 1...15 {
                    samples.append(try XCTUnwrap(brightness(image, x: bitmap.width * x / 16, y: bitmap.height * y / 16)))
                }
            }
            XCTAssertGreaterThan(samples.max()! - samples.min()!, 0.09, "\(name) should not be a blank surface")
        }
    }
}
#endif

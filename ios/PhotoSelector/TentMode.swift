import SwiftUI
import PhotoCore
import UIKit

/// Reveals a view through a soft gradient wipe instead of a hard cut.
struct GradientWipeMask: ViewModifier {
    var progress: Double
    var feather: Double = 0.28

    func body(content: Content) -> some View {
        let edge = progress * (1 + feather)
        content.mask(
            LinearGradient(stops: [
                .init(color: .black, location: 0),
                .init(color: .black, location: max(0, edge - feather)),
                .init(color: .clear, location: min(1, edge)),
                .init(color: .clear, location: 1),
            ], startPoint: .top, endPoint: .bottom)
        )
    }
}

/// The tent presentation flow: ask for a portfolio first, then play it.
struct TentModeFlow: View {
    @EnvironmentObject var model: AppModel
    @State private var playing: Portfolio?
    init(startWith: Portfolio?) {
        _playing = State(initialValue: startWith)
    }

    var body: some View {
        if let playing {
            TentSlideshowView(portfolio: playing)
        } else {
            TentPortfolioPicker { playing = $0 }
        }
    }
}

/// Asks which portfolio the tent presentation should play.
struct TentPortfolioPicker: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    let onPick: (Portfolio) -> Void

    var body: some View {
        NavigationStack {
            List {
                if model.state.portfolios.isEmpty {
                    ContentUnavailableView("还没有作品集", systemImage: "rectangle.stack", description: Text("先在作品集里新建一个，再回来开启帐篷模式。"))
                } else {
                    Section("选择要播放的作品集") {
                        ForEach(model.state.portfolios) { portfolio in
                            Button { onPick(portfolio) } label: {
                                HStack(spacing: 14) {
                                    Image(systemName: "rectangle.stack")
                                        .font(.title3)
                                        .foregroundStyle(PhotoPalette.accent)
                                        .frame(width: 46, height: 52)
                                        .background(PhotoPalette.accent.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(portfolio.name).font(.headline).foregroundStyle(.primary)
                                        Text("\(portfolio.assetIDs.count) 张照片").font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 0)
                                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                }
                            }
                            .accessibilityIdentifier("tent-portfolio-" + portfolio.id)
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .photoBackdrop()
            .navigationTitle("帐篷模式")
            .toolbar { Button("取消") { dismiss() } }
        }
    }
}

/// The tent presentation: a portfolio plays as a slideshow and every
/// photograph dissolves into its own abstract artwork.
struct TentSlideshowView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    let portfolio: Portfolio

    @State private var index = 0
    @State private var phase: Double = 0
    @State private var photo: UIImage?
    @State private var artwork: UIImage?
    private struct PosterPreview: Identifiable {
        let id = UUID()
        let image: UIImage
        let title: String
    }
    @State private var poster: PosterPreview?
    @State private var artworkTask: Task<Void, Never>?
    @State private var posterTask: Task<Void, Never>?
    @State private var slideTask: Task<Void, Never>?
    @State private var paused = false
    @State private var showingActions = false
    @State private var loadFailed = false

    /// Seconds the dissolve takes.
    static let transitionDuration: Double = 4.2
    /// Seconds the finished artwork is held before the next photograph.
    static let holdDuration: Double = 2.6

    private var assets: [LocalAsset] {
        portfolio.assetIDs.compactMap { model.assetByID[$0] }
    }
    private var current: LocalAsset? { assets.indices.contains(index) ? assets[index] : nil }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let photo {
                GeometryReader { proxy in
                    Image(uiImage: photo).resizable().scaledToFill()
                        .frame(width: proxy.size.width, height: proxy.size.height).clipped()
                        .blur(radius: 40).overlay(.black.opacity(0.56))
                }.ignoresSafeArea().allowsHitTesting(false)
            }
            GeometryReader { geometry in
                if geometry.duoPanes != nil || geometry.offersTwoColumns {
                    DuoWorkspace {
                        canvas
                    } secondary: {
                        rail
                    }
                } else {
                    canvas.overlay(alignment: .bottom) {
                        HStack(spacing: 8) {
                            Text("\(min(index + 1, assets.count)) / \(assets.count)")
                                .font(.caption.monospacedDigit())
                                .accessibilityIdentifier("tent-counter")
                            playbackButton
                            posterMenu
                            closeButton
                        }
                        .padding(8).photoGlass(cornerRadius: 24)
                        .frame(maxWidth: 520).padding(8)
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(true)
        .onAppear { start() }
        .onDisappear { stop() }
        .sheet(item: $poster) { preview in
            NavigationStack { PosterSheet(image: preview.image, title: preview.title) }
        }
    }

    // MARK: - Canvas

    private var canvas: some View {
        GeometryReader { geometry in
            ZStack {
                if let photo {
                    Image(uiImage: photo).resizable().scaledToFit().frame(width: geometry.size.width, height: geometry.size.height).clipped()
                        .accessibilityLabel(current?.name ?? "照片").accessibilityIdentifier("tent-ready-photo")
                }
                if photo == nil {
                    if loadFailed {
                        Button("来源不可用 · 重试") { loadArtwork() }.buttonStyle(.bordered)
                    } else { ProgressView().accessibilityIdentifier("tent-loading") }
                }
                if let artwork {
                    Image(uiImage: artwork).resizable().scaledToFill().frame(width: geometry.size.width, height: geometry.size.height).clipped()
                        .modifier(GradientWipeMask(progress: phase))
                }
                // A colour wash travels with the dissolve so the change reads as
                // a film transition rather than a slideshow cut.
                LinearGradient(colors: [.clear, .white.opacity(0.10 * phase), .clear], startPoint: .top, endPoint: .bottom)
                    .blendMode(.plusLighter)
                    .allowsHitTesting(false)
                FilmGrainOverlay(opacity: 0.07 + 0.05 * phase)
                VStack {
                    Spacer()
                    Text(current?.name ?? "")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, geometry.size.height < 490 ? 88 : 92)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("tent-canvas")
        }
    }

    private var rail: some View {
        VStack(spacing: 12) {
            if let photo {
                GeometryReader { proxy in
                    if proxy.size.height > 64 {
                        Image(uiImage: photo).resizable().scaledToFit()
                            .frame(width: proxy.size.width, height: proxy.size.height)
                            .clipShape(RoundedRectangle(cornerRadius: 16))
                            .accessibilityHidden(true)
                    }
                }
                .frame(minHeight: 0, maxHeight: .infinity)
            }
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("帐篷模式")
                        .font(.headline.weight(.semibold))
                    Text(portfolio.name)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Text("\(min(index + 1, assets.count)) / \(assets.count)")
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(.primary.opacity(0.85))
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(PhotoPalette.glassStroke, lineWidth: 1))
                    .accessibilityIdentifier("tent-counter")
            }
            Rectangle()
                .fill(PhotoPalette.glassStroke)
                .frame(height: 1)

            // Keep the two actions used during a slideshow together in a
            // floating glass row. Poster creation is intentionally secondary.
            HStack(spacing: 9) {
                playbackButton
                closeButton
            }

            posterMenu
        }
        .padding(11)
        .photoGlass(cornerRadius: 22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .padding(8)
    }

    /// The playback toggle remains visible and gets the primary visual weight.
    private var playbackButton: some View {
        TentControlButton(
            title: paused ? "继续播放" : "暂停",
            symbol: paused ? "play.fill" : "pause.fill",
            tint: PhotoPalette.accent,
            prominence: .primary,
            identifier: "tent-playback-button"
        ) {
            paused.toggle()
            if paused { slideTask?.cancel() } else { runSlide() }
        }
    }

    private var closeButton: some View {
        Button { dismiss() } label: {
            Image(systemName: "xmark")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 50, height: 50)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().strokeBorder(PhotoPalette.glassStroke, lineWidth: 1))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("关闭")
        .accessibilityHint("退出帐篷模式")
        .accessibilityIdentifier("tent-close-button")
    }

    private var posterMenu: some View {
        Button { showingActions = true } label: {
            Label("海报与更多", systemImage: "ellipsis.circle")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(PhotoPalette.glassStroke, lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("海报与更多")
        .accessibilityIdentifier("tent-more-menu")
        .popover(isPresented: $showingActions) {
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    showingActions = false
                    buildPoster()
                } label: {
                    Label("查看本张海报", systemImage: "doc.richtext")
                        .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
                }.accessibilityIdentifier("tent-poster-button")
                Divider()
                Button {
                    showingActions = false
                    Task { await model.generatePosters(portfolioID: portfolio.id) }
                } label: {
                    Label("生成全部海报", systemImage: "square.stack.3d.up")
                        .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
                }.accessibilityIdentifier("tent-all-posters-button")
            }
            .buttonStyle(.plain).padding(14).frame(width: 232)
            .presentationCompactAdaptation(.popover)
        }
    }

    // MARK: - Playback

    private func start() {
        loadArtwork()
    }

    private func stop() {
        artworkTask?.cancel()
        slideTask?.cancel()
        posterTask?.cancel()
    }

    private func runSlide() {
        slideTask?.cancel()
        guard !paused, artwork != nil || loadFailed else { return }
        slideTask = Task {
            guard !Task.isCancelled else { return }
            if !loadFailed {
                withAnimation(.linear(duration: Self.transitionDuration)) { phase = 1 }
                try? await Task.sleep(for: .seconds(Self.transitionDuration))
            }
            try? await Task.sleep(for: .seconds(Self.holdDuration))
            guard !Task.isCancelled, !paused else { return }
            if showingActions || poster != nil { runSlide(); return }
            advance()
        }
    }

    private func advance() {
        guard assets.count > 1 else { return }
        index = (index + 1) % assets.count
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { phase = 0 }
        loadArtwork()
    }

    private func loadArtwork() {
        guard let current else { return }
        artworkTask?.cancel()
        slideTask?.cancel()
        loadFailed = false
        artwork = nil
        photo = nil
        artworkTask = Task {
            do {
                #if DEBUG
                if ProcessInfo.processInfo.environment["PHOTO_SELECTOR_UI_SLOW_SOURCE"] == "1" {
                    try await Task.sleep(for: .seconds(3.4))
                }
                #endif
                let image = try await model.media.image(current, maxSize: 1800, allowNetwork: model.allowCloudDownload)
                try Task.checkCancellation()
                photo = image
                let result = await model.artwork(for: current, photo: image)
                try Task.checkCancellation()
                artwork = result
            } catch {
                guard !Task.isCancelled else { return }
                loadFailed = true
            }
            runSlide()
        }
    }

    private func buildPoster() {
        guard let current else { return }
        let number = index + 1
        posterTask?.cancel()
        posterTask = Task {
            do {
                let rendered = try await model.poster(for: current, portfolio: portfolio, index: number, total: assets.count)
                try Task.checkCancellation()
                poster = PosterPreview(image: rendered, title: current.name)
            } catch {
                if !Task.isCancelled { model.error = error.localizedDescription }
            }
        }
    }
}

/// A compact, glass-backed tent action with a persistent touch target and a
/// stable accessibility label across Duo postures.
private struct TentControlButton: View {
    enum Prominence: Equatable {
        case primary
        case regular
        case quiet
    }

    let title: String
    let symbol: String
    let tint: Color
    var prominence: Prominence = .regular
    let identifier: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 30, height: 30)
                    .background(tint.opacity(0.14), in: Circle())

                Text(title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 48)
            .background {
                let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    if prominence == .primary {
                        shape.fill(tint.opacity(0.08))
                    }
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(
                        prominence == .quiet ? PhotoPalette.glassStroke.opacity(0.65) : tint.opacity(0.22),
                        lineWidth: 1
                    )
            }
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
    }
}

/// Shows one finished poster.
struct PosterSheet: View {
    @Environment(\.dismiss) var dismiss
    let image: UIImage?
    let title: String

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                if let image {
                    Image(uiImage: image).resizable().scaledToFit()
                        .accessibilityIdentifier("poster-image")
                    ShareLink(item: Image(uiImage: image), preview: SharePreview(title, image: Image(uiImage: image))) {
                        Label("分享海报", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.bordered)
                } else {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 200)
                }
            }.padding(16)
        }
        .scrollContentBackground(.hidden)
        .photoBackdrop()
        .navigationTitle(title)
        .toolbar { Button("完成") { dismiss() } }
    }
}

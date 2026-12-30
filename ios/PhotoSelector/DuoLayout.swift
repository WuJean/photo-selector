import SwiftUI

/// Geometry comes from the current view, in its own coordinate system. A
/// partially open display may be divided vertically *or* horizontally.
struct DuoPanes: Equatable {
    let photo: CGRect
    let tools: CGRect
    let sideBySide: Bool

    init?(size: CGSize, division: CGRect) {
        let bounds = CGRect(origin: .zero, size: size)
        let band = division.intersection(bounds)
        guard !band.isNull, !band.isEmpty else { return nil }
        sideBySide = band.height > band.width
        if sideBySide {
            photo = CGRect(x: 0, y: 0, width: band.minX, height: size.height)
            tools = CGRect(x: band.maxX, y: 0, width: size.width - band.maxX, height: size.height)
        } else {
            photo = CGRect(x: 0, y: 0, width: size.width, height: band.minY)
            tools = CGRect(x: 0, y: band.maxY, width: size.width, height: size.height - band.maxY)
        }
        // A transient strip during a window transition isn't a usable pane.
        guard min(photo.width, tools.width) >= 180, min(photo.height, tools.height) >= 138 else { return nil }
    }
}

extension GeometryProxy {
    var duoPanes: DuoPanes? {
        #if compiler(>=6.4)
        if #available(iOS 27.1, *) {
            for region in reservedRegions(kind: .division) where region.isActive {
                if let panes = DuoPanes(size: size, division: region.frame) { return panes }
            }
        }
        #endif
        return nil
    }

    var offersTwoColumns: Bool {
        if duoPanes != nil { return true }
        return size.width >= 620 && size.height >= 310
    }
}

/// Split around the actual fold when present. Without a division, keep wide
/// windows side by side, including a nearly square unfolded inner display.
struct DuoWorkspace<Primary: View, Secondary: View>: View {
    let primary: Primary
    let secondary: Secondary
    var panelWidth: CGFloat
    init(panelWidth: CGFloat = 336, @ViewBuilder primary: () -> Primary, @ViewBuilder secondary: () -> Secondary) {
        self.primary = primary()
        self.secondary = secondary()
        self.panelWidth = panelWidth
    }

    var body: some View {
        GeometryReader { proxy in
            #if compiler(>=6.4)
            // Without a physical division, the split arrangement can collapse
            // the secondary view on a fully open portrait display. These tools
            // must remain reachable, so use two explicit columns in that case.
            if #available(iOS 27.1, *), let panes = proxy.duoPanes {
                let axes: Axis.Set = panes.sideBySide ? .horizontal : .vertical
                ArrangementView {
                    primary.splitArrangementLayoutSize(minWidth: 200, idealWidth: 480, minHeight: 138, idealHeight: 400)
                } secondary: {
                    secondary.splitArrangementLayoutSize(minWidth: 230, idealWidth: panelWidth, minHeight: 138, idealHeight: 310)
                }
                .arrangementViewStyle(.split.axes(axes))
            } else { columns(width: proxy.size.width) }
            #else
            columns(width: proxy.size.width)
            #endif
        }
    }

    private func columns(width: CGFloat) -> some View {
        HStack(spacing: 10) {
            primary.frame(maxWidth: .infinity)
            secondary.frame(width: min(width * 0.48, panelWidth))
        }
    }
}

enum DuoLayoutStyle: Equatable {
    case split
    case overlay
    /// Full-canvas presentation with controls floating above the content.
    /// Kept distinct from a generic overlay so folded layouts can adapt their
    /// comparison canvas without changing editors that use `.split`.
    case immersive
}

/// Uses system division/occlusion regions on Duo; never guesses hinge angles.
///
/// When the device folds, the crease is covered by a soft gradient so the two
/// halves read as one continuous surface instead of a hard cut.
struct DuoLayout<Primary: View, Secondary: View>: View {
    let primary: Primary
    let secondary: Secondary
    @ObservedObject var hinge: HingeState
    /// The existing split layout remains the default for editors and tent mode.
    var style: DuoLayoutStyle

    /// `hinge` comes first so the call sites can keep using trailing closures.
    init(hinge: HingeState, style: DuoLayoutStyle = .split, @ViewBuilder primary: () -> Primary, @ViewBuilder secondary: () -> Secondary) {
        self.primary = primary(); self.secondary = secondary(); self.hinge = hinge; self.style = style
    }

    var body: some View {
        #if compiler(>=6.4)
        if #available(iOS 27.1, *) {
            if style != .split {
                ZStack { secondary; primary }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .modifier(HingeObserver(state: hinge))
                    .overlay { creaseGradient }
            } else {
                ArrangementView {
                    primary.splitArrangementLayoutSize(minWidth: 200, idealWidth: 600, minHeight: 180, idealHeight: 600)
                } secondary: {
                    secondary.splitArrangementLayoutSize(minWidth: 220, idealWidth: 320, minHeight: 140, idealHeight: 260)
                }.arrangementViewStyle(.split)
                    .modifier(HingeObserver(state: hinge))
                    .overlay { creaseGradient }
            }
        } else { fallback }
        #else
        fallback
        #endif
    }

    @ViewBuilder
    private var creaseGradient: some View {
        #if compiler(>=6.4)
        if #available(iOS 27.1, *) {
            GeometryReader { proxy in
                FoldGradientOverlay(
                    bands: proxy.reservedRegions(kind: .division).filter(\.isActive).map(\.frame),
                    intensity: hinge.posture.foldIntensity
                )
            }
        }
        #endif
    }

    private var fallback: some View {
        GeometryReader { geometry in
            if style != .split {
                ZStack { secondary; primary }
                    .frame(width: geometry.size.width, height: geometry.size.height)
            } else if geometry.size.width >= 700 {
                HStack(spacing: 12) { primary.frame(maxWidth: .infinity, maxHeight: .infinity); secondary.frame(width: 300) }
            } else {
                VStack(spacing: 8) { primary; secondary }
            }
        }
    }
}

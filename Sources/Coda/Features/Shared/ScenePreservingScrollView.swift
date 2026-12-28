import SwiftUI

/// Keep the position with the SwiftUI page, rather than with a UIKit scroll
/// view that navigation can replace when the scene returns to the foreground.
struct ScenePreservingScrollView<Content: View>: View {
    var axes: Axis.Set = .vertical
    var showsIndicators = true
    var isPrimaryContent = true
    var snapsToItems = false
    var horizontalContentMargin: CGFloat? = nil
    var onUserScrollActivity: (@MainActor () -> Void)? = nil
    @ViewBuilder var content: () -> Content
    @Environment(\.compactWindowLayout) private var compactWindowLayout
    @Environment(\.mainColumnGeometry) private var mainColumnGeometry
    #if os(macOS)
    private var allowsChromeOverflow: Bool {
        !compactWindowLayout && (mainColumnGeometry?.layout.leadingInset ?? 0) > 0
    }

    /// Cards grow by 2% under the pointer. A cover flattened by `drawingGroup`
    /// is only rasterized inside the scroll view's bounds, even with clipping
    /// disabled, so a shelf exactly as tall as its cards cut the grown cover
    /// flat at the top and bottom. Room inside, cancelled outside, keeps the
    /// layout; it stays within the gap between a shelf and its header.
    private var verticalClearance: CGFloat { axes == .horizontal ? 8 : 0 }
    #endif
    #if os(iOS)
    @StateObject private var position: SceneScrollPosition
    @Environment(\.sceneScrollStore) private var scrollStore
    @Environment(\.sceneScrollPage) private var scrollPage
    @Environment(\.iPadChrome) private var iPadChrome
    @Environment(\.delaysTopScrollBlurUntilHeroExits) private var delaysTopScrollBlurUntilHeroExits

    private var allowsChromeOverflow: Bool {
        UIDevice.current.userInterfaceIdiom == .pad && !compactWindowLayout
            && iPadChrome == .legacy && (mainColumnGeometry?.layout.leadingInset ?? 0) > 0
    }

    /// iOS 16 drops a finger tap inside a nested horizontal scroll view when
    /// the touch's contact radius (about 30pt on iPad) reaches past the scroll
    /// view's top or bottom edge; a Pencil tap has no radius and still works.
    /// Transparent room inside the scroll view, cancelled by the same negative
    /// padding outside, keeps the layout while every finger contact on the
    /// content fits within the scroll view.
    ///
    /// The clearance makes the scroll view's frame reach 44pt past its laid
    /// out edges, over whatever sits next to it: the section header above a
    /// shelf ("推荐歌单 >"), a search field above keyword chips. The scroll
    /// view is drawn later, so it wins every tap in that band and the
    /// header's Button never fires (iOS 16 only). Whatever sits directly
    /// above a horizontal scroller must use `aboveHorizontalScroller()`.
    /// Restricting the scroll view with `contentShape` is not a fix: on
    /// iOS 16 it makes the scroll view swallow its own rows' taps.
    private var fingerTouchClearance: CGFloat {
        guard axes == .horizontal else { return 0 }
        if #available(iOS 17.0, *) { return 0 }
        return 44
    }

    private var verticalClearance: CGFloat { fingerTouchClearance }
    #endif

    /// Leading edge of this scroll view's laid-out frame, in window space.
    @State private var layoutMinX: CGFloat?

    /// A shelf that starts at the main column's edge scrolls on under the
    /// floating sidebar. Unclipped drawing alone is not enough: a lazy stack
    /// keeps only the columns inside the scroll view's own bounds, so one or
    /// two columns past the column edge the cards under the sidebar vanish.
    /// Extend the bounds to the window's leading edge and pad the content by
    /// the same amount: the layout, the content offset and every visible
    /// position stay as they were. Shelves inset from the column edge (side
    /// columns, nested panels) keep their frame and never reach over
    /// siblings. The sidebar is drawn above the whole page and still takes
    /// every touch on itself.
    private var leadingChromeOverflow: CGFloat {
        guard axes == .horizontal, allowsChromeOverflow,
              let inset = mainColumnGeometry?.layout.leadingInset, inset > 0,
              let minX = layoutMinX, abs(minX - inset) < 1 else { return 0 }
        return inset
    }

    init(_ axes: Axis.Set = .vertical, showsIndicators: Bool = true, isPrimaryContent: Bool = true,
         snapsToItems: Bool = false, horizontalContentMargin: CGFloat? = nil,
         onUserScrollActivity: (@MainActor () -> Void)? = nil,
         file: StaticString = #fileID, line: UInt = #line,
         @ViewBuilder content: @escaping () -> Content) {
        self.axes = axes
        self.showsIndicators = showsIndicators
        self.isPrimaryContent = isPrimaryContent
        self.snapsToItems = snapsToItems
        self.horizontalContentMargin = horizontalContentMargin
        self.onUserScrollActivity = onUserScrollActivity
        self.content = content
        #if os(iOS)
        _position = StateObject(wrappedValue: SceneScrollPosition(label: "\(file):\(line)"))
        #endif
    }

    var body: some View {
        ScrollView(axes, showsIndicators: showsIndicators) {
            content()
                #if os(iOS)
                .environment(\.scrollTopPullDown, isPrimaryContent && axes.contains(.vertical) ? position.pullDown : nil)
                .background(SceneScrollProbe(position: position,
                    store: axes.contains(.vertical) ? scrollStore : nil, page: scrollPage,
                    isPrimaryContent: isPrimaryContent && axes == .vertical,
                    allowsChromeOverflow: allowsChromeOverflow,
                    ignoresTopSafeArea: delaysTopScrollBlurUntilHeroExits,
                    onUserScrollActivity: onUserScrollActivity))
                #endif
                .padding(.vertical, verticalClearance)
                .padding(.leading, leadingChromeOverflow)
        }
        #if os(iOS)
        .modifier(HorizontalShelfSnapModifier(
            enabled: snapsToItems && axes == .horizontal,
            horizontalMargin: axes == .horizontal ? horizontalContentMargin : nil
        ))
        .modifier(FingerTouchClearancePadding(clearance: verticalClearance))
        .modifier(TopScrollEdgeGlass(enabled: isPrimaryContent && axes.contains(.vertical), scrollPosition: position))
        #else
        .padding(.vertical, -verticalClearance)
        #endif
        .padding(.leading, -leadingChromeOverflow)
        // Measured outside the negative padding: only attach when chrome overflow is active.
        .modifier(ChromeOverflowMinXReader(enabled: axes == .horizontal && allowsChromeOverflow, layoutMinX: $layoutMinX))
        #if os(iOS)
        .modifier(IPadScrollOverflow(enabled: allowsChromeOverflow))
        #elseif os(macOS)
        .modifier(DesktopScrollOverflow(enabled: allowsChromeOverflow))
        .modifier(DesktopScrollActivityObserver(enabled: axes.contains(.vertical) && onUserScrollActivity != nil,
                                                onActivity: onUserScrollActivity))
        #endif
    }
}

private struct ChromeOverflowMinXReader: ViewModifier {
    let enabled: Bool
    @Binding var layoutMinX: CGFloat?

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.onGeometryChange(for: CGFloat?.self) { geometry in
                geometry.frame(in: .global).minX
            } action: { layoutMinX = $0 }
        } else {
            content
        }
    }
}

#if os(macOS)
/// Both shelves and their enclosing vertical viewport must allow overflow;
/// MainWindow clips the resulting canvas at the actual window edges.
private struct DesktopScrollOverflow: ViewModifier {
    let enabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.scrollClipDisabled()
        } else {
            content
        }
    }
}

private struct DesktopScrollActivityObserver: ViewModifier {
    let enabled: Bool
    let onActivity: (@MainActor () -> Void)?
    @State private var hasSettled = false

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled, let onActivity {
            content
                .onScrollPhaseChange { _, newPhase in
                    if newPhase == .interacting || newPhase == .decelerating {
                        onActivity()
                    }
                }
                .onScrollGeometryChange(for: CGFloat.self) { geometry in
                    geometry.contentOffset.y
                } action: { oldValue, newValue in
                    guard hasSettled else {
                        hasSettled = true
                        return
                    }
                    if abs(newValue - oldValue) > 1.5 {
                        onActivity()
                    }
                }
        } else {
            content
        }
    }
}
#endif

#if os(iOS)
private struct HorizontalShelfSnapModifier: ViewModifier {
    let enabled: Bool
    let horizontalMargin: CGFloat?

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 17.0, *), enabled {
            if let horizontalMargin {
                content
                    .contentMargins(.horizontal, horizontalMargin, for: .scrollContent)
                    .scrollTargetBehavior(.viewAligned(limitBehavior: .never))
            } else {
                content
                    .scrollTargetBehavior(.viewAligned(limitBehavior: .never))
            }
        } else {
            content
        }
    }
}

/// Only wrap horizontal iOS 16 scroll views in negative padding; wrapping a
/// vertical `ScrollView` in `.padding(.vertical, 0)` prevents it from extending
/// behind the top safe area for iOS 26 Liquid Glass scroll-edge blur.
private struct FingerTouchClearancePadding: ViewModifier {
    let clearance: CGFloat

    @ViewBuilder
    func body(content: Content) -> some View {
        if clearance > 0 {
            content.padding(.vertical, -clearance)
        } else {
            content
        }
    }
}

private struct HidesTopScrollEdgeGlassKey: EnvironmentKey {
    static let defaultValue = false
}

private struct DelaysTopScrollBlurUntilHeroExitsKey: EnvironmentKey {
    static let defaultValue = false
}

struct TopScrollBlurHeroHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 { value = next }
    }
}

extension EnvironmentValues {
    /// Suppresses iOS 26's ~110pt system top scroll-edge blur on full-bleed
    /// hero pages, which draw their own narrow status-bar-height top blur.
    var hidesTopScrollEdgeGlass: Bool {
        get { self[HidesTopScrollEdgeGlassKey.self] }
        set { self[HidesTopScrollEdgeGlassKey.self] = newValue }
    }

    /// Delays the narrow status-bar blur overlay until the full-bleed hero
    /// artwork has scrolled past the top edge of the screen.
    var delaysTopScrollBlurUntilHeroExits: Bool {
        get { self[DelaysTopScrollBlurUntilHeroExitsKey.self] }
        set { self[DelaysTopScrollBlurUntilHeroExitsKey.self] = newValue }
    }
}

private struct TopScrollEdgeGlass: ViewModifier {
    let enabled: Bool
    let scrollPosition: SceneScrollPosition
    @Environment(\.hidesTopScrollEdgeGlass) private var hidesTopScrollEdgeGlass
    @Environment(\.delaysTopScrollBlurUntilHeroExits) private var delaysTopScrollBlurUntilHeroExits
    @Environment(\.phoneLandscapeChrome) private var phoneLandscapeChrome
    @Environment(\.detailPageTint) private var pageTint
    @State private var heroHeight: CGFloat = 0

    private var showsNarrowTopBlur: Bool {
        enabled && hidesTopScrollEdgeGlass && !phoneLandscapeChrome
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        baseContent(content)
            .onPreferenceChange(TopScrollBlurHeroHeightKey.self) { height in
                if abs(heroHeight - height) > 0.5 {
                    heroHeight = height
                }
            }
            .overlay(alignment: .top) {
                if showsNarrowTopBlur {
                    StatusBarTopBlurOverlay(
                        scrollPosition: scrollPosition,
                        tint: pageTint,
                        delaysUntilHeroExits: delaysTopScrollBlurUntilHeroExits,
                        heroHeight: heroHeight
                    )
                }
            }
    }

    @ViewBuilder
    private func baseContent(_ content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), enabled {
            if hidesTopScrollEdgeGlass {
                content.scrollEdgeEffectHidden(true, for: .top)
            } else {
                content.scrollEdgeEffectStyle(.soft, for: .top)
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

/// Dynamic, real-time progressive blur confined to the top 90pt status bar /
/// Dynamic Island band. Completely hidden at rest (`scroll == 0`) so full-bleed
/// covers stay crisp, fading in smoothly over the first 36pt of upward scroll
/// with multi-band variable blur from 90pt (fully clear) up to 0pt.
private struct StatusBarTopBlurOverlay: View {
    let scrollPosition: SceneScrollPosition
    var tint: Color?
    var delaysUntilHeroExits = false
    var heroHeight: CGFloat = 0

    private var topSafeAreaInset: CGFloat {
        let inset = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?
            .safeAreaInsets.top ?? 0
        return inset > 0 ? inset : 54
    }

    var body: some View {
        let totalHeight = max(90, topSafeAreaInset + 31)
        let revealOffset: CGFloat = if delaysUntilHeroExits {
            heroHeight > 0 ? max(0, heroHeight - totalHeight) : .infinity
        } else {
            0
        }

        DynamicLightBlurBar(
            scrollPosition: scrollPosition,
            tint: tint.map { UIColor($0) },
            revealOffset: revealOffset
        )
            .frame(maxWidth: .infinity)
            .frame(height: totalHeight)
            .ignoresSafeArea(edges: .top)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct DynamicLightBlurBar: UIViewRepresentable {
    let scrollPosition: SceneScrollPosition
    var tint: UIColor?
    var revealOffset: CGFloat = 0

    func makeUIView(context: Context) -> BlurContainerView {
        let view = BlurContainerView()
        view.attach(to: scrollPosition)
        view.setTint(tint)
        view.setRevealOffset(revealOffset)
        return view
    }

    func updateUIView(_ uiView: BlurContainerView, context: Context) {
        uiView.attach(to: scrollPosition)
        uiView.setTint(tint)
        uiView.setRevealOffset(revealOffset)
    }

    static func dismantleUIView(_ uiView: BlurContainerView, coordinator: Void) {
        uiView.detach()
    }

    final class BlurContainerView: UIView {
        private struct BlurBand {
            let heightRatio: CGFloat
            let intensity: CGFloat
            let effectView: UIVisualEffectView
            let maskLayer: CAGradientLayer
            var animator: UIViewPropertyAnimator?
        }

        /// Three overlapping light blur bands spanning 100% / 72% / 46% of the
        /// 75pt height, each masked with a smoothstep gradient from 0pt to its
        /// bottom edge. Stacking them produces a true progressive (variable)
        /// blur that ramps smoothly from completely transparent at 75pt to
        /// soft real-time blur at 0pt with no visible seam.
        private var bands: [BlurBand] = []
        /// Page-color wash over the blur so the status bar matches the page
        /// background instead of the material's whitish cast.
        private let tintView = UIView()
        private let tintMask = CAGradientLayer()

        func setTint(_ color: UIColor?) {
            tintView.backgroundColor = color?.withAlphaComponent(0.88)
            tintView.isHidden = color == nil
            // Tinted pages: plain blur (no white material cast).
            let style: UIBlurEffect.Style = color == nil ? .systemUltraThinMaterial : .regular
            if style != blurStyle {
                blurStyle = style
                reconfigureBlur()
            }
        }
        private var blurStyle: UIBlurEffect.Style = .systemUltraThinMaterial
        private weak var scrollPosition: SceneScrollPosition?
        private let fadeDistance: CGFloat = 36
        private var revealOffset: CGFloat = 0

        func setRevealOffset(_ offset: CGFloat) {
            let changed = revealOffset.isInfinite != offset.isInfinite
                || (revealOffset.isFinite && offset.isFinite && abs(revealOffset - offset) > 0.5)
            guard changed else { return }
            revealOffset = offset
            if let position = scrollPosition {
                applyScrollDistance(position.currentTopScrollDistance)
            }
        }

        private static let bandSpecs: [(heightRatio: CGFloat, intensity: CGFloat)] = [
            (1.00, 0.12),
            (0.72, 0.15),
            (0.46, 0.18)
        ]

        private static let smoothstepColors: [CGColor] = [
            UIColor.black.withAlphaComponent(1.00).cgColor,
            UIColor.black.withAlphaComponent(0.90).cgColor,
            UIColor.black.withAlphaComponent(0.65).cgColor,
            UIColor.black.withAlphaComponent(0.35).cgColor,
            UIColor.black.withAlphaComponent(0.10).cgColor,
            UIColor.black.withAlphaComponent(0.00).cgColor
        ]

        private static let smoothstepLocations: [NSNumber] = [
            0.0, 0.2, 0.4, 0.6, 0.8, 1.0
        ]

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            backgroundColor = .clear
            alpha = 0
            isHidden = true

            bands = Self.bandSpecs.map { spec in
                let effectView = UIVisualEffectView(effect: nil)
                effectView.isUserInteractionEnabled = false
                let mask = CAGradientLayer()
                mask.startPoint = CGPoint(x: 0.5, y: 0.0)
                mask.endPoint = CGPoint(x: 0.5, y: 1.0)
                mask.colors = Self.smoothstepColors
                mask.locations = Self.smoothstepLocations
                effectView.layer.mask = mask
                insertSubview(effectView, at: 0)
                return BlurBand(
                    heightRatio: spec.heightRatio,
                    intensity: spec.intensity,
                    effectView: effectView,
                    maskLayer: mask,
                    animator: nil
                )
            }

            tintMask.startPoint = CGPoint(x: 0.5, y: 0.0)
            tintMask.endPoint = CGPoint(x: 0.5, y: 1.0)
            tintMask.colors = Self.smoothstepColors
            tintMask.locations = Self.smoothstepLocations
            tintView.layer.mask = tintMask
            tintView.isUserInteractionEnabled = false
            tintView.isHidden = true
            addSubview(tintView)

            NotificationCenter.default.addObserver(
                self,
                selector: #selector(reconfigureBlur),
                name: UIApplication.willEnterForegroundNotification,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(reconfigureBlur),
                name: UIApplication.didBecomeActiveNotification,
                object: nil
            )
        }

        required init?(coder: NSCoder) { fatalError() }

        deinit {
            NotificationCenter.default.removeObserver(self)
            stopAnimators()
        }

        func attach(to position: SceneScrollPosition) {
            guard scrollPosition !== position else { return }
            scrollPosition?.onTopScrollChange = nil
            scrollPosition = position
            position.onTopScrollChange = { [weak self] scrolled in
                self?.applyScrollDistance(scrolled)
            }
            applyScrollDistance(position.currentTopScrollDistance)
        }

        func detach() {
            scrollPosition?.onTopScrollChange = nil
            scrollPosition = nil
            stopAnimators()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                reconfigureBlur()
                if let position = scrollPosition {
                    applyScrollDistance(position.currentTopScrollDistance)
                }
            } else {
                stopAnimators()
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for band in bands {
                let bandFrame = CGRect(
                    x: 0,
                    y: 0,
                    width: bounds.width,
                    height: bounds.height * band.heightRatio
                )
                band.effectView.frame = bandFrame
                band.maskLayer.frame = band.effectView.bounds
            }
            tintView.frame = bounds
            tintMask.frame = tintView.bounds
            CATransaction.commit()
        }

        private func applyScrollDistance(_ scrolled: CGFloat) {
            guard revealOffset.isFinite else {
                alpha = 0
                isHidden = true
                return
            }
            let progress = min(1, max(0, (scrolled - revealOffset) / fadeDistance))
            alpha = progress
            isHidden = progress <= 0.001
        }

        @objc private func reconfigureBlur() {
            guard window != nil else { return }
            stopAnimators()
            let style = blurStyle
            for index in bands.indices {
                let effectView = bands[index].effectView
                let intensity = bands[index].intensity
                effectView.effect = nil
                let next = UIViewPropertyAnimator(duration: 1.0, curve: .linear) { [weak effectView] in
                    effectView?.effect = UIBlurEffect(style: style)
                }
                next.pausesOnCompletion = true
                next.startAnimation()
                next.pauseAnimation()
                next.fractionComplete = intensity
                bands[index].animator = next
            }
        }

        private func stopAnimators() {
            for index in bands.indices {
                bands[index].animator?.stopAnimation(true)
                bands[index].animator = nil
            }
        }
    }
}

private struct IPadScrollOverflow: ViewModifier {
    let enabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 17.0, *), enabled {
            content.scrollClipDisabled()
        } else {
            content
        }
    }
}
#endif

extension View {
    /// Draws this view above a following horizontal `ScenePreservingScrollView`
    /// sibling. On iOS 16 that scroll view's frame reaches 44pt above its
    /// layout (`fingerTouchClearance`) and takes every tap there, so a section
    /// header or field right above a shelf cannot be tapped. Apply it to the
    /// stack child above the shelf (or inside the header's own body); the
    /// z-order trait must reach the stack that holds both.
    func aboveHorizontalScroller() -> some View {
        zIndex(1)
    }
}

/// Register Form/List pages with the same native bottom-bar behavior as scroll pages.
extension View {
    @ViewBuilder
    func nativeTabBarScrolling() -> some View {
        #if os(iOS)
        background(SceneScrollProbe(position: nil, store: nil, page: nil,
                                    isPrimaryContent: true, searchesDescendants: true))
        #else
        self
        #endif
    }
}

#if os(iOS)
/// Owned above NavigationSplitView. iPadOS 16 can replace the entire detail
/// subtree during app-switcher adaptation, including its SwiftUI StateObjects.
final class SceneScrollPositionStore: ObservableObject {
    struct Page: Hashable {
        var section: SidebarItem
        var path: [Destination]
    }

    struct Key: Hashable {
        var page: Page
        var location: String
    }

    var offsets: [Key: CGPoint] = [:]
}

private struct SceneScrollStoreKey: EnvironmentKey {
    static let defaultValue: SceneScrollPositionStore? = nil
}

private struct SceneScrollPageKey: EnvironmentKey {
    static let defaultValue: SceneScrollPositionStore.Page? = nil
}

/// Live pull-down overscroll distance (including active `UIRefreshControl` inset)
/// from the enclosing vertical `UIScrollView`, kept in its own observable object
/// so only full-bleed hero artwork re-evaluates during overscroll / refresh.
final class ScrollTopPullDown: ObservableObject {
    @Published private(set) var offset: CGFloat = 0

    func update(_ value: CGFloat) {
        let clamped = max(0, value)
        if clamped == 0 {
            guard offset != 0 else { return }
            offset = 0
            return
        }
        guard abs(clamped - offset) > 0.25 else { return }
        offset = clamped
    }
}

private struct ScrollTopPullDownKey: EnvironmentKey {
    static let defaultValue: ScrollTopPullDown? = nil
}

extension EnvironmentValues {
    var sceneScrollStore: SceneScrollPositionStore? {
        get { self[SceneScrollStoreKey.self] }
        set { self[SceneScrollStoreKey.self] = newValue }
    }

    var sceneScrollPage: SceneScrollPositionStore.Page? {
        get { self[SceneScrollPageKey.self] }
        set { self[SceneScrollPageKey.self] = newValue }
    }

    var scrollTopPullDown: ScrollTopPullDown? {
        get { self[ScrollTopPullDownKey.self] }
        set { self[ScrollTopPullDownKey.self] = newValue }
    }
}

private struct SceneScrollProbe: UIViewRepresentable {
    let position: SceneScrollPosition?
    let store: SceneScrollPositionStore?
    let page: SceneScrollPositionStore.Page?
    let isPrimaryContent: Bool
    var searchesDescendants = false
    var allowsChromeOverflow = false
    var ignoresTopSafeArea = false
    var onUserScrollActivity: (@MainActor () -> Void)? = nil

    func makeUIView(context: Context) -> Probe {
        position?.configure(store: store, page: page)
        position?.setIgnoresTopSafeArea(ignoresTopSafeArea)
        position?.onUserScrollActivity = onUserScrollActivity
        let probe = Probe()
        probe.isUserInteractionEnabled = false
        probe.position = position
        probe.isPrimaryContent = isPrimaryContent
        probe.searchesDescendants = searchesDescendants
        probe.allowsChromeOverflow = allowsChromeOverflow
        return probe
    }

    func updateUIView(_ view: Probe, context: Context) {
        position?.configure(store: store, page: page)
        position?.setIgnoresTopSafeArea(ignoresTopSafeArea)
        position?.onUserScrollActivity = onUserScrollActivity
        view.isPrimaryContent = isPrimaryContent
        view.searchesDescendants = searchesDescendants
        view.allowsChromeOverflow = allowsChromeOverflow
        view.connect()
        view.scheduleRegistration()
    }

    static func dismantleUIView(_ view: Probe, coordinator: Void) {
        view.unregisterPrimaryScrollView()
        view.restoreClipping()
    }

    final class Probe: UIView {
        var position: SceneScrollPosition?
        var isPrimaryContent = false
        var searchesDescendants = false
        var allowsChromeOverflow = false
        private weak var overflowScrollView: UIScrollView?
        private var originalClipping = true

        func restoreClipping() {
            overflowScrollView?.clipsToBounds = originalClipping
            overflowScrollView = nil
        }

        private func updateClipping() {
            guard allowsChromeOverflow else {
                restoreClipping()
                return
            }
            // Every shelf and enclosing vertical viewport has its own probe.
            // Change only our scroll view so nested probes never fight over
            // restoring an ancestor's clipping, or retain their own hierarchy.
            var ancestor = superview
            while let view = ancestor {
                if let scroll = view as? UIScrollView {
                    if overflowScrollView !== scroll {
                        restoreClipping()
                        originalClipping = scroll.clipsToBounds
                        overflowScrollView = scroll
                    }
                    scroll.clipsToBounds = false
                    return
                }
                ancestor = view.superview
            }
        }

        private struct Registration {
            weak var controller: UIViewController?
            weak var previousScrollView: UIScrollView?
        }
        private var registrations: [Registration] = []
        private weak var registeredScrollView: UIScrollView?
        private var registrationScheduled = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil {
                unregisterPrimaryScrollView()
                restoreClipping()
            }
            connect()
            scheduleRegistration()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            connect()
            position?.syncInsets()
        }

        func connect() {
            guard window != nil else { return }
            updateClipping()
            if !isPrimaryContent { unregisterPrimaryScrollView() }
            var ancestor = superview
            while let view = ancestor {
                if let scroll = view as? UIScrollView {
                    position?.attach(scroll)
                    registerPrimaryScrollView(scroll)
                    return
                }
                if searchesDescendants {
                    if let scroll = verticalScrollView(in: view) {
                        registerPrimaryScrollView(scroll)
                        return
                    }
                    // Stay inside this page's hosting controller; never attach
                    // a Form probe to another tab or a presented sheet.
                    if view.next is UIViewController { return }
                }
                ancestor = view.superview
            }
        }

        private func verticalScrollView(in view: UIView) -> UIScrollView? {
            guard !view.isHidden, view.alpha > 0 else { return nil }
            if let scroll = view as? UIScrollView,
               !(scroll is UITextView), scroll.isScrollEnabled,
               scroll.alwaysBounceVertical || scroll.contentSize.height > scroll.bounds.height {
                return scroll
            }
            for child in view.subviews {
                if let scroll = verticalScrollView(in: child) { return scroll }
            }
            return nil
        }

        func scheduleRegistration() {
            guard isPrimaryContent, window != nil, !registrationScheduled else { return }
            registrationScheduled = true
            // SwiftUI attaches its navigation/tab containers after the probe.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.registrationScheduled = false
                self.connect()
            }
        }

        @objc private func scrollGestureChanged(_ gesture: UIPanGestureRecognizer) {
            // Reconnect before UIKit processes a new scrolling interaction.
            if gesture.state == .began { connect() }
        }

        private func registerPrimaryScrollView(_ scroll: UIScrollView) {
            guard #available(iOS 26.0, *), isPrimaryContent,
                  UIDevice.current.userInterfaceIdiom == .phone else { return }
            var responder: UIResponder? = self
            var contentController: UIViewController?
            while let current = responder {
                if let controller = current as? UIViewController {
                    contentController = controller
                    break
                }
                responder = current.next
            }
            guard let contentController else { return }

            // The tab bar observes its direct child. Registering only the
            // navigation stack's top screen leaves SwiftUI's intervening
            // hosting controllers free to select a horizontal shelf instead.
            var owners: [UIViewController] = []
            var ancestor: UIViewController? = contentController
            while let controller = ancestor, !(controller is UITabBarController) {
                guard let view = controller.viewIfLoaded, scroll.isDescendant(of: view) else { break }
                if let navigation = controller as? UINavigationController,
                   let visible = navigation.topViewController,
                   let visibleView = visible.viewIfLoaded,
                   !scroll.isDescendant(of: visibleView) { return }
                owners.append(controller)
                ancestor = controller.parent
            }
            guard let tabController = ancestor as? UITabBarController,
                  let selected = tabController.selectedViewController,
                  owners.contains(where: { $0 === selected }) else { return }

            let sameOwners = registrations.count == owners.count
                && zip(registrations, owners).allSatisfy { $0.controller === $1 }
            if registeredScrollView !== scroll || !sameOwners {
                unregisterPrimaryScrollView()
                registeredScrollView = scroll
                registrations = owners.map { owner in
                    let previous = owner.contentScrollView(for: .bottom)
                    return Registration(controller: owner, previousScrollView: previous === scroll ? nil : previous)
                }
                scroll.panGestureRecognizer.addTarget(self, action: #selector(scrollGestureChanged(_:)))
                for owner in owners { owner.setContentScrollView(scroll, for: .bottom) }
            } else {
                for owner in owners where owner.contentScrollView(for: .bottom) !== scroll {
                    owner.setContentScrollView(scroll, for: .bottom)
                }
            }
        }

        func unregisterPrimaryScrollView() {
            guard let scroll = registeredScrollView else {
                registrations.removeAll()
                return
            }
            scroll.panGestureRecognizer.removeTarget(self, action: #selector(scrollGestureChanged(_:)))
            for registration in registrations.reversed() {
                if let controller = registration.controller,
                   controller.contentScrollView(for: .bottom) === scroll {
                    controller.setContentScrollView(registration.previousScrollView, for: .bottom)
                }
            }
            registrations.removeAll()
            registeredScrollView = nil
        }
    }
}

private final class SceneScrollPosition: NSObject, ObservableObject {
    private let label: String
    private weak var scrollView: UIScrollView?
    private var observations: [NSKeyValueObservation] = []
    private var store: SceneScrollPositionStore?
    private var storageKey: SceneScrollPositionStore.Key?
    /// Both axes are stored relative to the leading/top safe-area inset rather
    /// than as raw content offsets: rotation, dark/light mode transitions, and
    /// dynamic top bars (such as selection headers) change `adjustedContentInset`,
    /// and restoring a raw offset shifts the content under the bar or leaves a gap.
    private var offset: CGPoint? {
        didSet {
            if let storageKey, let offset { store?.offsets[storageKey] = offset }
        }
    }
    private var leadingInset: CGFloat?
    private var topInset: CGFloat?
    private var startsAtTop = false
    private var suspended = false
    private var restoring = false
    private var applying = false
    private var restoreScheduled = false
    private var settleWork: DispatchWorkItem?
    private var ignoresTopSafeArea = false
    let pullDown = ScrollTopPullDown()
    var onTopScrollChange: ((CGFloat) -> Void)?
    var onUserScrollActivity: (@MainActor () -> Void)?
    private var lastReportedActivityY: CGFloat?

    var currentTopScrollDistance: CGFloat {
        guard let scrollView else { return 0 }
        return max(0, scrollView.contentOffset.y + scrollView.adjustedContentInset.top)
    }

    init(label: String) {
        self.label = label
        super.init()
        suspended = UIApplication.shared.applicationState != .active
        // UIApplication resigns before the scene's snapshot layout starts.
        NotificationCenter.default.addObserver(self, selector: #selector(suspend),
                                               name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(resume),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    deinit {
        settleWork?.cancel()
    }

    func configure(store: SceneScrollPositionStore?, page: SceneScrollPositionStore.Page?) {
        guard let store, let page else { return }
        let key = SceneScrollPositionStore.Key(page: page, location: label)
        guard self.store !== store || storageKey != key else { return }
        self.store = store
        storageKey = key
        offset = store.offsets[key]
        startsAtTop = offset == nil
        if scrollView != nil, !suspended { beginRestoring() }
    }

    func setIgnoresTopSafeArea(_ ignores: Bool) {
        guard ignoresTopSafeArea != ignores else { return }
        ignoresTopSafeArea = ignores
        DispatchQueue.main.async { [weak self] in
            guard let self, let scroll = self.scrollView else { return }
            self.updatePullDown(for: scroll)
        }
    }

    private func updatePullDown(for scroll: UIScrollView) {
        let value: CGFloat
        if ignoresTopSafeArea {
            value = max(0, -scroll.contentOffset.y)
        } else {
            let refreshInset: CGFloat = (scroll.refreshControl?.isRefreshing == true)
                ? (scroll.refreshControl?.bounds.height ?? 0)
                : 0
            let baseTopInset = max(0, scroll.adjustedContentInset.top - refreshInset)
            value = max(0, -(scroll.contentOffset.y + baseTopInset))
        }
        pullDown.update(value)
    }

    func attach(_ scroll: UIScrollView) {
        guard scrollView !== scroll else { return }
        scrollView?.panGestureRecognizer.removeTarget(self, action: #selector(userDidScroll))
        observations.removeAll()
        scrollView = scroll
        scroll.panGestureRecognizer.addTarget(self, action: #selector(userDidScroll))
        if offset == nil { startsAtTop = true }
        leadingInset = scroll.adjustedContentInset.left
        topInset = scroll.adjustedContentInset.top
        observations = [
            scroll.observe(\.contentOffset, options: [.new]) { [weak self] scroll, _ in
                guard let self else { return }
                let scrolled = max(0, scroll.contentOffset.y + scroll.adjustedContentInset.top)
                self.onTopScrollChange?(scrolled)
                self.updatePullDown(for: scroll)
                if !self.applying, !self.restoring, !self.suspended,
                   (scroll.isTracking || scroll.isDragging || scroll.isDecelerating) {
                    let y = scroll.contentOffset.y
                    if let lastY = self.lastReportedActivityY {
                        if abs(y - lastY) > 1.5 {
                            self.lastReportedActivityY = y
                            if let onUserScrollActivity = self.onUserScrollActivity {
                                MainActor.assumeIsolated { onUserScrollActivity() }
                            }
                        }
                    } else {
                        self.lastReportedActivityY = y
                    }
                }
                guard !self.applying, !self.followInsets(of: scroll) else { return }
                if self.restoring { self.scheduleRestore() }
                else if !self.suspended && !self.startsAtTop { self.offset = self.recorded(scroll) }
            },
            scroll.observe(\.contentSize, options: [.new]) { [weak self] _, _ in
                if self?.restoring == true { self?.scheduleRestore() }
            },
            scroll.observe(\.bounds, options: [.new]) { [weak self] scroll, _ in
                guard let self else { return }
                self.updatePullDown(for: scroll)
                guard !self.applying, !self.followInsets(of: scroll) else { return }
                if self.restoring { self.scheduleRestore() }
            }
        ]
        onTopScrollChange?(max(0, scroll.contentOffset.y + scroll.adjustedContentInset.top))
        DispatchQueue.main.async { [weak self] in
            guard let self, let scroll = self.scrollView else { return }
            self.updatePullDown(for: scroll)
        }
        // A replacement scroll view must use the old page position as well.
        if !suspended { beginRestoring() }
    }

    @objc private func suspend() {
        settleWork?.cancel()
        // Offset observations keep the last foreground position; do not read
        // it here, when UIKit may already have performed a snapshot layout.
        suspended = true
        restoring = false
    }

    @objc private func resume() {
        guard suspended else { return }
        suspended = false
        beginRestoring()
    }

    @objc private func userDidScroll() {
        guard let scroll = scrollView,
              scroll.panGestureRecognizer.state == .began || scroll.panGestureRecognizer.state == .changed else { return }
        settleWork?.cancel()
        restoring = false
        startsAtTop = false
        offset = recorded(scroll)
    }

    private func recorded(_ scroll: UIScrollView) -> CGPoint {
        CGPoint(
            x: scroll.contentOffset.x + scroll.adjustedContentInset.left,
            y: scroll.contentOffset.y + scroll.adjustedContentInset.top
        )
    }

    private func contentOffset(for saved: CGPoint, in scroll: UIScrollView) -> CGPoint {
        let left = scroll.adjustedContentInset.left
        let top = scroll.adjustedContentInset.top
        return CGPoint(x: max(saved.x, 0) - left, y: max(saved.y, 0) - top)
    }

    func syncInsets() {
        guard let scroll = scrollView, !applying, !suspended else { return }
        _ = followInsets(of: scroll)
    }

    /// Rotation, dark/light mode changes, and dynamic top bars (such as
    /// selection headers) change `adjustedContentInset` without necessarily
    /// keeping `contentOffset` anchored to the same visible content edge.
    /// Preserve the scrolled distance so content neither slips under a top bar
    /// nor gains a stray leading gap.
    private func followInsets(of scroll: UIScrollView) -> Bool {
        let left = scroll.adjustedContentInset.left
        let top = scroll.adjustedContentInset.top
        let leftChanged = leadingInset.map { abs($0 - left) > 0.5 } ?? false
        let topChanged = topInset.map { abs($0 - top) > 0.5 } ?? false
        guard leftChanged || topChanged else {
            leadingInset = left
            topInset = top
            return false
        }
        let previousLeft = leadingInset ?? left
        let previousTop = topInset ?? top
        leadingInset = left
        topInset = top
        guard !scroll.isTracking, !scroll.isDecelerating else { return false }
        let savedX = startsAtTop ? 0 : (offset?.x ?? scroll.contentOffset.x + previousLeft)
        let savedY = startsAtTop ? 0 : (offset?.y ?? scroll.contentOffset.y + previousTop)
        let target = CGPoint(
            x: leftChanged ? max(savedX, 0) - left : scroll.contentOffset.x,
            y: topChanged ? max(savedY, 0) - top : scroll.contentOffset.y
        )
        guard abs(scroll.contentOffset.x - target.x) > 0.5 || abs(scroll.contentOffset.y - target.y) > 0.5 else {
            return true
        }
        applying = true
        UIView.performWithoutAnimation { scroll.setContentOffset(target, animated: false) }
        applying = false
        return true
    }

    private func beginRestoring() {
        restoring = true
        scheduleRestore()
    }

    private func scheduleRestore() {
        guard !restoreScheduled, !suspended else { return }
        restoreScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.restoreScheduled = false
            guard self.restoring, !self.suspended, let scroll = self.scrollView,
                  scroll.window != nil else { return }
            self.applying = true
            scroll.layoutIfNeeded()
            self.leadingInset = scroll.adjustedContentInset.left
            self.topInset = scroll.adjustedContentInset.top
            let offset = self.startsAtTop
                ? CGPoint(x: -scroll.adjustedContentInset.left, y: -scroll.adjustedContentInset.top)
                : self.contentOffset(for: self.offset ?? self.recorded(scroll), in: scroll)
            if scroll.contentOffset != offset {
                UIView.performWithoutAnimation { scroll.setContentOffset(offset, animated: false) }
            }
            self.applying = false
            // A scene can lay out more than once after activation. Continue
            // protecting the saved position until those changes have settled.
            self.settleWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.startsAtTop = false
                self.offset = self.recorded(scroll)
                self.restoring = false
            }
            self.settleWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
        }
    }
}

#endif

import Combine
import SwiftUI
#if os(macOS)
import AppKit
import ObjectiveC
import QuartzCore
#endif

#if os(macOS)
/// Top-level browsing slots on macOS: the 4 primary tabs plus the 4 right-side
/// library shortcuts, all sharing the same kept-alive crossfade stage so switching
/// any of the 8 bottom buttons runs identically without NavigationStack push jank.
private enum DesktopSlot: Hashable, CaseIterable {
    case home, explore, library, search
    case likedSongs, cloud, downloaded, collections

    init(_ tab: IOSTab) {
        switch tab {
        case .home: self = .home
        case .explore: self = .explore
        case .search: self = .search
        case .library: self = .library
        }
    }

    init?(shortcut: LandscapeShortcut) {
        switch shortcut {
        case .tab(let tab): self.init(tab)
        case .library(.likedSongs): self = .likedSongs
        case .library(.cloud): self = .cloud
        case .library(.downloaded): self = .downloaded
        case .library(.collections): self = .collections
        default: return nil
        }
    }

    var shortcut: LandscapeShortcut {
        switch self {
        case .home: return .tab(.home)
        case .explore: return .tab(.explore)
        case .library: return .tab(.library)
        case .search: return .tab(.search)
        case .likedSongs: return .library(.likedSongs)
        case .cloud: return .library(.cloud)
        case .downloaded: return .library(.downloaded)
        case .collections: return .library(.collections)
        }
    }

    var tab: IOSTab {
        switch self {
        case .home: return .home
        case .explore: return .explore
        case .search: return .search
        case .library, .likedSongs, .cloud, .downloaded, .collections: return .library
        }
    }

    var libraryRootDestination: Destination? {
        switch self {
        case .likedSongs: return .likedSongs
        case .cloud: return .cloud
        case .downloaded: return .downloaded
        case .collections: return .collections
        default: return nil
        }
    }

    var title: String {
        switch self {
        case .home: return String(localized: "推荐")
        case .explore: return String(localized: "探索")
        case .library: return String(localized: "音乐库")
        case .search: return String(localized: "搜索")
        case .likedSongs: return String(localized: "我喜欢的音乐")
        case .cloud: return String(localized: "音乐云盘")
        case .downloaded: return String(localized: "已下载 · 本地")
        case .collections: return String(localized: "我的收藏")
        }
    }

    func coverFlowRoute(path: [Destination]) -> (tab: IOSTab, path: [Destination]) {
        if let root = libraryRootDestination {
            return (.library, [root] + path)
        }
        return (tab, path)
    }
}

private final class BrowsingViewportBox {
    var size: CGSize?
    var pendingGeometrySize: CGSize?
}

/// Holds per-slot dynamic detail titles (playlist / album / artist names) without
/// storing them in `@State` on `MainWindow`, so loading a detail page title updates
/// `NSWindow.title` / `miniwindowTitle` directly without re-evaluating `MainWindow.body`.
@MainActor
private final class MainWindowTitleBox {
    private var detailTitles: [DesktopSlot: String] = [:]
    var onTitleChanged: (() -> Void)?

    func detailTitle(for slot: DesktopSlot) -> String? {
        detailTitles[slot]
    }

    func setDetailTitle(_ title: String?, for slot: DesktopSlot) {
        let normalized = (title?.isEmpty == false) ? title : nil
        guard detailTitles[slot] != normalized else { return }
        detailTitles[slot] = normalized
        onTitleChanged?()
    }

    func reset() {
        detailTitles.removeAll()
        onTitleChanged?()
    }
}

/// Hosts one macOS browsing slot in its own `NSHostingView` with true AppKit
/// `isHidden = true` when inactive and GPU-only CoreAnimation opacity crossfades.
/// Inactive tabs are completely skipped by AppKit layout, hit-testing, and tracking
/// areas, and receive zero SwiftUI updates while hidden or mid-zoom.
private struct DesktopSlotHost<Content: View>: NSViewRepresentable {
    let isShown: Bool
    let isActive: Bool
    let isInteractive: Bool
    let animatesFade: Bool
    let animatesFirstAppearance: Bool
    let fadeDuration: Double
    let content: () -> Content

    func makeNSView(context: Context) -> SlotContainerView {
        SlotContainerView(
            rootView: makeHosted(context),
            initiallyShown: isShown,
            initiallyActive: isActive,
            isInteractive: isInteractive,
            animatesFirstAppearance: animatesFirstAppearance,
            fadeDuration: fadeDuration
        )
    }

    func updateNSView(_ view: SlotContainerView, context: Context) {
        view.update(
            isShown: isShown,
            isActive: isActive,
            isInteractive: isInteractive,
            animatesFade: animatesFade,
            fadeDuration: fadeDuration
        ) {
            makeHosted(context)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SlotContainerView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    private func makeHosted(_ context: Context) -> AnyView {
        AnyView(content().environment(\.self, context.environment))
    }

    private final class SlotHostingView: NSHostingView<AnyView> {
        override func mouseMoved(with event: NSEvent) {
            DesktopHoverDispatch.hostedMouseMovedDepth += 1
            defer { DesktopHoverDispatch.hostedMouseMovedDepth -= 1 }
            super.mouseMoved(with: event)
        }

        override func mouseEntered(with event: NSEvent) {
            DesktopHoverDispatch.hostedMouseMovedDepth += 1
            defer { DesktopHoverDispatch.hostedMouseMovedDepth -= 1 }
            super.mouseEntered(with: event)
        }

        override func mouseExited(with event: NSEvent) {
            DesktopHoverDispatch.hostedMouseMovedDepth += 1
            defer { DesktopHoverDispatch.hostedMouseMovedDepth -= 1 }
            super.mouseExited(with: event)
        }
    }

    final class SlotContainerView: NSView {
        private let hosting: SlotHostingView
        private var isShownState: Bool
        private var isActiveState: Bool
        private var isInteractiveState: Bool
        private var pendingFirstFade: Bool
        private var firstFadeDuration: Double
        private var fadeGeneration: UInt64 = 0
        private var pendingResizeRootView: AnyView?
        private var resizeObservers: [NSObjectProtocol] = []

        init(
            rootView: AnyView,
            initiallyShown: Bool,
            initiallyActive: Bool,
            isInteractive: Bool,
            animatesFirstAppearance: Bool,
            fadeDuration: Double
        ) {
            DesktopHoverDispatch.installIfNeeded()
            self.hosting = SlotHostingView(rootView: rootView)
            self.isShownState = initiallyShown
            self.isActiveState = initiallyActive
            self.isInteractiveState = isInteractive
            self.pendingFirstFade = initiallyShown && animatesFirstAppearance
            self.firstFadeDuration = fadeDuration
            super.init(frame: .zero)
            wantsLayer = true
            layer?.masksToBounds = true
            hosting.sizingOptions = []
            hosting.safeAreaRegions = []
            addSubview(hosting)
            if initiallyShown {
                isHidden = false
                layer?.opacity = pendingFirstFade ? 0 : 1
            } else {
                isHidden = true
                layer?.opacity = 0
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        deinit {
            for observer in resizeObservers { NotificationCenter.default.removeObserver(observer) }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            for observer in resizeObservers { NotificationCenter.default.removeObserver(observer) }
            resizeObservers.removeAll()
            guard let window else { return }
            let center = NotificationCenter.default
            resizeObservers.append(center.addObserver(
                forName: .desktopWindowResizeDidStart,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.isHidden else { return }
                    self.needsLayout = true
                    self.layoutSubtreeIfNeeded()
                }
            })
            resizeObservers.append(center.addObserver(
                forName: .desktopWindowResizeDidEnd,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.flushPendingResizeContent()
                    if !self.isHidden {
                        self.needsLayout = true
                        self.layoutSubtreeIfNeeded()
                    }
                }
            })
        }

        override func viewDidEndLiveResize() {
            super.viewDidEndLiveResize()
            flushPendingResizeContent()
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard isInteractiveState, !isHidden, frame.contains(point) else { return nil }
            if DesktopHoverDispatch.isDispatchingOuterMouseMove {
                // MainWindow's outer HoverEventDispatcher only needs to know whether
                // this slot covers `point`; `hosting` receives `mouseMoved` directly
                // via its own NSTrackingArea.
                return self
            }
            return super.hitTest(point)
        }

        override func layout() {
            super.layout()
            // Inactive tabs never lay out on window resize or sibling switches.
            // An active slot hidden behind Cover Flow still lays out once so its
            // page runs `.onAppear`/`.task` and publishes tracks to `PhoneFlowCenter`.
            guard !isHidden || isActiveState else { return }
            let targetFrame = resolvedHostingFrame()
            if hosting.frame != targetFrame {
                hosting.frame = targetFrame
            }
            if isHidden {
                if bounds.width > 0, bounds.height > 0 {
                    hosting.layoutSubtreeIfNeeded()
                }
                return
            }
            if pendingFirstFade, bounds.width > 0, bounds.height > 0 {
                pendingFirstFade = false
                hosting.layoutSubtreeIfNeeded()
                let token = fadeGeneration
                let duration = firstFadeDuration
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.fadeGeneration == token, self.isShownState else { return }
                    self.animateOpacity(to: 1, duration: duration, hideOnComplete: false, token: token)
                }
            }
        }

        private func resolvedHostingFrame() -> CGRect {
            if let frozen = DesktopWindowResizeCoordinator.shared.frozenContentSize(for: window) {
                return CGRect(
                    x: 0,
                    y: bounds.height - frozen.height,
                    width: frozen.width,
                    height: frozen.height
                )
            }
            return bounds
        }

        private func flushPendingResizeContent() {
            guard let pending = pendingResizeRootView else { return }
            pendingResizeRootView = nil
            guard isShownState else { return }
            hosting.rootView = pending
        }

        func update(
            isShown: Bool,
            isActive: Bool,
            isInteractive: Bool,
            animatesFade: Bool,
            fadeDuration: Double,
            makeRootView: () -> AnyView
        ) {
            isInteractiveState = isInteractive
            let wasShown = isShownState
            isShownState = isShown
            isActiveState = isActive

            if isShown {
                let freshRoot = makeRootView()
                if isInDesktopWindowResize && wasShown {
                    pendingResizeRootView = freshRoot
                } else {
                    pendingResizeRootView = nil
                    hosting.rootView = freshRoot
                }

                if !wasShown {
                    pendingFirstFade = false
                    fadeGeneration &+= 1
                    let token = fadeGeneration
                    isHidden = false
                    let targetFrame = resolvedHostingFrame()
                    if hosting.frame != targetFrame {
                        hosting.frame = targetFrame
                    }
                    hosting.layoutSubtreeIfNeeded()
                    if animatesFade && window != nil {
                        animateOpacity(to: 1, duration: fadeDuration, hideOnComplete: false, token: token)
                    } else {
                        setOpacityImmediate(1, hidden: false)
                    }
                }
            } else {
                if isActive {
                    // Active slot hidden behind Cover Flow still receives SwiftUI
                    // updates and layout so its page can load and publish tracks.
                    let freshRoot = makeRootView()
                    if isInDesktopWindowResize {
                        pendingResizeRootView = freshRoot
                    } else {
                        pendingResizeRootView = nil
                        hosting.rootView = freshRoot
                    }
                    if bounds.width > 0, bounds.height > 0 {
                        let targetFrame = resolvedHostingFrame()
                        if hosting.frame != targetFrame {
                            hosting.frame = targetFrame
                        }
                        hosting.layoutSubtreeIfNeeded()
                    }
                }
                if wasShown {
                    // Leaving slot: keep its already-rendered CALayer intact (zero SwiftUI
                    // re-diff) and fade out on the GPU before truly hiding from AppKit.
                    pendingFirstFade = false
                    if !isActive { pendingResizeRootView = nil }
                    fadeGeneration &+= 1
                    let token = fadeGeneration
                    if animatesFade && window != nil && !isHidden {
                        animateOpacity(to: 0, duration: fadeDuration, hideOnComplete: true, token: token)
                    } else {
                        setOpacityImmediate(0, hidden: true)
                    }
                } else {
                    // Already hidden: skip SwiftUI rootView updates completely when inactive.
                    if !isActive { pendingResizeRootView = nil }
                    if !isHidden, layer?.animation(forKey: "slotFade") == nil {
                        isHidden = true
                    }
                }
            }
        }

        private func setOpacityImmediate(_ value: Float, hidden: Bool) {
            layer?.removeAnimation(forKey: "slotFade")
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.opacity = value
            CATransaction.commit()
            isHidden = hidden
        }

        private func animateOpacity(to target: Float, duration: Double, hideOnComplete: Bool, token: UInt64) {
            guard let layer else {
                isHidden = hideOnComplete
                return
            }
            let current = layer.presentation()?.opacity ?? layer.opacity
            layer.removeAnimation(forKey: "slotFade")
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.opacity = target
            CATransaction.commit()

            guard abs(current - target) > 0.001, duration > 0 else {
                if hideOnComplete { isHidden = true }
                return
            }

            let animation = CABasicAnimation(keyPath: "opacity")
            animation.fromValue = current
            animation.toValue = target
            animation.duration = duration
            animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)

            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                guard let self, self.fadeGeneration == token else { return }
                if hideOnComplete && !self.isShownState {
                    self.isHidden = true
                }
            }
            layer.add(animation, forKey: "slotFade")
            CATransaction.commit()
        }
    }
}
#endif

@MainActor
private final class MainWindowAccountSession: ObservableObject {
    static let shared = MainWindowAccountSession()
    @Published private(set) var sessionRevision: UUID

    private init() {
        let account = AccountStore.shared
        sessionRevision = account.sessionRevision
        account.$sessionRevision.removeDuplicates().assign(to: &$sessionRevision)
    }
}

@MainActor
private final class MainWindowSettingsState: ObservableObject {
    static let shared = MainWindowSettingsState()
    @Published private(set) var wideCoverFlowEnabled: Bool
    @Published private(set) var showDesktopLyrics: Bool
    @Published private(set) var showMainWindowAmbientBackground: Bool
    @Published private(set) var appearance: AppAppearance

    private init() {
        let settings = SettingsManager.shared
        wideCoverFlowEnabled = settings.wideCoverFlowEnabled
        showDesktopLyrics = settings.showDesktopLyrics
        showMainWindowAmbientBackground = settings.showMainWindowAmbientBackground
        appearance = settings.appearance
        settings.$wideCoverFlowEnabled.removeDuplicates().assign(to: &$wideCoverFlowEnabled)
        settings.$showDesktopLyrics.removeDuplicates().assign(to: &$showDesktopLyrics)
        settings.$showMainWindowAmbientBackground.removeDuplicates().assign(to: &$showMainWindowAmbientBackground)
        settings.$appearance.removeDuplicates().assign(to: &$appearance)
    }
}

/// How a tab page moves aside: on Mac it fades in place, the page coming in drawn above
/// the one going; on iPhone and iPad it is pushed a full width to the side it lies on.
private struct TabPageSwitch: ViewModifier {
    let isShown: Bool
    let side: CGFloat
    let width: CGFloat

    func body(content: Content) -> some View {
        if AppAnimation.PageSwitch.fades {
            content.opacity(isShown ? 1 : 0)
        } else {
            content.offset(x: isShown ? 0 : side * width)
        }
    }
}

private struct MainWindowAmbientLayer: View {
    @ObservedObject var artworkStore: NowPlayingArtworkStore
    @ObservedObject private var settings = SettingsManager.shared

    var body: some View {
        if settings.showMainWindowAmbientBackground {
            MainWindowAmbientBackground(
                colors: artworkStore.colors,
                intensity: settings.mainWindowAmbientBackgroundIntensity
            )
            .ignoresSafeArea()
        }
    }
}

struct MainWindow: View {
    private let externalPath: Binding<[Destination]>?
#if os(macOS)
    @Environment(\.openWindow) private var openWindow
    @State private var destinationAfterPlayerDismissal: Destination?
    @State private var isFullScreen = false
    @State private var titleBox = MainWindowTitleBox()
    @State private var zoomStageSize: CGSize?
#endif
    @State private var destinationRouter = DestinationRouter()
    @State private var loginRouter = ActionRouter()
    #if os(macOS)
    @State private var slotPopRouters: [DesktopSlot: ActionRouter] = Dictionary(
        uniqueKeysWithValues: DesktopSlot.allCases.map { ($0, ActionRouter()) }
    )
    @State private var slotVisibility: [DesktopSlot: TabVisibility] = Dictionary(
        uniqueKeysWithValues: DesktopSlot.allCases.map { ($0, TabVisibility()) }
    )
    #else
    @State private var popRouters: [IOSTab: ActionRouter] = [
        .home: ActionRouter(),
        .explore: ActionRouter(),
        .search: ActionRouter(),
        .library: ActionRouter()
    ]
    @State private var tabVisibility: [IOSTab: TabVisibility] = [
        .home: TabVisibility(),
        .explore: TabVisibility(),
        .search: TabVisibility(),
        .library: TabVisibility()
    ]
    #endif
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    @Environment(\.nowPlayingTransitionNamespace) private var compactPlayerNamespace
    @Environment(\.iPadChrome) private var iPadChrome
    @Environment(\.legacyIPadSystemInsets) private var legacySystemInsets
    @Environment(\.legacyIPadKeyboardOverlap) private var legacyKeyboardOverlap
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    // App-switcher snapshots can temporarily propose a compact size class.
    // Real foreground multitasking changes must still adapt normally.
    @State private var activeSizeClass: UserInterfaceSizeClass?
    @StateObject private var scrollPositions = SceneScrollPositionStore()
    @State private var viewportSize = SceneViewportSize()
    @State private var legacyPageBackground: Color?
    @State private var legacyPageColorScheme: ColorScheme?
    #endif
    // Observe only the chrome flags on both macOS and iOS. Every other PlayerService
    // change (queue, buffering, lyrics, quality) would otherwise re-render the window
    // and re-diff the whole hosted navigation tree (and 4 UIHostingControllers on iPadOS 16-25).
    @ObservedObject private var playerChrome = PlayerChromeState.shared
    private var player: PlayerService { PlayerService.shared }
    @ObservedObject private var accountSession = MainWindowAccountSession.shared
    @ObservedObject private var windowSettings = MainWindowSettingsState.shared
    @ObservedObject private var collectionsPage = CollectionsPage.shared
    private var account: AccountStore { AccountStore.shared }
    private var settings: SettingsManager { SettingsManager.shared }

    #if os(macOS)
    // Reference type stored in @State so artwork/color updates do not invalidate
    // MainWindow's three-tab navigation hierarchy; only MainWindowAmbientLayer
    // and NowPlayingView observe it directly.
    @State private var artworkStore = NowPlayingArtworkStore()
    @State private var browsingViewportBox = BrowsingViewportBox()
    #else
    @EnvironmentObject private var artworkStore: NowPlayingArtworkStore
    #endif

    @State private var compactWindowLayout = false
    #if os(macOS)
    @State private var selectedSlot: DesktopSlot = .home
    @State private var mountedSlots: Set<DesktopSlot> = [.home]
    @State private var likedSongsPath: [Destination] = []
    @State private var cloudPath: [Destination] = []
    @State private var downloadedPath: [Destination] = []
    @State private var collectionsPath: [Destination] = []
    #else
    @State private var selectedTab: IOSTab = .home
    @State private var pagerTab: IOSTab = .home
    @State private var leavingTab: IOSTab?
    @State private var leavingTabCoveredByCoverFlow = false
    @State private var slideCount = 0
    #endif
    @State private var homePath: [Destination] = []
    @State private var explorePath: [Destination] = []
    @State private var searchPath: [Destination] = []
    @State private var libraryPath: [Destination] = []
    @State private var searchFocusRequested = false
    @State private var showLogin = false
    @State private var coverFlowAnimatesSlide = true
    @State private var mainColumnGeometry = MainColumnGeometry()

    init(path: Binding<[Destination]>? = nil) {
        externalPath = path
    }

    #if os(macOS)
    private var activePath: [Destination] {
        get { binding(for: selectedSlot).wrappedValue }
        nonmutating set { binding(for: selectedSlot).wrappedValue = newValue }
    }

    private func binding(for slot: DesktopSlot) -> Binding<[Destination]> {
        switch slot {
        case .home: return $homePath
        case .explore: return $explorePath
        case .search: return $searchPath
        case .library: return $libraryPath
        case .likedSongs: return $likedSongsPath
        case .cloud: return $cloudPath
        case .downloaded: return $downloadedPath
        case .collections: return $collectionsPath
        }
    }

    private static func order(of slot: DesktopSlot) -> Int {
        DesktopSlot.allCases.firstIndex(of: slot) ?? 0
    }

    private var compactTabSelection: Binding<IOSTab> {
        Binding(get: { selectedSlot.tab }, set: { tab in
            let next = DesktopSlot(tab)
            guard next != selectedSlot else { return }
            slide(forward: Self.order(of: next) > Self.order(of: selectedSlot)) {
                mountedSlots.insert(next)
                selectedSlot = next
            }
        })
    }

    private var wideCoverFlowPage: CoverFlowOverlay.Page? {
        let route = selectedSlot.coverFlowRoute(path: activePath)
        return CoverFlowOverlay.Page(tab: route.tab, path: route.path)
    }

    private var canToggleCoverFlow: Bool {
        let route = selectedSlot.coverFlowRoute(path: activePath)
        return !compactWindowLayout && CoverFlowOverlay.Page.isAvailable(
            tab: route.tab, path: route.path, collectionsTab: collectionsPage.tab
        )
    }

    private var showsCoverFlow: Bool {
        !compactWindowLayout && windowSettings.wideCoverFlowEnabled && wideCoverFlowPage != nil
    }

    private var isCoverFlowUp: Bool {
        let route = selectedSlot.coverFlowRoute(path: activePath)
        return showsCoverFlow && CoverFlowOverlay.Page.isAvailable(
            tab: route.tab, path: route.path, collectionsTab: collectionsPage.tab
        )
    }
    #else
    private var activePath: [Destination] {
        get { binding(for: selectedTab).wrappedValue }
        nonmutating set { binding(for: selectedTab).wrappedValue = newValue }
    }

    private func binding(for tab: IOSTab) -> Binding<[Destination]> {
        switch tab {
        case .home: return $homePath
        case .explore: return $explorePath
        case .search: return $searchPath
        case .library: return $libraryPath
        }
    }

    private static func order(of tab: IOSTab) -> Int {
        IOSTab.barItems.firstIndex { $0.tab == tab } ?? 0
    }

    private var compactTabSelection: Binding<IOSTab> {
        Binding(get: { selectedTab }, set: { tab in
            guard tab != selectedTab else { return }
            slide(forward: Self.order(of: tab) > Self.order(of: selectedTab)) {
                selectedTab = tab
            }
        })
    }

    private var wideCoverFlowPage: CoverFlowOverlay.Page? {
        CoverFlowOverlay.Page(tab: selectedTab, path: activePath)
    }

    private var canToggleCoverFlow: Bool {
        !compactWindowLayout && CoverFlowOverlay.Page.isAvailable(
            tab: selectedTab, path: activePath, collectionsTab: collectionsPage.tab
        )
    }

    private var showsCoverFlow: Bool {
        !compactWindowLayout && windowSettings.wideCoverFlowEnabled && wideCoverFlowPage != nil
    }

    private var isCoverFlowUp: Bool {
        showsCoverFlow && CoverFlowOverlay.Page.isAvailable(
            tab: selectedTab, path: activePath, collectionsTab: collectionsPage.tab
        )
    }
    #endif

    private var hidesSelectedTabBehindCoverFlow: Bool {
        isCoverFlowUp && coverFlowAnimatesSlide
    }

    private var isSongListCoverFlowPage: Bool {
        if case .songs = wideCoverFlowPage { return true }
        return false
    }

    private var isShowingSettings: Bool {
        activePath.last == .sidebar(.settings)
    }

    private var compactBottomChromeHeight: CGFloat {
        let metrics = Theme.Layout.FloatingChrome.self
        return metrics.fullChromeClearance - metrics.extraPadding
    }

    private var wideBottomChromeHeight: CGFloat {
        LandscapeChromeBar.height + LandscapeChromeBar.bottomInset
    }

    var body: some View {
        stageWithLifecycle
            .onChange(of: accountSession.sessionRevision) { _ in
                homePath = []
                explorePath = []
                searchPath = []
                libraryPath = []
                #if os(macOS)
                likedSongsPath = []
                cloudPath = []
                downloadedPath = []
                collectionsPath = []
                mountedSlots = [selectedSlot]
                titleBox.reset()
                #endif
            }
            .onChange(of: windowSettings.showDesktopLyrics) { _ in
                DesktopLyricsController.shared.sync(with: windowSettings.showDesktopLyrics)
            }
            #if os(macOS)
            .onChange(of: windowSettings.showMainWindowAmbientBackground) { _ in
                artworkStore.setArtworkNeeded(needsCurrentArtwork)
            }
            // Warm the cover as soon as a track loads: the now-playing page only
            // slides in smoothly when the artwork is already in memory.
            .onChange(of: playerChrome.hasCurrentTrack) { _ in
                artworkStore.setArtworkNeeded(needsCurrentArtwork)
            }
            .onChange(of: playerChrome.showNowPlaying) { _ in
                artworkStore.setArtworkNeeded(needsCurrentArtwork)
            }
            #endif
            .loginSheet(isPresented: $showLogin)
            .modifier(FirstLaunchOnboarding())
            #if os(macOS)
            // iOS presents Now Playing exclusively in IOSMainWindow. Adding it
            // here as well leaves a second player visible behind a dragged cover.
            .overlay {
                // Preserve the surface across Dock and Mission Control transitions.
                // Animation leaves observe visibility themselves; the navigation
                // and hosting trees must not rebuild when occlusion changes.
                let resolvedScheme = windowSettings.appearance.colorScheme ?? colorScheme
                DesktopNowPlayingPresentation(isPresented: $playerChrome.showNowPlaying,
                    contentScheme: resolvedScheme,
                    onDismissed: {
                        if let destination = destinationAfterPlayerDismissal {
                            destinationAfterPlayerDismissal = nil
                            navigate(to: destination)
                        }
                    }) {
                    NowPlayingView(onOpenDestination: openDestination,
                        backgroundColorScheme: resolvedScheme)
                        .environmentObject(artworkStore)
                        .background(ArrowCursorOverride())
                        .onAppear {
                            DesktopFullScreenPlayerWindowController.shared.openFromMainWindow = {
                                DesktopFullScreenPlayerWindowController.shared.enter(
                                    artworkStore: artworkStore,
                                    colorScheme: resolvedScheme,
                                    onOpenDestination: openDestination
                                )
                            }
                        }
                        .onChange(of: resolvedScheme) { nextScheme in
                            DesktopFullScreenPlayerWindowController.shared.openFromMainWindow = {
                                DesktopFullScreenPlayerWindowController.shared.enter(
                                    artworkStore: artworkStore,
                                    colorScheme: nextScheme,
                                    onOpenDestination: openDestination
                                )
                            }
                        }
                        .modifier(ToastOverlay(topPadding: 12))
                }
                .ignoresSafeArea(.container)
            }
            // iOS shows toasts once, from IOSMainWindow, which embeds this view.
            .modifier(ToastOverlay(enabled: !playerChrome.showNowPlaying, topPadding: 12))
            #endif
    }

    private var stageWithLifecycle: some View {
        Group {
            #if os(iOS)
            GeometryReader { viewport in
                let size = viewportSize.resolved(viewport.size, active: scenePhase == .active)
                responsiveRoot(size: size, safeAreaInsets: viewport.safeAreaInsets)
                    .environment(\.sceneScrollStore, scrollPositions)
                    .environment(\.horizontalSizeClass,
                        UIDevice.current.userInterfaceIdiom == .pad ? (compactWindowLayout ? .compact : .regular) :
                            (scenePhase == .active ? horizontalSizeClass : (activeSizeClass ?? horizontalSizeClass)))
                    .frame(width: size.width, height: size.height)
                    .onAppear {
                        if scenePhase == .active {
                            compactWindowLayout = viewport.size.width < WindowLayout.compactWidth
                            activeSizeClass = horizontalSizeClass
                        }
                        viewportSize.record(viewport.size, active: scenePhase == .active)
                        mainColumnGeometry.update(.init(frame: CGRect(origin: .zero, size: size)))
                    }
                    .onChange(of: horizontalSizeClass) { sizeClass in
                        if scenePhase == .active { activeSizeClass = sizeClass }
                    }
                    .onChange(of: viewport.size) { next in
                        if scenePhase == .active {
                            compactWindowLayout = WindowLayout.resolveCompact(width: next.width, current: compactWindowLayout)
                            mainColumnGeometry.update(.init(frame: CGRect(origin: .zero, size: next)))
                        }
                        viewportSize.record(next, active: scenePhase == .active)
                    }
                    .onChange(of: scenePhase) { phase in
                        viewportSize.record(viewport.size, active: phase == .active)
                        if phase == .active {
                            compactWindowLayout = viewport.size.width < WindowLayout.compactWidth
                            activeSizeClass = horizontalSizeClass
                            mainColumnGeometry.update(.init(frame: CGRect(origin: .zero, size: viewport.size)))
                        }
                    }
            }
            #else
            GeometryReader { viewport in
                // The opaque player covers browsing content; animated titlebar zoom
                // freezes the browsing stage at a single target/start size so heavy
                // SwiftUI pages lay out once while the top/bottom chrome glides smoothly.
                let window = AppDelegate.shared?.mainWindow
                let _ = zoomStageSize
                let frozenZoomSize = DesktopWindowResizeCoordinator.shared.frozenContentSize(for: window)
                let stageSize = player.showNowPlaying
                    ? (browsingViewportBox.size ?? viewport.size)
                    : (frozenZoomSize ?? viewport.size)
                let chromeSize = player.showNowPlaying ? (browsingViewportBox.size ?? viewport.size) : viewport.size
                responsiveRoot(size: chromeSize, stageSize: stageSize, safeAreaInsets: viewport.safeAreaInsets)
                    .frame(width: chromeSize.width, height: chromeSize.height, alignment: .topLeading)
                    .clipped()
                    .onAppear {
                        browsingViewportBox.size = viewport.size
                        let nextCompact = viewport.size.width < WindowLayout.compactWidth
                        if nextCompact != compactWindowLayout { compactWindowLayout = nextCompact }
                        mainColumnGeometry.update(.init(frame: CGRect(origin: .zero, size: viewport.size)))
                    }
                    .onChange(of: viewport.size) { next in
                        guard !player.showNowPlaying else { return }
                        browsingViewportBox.size = next
                        let nextCompact = WindowLayout.resolveCompact(width: next.width, current: compactWindowLayout)
                        let crossedCompact = nextCompact != compactWindowLayout
                        if crossedCompact { compactWindowLayout = nextCompact }
                        let window = AppDelegate.shared?.mainWindow
                        let isResizing = window.map {
                            $0.inLiveResize || DesktopWindowResizeCoordinator.shared.isZooming($0)
                        } ?? false
                        if crossedCompact {
                            browsingViewportBox.pendingGeometrySize = nil
                            mainColumnGeometry.update(.init(frame: CGRect(origin: .zero, size: next)))
                        } else if isResizing {
                            browsingViewportBox.pendingGeometrySize = next
                        } else {
                            browsingViewportBox.pendingGeometrySize = nil
                            mainColumnGeometry.update(.init(frame: CGRect(origin: .zero, size: next)))
                        }
                    }
                    .onChange(of: player.showNowPlaying) { _ in
                        browsingViewportBox.size = viewport.size
                        browsingViewportBox.pendingGeometrySize = nil
                        let nextCompact = WindowLayout.resolveCompact(width: viewport.size.width, current: compactWindowLayout)
                        if nextCompact != compactWindowLayout { compactWindowLayout = nextCompact }
                        mainColumnGeometry.update(.init(frame: CGRect(origin: .zero, size: viewport.size)))
                    }
                    .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndLiveResizeNotification)) { notification in
                        guard (notification.object as? NSWindow) === AppDelegate.shared?.mainWindow else { return }
                        let finalSize = browsingViewportBox.pendingGeometrySize ?? viewport.size
                        browsingViewportBox.pendingGeometrySize = nil
                        browsingViewportBox.size = finalSize
                        let nextCompact = WindowLayout.resolveCompact(width: finalSize.width, current: compactWindowLayout)
                        if nextCompact != compactWindowLayout { compactWindowLayout = nextCompact }
                        mainColumnGeometry.update(.init(frame: CGRect(origin: .zero, size: finalSize)))
                    }
                    .onReceive(NotificationCenter.default.publisher(for: .desktopWindowResizeDidStart)) { notification in
                        guard let window = notification.object as? NSWindow,
                              window === AppDelegate.shared?.mainWindow else { return }
                        let nextFrozen = DesktopWindowResizeCoordinator.shared.frozenContentSize(for: window)
                        if zoomStageSize != nextFrozen { zoomStageSize = nextFrozen }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: .desktopWindowResizeDidEnd)) { notification in
                        guard (notification.object as? NSWindow) === AppDelegate.shared?.mainWindow else { return }
                        if zoomStageSize != nil { zoomStageSize = nil }
                        let finalSize = browsingViewportBox.pendingGeometrySize ?? viewport.size
                        browsingViewportBox.pendingGeometrySize = nil
                        browsingViewportBox.size = finalSize
                        let nextCompact = WindowLayout.resolveCompact(width: finalSize.width, current: compactWindowLayout)
                        if nextCompact != compactWindowLayout { compactWindowLayout = nextCompact }
                        mainColumnGeometry.update(.init(frame: CGRect(origin: .zero, size: finalSize)))
                    }
            }
            // The wide canvas extends under the hidden titlebar. The
            // resize-stabilizing frame must receive that full height as well;
            // otherwise its clip cuts off the child's safe-area extension.
            .ignoresSafeArea(.container, edges: compactWindowLayout ? [] : .top)
            #endif
        }
        #if os(iOS)
        .backgroundPreferenceValue(AppPageBackgroundKey.self) { color in
            (color ?? Theme.LikedMusic.background(colorScheme))
                .ignoresSafeArea(.container)
        }
        #endif
        .coordinateSpace(name: "mainWindow")
        #if os(macOS)
        .background(MainWindowConfigurator(showsNowPlaying: playerChrome.showNowPlaying,
                                           titleBox: titleBox,
                                           resolveBrowsingTitle: resolvedBrowsingWindowTitle,
                                           onFullScreenChange: { isFullScreen = $0 }))
        #endif
        .playerChrome(geometry: mainColumnGeometry)
        .environment(\.compactWindowLayout, compactWindowLayout)
        #if os(macOS)
        .modifier(OfflinePlaybackAlert(player: player, onDownloads: { openDestination(.downloaded) }))
        .modifier(MeteredDownloadAlert())
        .modifier(AddToPlaylistPresentation())
        #endif
        .environment(\.openLogin, loginRouter.action { showLogin = true })
        .environment(\.openDestination, destinationRouter.action(openDestination))
        #if os(macOS)
        .modifier(PlaybackLifecycle())
        #endif
        .onReceive(NotificationCenter.default.publisher(for: .showDownloadedMusic)) { _ in
            openDestination(.downloaded)
        }
        .onReceive(NotificationCenter.default.publisher(for: .showSettings)) { _ in
            player.showNowPlaying = false
            openSettings()
        }
        .onReceive(NotificationCenter.default.publisher(for: .toggleCoverFlow)) { _ in
            guard canToggleCoverFlow else { return }
            toggleCoverFlow()
        }
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: .desktopCriticalMemoryPressure)) { _ in
            let keep: Set<DesktopSlot> = [.home, selectedSlot]
            if mountedSlots != keep {
                mountedSlots = keep
            }
        }
        #endif
        .onChange(of: externalPath?.wrappedValue ?? []) { pending in
            guard let externalPath, !pending.isEmpty else { return }
            let items = pending
            externalPath.wrappedValue = []
            for item in items { navigate(to: item) }
        }
        #if os(macOS)
        .environmentObject(artworkStore)
        #endif
        .task {
#if os(macOS)
            // Keep this action in the app delegate: when the user closes the
            // last WindowGroup window, there is no view left to receive a
            // Dock reopen event directly.
            AppDelegate.shared?.openMainWindow = { openWindow(id: "main") }
            artworkStore.setArtworkNeeded(needsCurrentArtwork)
#endif
            Task { await PlatformCatalogStore.shared.prepareCatalog() }
            DesktopLyricsController.shared.sync(with: windowSettings.showDesktopLyrics)
            await DownloadManager.shared.start()
            if CodaPaths.isOfflineUITest {
                #if os(macOS)
                mountedSlots.insert(.downloaded)
                selectedSlot = .downloaded
                #else
                selectedTab = .library
                pagerTab = .library
                libraryPath = [.downloaded]
                #endif
            }
            await account.bootstrap()
        }
        .modifier(PluginInterfaceHost())
    }

    // MARK: - Responsive shell

    @ViewBuilder
    private func responsiveRoot(size: CGSize, stageSize: CGSize? = nil, safeAreaInsets: EdgeInsets) -> some View {
        #if os(iOS)
        if iPadChrome == .legacy {
            let topInset = legacySystemInsets.top + 8
            let bottomOffset = compactWindowLayout ? legacyKeyboardOverlap : (legacySystemInsets.bottom + legacyKeyboardOverlap)
            let bottomHeight = compactWindowLayout ? compactBottomChromeHeight : wideBottomChromeHeight
            WideChromeHost(
                showsTopChrome: !compactWindowLayout,
                topInset: topInset,
                sideInset: 20,
                bottomHeight: bottomHeight,
                bottomOffset: bottomOffset,
                onPageBackgroundChange: { legacyPageBackground = $0 },
                onPageColorSchemeChange: { legacyPageColorScheme = $0 }
            ) {
                browsingStage(size: size, topTitleInset: topInset, bottomCoverFlowInset: wideBottomChromeHeight + legacySystemInsets.bottom)
                    .padding(.bottom, compactWindowLayout ? legacyKeyboardOverlap : 0)
            } topLeading: {
                WideTopChromeLeading(canGoBack: !activePath.isEmpty, onBack: goBack)
            } topTrailing: {
                WideTopChromeTrailing(
                    canToggleCoverFlow: canToggleCoverFlow,
                    isCoverFlowEnabled: windowSettings.wideCoverFlowEnabled,
                    isSongListPage: isSongListCoverFlowPage,
                    showsSettingsButton: !isShowingSettings,
                    onToggleCoverFlow: toggleCoverFlow,
                    onOpenSettings: openSettings
                )
            } bottom: {
                if compactWindowLayout {
                    compactBottomChrome
                        .environment(\.colorScheme, legacyPageColorScheme ?? colorScheme)
                } else {
                    wideBottomBar(bottomInset: LandscapeChromeBar.bottomInset)
                }
            }
            .preference(key: AppPageBackgroundKey.self, value: legacyPageBackground)
        } else {
            let topInset: CGFloat = 8
            ZStack {
                browsingStage(size: size, topTitleInset: safeAreaInsets.top + topInset,
                              bottomCoverFlowInset: wideBottomChromeHeight + safeAreaInsets.bottom)
                if !compactWindowLayout {
                    wideFloatingOverlays(topInset: topInset, leadingInset: 20, trailingInset: 20,
                                         bottomInset: LandscapeChromeBar.bottomInset)
                } else {
                    compactBottomChrome
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .zIndex(1)
                }
            }
        }
        #else
        let topInset: CGFloat = isFullScreen ? 12 : 6
        let leadingInset: CGFloat = isFullScreen ? 20 : 88
        let effectiveStageSize = stageSize ?? size
        ZStack(alignment: .topLeading) {
            browsingStage(size: effectiveStageSize, topTitleInset: topInset, bottomCoverFlowInset: wideBottomChromeHeight)
                .frame(width: effectiveStageSize.width, height: effectiveStageSize.height, alignment: .topLeading)
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .clipped()
            if !compactWindowLayout {
                wideFloatingOverlays(topInset: topInset, leadingInset: leadingInset, trailingInset: 20,
                                     bottomInset: LandscapeChromeBar.bottomInset)
            } else {
                compactBottomChrome
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .zIndex(1)
            }
        }
        .background(Theme.LikedMusic.background(colorScheme))
        #endif
    }

    private func wideFloatingOverlays(topInset: CGFloat, leadingInset: CGFloat, trailingInset: CGFloat, bottomInset: CGFloat) -> some View {
        ZStack {
            #if os(macOS)
            if !isCoverFlowUp {
                DesktopTopProgressiveBlur(height: topInset + FloatingGlassCircleButton.defaultDiameter + 22)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            #endif

            WideTopChromeBar(
                canGoBack: !activePath.isEmpty,
                canToggleCoverFlow: canToggleCoverFlow,
                isCoverFlowEnabled: windowSettings.wideCoverFlowEnabled,
                isSongListPage: isSongListCoverFlowPage,
                showsSettingsButton: !isShowingSettings,
                topInset: topInset,
                leadingInset: leadingInset,
                trailingInset: trailingInset,
                onBack: goBack,
                onToggleCoverFlow: toggleCoverFlow,
                onOpenSettings: openSettings
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            wideBottomBar(bottomInset: bottomInset)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
        .zIndex(2)
    }

    private func wideBottomBar(bottomInset: CGFloat) -> some View {
        #if os(iOS)
        let namespace = compactPlayerNamespace
        #else
        let namespace: Namespace.ID? = nil
        #endif
        return LandscapeChromeBar(
            current: activeShortcut,
            transitionNamespace: namespace,
            usesAdaptivePlayer: true,
            horizontalInset: 20,
            verticalBottomInset: bottomInset,
            maxWidth: WindowLayout.landscapeBarMaxWidth,
            onSelect: selectLandscapeShortcut
        )
    }

    /// Kept structurally stable across wide ↔ compact width transitions so all four
    /// navigation stacks preserve their scroll positions and pushed pages during resize.
    private func browsingStage(size: CGSize, topTitleInset: CGFloat, bottomCoverFlowInset: CGFloat) -> some View {
        ZStack {
            ZStack {
                #if os(macOS)
                if mountedSlots.contains(.home) {
                    slotPage(.home, size: size) { HomeView() }
                }
                if mountedSlots.contains(.explore) {
                    slotPage(.explore, size: size) { ExploreView().id(accountSession.sessionRevision) }
                }
                if mountedSlots.contains(.search) {
                    slotPage(.search, size: size) {
                        SearchView(query: "", focusRequested: $searchFocusRequested).id(accountSession.sessionRevision)
                    }
                }
                if mountedSlots.contains(.library) {
                    slotPage(.library, size: size) { LibraryView(showLogin: $showLogin) }
                }
                if mountedSlots.contains(.likedSongs) {
                    slotPage(.likedSongs, size: size) { LikedSongsView().id(accountSession.sessionRevision) }
                }
                if mountedSlots.contains(.cloud) {
                    slotPage(.cloud, size: size) { CloudView().id(accountSession.sessionRevision) }
                }
                if mountedSlots.contains(.downloaded) {
                    slotPage(.downloaded, size: size) { DownloadedMusicView() }
                }
                if mountedSlots.contains(.collections) {
                    slotPage(.collections, size: size) { CollectionsView().id(accountSession.sessionRevision) }
                }
                #else
                tabPage(.home, size: size) { HomeView() }
                tabPage(.explore, size: size) { ExploreView().id(accountSession.sessionRevision) }
                tabPage(.search, size: size) {
                    SearchView(query: "", focusRequested: $searchFocusRequested).id(accountSession.sessionRevision)
                }
                tabPage(.library, size: size) { LibraryView(showLogin: $showLogin) }
                #endif
            }
            // iPad pages fill their window, which already hides a tab pushed
            // aside. Clipping here would end them at the safe area and cut
            // scrolling content in a straight line under the status bar.
            #if os(macOS)
            .clipped()
            #endif
            .overlay {
                if windowSettings.showMainWindowAmbientBackground {
                    MainWindowAmbientLayer(artworkStore: artworkStore)
                }
            }

            Group {
                if showsCoverFlow, let page = wideCoverFlowPage {
                    #if os(macOS)
                    let path = binding(for: selectedSlot)
                    let route = selectedSlot.coverFlowRoute(path: path.wrappedValue)
                    let previousCoverFlowPage: CoverFlowOverlay.Page? = path.wrappedValue.isEmpty
                        ? nil
                        : CoverFlowOverlay.Page(tab: route.tab, path: Array(route.path.dropLast()))
                    #else
                    let path = binding(for: selectedTab)
                    let previousCoverFlowPage: CoverFlowOverlay.Page? = path.wrappedValue.isEmpty
                        ? nil
                        : CoverFlowOverlay.Page(tab: selectedTab, path: Array(path.wrappedValue.dropLast()))
                    #endif
                    let trailingButtonCount = (canToggleCoverFlow ? 1 : 0) + (!isShowingSettings ? 1 : 0)
                    let topTrailingOffset = 20 + CGFloat(trailingButtonCount) * (FloatingGlassCircleButton.defaultDiameter + 8)
                    CoverFlowOverlay(
                        page: page,
                        previous: previousCoverFlowPage,
                        onBack: path.wrappedValue.isEmpty ? nil : {
                            slide(forward: false) { popWithoutAnimation(path) }
                        },
                        current: coverFlowShortcut(path: path.wrappedValue),
                        onShortcut: { shortcut in
                            applyShortcut(shortcut)
                            #if os(iOS)
                            pagerTab = selectedTab
                            #endif
                        },
                        onLeaveShortcut: openShortcut,
                        pageAfter: coverFlowPage(after:),
                        requiresLandscape: false,
                        hidesSystemOverlays: false,
                        animatesEntrySlide: coverFlowAnimatesSlide,
                        topInset: topTitleInset,
                        titleHorizontalInset: 180,
                        topTrailingControlInset: topTrailingOffset,
                        bottomInset: bottomCoverFlowInset
                    )
                    #if os(iOS)
                    .background(CoverFlowEdgeSwipeBack(isEnabled: isCoverFlowUp && !path.wrappedValue.isEmpty,
                                                       action: goBack))
                    #endif
                    .transition(coverFlowTransition)
                }
            }
            .animation(
                coverFlowAnimatesSlide
                    ? (reduceMotion && !AppAnimation.PageSwitch.fades ? AppAnimation.standard : AppAnimation.PageSwitch.animation)
                    : (reduceMotion ? nil : .easeInOut(duration: 0.24)),
                value: showsCoverFlow
            )
        }
        #if os(macOS)
        .onExitCommand {
            guard !player.showNowPlaying, !activePath.isEmpty else { return }
            goBack()
        }
        #endif
    }

    #if os(macOS)
    private func slotPage<Content: View>(
        _ slot: DesktopSlot,
        size: CGSize,
        @ViewBuilder _ content: @escaping () -> Content
    ) -> some View {
        let isSelected = selectedSlot == slot
        let coveredByCoverFlow = isSelected && hidesSelectedTabBehindCoverFlow
        let isShown = isSelected && !coveredByCoverFlow
        let isContentVisible = isSelected && !isCoverFlowUp
        let safeWidth = max(size.width, 1)
        return DesktopSlotHost(
            isShown: isShown,
            isActive: isSelected,
            isInteractive: isShown,
            animatesFade: !isCoverFlowUp,
            animatesFirstAppearance: slot != .home && !isCoverFlowUp,
            fadeDuration: AppAnimation.PageSwitch.duration
        ) {
            slotStack(slot, width: safeWidth, content)
                // A constant reference: switching pages must not change the environment.
                .environment(\.tabVisibility, slotVisibility[slot])
                .onPreferenceChange(AppWindowTitleKey.self) { next in
                    titleBox.setDetailTitle(next, for: slot)
                }
        }
        .onAppear { slotVisibility[slot]?.set(isContentVisible) }
        .onChange(of: isContentVisible) { slotVisibility[slot]?.set($0) }
        .zIndex(isShown ? 1 : 0)
    }

    private func slotStack<Content: View>(
        _ slot: DesktopSlot,
        width: CGFloat,
        @ViewBuilder _ content: () -> Content
    ) -> some View {
        let path = binding(for: slot)
        return NavigationStack(path: path) {
            content()
                .environment(\.pushedDestination, slot.libraryRootDestination)
                .desktopContentClearance()
                .legacyIPadContentClearance(geometry: mainColumnGeometry)
                .nativeIPadWideTopClearance()
                .playerContentInset()
                .appDestinations()
        }
        .environment(\.mainColumnGeometry, mainColumnGeometry)
        .environment(\.musicLibraryContentWidth, width)
        .environment(\.popDestination, slotPopRouters[slot]?.action {
            guard !path.wrappedValue.isEmpty else { return }
            path.wrappedValue.removeLast()
        })
        .safeAreaInset(edge: .bottom, spacing: compactWindowLayout ? Theme.Layout.FloatingChrome.extraPadding : 0) {
            if compactWindowLayout {
                Color.clear.frame(height: compactBottomChromeHeight)
            }
        }
    }
    #else
    private func tabPage<Content: View>(
        _ tab: IOSTab,
        size: CGSize,
        @ViewBuilder _ content: () -> Content
    ) -> some View {
        let isShown = pagerTab == tab
        let isVisible = isShown || leavingTab == tab
        let isContentVisible = isVisible && !(tab == selectedTab && isCoverFlowUp)
        let coveredByCoverFlow = (tab == selectedTab && hidesSelectedTabBehindCoverFlow)
            || (tab == leavingTab && leavingTabCoveredByCoverFlow)
        let isHidden = !isVisible || coveredByCoverFlow
        let safeWidth = max(size.width, 1)
        let slideAnimation: Animation? = leavingTab != nil && !(reduceMotion && !AppAnimation.PageSwitch.fades)
            ? AppAnimation.PageSwitch.animation : nil
        return tabStack(tab, width: safeWidth, content)
            // A constant reference: switching pages must not change the environment.
            .environment(\.tabVisibility, tabVisibility[tab])
            .onAppear { tabVisibility[tab]?.set(isContentVisible) }
            .onChange(of: isContentVisible) { tabVisibility[tab]?.set($0) }
            // Keep `.offset` directly on `tabStack`, before `.opacity`: on iOS 16 an `.opacity(0)`
            // effect layer inside `.offset` leaves the nested `NavigationStack`'s UIKit/hit-test
            // frame frozen at its initial off-screen offset after sliding into view.
            .modifier(TabPageSwitch(isShown: isShown,
                                    side: Self.order(of: tab) < Self.order(of: pagerTab) ? -1 : 1,
                                    width: safeWidth))
            .animation(slideAnimation, value: pagerTab)
            .opacity(isHidden ? 0 : 1)
            .animation(nil, value: isHidden)
            .allowsHitTesting(selectedTab == tab)
            .transformPreference(AppPageColorSchemeKey.self) { if !isShown { $0 = .none } }
            .zIndex(isShown ? 1 : 0)
    }

    private func tabStack<Content: View>(
        _ tab: IOSTab,
        width: CGFloat,
        @ViewBuilder _ content: () -> Content
    ) -> some View {
        let path = binding(for: tab)
        let scrollSection: SidebarItem = switch tab {
        case .home: .home
        case .explore: .explore
        case .search: .search
        case .library: .account
        }
        return NavigationStack(path: path) {
            content()
                .desktopContentClearance()
                .legacyIPadContentClearance(geometry: mainColumnGeometry)
                .nativeIPadWideTopClearance()
                .environment(\.sceneScrollPage, .init(section: scrollSection, path: []))
                .playerContentInset()
                .appDestinations()
        }
        .environment(\.mainColumnGeometry, mainColumnGeometry)
        .environment(\.musicLibraryContentWidth, width)
        .environment(\.popDestination, popRouters[tab]?.action {
            guard !path.wrappedValue.isEmpty else { return }
            path.wrappedValue.removeLast()
        })
        .safeAreaInset(edge: .bottom, spacing: compactWindowLayout ? Theme.Layout.FloatingChrome.extraPadding : 0) {
            if compactWindowLayout {
                Color.clear.frame(height: compactBottomChromeHeight)
            }
        }
        .ignoresSafeArea(.keyboard, edges: iPadChrome == .legacy ? .bottom : [])
        .environment(\.sceneScrollPage, .init(section: scrollSection, path: []))
        .onChange(of: path.wrappedValue) { destinations in
            if !destinations.isEmpty { searchFocusRequested = false }
            dismissLegacyIPadKeyboard()
            scrollPositions.offsets = scrollPositions.offsets.filter { key, _ in
                key.page.section != scrollSection || key.page.path.isEmpty
                    || key.page.path.allSatisfy { destinations.contains($0) }
            }
        }
    }
    #endif

    private var compactBottomChrome: some View {
        VStack(spacing: Theme.Layout.FloatingChrome.barSpacing) {
            #if os(iOS)
            IOSMiniPlayerBar(presentation: .legacyOverlay, transitionNamespace: compactPlayerNamespace)
                .frame(height: Theme.Layout.FloatingChrome.miniPlayerHeight)
                .padding(.horizontal, Theme.Layout.FloatingChrome.horizontalMargin)
            #else
            IOSMiniPlayerBar(presentation: .legacyOverlay)
                .frame(height: Theme.Layout.FloatingChrome.miniPlayerHeight)
                .padding(.horizontal, Theme.Layout.FloatingChrome.horizontalMargin)
                .modifier(NowPlayingZoomSourceReporter())
            #endif
            GlassTabBar(items: IOSTab.barItems, selection: compactTabSelection, onReselect: { tab in
                #if os(macOS)
                popToRoot(DesktopSlot(tab))
                #else
                popToRoot(tab)
                #endif
            })
                .frame(height: Theme.Layout.FloatingChrome.tabBarHeight)
                .padding(.horizontal, Theme.Layout.FloatingChrome.horizontalMargin)
        }
        .padding(.bottom, Theme.Layout.FloatingChrome.bottomMargin)
        .frame(height: compactBottomChromeHeight)
        .background {
            // Transparent padding and gaps belong to the chrome too. A hit
            // shape alone stops taps reaching the page; a tap gesture here
            // would win iPadOS 16's fuzzy finger hit-testing over the buttons.
            Color.clear
                .contentShape(Rectangle())
                .accessibilityHidden(true)
        }
    }

    // MARK: - Navigation & Cover Flow coordination

    private var activeShortcut: LandscapeShortcut? {
        #if os(macOS)
        coverFlowShortcut(path: activePath) ?? selectedSlot.shortcut
        #else
        coverFlowShortcut(path: activePath) ?? .tab(selectedTab)
        #endif
    }

    private func coverFlowShortcut(path: [Destination]) -> LandscapeShortcut? {
        #if os(macOS)
        guard let last = path.last else { return selectedSlot.shortcut }
        guard selectedSlot == .library, path.count == 1 else { return nil }
        let shortcut = LandscapeShortcut.library(last)
        return LandscapeShortcut.trailing.contains(shortcut) ? shortcut : nil
        #else
        guard let last = path.last else { return .tab(selectedTab) }
        guard selectedTab == .library, path.count == 1 else { return nil }
        let shortcut = LandscapeShortcut.library(last)
        return LandscapeShortcut.trailing.contains(shortcut) ? shortcut : nil
        #endif
    }

    private func coverFlowPage(after shortcut: LandscapeShortcut) -> CoverFlowOverlay.Page? {
        guard windowSettings.wideCoverFlowEnabled else { return nil }
        #if os(macOS)
        if let slot = DesktopSlot(shortcut: shortcut) {
            let poppedToRoot = slot == .library || slot == selectedSlot
            let path = poppedToRoot ? [] : binding(for: slot).wrappedValue
            let route = slot.coverFlowRoute(path: path)
            return CoverFlowOverlay.Page(tab: route.tab, path: route.path)
        }
        if case .library(let destination) = shortcut {
            return CoverFlowOverlay.Page(tab: .library, path: [destination])
        }
        return nil
        #else
        switch shortcut {
        case .tab(let tab):
            let poppedToRoot = tab == .library || tab == selectedTab
            return CoverFlowOverlay.Page(tab: tab, path: poppedToRoot ? [] : binding(for: tab).wrappedValue)
        case .library(let destination):
            return CoverFlowOverlay.Page(tab: .library, path: [destination])
        }
        #endif
    }

    private var coverFlowTransition: AnyTransition {
        guard coverFlowAnimatesSlide, !reduceMotion, !AppAnimation.PageSwitch.fades else { return .opacity }
        return .asymmetric(
            insertion: .identity,
            removal: .modifier(active: CoverFlowPush(phase: 1, leaving: true),
                               identity: CoverFlowPush(phase: 0, leaving: true))
        )
    }

    private func selectLandscapeShortcut(_ shortcut: LandscapeShortcut) {
        if isCoverFlowUp, let select = CoverFlowControls.shared.select {
            return select(shortcut)
        }
        openShortcut(shortcut)
    }

    private func openShortcut(_ shortcut: LandscapeShortcut) {
        let order = LandscapeShortcut.leading + LandscapeShortcut.trailing
        let from = coverFlowShortcut(path: activePath).flatMap { order.firstIndex(of: $0) } ?? 0
        slide(forward: (order.firstIndex(of: shortcut) ?? 0) >= from) {
            applyShortcut(shortcut)
        }
    }

    private func applyShortcut(_ shortcut: LandscapeShortcut) {
        #if os(macOS)
        switch shortcut {
        case .tab(let tab):
            let slot = DesktopSlot(tab)
            if slot == .library || selectedSlot == slot { popToRoot(slot) }
            mountedSlots.insert(slot)
            selectedSlot = slot
            if tab == .search {
                // Defer text-field focus past the tab pill hop so macOS IMK cold-start
                // never freezes the first click on Search.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                    guard selectedSlot == .search else { return }
                    searchFocusRequested = true
                }
            }
        case .library(let destination):
            if destination == .cloud && !account.hasAuthCookie {
                showLogin = true
                return
            }
            if let slot = DesktopSlot(shortcut: shortcut) {
                if selectedSlot == slot { popToRoot(slot) }
                mountedSlots.insert(slot)
                selectedSlot = slot
            } else {
                mountedSlots.insert(.library)
                selectedSlot = .library
                libraryPath = [destination]
            }
        }
        #else
        switch shortcut {
        case .tab(let tab):
            if tab == .library || selectedTab == tab { popToRoot(tab) }
            selectedTab = tab
            if tab == .search { searchFocusRequested = true }
        case .library(let destination):
            if destination == .cloud && !account.hasAuthCookie {
                showLogin = true
                return
            }
            selectedTab = .library
            libraryPath = [destination]
        }
        #endif
    }

    private func goBack() {
        if isCoverFlowUp, let back = CoverFlowControls.shared.back {
            return back()
        }
        #if os(macOS)
        let path = binding(for: selectedSlot)
        #else
        let path = binding(for: selectedTab)
        #endif
        guard !path.wrappedValue.isEmpty else { return }
        slide(forward: false) { _ = path.wrappedValue.popLast() }
    }

    private func toggleCoverFlow() {
        coverFlowAnimatesSlide = false
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) {
            settings.wideCoverFlowEnabled.toggle()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            coverFlowAnimatesSlide = true
        }
    }

    private func openSettings() {
        guard !isShowingSettings else { return }
        #if os(macOS)
        let activeBinding = binding(for: selectedSlot)
        #else
        let activeBinding = binding(for: selectedTab)
        #endif
        if isCoverFlowUp {
            // Leave Cover Flow smoothly when opening Settings from a Cover Flow page.
            slide(forward: true) {
                var path = activeBinding.wrappedValue
                path.appendIfNotCurrent(.sidebar(.settings))
                activeBinding.wrappedValue = path
            }
        } else {
            var path = activeBinding.wrappedValue
            path.appendIfNotCurrent(.sidebar(.settings))
            activeBinding.wrappedValue = path
        }
    }

    #if os(macOS)
    private func popToRoot(_ slot: DesktopSlot) {
        binding(for: slot).wrappedValue = []
    }
    #else
    private func popToRoot(_ tab: IOSTab) {
        switch tab {
        case .home: homePath = []
        case .explore: explorePath = []
        case .search: searchPath = []
        case .library: libraryPath = []
        }
    }
    #endif

    /// Pops a NavigationStack destination without triggering the underlying UIKit pop
    /// animation, while preserving SwiftUI's transaction so CoverFlowOverlay's removal
    /// transition stays alive for its Core Animation slide-away.
    private func popWithoutAnimation(_ path: Binding<[Destination]>) {
        #if os(iOS)
        UIView.performWithoutAnimation {
            _ = path.wrappedValue.popLast()
        }
        #else
        _ = path.wrappedValue.popLast()
        #endif
    }

    private func slide(forward: Bool, _ change: @escaping () -> Void) {
        PageSlideDirection.forward = forward
        PageSlideDirection.leavingForward = forward
        #if os(macOS)
        // Crossfades run on CoreAnimation inside `DesktopSlotHost` so switching
        // tabs triggers a single MainWindow body evaluation with zero hidden-tab diffing.
        change()
        #else
        let from = selectedTab
        let leavingCoverFlow = isCoverFlowUp
        leavingTab = from
        leavingTabCoveredByCoverFlow = leavingCoverFlow
        change()
        dismissLegacyIPadKeyboard()
        guard selectedTab != from else {
            leavingTab = nil
            leavingTabCoveredByCoverFlow = false
            return settle()
        }
        // iPhone / iPad 左右推入；动画由 `tabPage` 的 `.animation(_:value: pagerTab)` 提供。
        pagerTab = selectedTab
        settle()

        func settle() {
            slideCount += 1
            let count = slideCount
            DispatchQueue.main.asyncAfter(deadline: .now() + AppAnimation.PageSwitch.duration + 0.3) {
                guard count == slideCount else { return }
                leavingTab = nil
                leavingTabCoveredByCoverFlow = false
                PageSlideDirection.forward = true
            }
        }
        #endif
    }

    private func navigate(to destination: Destination) {
        if case .sidebar(let item) = destination {
            switch item {
            case .home:
                openShortcut(.tab(.home))
            case .explore:
                openShortcut(.tab(.explore))
            case .search:
                openShortcut(.tab(.search))
            case .account:
                openShortcut(.tab(.library))
            case .collections:
                openShortcut(.library(.collections))
            case .recents:
                openShortcut(.library(.recents))
            case .cloud:
                openShortcut(.library(.cloud))
            case .downloaded:
                openShortcut(.library(.downloaded))
            case .playlist(let id):
                pushOnActiveTab(.playlist(id))
            case .daily:
                pushOnActiveTab(.daily)
            case .likedSongs, .settings, .fm:
                pushOnActiveTab(destination)
            }
        } else {
            pushOnActiveTab(destination)
        }
    }

    private func pushOnActiveTab(_ destination: Destination) {
        #if os(macOS)
        let path = binding(for: selectedSlot)
        #else
        let path = binding(for: selectedTab)
        #endif
        var destinations = path.wrappedValue
        destinations.appendIfNotCurrent(destination)
        path.wrappedValue = destinations
    }

    #if os(iOS)
    private func dismissLegacyIPadKeyboard() {
        guard iPadChrome == .legacy else { return }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                        to: nil, from: nil, for: nil)
    }
    #endif

    private func openDestination(_ destination: Destination) {
        #if os(macOS)
        guard player.showNowPlaying else {
            navigate(to: destination)
            return
        }

        destinationAfterPlayerDismissal = destination
        player.showNowPlaying = false
        #else
        player.showNowPlaying = false
        navigate(to: destination)
        #endif
    }

    #if os(macOS)
    private var needsCurrentArtwork: Bool {
        settings.showMainWindowAmbientBackground || player.hasCurrentTrack
    }

    private func resolvedBrowsingWindowTitle() -> String {
        guard let top = activePath.last else { return selectedSlot.title }
        if top.usesDynamicDetailTitle,
           let detailTitle = titleBox.detailTitle(for: selectedSlot),
           !detailTitle.isEmpty {
            return detailTitle
        }
        return top.desktopWindowTitle
    }
    #endif
}

#if os(macOS)
private extension Destination {
    var usesDynamicDetailTitle: Bool {
        switch self {
        case .playlist, .radarPlaylist, .album, .artist, .sidebar(.playlist):
            return true
        default:
            return false
        }
    }

    var desktopWindowTitle: String {
        switch self {
        case .sidebar(let item):
            switch item {
            case .home: return String(localized: "推荐")
            case .explore: return String(localized: "探索")
            case .fm: return String(localized: "漫游")
            case .search: return String(localized: "搜索")
            case .account: return String(localized: "音乐库")
            case .settings: return String(localized: "设置")
            case .likedSongs: return String(localized: "我喜欢的音乐")
            case .daily: return String(localized: "每日推荐")
            case .recents: return String(localized: "最近播放")
            case .collections: return String(localized: "我的收藏")
            case .cloud: return String(localized: "音乐云盘")
            case .downloaded: return String(localized: "已下载 · 本地")
            case .playlist: return String(localized: "歌单")
            }
        case .downloaded: return String(localized: "已下载 · 本地")
        case .downloadTasks: return String(localized: "下载任务")
        case .settings(let page): return page.desktopWindowTitle
        case .playlist, .radarPlaylist: return String(localized: "歌单")
        case .album: return String(localized: "专辑")
        case .artist: return String(localized: "歌手")
        case .artistSection(_, let section): return section.title
        case .daily: return String(localized: "每日推荐")
        case .toplists: return String(localized: "排行榜")
        case .providerToplists(let provider): return provider.name
        case .newAlbums: return String(localized: "新碟上架")
        case .recommendedArtists: return String(localized: "推荐歌手")
        case .recents: return String(localized: "最近播放")
        case .likedSongs: return String(localized: "我喜欢的音乐")
        case .playRanking: return String(localized: "播放排行")
        case .listeningReport: return String(localized: "听歌报告")
        case .collections: return String(localized: "我的收藏")
        case .librarySection(let section): return section.title
        case .cloud: return String(localized: "音乐云盘")
        case .search(let query):
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? String(localized: "搜索") : trimmed
        case .searchKind(let route): return String(localized: String.LocalizationValue(route.kind.rawValue))
        case .qqBrowse: return String(localized: "相关推荐")
        case .exploreCategory(let category): return category
        case .aggregate(let page): return page.title
        case .platformPlaylists(let provider): return provider.name
        case .recentCollections: return String(localized: "继续播放")
        }
    }
}

private extension SettingsPage {
    var desktopWindowTitle: String {
        switch self {
        case .general: return String(localized: "外观")
        case .shortcuts: return String(localized: "快捷键")
        case .audioAndCache: return String(localized: "播放与缓存")
        case .audioSourcePreferences: return String(localized: "音源优先级与开关")
        case .lyricsSourcePreferences: return String(localized: "歌词优选顺序")
        case .autoMix: return String(localized: "歌曲过渡")
        case .labs: return String(localized: "实验性功能")
        case .customSources: return String(localized: "自定义源管理")
        case .plugins: return String(localized: "插件")
        case .storage: return String(localized: "存储空间")
        case .sync: return String(localized: "iCloud 同步")
        case .runLog: return String(localized: "运行日志")
        case .about: return String(localized: "关于")
        case .licenses: return String(localized: "开源许可与致谢")
        }
    }
}
// MARK: - Top progressive blur

/// Soft progressive top-bar veil for macOS wide browsing and settings pages,
/// matching iOS's top scroll-edge softness while staying hidden on Cover Flow
/// and absent on the Now Playing / lyrics page. Rendered as a pure GPU gradient
/// (no `.withinWindow` `NSVisualEffectView` + `maskImage` offscreen backdrop stall).
private struct DesktopTopProgressiveBlur: View {
    let height: CGFloat
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let background = Theme.LikedMusic.background(colorScheme)
        let dark = colorScheme == .dark
        LinearGradient(
            stops: [
                .init(color: background.opacity(reduceTransparency ? 0.98 : (dark ? 0.92 : 0.94)), location: 0.0),
                .init(color: background.opacity(reduceTransparency ? 0.90 : (dark ? 0.78 : 0.80)), location: 0.34),
                .init(color: background.opacity(reduceTransparency ? 0.62 : (dark ? 0.44 : 0.48)), location: 0.62),
                .init(color: background.opacity(reduceTransparency ? 0.24 : (dark ? 0.14 : 0.16)), location: 0.84),
                .init(color: background.opacity(0), location: 1.0)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Cursor override

/// Claims the arrow cursor over the whole now-playing page. AppKit cursor
/// rects ignore hit-testing, so without this the split-view divider's resize
/// cursor leaks through the full-window overlay wherever the divider sits (#6).
struct ArrowCursorOverride: NSViewRepresentable {
    func makeNSView(context: Context) -> CursorOverrideView { CursorOverrideView() }

    func updateNSView(_ nsView: CursorOverrideView, context: Context) {}

    final class CursorOverrideView: NSView {
        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .arrow)
        }
    }
}

/// Intercepts AppKit's titlebar and traffic-light geometry setters synchronously
/// so `NSThemeFrame` / `NSTitlebarView` layout passes (including those running
/// inside `CA::Transaction::commit` or window activation) can never commit a
/// single frame at the default 28pt titlebar coordinates.
@MainActor
private final class TrafficLightGeometryLock {
    struct Config {
        let titlebarHeight: CGFloat
        let centerY: CGFloat
        let leadingX: CGFloat
        let spacing: CGFloat
    }

    private final class WeakView {
        weak var value: NSView?
        init(_ value: NSView) { self.value = value }
    }

    private final class Entry {
        weak var window: NSWindow?
        weak var titlebarContainer: NSView?
        weak var titlebarView: NSView?
        var buttons: [(index: Int, view: WeakView)]
        let config: Config

        init(
            window: NSWindow,
            titlebarContainer: NSView,
            titlebarView: NSView,
            buttons: [NSButton],
            config: Config
        ) {
            self.window = window
            self.titlebarContainer = titlebarContainer
            self.titlebarView = titlebarView
            self.buttons = buttons.enumerated().map { ($0.offset, WeakView($0.element)) }
            self.config = config
        }
    }

    static let shared = TrafficLightGeometryLock()

    private var windowEntries: [ObjectIdentifier: Entry] = [:]
    private var containerEntries: [ObjectIdentifier: Entry] = [:]
    private var titlebarEntries: [ObjectIdentifier: Entry] = [:]
    private var buttonEntries: [ObjectIdentifier: (entry: Entry, index: Int)] = [:]

    private var hookedContainerClasses: Set<ObjectIdentifier> = []
    private var hookedTitlebarClasses: Set<ObjectIdentifier> = []
    private var hookedButtonClasses: Set<ObjectIdentifier> = []
    private var isEnforcingLayout = false

    private init() {}

    func lock(
        window: NSWindow,
        titlebarContainer: NSView,
        titlebarView: NSView,
        buttons: [NSButton],
        config: Config
    ) {
        let windowID = ObjectIdentifier(window)
        if let existing = windowEntries[windowID],
           existing.titlebarContainer === titlebarContainer,
           existing.titlebarView === titlebarView,
           existing.buttons.count == buttons.count,
           zip(existing.buttons, buttons).allSatisfy({ $0.0.view.value === $0.1 }) {
            return
        }

        unlock(window: window)

        installContainerHooksIfNeeded(on: type(of: titlebarContainer))
        installTitlebarHooksIfNeeded(on: type(of: titlebarView))
        for button in buttons {
            installButtonHooksIfNeeded(on: type(of: button))
        }

        let entry = Entry(
            window: window,
            titlebarContainer: titlebarContainer,
            titlebarView: titlebarView,
            buttons: buttons,
            config: config
        )
        windowEntries[windowID] = entry
        containerEntries[ObjectIdentifier(titlebarContainer)] = entry
        titlebarEntries[ObjectIdentifier(titlebarView)] = entry
        for (index, button) in buttons.enumerated() {
            buttonEntries[ObjectIdentifier(button)] = (entry, index)
        }
    }

    func unlock(window: NSWindow) {
        let windowID = ObjectIdentifier(window)
        guard let entry = windowEntries.removeValue(forKey: windowID) else { return }
        containerEntries = containerEntries.filter { $0.value !== entry }
        titlebarEntries = titlebarEntries.filter { $0.value !== entry }
        buttonEntries = buttonEntries.filter { $0.value.entry !== entry }
    }

    private func isActive(_ entry: Entry, for view: NSView) -> Bool {
        guard let window = entry.window,
              view.window === window,
              !window.styleMask.contains(.fullScreen) else { return false }
        return true
    }

    private func targetContainerFrame(for container: NSView, proposedWidth: CGFloat, config: Config) -> NSRect? {
        guard let themeFrame = container.superview else { return nil }
        let width = proposedWidth > 0 ? proposedWidth : themeFrame.bounds.width
        let y = themeFrame.isFlipped ? 0 : themeFrame.bounds.height - config.titlebarHeight
        return NSRect(x: 0, y: y, width: width, height: config.titlebarHeight)
    }

    private func targetTitlebarFrame(for titlebarView: NSView, config: Config) -> NSRect? {
        guard let container = titlebarView.superview else { return nil }
        let bounds = container.bounds
        return NSRect(x: 0, y: 0, width: bounds.width, height: max(bounds.height, config.titlebarHeight))
    }

    private func targetButtonOrigin(for button: NSView, index: Int, size: NSSize, entry: Entry) -> NSPoint? {
        guard size.width > 0, size.height > 0,
              let titlebarView = button.superview else { return nil }
        let titlebarHeight = titlebarView.bounds.height
        guard titlebarHeight >= entry.config.titlebarHeight - 0.5 else { return nil }
        let x = entry.config.leadingX + CGFloat(index) * entry.config.spacing
        let y: CGFloat = titlebarView.isFlipped
            ? entry.config.centerY - size.height / 2
            : titlebarHeight - entry.config.centerY - size.height / 2
        return NSPoint(x: x, y: y)
    }

    private func enforceLayout(for entry: Entry) {
        guard !isEnforcingLayout,
              let container = entry.titlebarContainer,
              let titlebarView = entry.titlebarView,
              isActive(entry, for: container) else { return }
        isEnforcingLayout = true
        defer { isEnforcingLayout = false }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        if let target = targetContainerFrame(for: container, proposedWidth: container.frame.width, config: entry.config),
           abs(container.frame.minX - target.minX) > 0.5
            || abs(container.frame.minY - target.minY) > 0.5
            || abs(container.frame.width - target.width) > 0.5
            || abs(container.frame.height - target.height) > 0.5 {
            container.frame = target
        }

        if let target = targetTitlebarFrame(for: titlebarView, config: entry.config),
           abs(titlebarView.frame.minX - target.minX) > 0.5
            || abs(titlebarView.frame.minY - target.minY) > 0.5
            || abs(titlebarView.frame.width - target.width) > 0.5
            || abs(titlebarView.frame.height - target.height) > 0.5 {
            titlebarView.frame = target
        }

        for item in entry.buttons {
            guard let button = item.view.value else { continue }
            if button.isHidden { button.isHidden = false }
            if let origin = targetButtonOrigin(for: button, index: item.index, size: button.frame.size, entry: entry),
               abs(button.frame.origin.x - origin.x) > 0.5 || abs(button.frame.origin.y - origin.y) > 0.5 {
                button.setFrameOrigin(origin)
            }
        }
    }

    private static func hookMethod(on cls: AnyClass, selector: Selector, makeBlock: (IMP) -> Any) {
        guard cls != NSView.self, cls != NSControl.self, cls != NSButton.self else { return }
        guard let method = class_getInstanceMethod(cls, selector) else { return }
        let typeEncoding = method_getTypeEncoding(method)
        let originalIMP = method_getImplementation(method)
        let newIMP = imp_implementationWithBlock(makeBlock(originalIMP))
        if !class_addMethod(cls, selector, newIMP, typeEncoding) {
            method_setImplementation(method, newIMP)
        }
    }

    private func installContainerHooksIfNeeded(on cls: AnyClass) {
        let classID = ObjectIdentifier(cls)
        guard hookedContainerClasses.insert(classID).inserted else { return }

        typealias SetFrameIMP = @convention(c) (AnyObject, Selector, NSRect) -> Void
        typealias SetOriginIMP = @convention(c) (AnyObject, Selector, NSPoint) -> Void
        typealias SetSizeIMP = @convention(c) (AnyObject, Selector, NSSize) -> Void
        typealias LayoutIMP = @convention(c) (AnyObject, Selector) -> Void

        let setFrameSel = #selector(setter: NSView.frame)
        Self.hookMethod(on: cls, selector: setFrameSel) { originalIMP in
            let original = unsafeBitCast(originalIMP, to: SetFrameIMP.self)
            let block: @convention(block) (NSView, NSRect) -> Void = { view, rect in
                guard Thread.isMainThread else { original(view, setFrameSel, rect); return }
                let resolved = MainActor.assumeIsolated { () -> NSRect in
                    let lock = TrafficLightGeometryLock.shared
                    guard let entry = lock.containerEntries[ObjectIdentifier(view)],
                          lock.isActive(entry, for: view),
                          let target = lock.targetContainerFrame(for: view, proposedWidth: rect.width, config: entry.config) else {
                        return rect
                    }
                    return target
                }
                original(view, setFrameSel, resolved)
            }
            return block
        }

        let setOriginSel = #selector(NSView.setFrameOrigin(_:))
        Self.hookMethod(on: cls, selector: setOriginSel) { originalIMP in
            let original = unsafeBitCast(originalIMP, to: SetOriginIMP.self)
            let block: @convention(block) (NSView, NSPoint) -> Void = { view, origin in
                guard Thread.isMainThread else { original(view, setOriginSel, origin); return }
                let resolved = MainActor.assumeIsolated { () -> NSPoint in
                    let lock = TrafficLightGeometryLock.shared
                    guard let entry = lock.containerEntries[ObjectIdentifier(view)],
                          lock.isActive(entry, for: view),
                          let target = lock.targetContainerFrame(for: view, proposedWidth: view.frame.width, config: entry.config) else {
                        return origin
                    }
                    return target.origin
                }
                original(view, setOriginSel, resolved)
            }
            return block
        }

        let setSizeSel = #selector(NSView.setFrameSize(_:))
        Self.hookMethod(on: cls, selector: setSizeSel) { originalIMP in
            let original = unsafeBitCast(originalIMP, to: SetSizeIMP.self)
            let block: @convention(block) (NSView, NSSize) -> Void = { view, size in
                guard Thread.isMainThread else { original(view, setSizeSel, size); return }
                MainActor.assumeIsolated {
                    let lock = TrafficLightGeometryLock.shared
                    guard let entry = lock.containerEntries[ObjectIdentifier(view)],
                          lock.isActive(entry, for: view),
                          let target = lock.targetContainerFrame(for: view, proposedWidth: size.width, config: entry.config) else {
                        original(view, setSizeSel, size)
                        return
                    }
                    original(view, setSizeSel, target.size)
                    if abs(view.frame.origin.x - target.origin.x) > 0.5
                        || abs(view.frame.origin.y - target.origin.y) > 0.5 {
                        view.setFrameOrigin(target.origin)
                    }
                }
            }
            return block
        }

        let layoutSel = #selector(NSView.layout)
        Self.hookMethod(on: cls, selector: layoutSel) { originalIMP in
            let original = unsafeBitCast(originalIMP, to: LayoutIMP.self)
            let block: @convention(block) (NSView) -> Void = { view in
                original(view, layoutSel)
                guard Thread.isMainThread else { return }
                MainActor.assumeIsolated {
                    let lock = TrafficLightGeometryLock.shared
                    guard let entry = lock.containerEntries[ObjectIdentifier(view)] else { return }
                    lock.enforceLayout(for: entry)
                }
            }
            return block
        }
    }

    private func installTitlebarHooksIfNeeded(on cls: AnyClass) {
        let classID = ObjectIdentifier(cls)
        guard hookedTitlebarClasses.insert(classID).inserted else { return }

        typealias SetFrameIMP = @convention(c) (AnyObject, Selector, NSRect) -> Void
        typealias SetOriginIMP = @convention(c) (AnyObject, Selector, NSPoint) -> Void
        typealias SetSizeIMP = @convention(c) (AnyObject, Selector, NSSize) -> Void
        typealias LayoutIMP = @convention(c) (AnyObject, Selector) -> Void

        let setFrameSel = #selector(setter: NSView.frame)
        Self.hookMethod(on: cls, selector: setFrameSel) { originalIMP in
            let original = unsafeBitCast(originalIMP, to: SetFrameIMP.self)
            let block: @convention(block) (NSView, NSRect) -> Void = { view, rect in
                guard Thread.isMainThread else { original(view, setFrameSel, rect); return }
                let resolved = MainActor.assumeIsolated { () -> NSRect in
                    let lock = TrafficLightGeometryLock.shared
                    guard let entry = lock.titlebarEntries[ObjectIdentifier(view)],
                          lock.isActive(entry, for: view),
                          let target = lock.targetTitlebarFrame(for: view, config: entry.config) else {
                        return rect
                    }
                    return target
                }
                original(view, setFrameSel, resolved)
            }
            return block
        }

        let setOriginSel = #selector(NSView.setFrameOrigin(_:))
        Self.hookMethod(on: cls, selector: setOriginSel) { originalIMP in
            let original = unsafeBitCast(originalIMP, to: SetOriginIMP.self)
            let block: @convention(block) (NSView, NSPoint) -> Void = { view, origin in
                guard Thread.isMainThread else { original(view, setOriginSel, origin); return }
                let resolved = MainActor.assumeIsolated { () -> NSPoint in
                    let lock = TrafficLightGeometryLock.shared
                    guard let entry = lock.titlebarEntries[ObjectIdentifier(view)],
                          lock.isActive(entry, for: view) else {
                        return origin
                    }
                    return .zero
                }
                original(view, setOriginSel, resolved)
            }
            return block
        }

        let setSizeSel = #selector(NSView.setFrameSize(_:))
        Self.hookMethod(on: cls, selector: setSizeSel) { originalIMP in
            let original = unsafeBitCast(originalIMP, to: SetSizeIMP.self)
            let block: @convention(block) (NSView, NSSize) -> Void = { view, size in
                guard Thread.isMainThread else { original(view, setSizeSel, size); return }
                let resolved = MainActor.assumeIsolated { () -> NSSize in
                    let lock = TrafficLightGeometryLock.shared
                    guard let entry = lock.titlebarEntries[ObjectIdentifier(view)],
                          lock.isActive(entry, for: view),
                          let target = lock.targetTitlebarFrame(for: view, config: entry.config) else {
                        return size
                    }
                    return NSSize(width: size.width > 0 ? size.width : target.width, height: target.height)
                }
                original(view, setSizeSel, resolved)
            }
            return block
        }

        let layoutSel = #selector(NSView.layout)
        Self.hookMethod(on: cls, selector: layoutSel) { originalIMP in
            let original = unsafeBitCast(originalIMP, to: LayoutIMP.self)
            let block: @convention(block) (NSView) -> Void = { view in
                original(view, layoutSel)
                guard Thread.isMainThread else { return }
                MainActor.assumeIsolated {
                    let lock = TrafficLightGeometryLock.shared
                    guard let entry = lock.titlebarEntries[ObjectIdentifier(view)] else { return }
                    lock.enforceLayout(for: entry)
                }
            }
            return block
        }
    }

    private func installButtonHooksIfNeeded(on cls: AnyClass) {
        let classID = ObjectIdentifier(cls)
        guard hookedButtonClasses.insert(classID).inserted else { return }

        typealias SetFrameIMP = @convention(c) (AnyObject, Selector, NSRect) -> Void
        typealias SetOriginIMP = @convention(c) (AnyObject, Selector, NSPoint) -> Void
        typealias SetOriginIgnoreIMP = @convention(c) (AnyObject, Selector, NSPoint, ObjCBool) -> Void
        typealias SetHiddenIMP = @convention(c) (AnyObject, Selector, ObjCBool) -> Void

        let setFrameSel = #selector(setter: NSView.frame)
        Self.hookMethod(on: cls, selector: setFrameSel) { originalIMP in
            let original = unsafeBitCast(originalIMP, to: SetFrameIMP.self)
            let block: @convention(block) (NSView, NSRect) -> Void = { view, rect in
                guard Thread.isMainThread else { original(view, setFrameSel, rect); return }
                let resolved = MainActor.assumeIsolated { () -> NSRect in
                    let lock = TrafficLightGeometryLock.shared
                    guard let binding = lock.buttonEntries[ObjectIdentifier(view)],
                          lock.isActive(binding.entry, for: view),
                          let origin = lock.targetButtonOrigin(for: view, index: binding.index, size: rect.size, entry: binding.entry) else {
                        return rect
                    }
                    return NSRect(origin: origin, size: rect.size)
                }
                original(view, setFrameSel, resolved)
            }
            return block
        }

        let setOriginSel = #selector(NSView.setFrameOrigin(_:))
        Self.hookMethod(on: cls, selector: setOriginSel) { originalIMP in
            let original = unsafeBitCast(originalIMP, to: SetOriginIMP.self)
            let block: @convention(block) (NSView, NSPoint) -> Void = { view, origin in
                guard Thread.isMainThread else { original(view, setOriginSel, origin); return }
                let resolved = MainActor.assumeIsolated { () -> NSPoint in
                    let lock = TrafficLightGeometryLock.shared
                    guard let binding = lock.buttonEntries[ObjectIdentifier(view)],
                          lock.isActive(binding.entry, for: view),
                          let target = lock.targetButtonOrigin(for: view, index: binding.index, size: view.frame.size, entry: binding.entry) else {
                        return origin
                    }
                    return target
                }
                original(view, setOriginSel, resolved)
            }
            return block
        }

        // `-[NSThemeFrame _updateButtonPositions]` calls `-[_NSThemeWidget setFrameOrigin:ignoreRentry:]`,
        // which invokes `[super setFrameOrigin:]` (`NSView`) directly and bypasses `setFrameOrigin:`.
        let setOriginIgnoreSel = NSSelectorFromString("setFrameOrigin:ignoreRentry:")
        Self.hookMethod(on: cls, selector: setOriginIgnoreSel) { originalIMP in
            let original = unsafeBitCast(originalIMP, to: SetOriginIgnoreIMP.self)
            let block: @convention(block) (NSView, NSPoint, ObjCBool) -> Void = { view, origin, ignoreRentry in
                guard Thread.isMainThread else { original(view, setOriginIgnoreSel, origin, ignoreRentry); return }
                let resolved = MainActor.assumeIsolated { () -> NSPoint in
                    let lock = TrafficLightGeometryLock.shared
                    guard let binding = lock.buttonEntries[ObjectIdentifier(view)],
                          lock.isActive(binding.entry, for: view),
                          let target = lock.targetButtonOrigin(for: view, index: binding.index, size: view.frame.size, entry: binding.entry) else {
                        return origin
                    }
                    return target
                }
                original(view, setOriginIgnoreSel, resolved, ignoreRentry)
            }
            return block
        }

        let setHiddenSel = #selector(setter: NSView.isHidden)
        Self.hookMethod(on: cls, selector: setHiddenSel) { originalIMP in
            let original = unsafeBitCast(originalIMP, to: SetHiddenIMP.self)
            let block: @convention(block) (NSView, ObjCBool) -> Void = { view, hidden in
                guard Thread.isMainThread else { original(view, setHiddenSel, hidden); return }
                let resolved = MainActor.assumeIsolated { () -> ObjCBool in
                    guard hidden.boolValue else { return hidden }
                    let lock = TrafficLightGeometryLock.shared
                    guard let binding = lock.buttonEntries[ObjectIdentifier(view)],
                          lock.isActive(binding.entry, for: view) else {
                        return hidden
                    }
                    return ObjCBool(false)
                }
                original(view, setHiddenSel, resolved)
            }
            return block
        }
    }
}

// MARK: - Main window configurator

/// Grabs the single main `NSWindow` once it exists and installs a close
/// interceptor: Cmd+W / the red button *hide* the window (`orderOut`) instead
/// of destroying the single-instance `Window` scene. Destroying the scene left
/// the app running with no way to reopen it (#60/#66/#70); hiding keeps the
/// SwiftUI scene fully alive so `AppDelegate.applicationShouldHandleReopen`
/// can front it again on a Dock click. Every other window-delegate callback is
/// forwarded untouched to SwiftUI's own delegate.
private struct MainWindowConfigurator: NSViewRepresentable {
    @Environment(\.compactWindowLayout) private var compactWindowLayout
    let showsNowPlaying: Bool
    let titleBox: MainWindowTitleBox
    let resolveBrowsingTitle: () -> String
    var onFullScreenChange: (Bool) -> Void = { _ in }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WindowHost {
        let view = WindowHost(frame: .zero)
        let coordinator = context.coordinator
        coordinator.onFullScreenChange = onFullScreenChange
        coordinator.resolveBrowsingTitle = resolveBrowsingTitle
        coordinator.showsNowPlaying = showsNowPlaying
        titleBox.onTitleChanged = { [weak coordinator] in
            coordinator?.applyWindowTitle()
        }
        view.windowDidChange = { [weak coordinator, weak view] in
            guard let view else { return }
            coordinator?.scheduleConfiguration(from: view)
        }
        return view
    }

    func updateNSView(_ view: WindowHost, context: Context) {
        let coordinator = context.coordinator
        coordinator.onFullScreenChange = onFullScreenChange
        coordinator.resolveBrowsingTitle = resolveBrowsingTitle
        coordinator.showsNowPlaying = showsNowPlaying
        titleBox.onTitleChanged = { [weak coordinator] in
            coordinator?.applyWindowTitle()
        }
        coordinator.applyWindowTitle()
        let showsNavigationBar = compactWindowLayout && !showsNowPlaying
        if coordinator.showsNavigationBar != showsNavigationBar || coordinator.window !== view.window {
            coordinator.showsNavigationBar = showsNavigationBar
            coordinator.scheduleConfiguration(from: view)
        } else if !showsNavigationBar {
            coordinator.applyTrafficLightLayoutIfNeeded()
        }
    }

    static func dismantleNSView(_ view: WindowHost, coordinator: Coordinator) {
        view.windowDidChange = nil
        coordinator.detach()
    }

    final class WindowHost: NSView {
        var windowDidChange: (() -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            windowDidChange?()
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSWindowDelegate {
        private(set) weak var window: NSWindow?
        private weak var forwardee: NSWindowDelegate?
        private weak var configurationHost: NSView?
        private var hasScheduledConfiguration = false
        private var isApplyingChrome = false
        private var isApplyingTrafficLights = false
        private var isApplyingTitle = false
        private var windowObservers: [NSObjectProtocol] = []
        private var titleObservation: NSKeyValueObservation?
        private var trackCancellable: AnyCancellable?
        private var fullScreenUpdate: Task<Void, Never>?
        private var titlebarMouseMonitor: Any?
        private var savedRestoreFrame: NSRect?
        private var zoomGeneration: UInt64 = 0
        private var memoryPressureSource: DispatchSourceMemoryPressure?
        var showsNavigationBar = false
        var showsNowPlaying = false
        var resolveBrowsingTitle: () -> String = { "Coda" }
        var onFullScreenChange: (Bool) -> Void = { _ in }

        /// Matches the wide macOS top chrome (`topInset = 6`, 36pt floating buttons
        /// centered at `y = 24pt`) so the traffic lights sit inset from the corner
        /// and align horizontally with the leading pill / back button.
        private static let wideTitlebarHeight: CGFloat = 48
        private static let wideTrafficLightCenterY: CGFloat = 24
        private static let wideTrafficLightLeadingX: CGFloat = 16
        private static let wideTrafficLightSpacing: CGFloat = 20

        private var resolvedWindowTitle: String {
            if showsNowPlaying {
                if let track = PlayerService.shared.currentTrack {
                    let artist = track.artistNames.trimmingCharacters(in: .whitespacesAndNewlines)
                    return artist.isEmpty ? track.name : "\(track.name) - \(artist)"
                }
                return String(localized: "正在播放")
            }
            let title = resolveBrowsingTitle()
            return title.isEmpty ? "Coda" : title
        }

        func applyWindowTitle() {
            guard !isApplyingTitle, let window else { return }
            let target = resolvedWindowTitle
            isApplyingTitle = true
            defer { isApplyingTitle = false }
            var titleChanged = false
            if window.title != target {
                window.title = target
                titleChanged = true
            }
            if window.miniwindowTitle != target {
                window.miniwindowTitle = target
            }
            if titleChanged && !showsNavigationBar {
                applyTrafficLightLayout()
            }
        }

        /// Keep the standard window controls while removing all toolbar chrome.
        private func applyWindowToolbarVisibility() {
            guard !isApplyingChrome, let window else { return }
            isApplyingChrome = true
            defer { isApplyingChrome = false }
            let visibility: NSWindow.TitleVisibility = showsNavigationBar ? .visible : .hidden
            if window.titleVisibility != visibility { window.titleVisibility = visibility }
            if window.titlebarAppearsTransparent == showsNavigationBar {
                window.titlebarAppearsTransparent = !showsNavigationBar
            }
            if showsNavigationBar, window.toolbarStyle != .unifiedCompact {
                window.toolbarStyle = .unifiedCompact
            }
            if !window.styleMask.contains(.fullSizeContentView) {
                window.styleMask.insert(.fullSizeContentView)
            }
            // Only the titlebar strip drags the window; content clicks never move it.
            if window.isMovableByWindowBackground { window.isMovableByWindowBackground = false }
            if let toolbar = window.toolbar, toolbar.isVisible != showsNavigationBar {
                toolbar.isVisible = showsNavigationBar
            }
            let fullScreen = window.styleMask.contains(.fullScreen)
            onFullScreenChange(fullScreen)
            // Keep AppKit's controls even when the wide layout has no toolbar.
            // Full screen owns their visibility while its titlebar is revealed.
            if !fullScreen {
                for buttonType: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                    if let button = window.standardWindowButton(buttonType), button.isHidden {
                        button.isHidden = false
                    }
                }
            }
            if !showsNavigationBar && !fullScreen {
                applyTrafficLightLayout()
            } else if showsNavigationBar {
                unlockTrafficLightLayout()
                window.contentView?.superview?.needsLayout = true
            }
        }

        private func unlockTrafficLightLayout() {
            guard let window else { return }
            TrafficLightGeometryLock.shared.unlock(window: window)
        }

        func applyTrafficLightLayoutIfNeeded() {
            guard !isApplyingTrafficLights else { return }
            applyTrafficLightLayout()
        }

        private func applyTrafficLightLayout(forceTrackingAreaUpdate: Bool = false) {
            guard !isApplyingTrafficLights, let window else { return }
            let fullScreen = window.styleMask.contains(.fullScreen)
            guard !showsNavigationBar else {
                TrafficLightGeometryLock.shared.unlock(window: window)
                return
            }
            guard !fullScreen else { return }
            guard let closeButton = window.standardWindowButton(.closeButton),
                  let titlebarView = closeButton.superview,
                  let titlebarContainer = titlebarView.superview,
                  let themeFrame = titlebarContainer.superview else { return }
            let miniaturizeButton = window.standardWindowButton(.miniaturizeButton)
            let zoomButton = window.standardWindowButton(.zoomButton)
            let buttons = [closeButton, miniaturizeButton, zoomButton].compactMap { $0 }

            TrafficLightGeometryLock.shared.lock(
                window: window,
                titlebarContainer: titlebarContainer,
                titlebarView: titlebarView,
                buttons: buttons,
                config: .init(
                    titlebarHeight: Self.wideTitlebarHeight,
                    centerY: Self.wideTrafficLightCenterY,
                    leadingX: Self.wideTrafficLightLeadingX,
                    spacing: Self.wideTrafficLightSpacing
                )
            )

            isApplyingTrafficLights = true
            defer { isApplyingTrafficLights = false }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }

            var changed = false
            let targetHeight = Self.wideTitlebarHeight
            let targetContainerFrame = NSRect(
                x: 0,
                y: themeFrame.isFlipped ? 0 : themeFrame.bounds.height - targetHeight,
                width: themeFrame.bounds.width,
                height: targetHeight
            )
            if abs(titlebarContainer.frame.minX - targetContainerFrame.minX) > 0.5
                || abs(titlebarContainer.frame.minY - targetContainerFrame.minY) > 0.5
                || abs(titlebarContainer.frame.height - targetContainerFrame.height) > 0.5
                || abs(titlebarContainer.frame.width - targetContainerFrame.width) > 0.5 {
                titlebarContainer.frame = targetContainerFrame
                changed = true
            }
            let targetTitlebarBounds = titlebarContainer.bounds
            if abs(titlebarView.frame.minX - targetTitlebarBounds.minX) > 0.5
                || abs(titlebarView.frame.minY - targetTitlebarBounds.minY) > 0.5
                || abs(titlebarView.frame.height - targetTitlebarBounds.height) > 0.5
                || abs(titlebarView.frame.width - targetTitlebarBounds.width) > 0.5 {
                titlebarView.frame = targetTitlebarBounds
                changed = true
            }

            let titlebarHeight = titlebarView.bounds.height
            guard titlebarHeight >= targetHeight - 0.5 else { return }

            for (index, button) in buttons.enumerated() {
                if button.isHidden { button.isHidden = false }
                let buttonSize = button.frame.size
                guard buttonSize.width > 0, buttonSize.height > 0 else { continue }
                let x = Self.wideTrafficLightLeadingX + CGFloat(index) * Self.wideTrafficLightSpacing
                let y: CGFloat = titlebarView.isFlipped
                    ? Self.wideTrafficLightCenterY - buttonSize.height / 2
                    : titlebarHeight - Self.wideTrafficLightCenterY - buttonSize.height / 2
                if abs(button.frame.origin.x - x) > 0.5 || abs(button.frame.origin.y - y) > 0.5 {
                    button.setFrameOrigin(NSPoint(x: x, y: y))
                    changed = true
                }
            }

            let isResizing = window.inLiveResize || DesktopWindowResizeCoordinator.shared.isZooming(window)
            if (changed && !isResizing) || forceTrackingAreaUpdate {
                titlebarView.updateTrackingAreas()
            }
        }

        func attach(to window: NSWindow?) {
            guard window !== self.window else { return }
            detach()
            guard let window else { return }
            self.window = window
            window.isReleasedWhenClosed = false
            installTitlebarDoubleClickHandler()
            if let zoomButton = window.standardWindowButton(.zoomButton) {
                originalZoomTarget = zoomButton.target
                originalZoomAction = zoomButton.action
                zoomButton.target = self
                zoomButton.action = #selector(handleZoomButton(_:))
            }
            // Insert ourselves as the delegate, forwarding to whatever
            // delegate SwiftUI installed.
            if window.delegate !== self {
                forwardee = window.delegate
                window.delegate = self
            }
            AppDelegate.shared?.mainWindow = window
            observeFullScreenChanges(of: window)
            observeWindowVisibility(of: window)
            observeWindowTitle(of: window)
            installMemoryPressureObserver()
            applyWindowTitle()
            refreshWindowVisibility()
        }

        private func installMemoryPressureObserver() {
            memoryPressureSource?.cancel()
            let source = DispatchSource.makeMemoryPressureSource(eventMask: .critical, queue: .main)
            source.setEventHandler {
                NotificationCenter.default.post(name: .desktopCriticalMemoryPressure, object: nil)
            }
            source.resume()
            memoryPressureSource = source
        }

        private func observeWindowTitle(of window: NSWindow) {
            titleObservation = window.observe(\.title, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.applyWindowTitle()
                }
            }
            trackCancellable = PlayerService.shared.$currentTrack
                .sink { [weak self] _ in
                    self?.applyWindowTitle()
                }
        }

        func detach() {
            configurationHost = nil
            fullScreenUpdate?.cancel()
            fullScreenUpdate = nil
            titleObservation?.invalidate()
            titleObservation = nil
            trackCancellable?.cancel()
            trackCancellable = nil
            for observer in windowObservers { NotificationCenter.default.removeObserver(observer) }
            windowObservers.removeAll()
            unlockTrafficLightLayout()
            if let titlebarMouseMonitor { NSEvent.removeMonitor(titlebarMouseMonitor) }
            titlebarMouseMonitor = nil
            memoryPressureSource?.cancel()
            memoryPressureSource = nil
            if let window {
                if let zoomButton = window.standardWindowButton(.zoomButton),
                   zoomButton.target === self {
                    zoomButton.target = originalZoomTarget
                    zoomButton.action = originalZoomAction
                }
                originalZoomTarget = nil
                originalZoomAction = nil
                if window.delegate === self { window.delegate = forwardee }
                if AppDelegate.shared?.mainWindow === window { AppDelegate.shared?.mainWindow = nil }
            }
            window = nil
            forwardee = nil
        }

        /// Keep title-bar double clicks consistent regardless of the system's
        /// minimize/zoom preference, without intercepting content or window buttons.
        private func installTitlebarDoubleClickHandler() {
            titlebarMouseMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .leftMouseUp]
            ) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                      event.clickCount == 2, !window.styleMask.contains(.fullScreen),
                      let frameView = window.contentView?.superview else { return event }
                let baseTitlebarHeight = window.frame.height - window.contentLayoutRect.height
                let titlebarHeight = self.showsNavigationBar
                    ? baseTitlebarHeight
                    : max(baseTitlebarHeight, Self.wideTitlebarHeight)
                let point = frameView.convert(event.locationInWindow, from: nil)
                let titlebar = NSRect(
                    x: frameView.bounds.minX,
                    y: frameView.isFlipped ? frameView.bounds.minY : frameView.bounds.maxY - titlebarHeight,
                    width: frameView.bounds.width, height: titlebarHeight
                )
                guard titlebar.contains(point) else { return event }
                var hit = frameView.hitTest(point)
                while let view = hit {
                    if view is NSControl { return event }
                    hit = view.superview
                }
                if event.type == .leftMouseUp {
                    DispatchQueue.main.async { [weak self, weak window] in
                        guard let self, let window, self.window === window else { return }
                        self.toggleZoom(for: window)
                    }
                }
                return nil
            }
        }

        /// Toggles between maximized (`visibleFrame`) and the prior windowed frame
        /// in a single layout pass. AppKit's animated `performZoom` steps `setFrame`
        /// ~20 times synchronously with `inLiveResize == false`, forcing full SwiftUI,
        /// Liquid Glass, and Metal re-layouts on every intermediate frame.
        private func toggleZoom(for window: NSWindow) {
            guard !window.styleMask.contains(.fullScreen),
                  let visibleFrame = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
            let current = window.frame
            let tolerance: CGFloat = 4
            let isMaximized = abs(current.width - visibleFrame.width) <= tolerance
                && abs(current.height - visibleFrame.height) <= tolerance
                && abs(current.minX - visibleFrame.minX) <= tolerance
                && abs(current.minY - visibleFrame.minY) <= tolerance

            let targetFrame: NSRect
            if isMaximized {
                if let saved = savedRestoreFrame,
                   abs(saved.width - visibleFrame.width) > tolerance || abs(saved.height - visibleFrame.height) > tolerance {
                    let clampedWidth = min(max(saved.width, window.minSize.width), visibleFrame.width)
                    let clampedHeight = min(max(saved.height, window.minSize.height), visibleFrame.height)
                    let clampedX = min(max(saved.minX, visibleFrame.minX), visibleFrame.maxX - clampedWidth)
                    let clampedY = min(max(saved.minY, visibleFrame.minY), visibleFrame.maxY - clampedHeight)
                    targetFrame = NSRect(x: clampedX, y: clampedY, width: clampedWidth, height: clampedHeight)
                } else {
                    let width = min(Theme.Layout.defaultWindowWidth, visibleFrame.width)
                    let height = min(Theme.Layout.defaultWindowHeight, visibleFrame.height)
                    targetFrame = NSRect(
                        x: visibleFrame.midX - width / 2,
                        y: visibleFrame.midY - height / 2,
                        width: width,
                        height: height
                    )
                }
            } else {
                savedRestoreFrame = current
                targetFrame = visibleFrame
            }

            zoomGeneration &+= 1
            let generation = zoomGeneration

            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                DesktopWindowResizeCoordinator.shared.beginZoom(for: window)
                LyricBlurGate.shared.beginArtworkTransition(duration: 0.25)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                window.setFrame(targetFrame, display: true, animate: false)
                CATransaction.commit()
                DispatchQueue.main.async { [weak self, weak window] in
                    guard let self, let window, self.zoomGeneration == generation else { return }
                    DesktopWindowResizeCoordinator.shared.endZoom(for: window)
                    self.applyTrafficLightLayout(forceTrackingAreaUpdate: true)
                    self.refreshWindowVisibility()
                }
                return
            }

            // Signal zoom so off-screen tabs stay hidden, PageSectionView keeps its
            // cached heights, and Metal fluid drawables pause reallocation, while
            // letting the visible stage track the live window bounds so vertically
            // centered split-page artwork glides smoothly without jumping down.
            DesktopWindowResizeCoordinator.shared.beginZoom(for: window)
            LyricBlurGate.shared.beginArtworkTransition(duration: 0.35)
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.20
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                window.animator().setFrame(targetFrame, display: true)
            }, completionHandler: { [weak self, weak window] in
                Task { @MainActor [weak self, weak window] in
                    guard let self, let window, self.zoomGeneration == generation else { return }
                    DesktopWindowResizeCoordinator.shared.endZoom(for: window)
                    self.applyTrafficLightLayout(forceTrackingAreaUpdate: true)
                    self.refreshWindowVisibility()
                }
            })
        }

        private weak var originalZoomTarget: AnyObject?
        private var originalZoomAction: Selector?

        @objc private func handleZoomButton(_ sender: Any?) {
            if PlayerService.shared.showNowPlaying,
               let openFullScreenLyrics = DesktopFullScreenPlayerWindowController.shared.openFromMainWindow {
                openFullScreenLyrics()
                return
            }
            if let window {
                if let action = originalZoomAction, let target = originalZoomTarget {
                    NSApp.sendAction(action, to: target, from: sender)
                } else {
                    window.toggleFullScreen(sender)
                }
            }
        }

        func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame newFrame: NSRect) -> NSRect {
            window.screen?.visibleFrame ?? newFrame
        }

        /// Reapply the floating layout when AppKit hands chrome back after
        /// a full-screen transition.
        private func observeFullScreenChanges(of window: NSWindow) {
            let center = NotificationCenter.default
            for name in [
                NSWindow.didEnterFullScreenNotification,
                NSWindow.didExitFullScreenNotification
            ] {
                windowObservers.append(center.addObserver(
                    forName: name,
                    object: window,
                    queue: .main
                ) { [weak self, weak window] _ in
                    MainActor.assumeIsolated {
                        guard let self, let window, self.window === window else { return }
                        self.reassertChromeState()
                        self.fullScreenUpdate?.cancel()
                        // Reapply once SwiftUI finishes committing window chrome.
                        self.fullScreenUpdate = Task { @MainActor [weak self] in
                            do { try await Task.sleep(for: .milliseconds(100)) }
                            catch { return }
                            self?.reassertChromeState()
                        }
                    }
                })
            }
        }

        /// SwiftUI keeps the page's `TimelineView`s ticking while the window
        /// is off screen, so track the states that take it there — and bring
        /// it back — and tell `MainWindowVisibility`.
        private func observeWindowVisibility(of window: NSWindow) {
            let center = NotificationCenter.default
            for name in [
                NSWindow.didMiniaturizeNotification,
                NSWindow.didDeminiaturizeNotification,
                NSWindow.didChangeOcclusionStateNotification
            ] {
                windowObservers.append(center.addObserver(
                    forName: name,
                    object: window,
                    queue: .main
                ) { [weak self, weak window] _ in
                    MainActor.assumeIsolated {
                        guard let self, let window, self.window === window else { return }
                        self.refreshWindowVisibility()
                        if name == NSWindow.didDeminiaturizeNotification {
                            self.applyTrafficLightLayout(forceTrackingAreaUpdate: true)
                        }
                    }
                })
            }
        }

        /// Pause animated leaves without removing their hosting trees.
        private func refreshWindowVisibility() {
            guard let window else { return }
            let onScreen = window.isVisible && !window.isMiniaturized
            MainWindowVisibility.shared.update(
                isVisible: onScreen && window.occlusionState.contains(.visible),
                isOnScreen: onScreen
            )
        }

        private func reassertChromeState() {
            applyWindowToolbarVisibility()
            refreshWindowVisibility()
        }

        func scheduleConfiguration(from host: NSView) {
            configurationHost = host
            guard !hasScheduledConfiguration else { return }
            hasScheduledConfiguration = true

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.hasScheduledConfiguration = false
                guard let host = self.configurationHost else { return }
                self.attach(to: host.window)
                self.applyWindowToolbarVisibility()
            }
        }

        func windowDidUpdate(_ notification: Notification) {
            forwardee?.windowDidUpdate?(notification)
            // Mission Control also updates windows. Chrome belongs to explicit
            // configuration/full-screen changes, not every compositor update.
        }

        func windowDidResize(_ notification: Notification) {
            forwardee?.windowDidResize?(notification)
            applyTrafficLightLayout()
            if let window, !window.inLiveResize, !DesktopWindowResizeCoordinator.shared.isZooming(window) {
                refreshWindowVisibility()
            }
        }

        func windowWillMiniaturize(_ notification: Notification) {
            applyWindowTitle()
            forwardee?.windowWillMiniaturize?(notification)
        }

        func windowDidEndLiveResize(_ notification: Notification) {
            forwardee?.windowDidEndLiveResize?(notification)
            applyTrafficLightLayout(forceTrackingAreaUpdate: true)
            refreshWindowVisibility()
        }

        // Hide instead of close; keep the scene alive.
        func windowShouldClose(_ sender: NSWindow) -> Bool {
            sender.orderOut(nil)
            refreshWindowVisibility()
            return false
        }

        // Transparently forward every other delegate callback to SwiftUI.
        override func responds(to aSelector: Selector!) -> Bool {
            super.responds(to: aSelector) || (forwardee?.responds(to: aSelector) ?? false)
        }

        override func forwardingTarget(for aSelector: Selector!) -> Any? {
            if forwardee?.responds(to: aSelector) == true { return forwardee }
            return super.forwardingTarget(for: aSelector)
        }
    }
}

#endif

// MARK: - Toast

struct ToastView: View {
    let toast: Toast

    var body: some View {
        Text(toast.message)
            .font(.system(size: 13, weight: .medium))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .compatGlass(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .shadow(color: .black.opacity(0.15), radius: 8, y: 4)
    }
}

/// Shows the current toast at the top of a surface. The now-playing page is
/// presented above the window root (a full-screen cover on iOS, an AppKit
/// surface on macOS), so it hosts its own copy while the root hides theirs.
struct ToastOverlay: ViewModifier {
    @ObservedObject private var center = ToastCenter.shared
    var enabled = true
    var topPadding: CGFloat = 8

    func body(content: Content) -> some View {
        content.overlay(alignment: .top) {
            ZStack {
                if enabled, let toast = center.current {
                    ToastView(toast: toast)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .padding(.top, topPadding)
                        .frame(maxWidth: 460)
                        .padding(.horizontal, 16)
                }
            }
            .allowsHitTesting(false)
            .animation(.spring(duration: 0.3), value: center.current)
        }
    }
}

/// The same page content can be the initial root or a native navigation destination.
struct SidebarDestinationView: View {
    let item: SidebarItem
    var searchFocusRequested: Binding<Bool> = .constant(false)
    var onPlaylistDeleted: (() -> Void)? = nil
    @EnvironmentObject private var account: AccountStore
    @Environment(\.openLogin) private var openLogin

    @ViewBuilder
    var body: some View {
        switch item {
        case .downloaded:
            DownloadedMusicView()
        case .home:
            HomeView()
        case .explore:
            ExploreView().id(account.sessionRevision)
        case .fm:
            FMView()
        case .account:
            AccountDetailsView()
        case .settings:
            SettingsView()
                .navigationTitle("设置")
        case .search:
            SearchView(query: "", focusRequested: searchFocusRequested).id(account.sessionRevision)
        case .likedSongs:
            if account.likedSongsPlaylist != nil || !AggregateMode.shared.providers.isEmpty {
                LikedSongsView()
            } else {
                loginPrompt
            }
        case .daily:
            DailySongsView()
        case .recents:
            RecentsView()
        case .collections:
            CollectionsView()
        case .cloud:
            CloudView()
        case .playlist(let id):
            PlaylistDetailView(playlistID: id, onDeleted: onPlaylistDeleted)
                .id(id)
        }
    }

    private var loginPrompt: some View {
        VStack(spacing: 16) {
            Image(systemName: "heart.circle")
                .font(.system(size: 48))
                .foregroundStyle(.tertiary)
            Text("登录后查看你喜欢的音乐")
                .font(.headline)
            Button("登录") { openLogin() }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

#if DEBUG
#Preview("主窗口") {
    #if os(macOS)
    MainWindow()
        .environmentObject(PlayerService.shared)
        .environmentObject(AccountStore.shared)
        .environmentObject(SettingsManager.shared)
        .environmentObject(ToastCenter.shared)
        .tint(Theme.accent)
        .frame(width: 1000, height: 680)
    #else
    IOSMainWindow()
    #endif
}
#endif

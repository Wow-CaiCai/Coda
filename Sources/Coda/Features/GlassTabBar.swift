import Combine
import QuartzCore
import SwiftUI

enum IOSTab: Hashable {
    case home, explore, library, search
}

extension IOSTab {
    /// Bottom navigation order shared by iPhone and compact windows.
    static let barItems: [GlassTabBar.Item] = [
        .init(tab: .home, title: "推荐", icon: "house"),
        .init(tab: .explore, title: "探索", icon: "safari"),
        .init(tab: .search, title: "搜索", icon: "magnifyingglass"),
        .init(tab: .library, title: "音乐库", icon: NavigationSymbol.library),
    ]
}

private struct CompactWindowLayoutKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var compactWindowLayout: Bool {
        get { self[CompactWindowLayoutKey.self] }
        set { self[CompactWindowLayoutKey.self] = newValue }
    }
}

/// The phone presentation is shared by iPhone and every compact app window.
struct PhonePageLayout: DynamicProperty {
    var contentInset: CGFloat { isEnabled ? Theme.Spacing.phonePage : Theme.Layout.contentInset }
    @Environment(\.compactWindowLayout) private var compactWindowLayout
    var isEnabled: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone || compactWindowLayout
        #else
        compactWindowLayout
        #endif
    }
}

enum WindowLayout {
    static let compactWidth: CGFloat = 760
    /// Hysteresis band around `compactWidth` to prevent rapid layout flipping during window drag.
    static let compactHysteresis: CGFloat = 16
    /// Width at which the center player capsule expands to full desktop/iPad controls.
    static let expandedChromeWidth: CGFloat = 1080
    /// Maximum width of the floating three-segment landscape bar on very wide screens.
    static let landscapeBarMaxWidth: CGFloat = 1360
    #if os(macOS)
    // Playback needs more room for two columns than browsing with a sidebar.
    static let singleColumnPlayerWidth: CGFloat = 1180
    #endif
    static let minimumWidth: CGFloat = 360

    static func resolveCompact(width: CGFloat, current: Bool) -> Bool {
        guard width > 0 else { return current }
        if current {
            return width < compactWidth + compactHysteresis
        } else {
            return width < compactWidth - compactHysteresis
        }
    }
}


/// The navigation capsule stays fully expanded; every tab, search included,
/// is a regular item in it.
struct GlassTabBar: View {
    struct Item: Identifiable {
        let tab: IOSTab
        let title: LocalizedStringKey
        let icon: String
        var id: IOSTab { tab }
    }

    let items: [Item]
    @Binding var selection: IOSTab
    var onReselect: (IOSTab) -> Void = { _ in }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Finger x (in content space) while actively dragging the pill; nil at rest.
    @State private var dragX: CGFloat?
    @State private var isDragging = false

    private let innerInset: CGFloat = 4
    private let contentHeight: CGFloat = 56
    private var settle: Animation {
        reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.35, dampingFraction: 0.82)
    }

    var body: some View {
        GeometryReader { geo in
            let count = max(items.count, 1)
            let cellW = max(geo.size.width, 1) / CGFloat(count)
            let selectedIndex = items.firstIndex { $0.tab == selection } ?? 0
            let restX = cellW * (CGFloat(selectedIndex) + 0.5)
            let pillX = isDragging
                ? min(max(dragX ?? restX, cellW / 2), geo.size.width - cellW / 2)
                : restX

            ZStack(alignment: .leading) {
                selectionPill
                    .frame(width: cellW, height: contentHeight)
                    .position(x: pillX, y: geo.size.height / 2)
                    .animation(isDragging ? nil : settle, value: selection)
                    .animation(settle, value: isDragging)

                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    Button {
                        if selection == item.tab {
                            onReselect(item.tab)
                        } else {
                            selection = item.tab
                        }
                    } label: {
                        itemLabel(item)
                            .animation(isDragging ? nil : settle, value: selection == item.tab)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selection == item.tab ? .isSelected : [])
                    .frame(width: cellW, height: contentHeight)
                    .position(x: cellW * (CGFloat(index) + 0.5), y: contentHeight / 2)
                }
            }
            .contentShape(Rectangle())
            .simultaneousGesture(dragGesture(cellW: cellW, count: count))
        }
        .frame(height: contentHeight)
        .padding(innerInset)
        .blocksTouchPassThrough(in: Capsule())
        .modifier(LegacyTabSurface())
    }

    private func itemLabel(_ item: GlassTabBar.Item) -> some View {
        TabBarItemLabel(title: Text(item.title), icon: item.icon, isSelected: selection == item.tab)
    }

    private var selectionPill: some View { TabSelectionPill() }

    private func index(for x: CGFloat, cellW: CGFloat, count: Int) -> Int {
        min(max(Int(x / cellW), 0), count - 1)
    }

    private func dragGesture(cellW: CGFloat, count: Int) -> some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                // Wait for a clear horizontal intent before "lifting" the pill,
                // so a plain tap slides rather than teleporting to the finger.
                guard abs(value.translation.width) > abs(value.translation.height), !items.isEmpty else { return }
                if !isDragging && abs(value.translation.width) < 8 { return }
                isDragging = true
                dragX = value.location.x
                let tab = items[index(for: value.location.x, cellW: cellW, count: count)].tab
                if tab != selection { selection = tab }   // live switch, pill tracks finger
            }
            .onEnded { value in
                guard isDragging, !items.isEmpty else { return }
                let tab = items[index(for: value.location.x, cellW: cellW, count: count)].tab
                if selection != tab { selection = tab }
                withAnimation(settle) {
                    dragX = nil
                    isDragging = false
                }
            }
    }
}

/// One tab bar item: icon over title, tinted when selected.
struct TabBarItemLabel: View {
    struct Metrics {
        var iconSize: CGFloat = 23
        var libraryIconSize: CGFloat = 26
        var titleSize: CGFloat = 10
        var spacing: CGFloat = 3

        static let regular = Metrics()
    }

    /// Nil shows the icon alone; give the item an accessibility label then.
    let title: Text?
    let icon: String
    let isSelected: Bool
    var metrics: Metrics = .regular

    var body: some View {
        VStack(spacing: metrics.spacing) {
            Group {
                if icon == NavigationSymbol.library {
                    LibraryStackIcon().frame(width: metrics.libraryIconSize, height: metrics.libraryIconSize)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: metrics.iconSize, weight: .semibold))
                        .symbolVariant(.fill)
                }
            }
            if let title {
                title
                    .font(.system(size: metrics.titleSize, weight: .semibold))
                    .lineLimit(1)
            }
        }
        .foregroundStyle(isSelected
                         ? AnyShapeStyle(Theme.accent)
                         : AnyShapeStyle(Color.primary.opacity(0.8)))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
    }
}

/// The sliding indicator — a bar-height capsule with Telegram's faint tint.
struct TabSelectionPill: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Capsule()
            .fill(colorScheme == .dark
                  ? Color.white.opacity(0.10)
                  : Color.black.opacity(0.075))
    }
}

/// Shared floating glass material for the tab capsule.
struct LegacyTabSurface: ViewModifier {
    func body(content: Content) -> some View {
        content.modifier(FloatingGlassSurface(shape: Capsule(), interactive: true))
    }
}

/// Filters `PlayerService` mutations down to the narrow state the mini player
/// displays, so unrelated player publishes (lyrics, quality badges, panels)
/// never re-evaluate `IOSMiniPlayerBar`.
@MainActor
private final class MiniPlayerBarState: ObservableObject {
    struct Snapshot: Equatable {
        let current: MiniPlayerTrackSnapshot
        let previous: MiniPlayerTrackSnapshot?
        let next: MiniPlayerTrackSnapshot?
        let isFMMode: Bool
        let hasCurrentTrack: Bool
        let isPlaying: Bool
        let isLoading: Bool
        let accessibilityLabel: String
    }

    static let shared = MiniPlayerBarState()
    @Published private(set) var snapshot: Snapshot
    private var cancellable: AnyCancellable?
    private var needsSync = false

    private init() {
        snapshot = Self.capture(PlayerService.shared)
        cancellable = PlayerService.shared.objectWillChange.sink { [weak self] _ in
            guard let self, !self.needsSync else { return }
            self.needsSync = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.needsSync = false
                let next = Self.capture(PlayerService.shared)
                if next != self.snapshot {
                    self.snapshot = next
                }
            }
        }
    }

    private static func capture(_ player: PlayerService) -> Snapshot {
        let current = MiniPlayerTrackSnapshot(
            id: player.currentTrack?.id ?? 0,
            name: player.currentTrack?.name ?? String(localized: "未在播放"),
            artistNames: player.currentTrack?.artistNames ?? "Coda",
            picUrl: player.currentTrack?.album.picUrl
        )
        let previous: MiniPlayerTrackSnapshot? = {
            guard let idx = PlaybackAdvancePlan.previousIndex(
                queueCount: player.activeQueue.count,
                currentIndex: player.currentIndex,
                isFM: player.isFMMode,
                repeatMode: player.repeatMode
            ), player.activeQueue.indices.contains(idx) else { return nil }
            return MiniPlayerTrackSnapshot(track: player.activeQueue[idx])
        }()
        let next: MiniPlayerTrackSnapshot? = {
            if let first = player.playNextList.first {
                return MiniPlayerTrackSnapshot(track: first)
            }
            let nextIndex = player.currentIndex + 1
            if player.activeQueue.indices.contains(nextIndex) {
                return MiniPlayerTrackSnapshot(track: player.activeQueue[nextIndex])
            }
            if player.isFMMode, let firstFM = player.fmUpcoming.first {
                return MiniPlayerTrackSnapshot(track: firstFM)
            }
            if player.repeatMode == .all, let first = player.activeQueue.first {
                return MiniPlayerTrackSnapshot(track: first)
            }
            return nil
        }()
        let title = player.currentTrack?.name ?? String(localized: "正在播放")
        let accessibilityLabel: String
        if let artist = player.currentTrack?.artistNames, !artist.isEmpty {
            accessibilityLabel = "\(title)，\(artist)"
        } else {
            accessibilityLabel = title
        }
        return Snapshot(
            current: current,
            previous: previous,
            next: next,
            isFMMode: player.isFMMode,
            hasCurrentTrack: player.hasCurrentTrack,
            isPlaying: player.isPlaying,
            isLoading: player.showsPlaybackLoading,
            accessibilityLabel: accessibilityLabel
        )
    }
}

/// Renders mini-player content inside either a system-owned tab accessory or
/// the material-backed compatibility overlay used before iOS 26.
///
/// Do not add a background for `bottomAccessory` or `inlineAccessory`: the
/// tab view owns their Liquid Glass surface and adding another material creates
/// a visibly nested card.
struct IOSMiniPlayerBar: View {
    enum Presentation: Equatable {
        case bottomAccessory
        case inlineAccessory
        case legacyOverlay
        case compactOverlay

        var isInline: Bool { self == .inlineAccessory || self == .compactOverlay }
        var drawsBackground: Bool { self == .legacyOverlay || self == .compactOverlay }
    }

    @ObservedObject private var state = MiniPlayerBarState.shared
    private let player = PlayerService.shared
    let presentation: Presentation
    /// Marks the bar as the Now Playing zoom source (bars that draw their own glass).
    var transitionNamespace: Namespace.ID? = nil
    /// Type and control color; nil follows the surrounding color scheme.
    var ink: Color? = nil

    var body: some View {
        playerBarSurface
            .simultaneousGesture(verticalExpandGesture)
    }

    @ViewBuilder
    private var playerBarSurface: some View {
        if presentation.drawsBackground {
            // The zoom source wraps the glass, so the surface travels with the content. Keep
            // this out of a GlassEffectContainer: that lifts the glass into the container's
            // own views, and the zoom then flies a bare bar on an opaque white backing.
            equatableContent
                .blocksTouchPassThrough(in: Capsule())
                .modifier(FloatingGlassSurface(shape: Capsule(), interactive: true, isZoomSource: transitionNamespace != nil))
                .modifier(MiniPlayerZoomSource(namespace: transitionNamespace))
        } else {
            equatableContent
        }
    }

    /// Equatable boundary shields the mini player and UIKit carousel from
    /// redundant view diffing when presentation or ink is unchanged.
    private var equatableContent: some View {
        let s = state.snapshot
        return MiniPlayerBarContent(
            snapshot: MiniPlayerBarSnapshot(
                playerID: ObjectIdentifier(player),
                presentation: presentation,
                current: s.current,
                previous: presentation.isInline ? s.previous : nil,
                next: presentation.isInline ? s.next : nil,
                isFMMode: s.isFMMode,
                hasCurrentTrack: s.hasCurrentTrack,
                isPlaying: s.isPlaying,
                isLoading: s.isLoading,
                accessibilityLabel: s.accessibilityLabel,
                ink: ink
            ),
            onTap: showNowPlaying,
            onTogglePlayPause: player.togglePlayPause,
            onNext: player.next,
            onPrevious: player.previous,
            onSwipeUp: showNowPlaying
        )
        .equatable()
    }

    private var verticalExpandGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .onEnded { value in
                guard abs(value.translation.height) > abs(value.translation.width) else { return }
                #if os(iOS)
                guard NowPlayingPresentationMetrics.shouldExpandFromMiniPlayer(
                    translation: value.translation.height,
                    predictedTranslation: value.predictedEndTranslation.height
                ) else { return }
                #else
                guard value.translation.height < -24 || value.predictedEndTranslation.height < -60 else { return }
                #endif
                showNowPlaying()
            }
    }

    private func showNowPlaying() {
        // The bar stays visible while idle; there is no player page to open yet.
        guard player.hasCurrentTrack else { return }
        #if os(iOS)
        if #available(iOS 18.0, *) {
            player.showNowPlaying = true
        } else {
            withAnimation(NowPlayingPresentationMetrics.presentationAnimation) {
                player.showNowPlaying = true
            }
        }
        #else
        withAnimation(AppAnimation.smooth) { player.showNowPlaying = true }
        #endif
    }
}

private struct MiniPlayerBarSnapshot: Equatable {
    let playerID: ObjectIdentifier
    let presentation: IOSMiniPlayerBar.Presentation
    let current: MiniPlayerTrackSnapshot
    let previous: MiniPlayerTrackSnapshot?
    let next: MiniPlayerTrackSnapshot?
    let isFMMode: Bool
    let hasCurrentTrack: Bool
    let isPlaying: Bool
    let isLoading: Bool
    let accessibilityLabel: String
    let ink: Color?

    var isInline: Bool { presentation.isInline }
    var drawsBackground: Bool { presentation.drawsBackground }
    var artworkSize: CGFloat { isInline ? 30 : 32 }
    var controlSize: CGFloat { isInline ? 34 : 32 }
    var controlIconSize: CGFloat { isInline ? 18 : 17 }
}

private struct MiniPlayerBarContent: View, Equatable {
    let snapshot: MiniPlayerBarSnapshot
    let onTap: () -> Void
    let onTogglePlayPause: () -> Void
    let onNext: () -> Void
    let onPrevious: () -> Void
    let onSwipeUp: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.snapshot == rhs.snapshot
    }

    // Cover, type, control sizes and spacing: expanded keeps MeloX's iOS bar;
    // collapsed inline (`⭕️播放栏⭕️`) mirrors Apple Music's full-height inline pill.
    var body: some View {
        HStack(spacing: snapshot.isInline ? 8 : 6) {
            MiniPlayerSwipeCarousel(
                current: snapshot.current,
                previous: snapshot.previous,
                next: snapshot.next,
                isInline: snapshot.isInline,
                isFMMode: snapshot.isFMMode,
                hasCurrentTrack: snapshot.hasCurrentTrack,
                artworkSize: snapshot.artworkSize,
                accessibilityLabel: snapshot.accessibilityLabel,
                ink: snapshot.ink,
                onTap: onTap,
                onNext: onNext,
                onPrevious: onPrevious,
                onSwipeUp: onSwipeUp
            )

            if !snapshot.isInline {
                PlayerTransportButton(icon: "backward.fill", label: "上一首", size: snapshot.controlIconSize,
                                      width: snapshot.controlSize, tint: snapshot.ink ?? PlayerControlAppearance.barTint,
                                      height: snapshot.controlSize, disabled: snapshot.isFMMode,
                                      action: onPrevious)
                    .transition(.identity)
            }

            PlayerPlayPauseButton(isPlaying: snapshot.isPlaying, isLoading: snapshot.isLoading,
                                  size: snapshot.controlIconSize, width: snapshot.controlSize,
                                  tint: snapshot.ink ?? PlayerControlAppearance.barTint,
                                  height: snapshot.controlSize, action: onTogglePlayPause)

            if !snapshot.isInline {
                PlayerTransportButton(icon: "forward.fill", label: "下一首", size: snapshot.controlIconSize,
                                      width: snapshot.controlSize, tint: snapshot.ink ?? PlayerControlAppearance.barTint,
                                      height: snapshot.controlSize, action: onNext)
                    .transition(.identity)
            }
        }
        .padding(.leading, snapshot.isInline ? 15 : 16)
        .padding(.trailing, snapshot.isInline ? 10 : 20)
        .padding(.vertical, snapshot.isInline ? 5 : 6)
        .frame(maxWidth: .infinity, maxHeight: snapshot.drawsBackground ? .infinity : nil)
        .animation(nil, value: snapshot.isInline)
    }
}

private struct MiniPlayerTrackSnapshot: Equatable {
    let id: Int
    let name: String
    let artistNames: String
    let picUrl: String?

    init(id: Int, name: String, artistNames: String, picUrl: String?) {
        self.id = id
        self.name = name
        self.artistNames = artistNames
        self.picUrl = picUrl
    }

    init(track: Track) {
        self.id = track.id
        self.name = track.name
        self.artistNames = track.artistNames
        self.picUrl = track.album.picUrl
    }
}

/// Isolated swipe carousel. On iOS, both expanded and inline presentations reuse
/// the exact same UIKit `CarouselView` instance so minimizing into the inline pill
/// never tears down and rebuilds the view tree or flashes an unloaded artwork placeholder.
private struct MiniPlayerSwipeCarousel: View {
    let current: MiniPlayerTrackSnapshot
    let previous: MiniPlayerTrackSnapshot?
    let next: MiniPlayerTrackSnapshot?
    let isInline: Bool
    let isFMMode: Bool
    let hasCurrentTrack: Bool
    let artworkSize: CGFloat
    let accessibilityLabel: String
    var ink: Color? = nil
    let onTap: () -> Void
    let onNext: () -> Void
    let onPrevious: () -> Void
    let onSwipeUp: () -> Void

    var body: some View {
        #if os(iOS)
        IOSInlineMiniPlayerCarousel(
            current: current,
            previous: isInline ? previous : nil,
            next: isInline ? next : nil,
            allowsHorizontalSwipe: isInline,
            isFMMode: isFMMode,
            hasCurrentTrack: hasCurrentTrack,
            artworkSize: artworkSize,
            ink: ink,
            onTap: onTap,
            onNext: onNext,
            onPrevious: onPrevious,
            onSwipeUp: onSwipeUp
        )
        .frame(maxWidth: .infinity)
        .frame(height: max(artworkSize, 34))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(isInline ? "点按打开正在播放，左右滑动切歌" : "打开正在播放")
        .accessibilityAddTraits(.isButton)
        #else
        expandedSummaryButton
        #endif
    }

    #if !os(iOS)
    private var expandedSummaryButton: some View {
        Button(action: onTap) {
            MiniPlayerCurrentRow(track: current, isInline: isInline, artworkSize: artworkSize, ink: ink)
                .equatable()
                .contentShape(Rectangle())
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .clipped()
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint("打开正在播放")
    }
    #endif
}

#if os(iOS)
private struct IOSInlineMiniPlayerCarousel: UIViewRepresentable {
    let current: MiniPlayerTrackSnapshot
    let previous: MiniPlayerTrackSnapshot?
    let next: MiniPlayerTrackSnapshot?
    let allowsHorizontalSwipe: Bool
    let isFMMode: Bool
    let hasCurrentTrack: Bool
    let artworkSize: CGFloat
    var ink: Color? = nil
    let onTap: () -> Void
    let onNext: () -> Void
    let onPrevious: () -> Void
    let onSwipeUp: () -> Void

    func makeUIView(context: Context) -> CarouselView {
        CarouselView()
    }

    func updateUIView(_ view: CarouselView, context: Context) {
        view.onTap = onTap
        view.onNext = onNext
        view.onPrevious = onPrevious
        view.onSwipeUp = onSwipeUp
        view.allowsHorizontalSwipe = allowsHorizontalSwipe
        view.isFMMode = isFMMode
        view.hasCurrentTrack = hasCurrentTrack
        view.update(
            current: current,
            previous: previous,
            next: next,
            allowsHorizontalSwipe: allowsHorizontalSwipe,
            artworkSize: artworkSize
        )
        view.updateInk(ink.map(UIColor.init))
    }

    final class CarouselView: UIView, UIGestureRecognizerDelegate {
        var onTap: (() -> Void)?
        var onNext: (() -> Void)?
        var onPrevious: (() -> Void)?
        var onSwipeUp: (() -> Void)?
        var allowsHorizontalSwipe = false
        var isFMMode = false
        var hasCurrentTrack = false

        private let trackStrip = UIView()
        private let prevSlot = SlotView(allowsMarquee: false)
        private let currentSlot = SlotView(allowsMarquee: true)
        private let nextSlot = SlotView(allowsMarquee: false)

        private var hasPrev = false
        private var hasNext = false
        private var currentSnapshot: MiniPlayerTrackSnapshot?
        private var pendingPreviousSnapshot: MiniPlayerTrackSnapshot?
        private var pendingNextSnapshot: MiniPlayerTrackSnapshot?
        private var configuredPreviousSnapshot: MiniPlayerTrackSnapshot?
        private var configuredNextSnapshot: MiniPlayerTrackSnapshot?
        private var lastArtworkSize: CGFloat = 32
        private var lastAllowsHorizontalSwipe: Bool?
        private var lastInk: UIColor?
        private var didApplyInitialInk = false
        private var isShowingAdjacentSlots = false
        private var isCommitting = false
        private var dragAxis: Axis?
        private let gap: CGFloat = 12
        private let haptic = UIImpactFeedbackGenerator(style: .light)

        private enum Axis { case horizontal, vertical }

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            clipsToBounds = true

            trackStrip.backgroundColor = .clear
            addSubview(trackStrip)
            // Keep adjacent slots hidden at rest and behind `currentSlot` in Z-order
            // so tab-bar collapse/expand layout animations can never sweep next-track
            // artwork across the current slot.
            prevSlot.isHidden = true
            nextSlot.isHidden = true
            trackStrip.addSubview(prevSlot)
            trackStrip.addSubview(nextSlot)
            trackStrip.addSubview(currentSlot)

            let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            pan.delegate = self
            pan.cancelsTouchesInView = false
            addGestureRecognizer(pan)

            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
            tap.require(toFail: pan)
            addGestureRecognizer(tap)
        }

        required init?(coder: NSCoder) { fatalError() }

        private var pageWidth: CGFloat {
            max(bounds.width, 120) + gap
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard !isCommitting else { return }
            let w = bounds.width
            let h = bounds.height
            trackStrip.bounds = CGRect(x: 0, y: 0, width: w, height: h)
            trackStrip.center = CGPoint(x: w / 2, y: h / 2)
            currentSlot.frame = CGRect(x: 0, y: 0, width: w, height: h)
            // Only lay out adjacent slots while actively swiping, and always without
            // inherited UIKit animations so collapse/expand morphs never animate them.
            if isShowingAdjacentSlots {
                let pw = pageWidth
                UIView.performWithoutAnimation {
                    prevSlot.frame = CGRect(x: -pw, y: 0, width: w, height: h)
                    nextSlot.frame = CGRect(x: pw, y: 0, width: w, height: h)
                }
            }
        }

        func update(
            current: MiniPlayerTrackSnapshot,
            previous: MiniPlayerTrackSnapshot?,
            next: MiniPlayerTrackSnapshot?,
            allowsHorizontalSwipe: Bool,
            artworkSize: CGFloat
        ) {
            let sizeChanged = abs(lastArtworkSize - artworkSize) > 0.1
            let modeChanged = lastAllowsHorizontalSwipe != allowsHorizontalSwipe
            lastArtworkSize = artworkSize
            lastAllowsHorizontalSwipe = allowsHorizontalSwipe

            hasPrev = allowsHorizontalSwipe && previous != nil
            hasNext = allowsHorizontalSwipe && next != nil
            pendingPreviousSnapshot = allowsHorizontalSwipe ? previous : nil
            pendingNextSnapshot = allowsHorizontalSwipe ? next : nil

            if currentSnapshot != current || sizeChanged {
                currentSnapshot = current
                currentSlot.configure(track: current, artworkSize: artworkSize)
            }

            if !allowsHorizontalSwipe {
                if modeChanged || isShowingAdjacentSlots {
                    hideAdjacentSlots(cancelLoads: true)
                    if !isCommitting {
                        trackStrip.transform = .identity
                    }
                }
            } else if isShowingAdjacentSlots {
                syncAdjacentSlotsIfNeeded(sizeChanged: sizeChanged)
            }
        }

        func updateInk(_ ink: UIColor?) {
            if didApplyInitialInk && lastInk == ink { return }
            didApplyInitialInk = true
            lastInk = ink
            prevSlot.applyInk(ink)
            currentSlot.applyInk(ink)
            nextSlot.applyInk(ink)
        }

        private func showAdjacentSlotsForDrag() {
            guard allowsHorizontalSwipe else { return }
            isShowingAdjacentSlots = true
            let w = bounds.width
            let h = bounds.height
            let pw = pageWidth
            UIView.performWithoutAnimation {
                syncAdjacentSlotsIfNeeded(sizeChanged: false)
                prevSlot.frame = CGRect(x: -pw, y: 0, width: w, height: h)
                nextSlot.frame = CGRect(x: pw, y: 0, width: w, height: h)
                prevSlot.isHidden = pendingPreviousSnapshot == nil
                nextSlot.isHidden = pendingNextSnapshot == nil
                prevSlot.layoutIfNeeded()
                nextSlot.layoutIfNeeded()
            }
        }

        private func syncAdjacentSlotsIfNeeded(sizeChanged: Bool) {
            if configuredPreviousSnapshot != pendingPreviousSnapshot || sizeChanged {
                configuredPreviousSnapshot = pendingPreviousSnapshot
                if let previous = pendingPreviousSnapshot {
                    prevSlot.configure(track: previous, artworkSize: lastArtworkSize)
                } else {
                    prevSlot.cancelImageLoad()
                }
            }
            if configuredNextSnapshot != pendingNextSnapshot || sizeChanged {
                configuredNextSnapshot = pendingNextSnapshot
                if let next = pendingNextSnapshot {
                    nextSlot.configure(track: next, artworkSize: lastArtworkSize)
                } else {
                    nextSlot.cancelImageLoad()
                }
            }
            prevSlot.isHidden = !isShowingAdjacentSlots || pendingPreviousSnapshot == nil
            nextSlot.isHidden = !isShowingAdjacentSlots || pendingNextSnapshot == nil
        }

        private func hideAdjacentSlots(cancelLoads: Bool) {
            isShowingAdjacentSlots = false
            prevSlot.isHidden = true
            nextSlot.isHidden = true
            if cancelLoads {
                configuredPreviousSnapshot = nil
                configuredNextSnapshot = nil
                prevSlot.cancelImageLoad()
                nextSlot.cancelImageLoad()
            }
        }

        @objc private func handleTap() {
            guard !isCommitting else { return }
            onTap?()
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            let v = pan.velocity(in: self)
            if allowsHorizontalSwipe && abs(v.x) > 10 { return true }
            return v.y < -10
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }

        @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
            guard !isCommitting, hasCurrentTrack else { return }
            let translation = pan.translation(in: self)
            let velocity = pan.velocity(in: self)

            switch pan.state {
            case .began:
                dragAxis = nil
                if allowsHorizontalSwipe { haptic.prepare() }
                currentSlot.pauseMarquee()

            case .changed:
                if dragAxis == nil {
                    guard abs(translation.x) >= 6 || abs(translation.y) >= 6 else { return }
                    dragAxis = (allowsHorizontalSwipe && abs(translation.x) >= abs(translation.y))
                        ? .horizontal : .vertical
                    if dragAxis == .horizontal {
                        showAdjacentSlotsForDrag()
                    }
                }
                guard allowsHorizontalSwipe, dragAxis == .horizontal else { return }
                let pw = pageWidth
                let dx: CGFloat
                if translation.x < 0 {
                    dx = hasNext ? max(-pw, translation.x) : rubberBand(translation.x, limit: 18)
                } else {
                    dx = hasPrev ? min(pw, translation.x) : rubberBand(translation.x, limit: 14)
                }
                trackStrip.transform = CGAffineTransform(translationX: dx, y: 0)

            case .ended, .cancelled, .failed:
                let axis = dragAxis
                dragAxis = nil

                if axis == .vertical {
                    if translation.y < -24 || velocity.y < -360 {
                        onSwipeUp?()
                    }
                    currentSlot.resumeMarquee()
                    return
                }

                guard allowsHorizontalSwipe, axis == .horizontal else {
                    hideAdjacentSlots(cancelLoads: false)
                    currentSlot.resumeMarquee()
                    return
                }

                let pw = pageWidth
                let dx = translation.x
                let vx = velocity.x
                let threshold = pw * 0.28
                let velocityThreshold: CGFloat = 320

                let triggeredNext = (hasNext && (dx <= -threshold || (dx < -16 && vx <= -velocityThreshold)))
                    || (!hasNext && isFMMode && (dx <= -36 || vx <= -360))
                let triggeredPrev = hasPrev && (dx >= threshold || (dx > 16 && vx >= velocityThreshold))

                if (triggeredNext && hasNext) || (triggeredPrev && hasPrev) {
                    isCommitting = true
                    haptic.impactOccurred()
                    let targetX: CGFloat = triggeredNext ? -pw : pw
                    let incomingSlot = triggeredNext ? nextSlot : prevSlot
                    let incomingSnapshot = triggeredNext ? pendingNextSnapshot : pendingPreviousSnapshot
                    UIView.animate(
                        withDuration: 0.20,
                        delay: 0,
                        options: [.curveEaseOut, .beginFromCurrentState]
                    ) {
                        self.trackStrip.transform = CGAffineTransform(translationX: targetX, y: 0)
                    } completion: { _ in
                        if let incomingSnapshot {
                            self.currentSnapshot = incomingSnapshot
                            self.currentSlot.adopt(from: incomingSlot, track: incomingSnapshot)
                        }
                        self.trackStrip.transform = .identity
                        self.hideAdjacentSlots(cancelLoads: false)
                        self.isCommitting = false
                        if triggeredNext {
                            self.onNext?()
                        } else {
                            self.onPrevious?()
                        }
                    }
                } else if triggeredNext && isFMMode {
                    haptic.impactOccurred()
                    onNext?()
                    springBack()
                } else {
                    springBack()
                }

            default:
                break
            }
        }

        private func springBack() {
            UIView.animate(
                withDuration: 0.30,
                delay: 0,
                usingSpringWithDamping: 0.84,
                initialSpringVelocity: 0.3,
                options: [.beginFromCurrentState, .allowUserInteraction]
            ) {
                self.trackStrip.transform = .identity
            } completion: { _ in
                if self.dragAxis == nil && !self.isCommitting {
                    self.hideAdjacentSlots(cancelLoads: false)
                }
                self.currentSlot.resumeMarquee()
            }
        }

        private func rubberBand(_ translation: CGFloat, limit: CGFloat) -> CGFloat {
            let sign: CGFloat = translation < 0 ? -1 : 1
            return sign * limit * (1 - exp(-abs(translation) / 56))
        }
    }

    private final class MarqueeLineView: UIView {
        private let allowsMarquee: Bool
        private let strip = UIView()
        private let primaryLabel = UILabel()
        private let duplicateLabel = UILabel()
        private let maskLayer = CAGradientLayer()
        private let gap: CGFloat = 32
        private let speed: CGFloat = 28
        private var isAnimating = false

        var textColor: UIColor {
            didSet {
                guard textColor != oldValue else { return }
                primaryLabel.textColor = textColor
                duplicateLabel.textColor = textColor
            }
        }

        var text: String = "" {
            didSet {
                guard text != oldValue else { return }
                primaryLabel.text = text
                duplicateLabel.text = text
                setNeedsLayout()
            }
        }

        init(allowsMarquee: Bool, font: UIFont, textColor: UIColor) {
            self.allowsMarquee = allowsMarquee
            self.textColor = textColor
            super.init(frame: .zero)
            backgroundColor = .clear
            clipsToBounds = true

            strip.backgroundColor = .clear
            addSubview(strip)

            for label in [primaryLabel, duplicateLabel] {
                label.font = font
                label.textColor = textColor
                label.numberOfLines = 1
                label.lineBreakMode = .byClipping
                strip.addSubview(label)
            }
            duplicateLabel.isHidden = true

            maskLayer.startPoint = CGPoint(x: 0, y: 0.5)
            maskLayer.endPoint = CGPoint(x: 1, y: 0.5)
            maskLayer.colors = [
                UIColor.clear.cgColor,
                UIColor.white.cgColor,
                UIColor.white.cgColor,
                UIColor.clear.cgColor,
            ]
        }

        required init?(coder: NSCoder) { fatalError() }

        var measuredWidth: CGFloat {
            ceil(primaryLabel.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: max(bounds.height, 16))).width)
        }

        var overflows: Bool {
            allowsMarquee && bounds.width > 1 && measuredWidth > bounds.width + 1
        }

        var scrollDuration: Double {
            guard overflows else { return 0 }
            return Double(measuredWidth + gap) / Double(speed)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let clipW = bounds.width
            let h = bounds.height
            let textW = measuredWidth
            let doesOverflow = allowsMarquee && clipW > 1 && textW > clipW + 1
            primaryLabel.frame = CGRect(x: 0, y: 0, width: max(textW, clipW), height: h)
            duplicateLabel.isHidden = !doesOverflow
            if doesOverflow {
                duplicateLabel.frame = CGRect(x: textW + gap, y: 0, width: textW, height: h)
                strip.frame = CGRect(x: 0, y: 0, width: textW * 2 + gap, height: h)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                maskLayer.frame = bounds
                if maskLayer.locations == nil {
                    let trailingStop = Double(max(0.08, 1 - min(0.14, 14 / max(clipW, 1))))
                    maskLayer.locations = [0, 0, NSNumber(value: trailingStop), 1]
                }
                CATransaction.commit()
                if layer.mask !== maskLayer { layer.mask = maskLayer }
            } else {
                strip.frame = CGRect(x: 0, y: 0, width: clipW, height: h)
                if isAnimating {
                    isAnimating = false
                    strip.layer.removeAnimation(forKey: MarqueeCoreAnimationBuilder.scrollKey)
                    maskLayer.removeAnimation(forKey: MarqueeCoreAnimationBuilder.maskKey)
                }
                if layer.mask != nil { layer.mask = nil }
            }
        }

        func stopAnimation() {
            guard isAnimating else { return }
            isAnimating = false
            strip.layer.removeAnimation(forKey: MarqueeCoreAnimationBuilder.scrollKey)
            maskLayer.removeAnimation(forKey: MarqueeCoreAnimationBuilder.maskKey)
            if overflows {
                let trailingStop = Double(max(0.08, 1 - min(0.14, 14 / max(bounds.width, 1))))
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                maskLayer.locations = [0, 0, NSNumber(value: trailingStop), 1]
                CATransaction.commit()
            }
        }

        func startAnimation(pauseDuration: Double, totalDuration: Double) {
            strip.layer.removeAnimation(forKey: MarqueeCoreAnimationBuilder.scrollKey)
            maskLayer.removeAnimation(forKey: MarqueeCoreAnimationBuilder.maskKey)
            isAnimating = false
            guard overflows, totalDuration > 0 else { return }

            let rowScrollDuration = scrollDuration
            guard rowScrollDuration > 0 else { return }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            maskLayer.frame = bounds
            CATransaction.commit()
            if layer.mask !== maskLayer { layer.mask = maskLayer }

            let spec = MarqueeAnimationSpec(
                resetKey: text,
                containerWidth: bounds.width,
                rowHeight: max(bounds.height, 16),
                contentWidth: measuredWidth,
                gap: gap,
                pauseDuration: pauseDuration,
                rowScrollDuration: rowScrollDuration,
                totalDuration: totalDuration,
                cycleStartTime: CACurrentMediaTime()
            )
            MarqueeCoreAnimationBuilder.apply(
                spec: spec,
                to: strip.layer,
                maskLayer: maskLayer,
                maxLeadingFade: 0.10,
                leadingFadeWidth: 10,
                maxTrailingFade: 0.14,
                trailingFadeWidth: 14
            )
            isAnimating = true
        }
    }

    private final class SlotView: UIView {
        /// Small synchronous thumbnail cache so track switches or view re-attachments
        /// display cached mini-player artwork on frame 0 without a gray placeholder flash.
        private static let thumbCache: NSCache<NSURL, UIImage> = {
            let cache = NSCache<NSURL, UIImage>()
            cache.countLimit = 12
            return cache
        }()

        private let allowsMarquee: Bool
        private let imageView = UIImageView()
        private let titleLine: MarqueeLineView
        private let artistLine: MarqueeLineView
        private var imageTask: Task<Void, Never>?
        private var loadedURL: URL?
        private var currentArtworkSize: CGFloat = 32
        private var marqueeWorkItem: DispatchWorkItem?
        private var isMarqueePaused = false
        private var lastLaidOutTextWidth: CGFloat = 0

        init(allowsMarquee: Bool) {
            self.allowsMarquee = allowsMarquee
            self.titleLine = MarqueeLineView(
                allowsMarquee: allowsMarquee,
                font: UIFont.systemFont(ofSize: 13.5, weight: .semibold),
                textColor: .label
            )
            self.artistLine = MarqueeLineView(
                allowsMarquee: allowsMarquee,
                font: UIFont.systemFont(ofSize: 11.5, weight: .regular),
                textColor: UIColor.label.withAlphaComponent(0.62)
            )
            super.init(frame: .zero)
            backgroundColor = .clear

            imageView.contentMode = .scaleAspectFill
            imageView.clipsToBounds = true
            imageView.layer.cornerRadius = 6
            imageView.layer.cornerCurve = .continuous
            imageView.backgroundColor = UIColor.label.withAlphaComponent(0.08)
            addSubview(imageView)

            addSubview(titleLine)
            addSubview(artistLine)
        }

        required init?(coder: NSCoder) { fatalError() }

        deinit {
            imageTask?.cancel()
            marqueeWorkItem?.cancel()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let size = currentArtworkSize
            imageView.frame = CGRect(x: 0, y: (bounds.height - size) / 2, width: size, height: size)
            let textX = size + 9
            let textW = max(0, bounds.width - textX)
            let hasArtist = !artistLine.text.isEmpty
            if hasArtist {
                let titleH: CGFloat = 17
                let artistH: CGFloat = 14
                let gapY: CGFloat = Theme.Spacing.micro
                let totalH = titleH + gapY + artistH
                let topY = (bounds.height - totalH) / 2
                titleLine.frame = CGRect(x: textX, y: topY, width: textW, height: titleH)
                artistLine.frame = CGRect(x: textX, y: topY + titleH + gapY, width: textW, height: artistH)
                artistLine.isHidden = false
            } else {
                titleLine.frame = CGRect(x: textX, y: 0, width: textW, height: bounds.height)
                artistLine.isHidden = true
            }
            let widthChanged = abs(textW - lastLaidOutTextWidth) > 0.5
            lastLaidOutTextWidth = textW
            if widthChanged {
                scheduleMarqueeIfNeeded()
            }
        }

        func applyInk(_ ink: UIColor?) {
            let primary = ink ?? .label
            titleLine.textColor = primary
            artistLine.textColor = primary.withAlphaComponent(0.62)
        }

        func cancelImageLoad() {
            imageTask?.cancel()
            imageTask = nil
        }

        func configure(track: MiniPlayerTrackSnapshot, artworkSize: CGFloat) {
            let textChanged = titleLine.text != track.name || artistLine.text != track.artistNames
            let sizeChanged = abs(currentArtworkSize - artworkSize) > 0.1
            currentArtworkSize = artworkSize
            titleLine.text = track.name
            artistLine.text = track.artistNames
            if textChanged || sizeChanged {
                setNeedsLayout()
                if textChanged {
                    scheduleMarqueeIfNeeded()
                }
            }

            let url = track.picUrl?.resizedImageURL(128)
            if url != loadedURL {
                loadedURL = url
                imageTask?.cancel()
                imageTask = nil
                if let url {
                    if let cached = Self.thumbCache.object(forKey: url as NSURL) {
                        imageView.image = cached
                    } else {
                        imageView.image = nil
                        imageTask = Task { @MainActor [weak self] in
                            let img = await ImageCache.shared.image(for: url)
                            if let img {
                                Self.thumbCache.setObject(img, forKey: url as NSURL)
                            }
                            guard !Task.isCancelled, let self, self.loadedURL == url else { return }
                            self.imageView.image = img
                        }
                    }
                } else {
                    imageView.image = nil
                }
            }
        }

        func adopt(from other: SlotView, track: MiniPlayerTrackSnapshot) {
            imageTask?.cancel()
            imageTask = nil
            loadedURL = other.loadedURL
            imageView.image = other.imageView.image
            titleLine.text = track.name
            artistLine.text = track.artistNames
            isMarqueePaused = false
            setNeedsLayout()
            scheduleMarqueeIfNeeded()
        }

        func pauseMarquee() {
            isMarqueePaused = true
            marqueeWorkItem?.cancel()
            marqueeWorkItem = nil
            titleLine.stopAnimation()
            artistLine.stopAnimation()
        }

        func resumeMarquee() {
            isMarqueePaused = false
            scheduleMarqueeIfNeeded()
        }

        private func scheduleMarqueeIfNeeded() {
            marqueeWorkItem?.cancel()
            marqueeWorkItem = nil
            titleLine.stopAnimation()
            artistLine.stopAnimation()
            guard allowsMarquee, !isMarqueePaused else { return }

            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.isMarqueePaused else { return }
                let titleDuration = self.titleLine.scrollDuration
                let artistDuration = self.artistLine.isHidden ? 0 : self.artistLine.scrollDuration
                let maxScroll = max(titleDuration, artistDuration)
                guard maxScroll > 0 else { return }
                let pauseDuration = 3.0
                let totalDuration = pauseDuration + maxScroll
                self.titleLine.startAnimation(pauseDuration: pauseDuration, totalDuration: totalDuration)
                if !self.artistLine.isHidden {
                    self.artistLine.startAnimation(pauseDuration: pauseDuration, totalDuration: totalDuration)
                }
            }
            marqueeWorkItem = work
            // Debounce past tab-bar collapse/expand morph frames so CoreAnimation
            // marquee setup never contends with Liquid Glass layout transitions.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16, execute: work)
        }
    }
}
#endif

#if !os(iOS)
private struct MiniPlayerCurrentRow: View, Equatable {
    let track: MiniPlayerTrackSnapshot
    let isInline: Bool
    let artworkSize: CGFloat
    var ink: Color? = nil

    var body: some View {
        HStack(spacing: isInline ? 8 : 9) {
            CachedAsyncImage(url: track.picUrl?.resizedImageURL(128))
                .frame(width: artworkSize, height: artworkSize)
                .clipShape(RoundedRectangle(cornerRadius: isInline ? 5 : 6, style: .continuous))
                .shadow(color: isInline ? .clear : .black.opacity(0.15), radius: isInline ? 0 : 4, y: isInline ? 0 : 1)

            SyncedMarqueePair(
                resetKey: "\(track.id)-\(track.name)-\(track.artistNames)-\(isInline)",
                spacing: Theme.Spacing.micro,
                alignment: .leading,
                showsSecondary: !isInline
            ) {
                Text(track.name)
                    .font(isInline ? .footnote.weight(.semibold) : .system(size: 13.5, weight: .semibold))
                    .foregroundStyle(ink ?? Color.primary)
                    .lineLimit(1)
            } secondary: {
                // Use primary with alpha instead of `.secondary` so iOS 26 Liquid Glass
                // vibrancy does not delay rendering the artist name after dismissing Now Playing.
                Text(track.artistNames)
                    .font(.system(size: 12))
                    .foregroundStyle((ink ?? Color.primary).opacity(0.62))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
#endif

/// Where the round buttons beside the mini player lead.
enum LandscapeShortcut: Hashable {
    case tab(IOSTab)
    case library(Destination)

    static let leading: [LandscapeShortcut] = [.tab(.home), .tab(.explore), .tab(.library), .tab(.search)]
    static let trailing: [LandscapeShortcut] = [.library(.likedSongs), .library(.cloud), .library(.downloaded), .library(.collections)]

    var icon: String {
        switch self {
        case .tab(.home): return "house"
        case .tab(.explore): return "safari"
        case .tab(.library): return NavigationSymbol.library
        case .tab(.search): return "magnifyingglass"
        case .library(.likedSongs): return "heart"
        case .library(.cloud): return "icloud"
        case .library(.recents): return "clock"
        case .library(.downloaded): return "arrow.down"
        default: return "star"
        }
    }

    var iconSize: CGFloat {
        switch self {
        case .library(.downloaded): return 16
        default: return 19
        }
    }

    var title: String {
        switch self {
        case .tab(.home): return String(localized: "推荐")
        case .tab(.explore): return String(localized: "探索")
        case .tab(.library): return String(localized: "音乐库")
        case .tab(.search): return String(localized: "搜索")
        case .library(.likedSongs): return String(localized: "喜欢")
        case .library(.cloud): return String(localized: "云盘")
        case .library(.recents): return String(localized: "最近")
        case .library(.downloaded): return String(localized: "下载")
        default: return String(localized: "收藏")
        }
    }
}


/// The iPhone's landscape chrome: the shortcuts gathered into two tab-bar capsules on
/// either side of the mini player, in place of the tab bar. Laid out against the whole
/// screen, so it sits the same over Cover Flow and over ordinary pages.
struct LandscapeChromeBar: View {
    static let height: CGFloat = 52
    static let bottomInset: CGFloat = 12
    /// Clears the notch and the rounded corners on either side; a square screen
    /// (iPhone SE, no home indicator) needs only an ordinary margin.
    @MainActor static var sideInset: CGFloat {
        #if os(iOS)
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0.isKeyWindow }
        return (window?.safeAreaInsets.bottom ?? 0) > 0 ? 52 : 16
        #else
        return 52
        #endif
    }
    private static let spacing: CGFloat = 10
    /// The share of the bar's width the two capsules take; the mini player has the rest.
    private static let shortcutShare: CGFloat = 0.58
    private static let shortcutCount = LandscapeShortcut.leading.count + LandscapeShortcut.trailing.count

    /// One shortcut's width, grown with the screen: about 48pt on an iPhone SE,
    /// 60pt on a 6.3" Pro and 67pt on a Pro Max. Adaptive wide mode keeps side
    /// capsules slightly slimmer so the center Apple Music player pill has room.
    static func cellWidth(forBarWidth width: CGFloat, adaptivePlayer: Bool = false) -> CGFloat {
        let available = width - spacing * 2
        let insets = LandscapeShortcutGroup.innerInset * 4
        let share: CGFloat = adaptivePlayer ? 0.46 : shortcutShare
        let maxCell: CGFloat = adaptivePlayer ? 56 : 68
        let cell = (available * share - insets) / CGFloat(shortcutCount)
        return min(max(cell.rounded(), 46), maxCell)
    }
    /// What pages keep clear above the screen's bottom edge.
    static let clearance: CGFloat = height + bottomInset

    /// The item shown as selected, in whichever capsule holds it.
    var current: LandscapeShortcut?
    var transitionNamespace: Namespace.ID? = nil
    /// Mac & iPad wide screens use the adaptive capsule player so desktop/iPad controls expand with width.
    var usesAdaptivePlayer = false
    /// Horizontal margin from the window edges; iPhone defaults to `Self.sideInset` to clear the notch.
    var horizontalInset: CGFloat? = nil
    /// Bottom margin from the window edge; defaults to `Self.bottomInset`.
    var verticalBottomInset: CGFloat = LandscapeChromeBar.bottomInset
    /// Optional width cap for very wide desktop/iPad screens, centered horizontally.
    var maxWidth: CGFloat? = nil
    let onSelect: (LandscapeShortcut) -> Void

    /// The item just chosen, marked at once. The page itself may follow later and
    /// without animation: a Cover Flow row (every shortcut on the right) changes the
    /// page in a still transaction once its picture is held, which left the right
    /// capsule's pill jumping late while the left one slid.
    @State private var chosen: LandscapeShortcut?
    @State private var chosenGeneration = 0
    @StateObject private var leadingEngine = LiquidGlassTabBarEngine()
    @StateObject private var trailingEngine = LiquidGlassTabBarEngine()
    /// The scheme each capsule's glass currently gives its content.
    @State private var leadingGlassScheme: ColorScheme?
    @State private var trailingGlassScheme: ColorScheme?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var shown: LandscapeShortcut? { chosen ?? current }
    private var resolvedSideInset: CGFloat { horizontalInset ?? Self.sideInset }

    var body: some View {
        GeometryReader { proxy in
            let effectiveWidth = maxWidth.map { min(proxy.size.width, $0) } ?? proxy.size.width
            let cell = Self.cellWidth(forBarWidth: effectiveWidth, adaptivePlayer: usesAdaptivePlayer)
            ZStack {
                // Layer 1: Liquid Glass surfaces & touch targets. Each capsule keeps its own glass:
                // a shared container would take it from the player, the Now Playing zoom source.
                HStack(spacing: Self.spacing) {
                    LandscapeShortcutCapsule(
                        items: LandscapeShortcut.leading,
                        selection: shown,
                        cellWidth: cell,
                        engine: leadingEngine,
                        glassScheme: $leadingGlassScheme,
                        onSelect: choose
                    )
                    if usesAdaptivePlayer {
                        AdaptiveCapsulePlayerBar(transitionNamespace: transitionNamespace)
                            .frame(maxWidth: .infinity)
                    } else {
                        IOSMiniPlayerBar(presentation: .legacyOverlay, transitionNamespace: transitionNamespace)
                            .frame(maxWidth: .infinity)
                    }
                    LandscapeShortcutCapsule(
                        items: LandscapeShortcut.trailing,
                        selection: shown,
                        cellWidth: cell,
                        engine: trailingEngine,
                        glassScheme: $trailingGlassScheme,
                        onSelect: choose
                    )
                }

                // Layer 2: Unclipped Metal icons & lifted refractive magnifier lenses, placed
                // strictly outside the glass so OS 26 never blurs or refracts the MTKView
                // layers beneath its backdrop pass.
                HStack(spacing: Self.spacing) {
                    LandscapeShortcutMetalOverlay(
                        items: LandscapeShortcut.leading,
                        cellWidth: cell,
                        engine: leadingEngine,
                        glassScheme: leadingGlassScheme
                    )
                    Spacer(minLength: 0)
                    LandscapeShortcutMetalOverlay(
                        items: LandscapeShortcut.trailing,
                        cellWidth: cell,
                        engine: trailingEngine,
                        glassScheme: trailingGlassScheme
                    )
                }
                .allowsHitTesting(false)
                .zIndex(1)
            }
            .frame(width: effectiveWidth)
            .frame(maxWidth: .infinity)
        }
        .frame(height: Self.height)
        .padding(.horizontal, resolvedSideInset)
        .padding(.bottom, verticalBottomInset)
        .onChange(of: current) { _ in chosen = nil }
    }

    private func choose(_ item: LandscapeShortcut) {
        chosen = item
        chosenGeneration &+= 1
        let generation = chosenGeneration
        // A turn later, so the pill's first frames are committed before the page work.
        DispatchQueue.main.async { onSelect(item) }
        // A choice that opens nothing (云盘 asking for a login first) hands back to the page.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            if chosenGeneration == generation, chosen == item { chosen = nil }
        }
    }

}

private enum LandscapeShortcutGroup {
    static let innerInset: CGFloat = 4

    static func metrics(for cellWidth: CGFloat) -> TabBarItemLabel.Metrics {
        #if os(macOS)
        let icon = min(max((cellWidth * 0.32).rounded(), 16), 18)
        return .init(iconSize: icon, libraryIconSize: icon + 2.5, titleSize: 0, spacing: 0)
        #else
        let icon = min(max((cellWidth * 0.37).rounded(), 19), 23)
        return .init(iconSize: icon, libraryIconSize: icon + 3, titleSize: 0, spacing: 0)
        #endif
    }
}

/// Glass capsule backdrop + native touch/mouse target for one wide-screen shortcut group.
/// Its Metal icons & refractive magnifier lens render in `LandscapeShortcutMetalOverlay`
/// above the glass so OS 26 never blurs them.
private struct LandscapeShortcutCapsule: View {
    let items: [LandscapeShortcut]
    let selection: LandscapeShortcut?
    let cellWidth: CGFloat
    let engine: LiquidGlassTabBarEngine
    @Binding var glassScheme: ColorScheme?
    let onSelect: (LandscapeShortcut) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var innerInset: CGFloat { LandscapeShortcutGroup.innerInset }
    private var selectedIndex: Int? {
        selection.flatMap { items.firstIndex(of: $0) }
    }

    var body: some View {
        let barWidth = cellWidth * CGFloat(items.count) + innerInset * 2
        let barHeight = LandscapeChromeBar.height

        LiquidGlassTabBarTouchSurface(
            engine: engine,
            itemTitles: items.map(\.title),
            selectedIndex: selectedIndex,
            innerInset: innerInset,
            cellWidth: cellWidth
        ) { index, didDrag in
            guard items.indices.contains(index) else { return }
            let item = items[index]
            if !didDrag || item != selection {
                onSelect(item)
            }
        }
        .frame(width: barWidth, height: barHeight)
        // Inside the glass, so it reads the scheme the glass hands its content.
        .background { GlassSchemeReader(scheme: $glassScheme) }
        .modifier(FloatingGlassSurface(shape: Capsule(), interactive: false))
        .accessibilityRepresentation {
            HStack(spacing: 0) {
                ForEach(items, id: \.self) { item in
                    Button(item.title) { onSelect(item) }
                        .accessibilityAddTraits(item == selection ? .isSelected : [])
                }
            }
        }
        .onAppear {
            engine.configure(itemCount: items.count, selectedIndex: selectedIndex, reduceMotion: reduceMotion)
        }
        .onChange(of: selectedIndex) { next in
            engine.syncSelection(next)
        }
        .onChange(of: reduceMotion) { next in
            engine.reduceMotion = next
            engine.wake()
        }
    }
}

/// Liquid Glass (OS 26) samples what lies beneath it and switches its content
/// between light and dark, as the system tab bar does. Artwork drawn outside the
/// glass misses that switch; this reports it from within. Older glass never
/// switches, so there it reports the app's own scheme.
private struct GlassSchemeReader: View {
    @Binding var scheme: ColorScheme?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Color.clear
            .onAppear { scheme = colorScheme }
            .onChange(of: colorScheme) { scheme = $0 }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Unclipped Metal overlay rendering the capsule's resting pill, crisp icons, and lifted
/// refractive magnifier lens strictly in front of the glass.
private struct LandscapeShortcutMetalOverlay: View {
    let items: [LandscapeShortcut]
    let cellWidth: CGFloat
    let engine: LiquidGlassTabBarEngine
    /// From the capsule's glass; nil until it has reported.
    let glassScheme: ColorScheme?

    @Environment(\.colorScheme) private var colorScheme

    private var innerInset: CGFloat { LandscapeShortcutGroup.innerInset }

    var body: some View {
        let barWidth = cellWidth * CGFloat(items.count) + innerInset * 2
        let barHeight = LandscapeChromeBar.height
        let barSize = CGSize(width: barWidth, height: barHeight)
        let metrics = LandscapeShortcutGroup.metrics(for: cellWidth)

        Color.clear
            .frame(width: barWidth, height: barHeight)
            .overlay(alignment: .topLeading) {
                LiquidGlassTabBarOverlay(
                    engine: engine,
                    icons: items.map(\.icon),
                    barSize: barSize,
                    innerInset: innerInset,
                    cellWidth: cellWidth,
                    iconSize: metrics.iconSize,
                    libraryIconSize: metrics.libraryIconSize,
                    isDark: (glassScheme ?? colorScheme) == .dark
                )
                .frame(
                    width: barWidth + LiquidGlassTabBarOverlay.bleedX * 2,
                    height: barHeight + LiquidGlassTabBarOverlay.bleedTop + LiquidGlassTabBarOverlay.bleedBottom
                )
                .offset(x: -LiquidGlassTabBarOverlay.bleedX, y: -LiquidGlassTabBarOverlay.bleedTop)
                .allowsHitTesting(false)
            }
            .allowsHitTesting(false)
    }
}

/// Floating top chrome for Mac and iPad wide windows:
/// - Leading: back button on pushed pages, or the platform/account switcher pill on root pages.
/// - Trailing: Cover Flow ↔ standard style toggle (when the current page supports Cover Flow)
///   and the Settings button, grouped inside `CompatGlassGroup` for OS 26 Liquid Glass morphing.
/// The center remains empty and hit-test transparent so macOS titlebar dragging and double-click
/// zoom continue to work naturally, and Cover Flow's centered title sits cleanly in between.
struct WideTopChromeLeading: View {
    let canGoBack: Bool
    let onBack: () -> Void

    @Namespace private var glassNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        CompatGlassGroup(spacing: 8) {
            HStack(spacing: 8) {
                if canGoBack {
                    FloatingGlassCircleButton(
                        systemImage: "chevron.backward",
                        label: "返回",
                        accessibilityID: "wideTopBackButton",
                        action: onBack
                    )
                    .blocksTouchPassThrough(in: Circle())
                    .compatGlassEffectID("top-back", in: glassNamespace)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                } else {
                    AccountSwitcherGlassPill()
                        .compatGlassEffectID("top-account", in: glassNamespace)
                        .transition(.opacity.combined(with: .scale(scale: 0.95)))
                }
            }
        }
        .animation(reduceMotion ? nil : AppAnimation.snappy, value: canGoBack)
    }
}

struct WideTopChromeTrailing: View {
    let canToggleCoverFlow: Bool
    let isCoverFlowEnabled: Bool
    let isSongListPage: Bool
    let showsSettingsButton: Bool
    let onToggleCoverFlow: () -> Void
    let onOpenSettings: () -> Void

    @Namespace private var glassNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var standardStyleIcon: String {
        isSongListPage ? "list.bullet" : "square.grid.2x2"
    }

    var body: some View {
        CompatGlassGroup(spacing: 8) {
            HStack(spacing: 8) {
                if canToggleCoverFlow {
                    FloatingGlassCircleButton(
                        systemImage: isCoverFlowEnabled ? standardStyleIcon : "rectangle.stack",
                        label: isCoverFlowEnabled ? "切换到一般样式" : "切换到封面流",
                        accessibilityID: "wideCoverFlowToggle",
                        action: onToggleCoverFlow
                    )
                    .blocksTouchPassThrough(in: Circle())
                    .compatGlassEffectID("top-coverflow", in: glassNamespace)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }

                if showsSettingsButton {
                    FloatingGlassCircleButton(
                        systemImage: "gearshape",
                        label: "设置",
                        accessibilityID: "wideSettingsButton",
                        action: onOpenSettings
                    )
                    .blocksTouchPassThrough(in: Circle())
                    .compatGlassEffectID("top-settings", in: glassNamespace)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }
            }
        }
        .animation(reduceMotion ? nil : AppAnimation.snappy, value: canToggleCoverFlow)
        .animation(reduceMotion ? nil : AppAnimation.snappy, value: isCoverFlowEnabled)
        .animation(reduceMotion ? nil : AppAnimation.snappy, value: showsSettingsButton)
    }
}

struct WideTopChromeBar: View {
    let canGoBack: Bool
    let canToggleCoverFlow: Bool
    let isCoverFlowEnabled: Bool
    /// Whether the current Cover Flow page is a list of songs (vs playlist/album grid).
    let isSongListPage: Bool
    let showsSettingsButton: Bool
    let topInset: CGFloat
    let leadingInset: CGFloat
    let trailingInset: CGFloat
    let onBack: () -> Void
    let onToggleCoverFlow: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            WideTopChromeLeading(canGoBack: canGoBack, onBack: onBack)
            Spacer(minLength: 0)
            WideTopChromeTrailing(
                canToggleCoverFlow: canToggleCoverFlow,
                isCoverFlowEnabled: isCoverFlowEnabled,
                isSongListPage: isSongListPage,
                showsSettingsButton: showsSettingsButton,
                onToggleCoverFlow: onToggleCoverFlow,
                onOpenSettings: onOpenSettings
            )
        }
        .padding(.leading, leadingInset)
        .padding(.trailing, trailingInset)
        .padding(.top, topInset)
    }
}

private struct MiniPlayerZoomSource: ViewModifier {
    let namespace: Namespace.ID?
    func body(content: Content) -> some View {
        #if os(iOS)
        if let namespace { content.nowPlayingTransitionSource(in: namespace) } else { content }
        #else
        content
        #endif
    }
}

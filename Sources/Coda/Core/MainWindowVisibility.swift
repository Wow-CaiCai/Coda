import Combine
import Foundation
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

private struct MainTabVisibleKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// False when an enclosing tab/page is parked offscreen or covered by a full-window overlay.
    var isMainTabVisible: Bool {
        get { self[MainTabVisibleKey.self] }
        set { self[MainTabVisibleKey.self] = newValue }
    }
}

/// Whether the main window is actually on screen.
///
/// The now-playing page runs several per-frame animations — the spinning
/// vinyl, the tonearm's wobble, the karaoke wipe. SwiftUI keeps their
/// `TimelineView`s ticking while the window is miniaturised, hidden by the
/// close interceptor or fully occluded, burning CPU on frames nobody can see.
/// `MainWindowConfigurator`'s coordinator feeds this from the live `NSWindow`
/// and the page's timelines pause while it reads `false`. On iOS it follows
/// the background state: Control Center, Notification Center and the app
/// switcher only resign the app while its window stays on screen, so the
/// karaoke wipe and the background keep moving there and pause once the app
/// is actually backgrounded.
final class MainWindowVisibility: ObservableObject {
    static let shared = MainWindowVisibility()

    /// On screen — not miniaturised, not ordered out, not covered. Focus does
    /// not matter: a visible window that lost key status keeps animating. The
    /// page's per-frame animations pause while this reads `false`.
    @Published private(set) var isVisible = true
    /// The same idea without the occlusion clause: `false` only while the
    /// window is miniaturised or ordered out. Page identity is retained during
    /// native window transitions so Dock snapshots match the restored surface.
    @Published private(set) var isOnScreen = true
    /// Visible and frontmost. On iOS this drops as soon as the app resigns
    /// (Control Center, the app switcher), before it is backgrounded: the
    /// system scales and snapshots the window then, so offscreen effects such
    /// as the lyric blur step aside while per-frame animation continues.
    @Published private(set) var isActive = true

    #if os(macOS)
    private var mainWindowVisible = true
    private var mainWindowOnScreen = true
    private var fullScreenPlayerVisible = false

    func setFullScreenPlayerVisible(_ visible: Bool) {
        guard fullScreenPlayerVisible != visible else { return }
        fullScreenPlayerVisible = visible
        applyCombinedVisibility()
    }

    private func applyCombinedVisibility() {
        let visible = mainWindowVisible || fullScreenPlayerVisible
        let onScreen = mainWindowOnScreen || fullScreenPlayerVisible
        if visible != self.isVisible {
            self.isVisible = visible
        }
        if onScreen != self.isOnScreen {
            self.isOnScreen = onScreen
        }
        setActive(visible)
    }
    #endif

    #if os(iOS)
    private var observers: [NSObjectProtocol] = []

    private init() {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil,
                               queue: .main) { [weak self] _ in
                self?.setActive(false)
            },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil,
                               queue: .main) { [weak self] _ in
                self?.update(isVisible: false, isOnScreen: false)
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil,
                               queue: .main) { [weak self] _ in
                self?.update(isVisible: true, isOnScreen: true)
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil,
                               queue: .main) { [weak self] _ in
                self?.update(isVisible: true, isOnScreen: true)
                self?.setActive(true)
            },
        ]
    }
    #endif

    func update(isVisible: Bool, isOnScreen: Bool) {
        #if os(macOS)
        mainWindowVisible = isVisible
        mainWindowOnScreen = isOnScreen
        applyCombinedVisibility()
        #else
        if isVisible != self.isVisible {
            self.isVisible = isVisible
        }
        if isOnScreen != self.isOnScreen {
            self.isOnScreen = isOnScreen
        }
        #endif
    }

    private func setActive(_ active: Bool) {
        if active != isActive { isActive = active }
    }
}

#if os(macOS)
extension Notification.Name {
    static let desktopWindowResizeDidStart = Notification.Name("coda.desktopWindowResizeDidStart")
    static let desktopWindowResizeDidEnd = Notification.Name("coda.desktopWindowResizeDidEnd")
    static let desktopCriticalMemoryPressure = Notification.Name("coda.desktopCriticalMemoryPressure")
}

/// Tracks programmatic window zoom/resize transitions on macOS where AppKit's
/// `inLiveResize` remains `false`, without publishing SwiftUI invalidations.
@MainActor
final class DesktopWindowResizeCoordinator {
    static let shared = DesktopWindowResizeCoordinator()

    private var zoomingWindows: Set<ObjectIdentifier> = []
    private var frozenSizes: [ObjectIdentifier: CGSize] = [:]

    func isZooming(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return zoomingWindows.contains(ObjectIdentifier(window))
    }

    /// Fixed content size held across intermediate animated zoom frames so heavy
    /// hosted SwiftUI trees lay out once instead of ~25 times during a 0.2s zoom.
    func frozenContentSize(for window: NSWindow?) -> CGSize? {
        guard let window else { return nil }
        return frozenSizes[ObjectIdentifier(window)]
    }

    func beginZoom(for window: NSWindow, frozenContentSize: CGSize? = nil) {
        let id = ObjectIdentifier(window)
        let inserted = zoomingWindows.insert(id).inserted
        if let frozenContentSize, frozenContentSize.width > 0, frozenContentSize.height > 0 {
            frozenSizes[id] = frozenContentSize
        } else {
            frozenSizes.removeValue(forKey: id)
        }
        if inserted {
            NotificationCenter.default.post(name: .desktopWindowResizeDidStart, object: window)
        }
    }

    func endZoom(for window: NSWindow) {
        let id = ObjectIdentifier(window)
        let hadFrozen = frozenSizes.removeValue(forKey: id) != nil
        let wasZooming = zoomingWindows.remove(id) != nil
        guard wasZooming || hadFrozen else { return }
        NotificationCenter.default.post(name: .desktopWindowResizeDidEnd, object: window)
    }
}

extension NSView {
    /// True during either a manual live resize drag or a programmatic titlebar zoom.
    @MainActor
    var isInDesktopWindowResize: Bool {
        inLiveResize || DesktopWindowResizeCoordinator.shared.isZooming(window)
    }
}

/// Coordinates hover hit-testing across nested `NSHostingView` layers on macOS
/// (`MainWindow` -> `DesktopSlotHost`/`PlayerSurface` -> `PageSectionView`).
/// Without this, every 120 Hz `mouseMoved` event walks the inner card/row tree
/// 3-4 times because each ancestor `NSHostingView` runs its own `HoverEventDispatcher`
/// while inner hosting views already receive `mouseMoved` directly via their own
/// `NSTrackingArea`s.
@MainActor
enum DesktopHoverDispatch {
    private static var observer: CFRunLoopObserver?
    private static var inRunLoop = true
    /// Re-entrancy depth while an inner slot `NSHostingView` is dispatching hover.
    static var hostedMouseMovedDepth = 0

    static var isDispatchingHostedHover: Bool {
        hostedMouseMovedDepth > 0
    }

    /// True while AppKit is dispatching a `mouseMoved` event outside `CFRunLoopRunSpecific`
    /// (so display-cycle cursor updates and tooltip timers still perform full hit-testing).
    static var isDispatchingOuterMouseMove: Bool {
        installIfNeeded()
        guard !inRunLoop, NSApp.currentEvent?.type == .mouseMoved else { return false }
        return true
    }

    static func installIfNeeded() {
        guard observer == nil else { return }
        let activities: CFRunLoopActivity = [.entry, .beforeTimers, .beforeSources, .beforeWaiting, .exit]
        let created = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault,
            activities.rawValue,
            true,
            CFIndex.min
        ) { _, activity in
            MainActor.assumeIsolated {
                DesktopHoverDispatch.inRunLoop = (activity != .exit)
            }
        }
        if let created {
            CFRunLoopAddObserver(CFRunLoopGetMain(), created, .commonModes)
            observer = created
        }
    }
}
#endif

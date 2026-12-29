#if os(macOS)
import AppKit
import SwiftUI

private struct DesktopFullScreenPlayerKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var isDesktopFullScreenPlayer: Bool {
        get { self[DesktopFullScreenPlayerKey.self] }
        set { self[DesktopFullScreenPlayerKey.self] = newValue }
    }
}

/// Hosts NowPlayingView in its own full-screen NSWindow (macOS Space 2),
/// mirroring Apple Music so the main browsing window stays on Space 1.
@MainActor
final class DesktopFullScreenPlayerWindowController: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = DesktopFullScreenPlayerWindowController()

    @Published private(set) var isOpen = false
    /// Installed by MainWindow so the traffic-light full-screen button and the
    /// bottom-right lyrics button share one entry point.
    var openFromMainWindow: (() -> Void)?
    private var window: NSWindow?
    private var onOpenDestination: ((Destination) -> Void)?
    private var escMonitor: Any?
    private var visibilityObservers: [NSObjectProtocol] = []
    private var restoreWindowedPlayerOnExit = true

    func enter(artworkStore: NowPlayingArtworkStore,
               colorScheme: ColorScheme,
               onOpenDestination: @escaping (Destination) -> Void) {
        self.onOpenDestination = onOpenDestination

        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            isOpen = true
            refreshFullScreenVisibility()
            return
        }

        let player = PlayerService.shared
        let initialFrame = AppDelegate.shared?.mainWindow?.frame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1280, height: 800)

        let window = NSWindow(
            contentRect: initialFrame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Coda"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.backgroundColor = .black
        window.collectionBehavior = [.fullScreenPrimary, .fullScreenAllowsTiling]
        window.delegate = self

        let content = NowPlayingView(
            onOpenDestination: { [weak self] destination in
                self?.openOnMainWindow(destination)
            },
            backgroundColorScheme: colorScheme
        )
        .environmentObject(player)
        .environmentObject(AccountStore.shared)
        .environmentObject(SettingsManager.shared)
        .environmentObject(ToastCenter.shared)
        .environmentObject(artworkStore)
        .environment(\.isDesktopFullScreenPlayer, true)
        // A raw NSWindow + NSHostingView sits outside any SwiftUI Scene, where
        // `scenePhase` defaults to `.background` and freezes karaoke lyrics,
        // the fluid background, and the scrubber unless explicitly active.
        .environment(\.scenePhase, .active)
        .tint(Theme.accent)
        .preferredColorScheme(colorScheme)
        .background(ArrowCursorOverride())
        .modifier(ToastOverlay(topPadding: 12))
        .ignoresSafeArea(.container)

        let hosting = NSHostingView(rootView: content)
        hosting.sizingOptions = []
        window.contentView = hosting

        self.window = window
        self.isOpen = true
        self.restoreWindowedPlayerOnExit = true
        observeFullScreenVisibility(of: window)
        MainWindowVisibility.shared.setFullScreenPlayerVisible(true)

        installEscapeMonitor()
        window.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async { [weak window] in
            guard let window, !window.styleMask.contains(.fullScreen) else { return }
            window.toggleFullScreen(nil)
        }
    }

    func exit(restoreWindowedPlayer: Bool = true) {
        restoreWindowedPlayerOnExit = restoreWindowedPlayer
        guard let window else { return }
        if window.styleMask.contains(.fullScreen) {
            window.toggleFullScreen(nil)
        } else {
            tearDown()
        }
    }

    private func openOnMainWindow(_ destination: Destination) {
        let callback = onOpenDestination
        exit(restoreWindowedPlayer: false)
        if let main = AppDelegate.shared?.mainWindow {
            main.makeKeyAndOrderFront(nil)
        }
        callback?(destination)
    }

    private func installEscapeMonitor() {
        removeEscapeMonitor()
        escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  event.keyCode == 53,
                  event.window === self.window else {
                return event
            }
            self.exit()
            return nil
        }
    }

    private func removeEscapeMonitor() {
        if let escMonitor {
            NSEvent.removeMonitor(escMonitor)
            self.escMonitor = nil
        }
    }

    private func observeFullScreenVisibility(of window: NSWindow) {
        removeVisibilityObservers()
        let center = NotificationCenter.default
        for name in [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification
        ] {
            visibilityObservers.append(center.addObserver(
                forName: name,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshFullScreenVisibility() }
            })
        }
    }

    private func removeVisibilityObservers() {
        for observer in visibilityObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        visibilityObservers.removeAll()
    }

    private func refreshFullScreenVisibility() {
        guard let window else {
            MainWindowVisibility.shared.setFullScreenPlayerVisible(false)
            return
        }
        let visible = window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
        MainWindowVisibility.shared.setFullScreenPlayerVisible(visible)
    }

    private func tearDown() {
        removeEscapeMonitor()
        removeVisibilityObservers()
        let shouldRestore = restoreWindowedPlayerOnExit
        restoreWindowedPlayerOnExit = true
        let closingWindow = window
        window = nil
        onOpenDestination = nil
        isOpen = false

        if shouldRestore {
            DesktopNowPlayingPresentationControl.setShowNowPlayingWithoutTransition(true)
            if let main = AppDelegate.shared?.mainWindow {
                main.contentView?.layoutSubtreeIfNeeded()
                NSApp.activate(ignoringOtherApps: true)
                main.makeKeyAndOrderFront(nil)
            }
        }
        if let closingWindow {
            closingWindow.delegate = nil
            closingWindow.orderOut(nil)
            closingWindow.contentView = nil
        }
        MainWindowVisibility.shared.setFullScreenPlayerVisible(false)
    }

    // MARK: - NSWindowDelegate

    func windowDidEnterFullScreen(_ notification: Notification) {
        // Silently release Space 1's in-window player once Space 2 has settled
        // so switching back to Space 1 reveals the browsing interface right away.
        DesktopNowPlayingPresentationControl.setShowNowPlayingWithoutTransition(false)
        refreshFullScreenVisibility()
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        tearDown()
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        // Pre-mount the windowed lyrics page without animation before macOS's
        // exit shrink lands on Space 1, so exiting full screen transitions straight
        // into the windowed lyrics view instead of closing and re-opening it.
        guard restoreWindowedPlayerOnExit else { return }
        DesktopNowPlayingPresentationControl.setShowNowPlayingWithoutTransition(true)
        AppDelegate.shared?.mainWindow?.contentView?.layoutSubtreeIfNeeded()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        tearDown()
    }

    func windowWillClose(_ notification: Notification) {
        tearDown()
    }
}
#endif

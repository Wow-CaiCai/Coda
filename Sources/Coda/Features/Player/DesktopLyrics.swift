#if os(macOS)
import AppKit
import Combine
import SwiftUI

/// LyricsX-style desktop lyrics: a borderless, transparent, screen-sized
/// window that never becomes key. Only the lyric box is hit-testable
/// (transparent regions pass clicks through); when locked, the entire window
/// ignores mouse events so clicks pass straight through to apps underneath.
@MainActor
final class DesktopLyricsController {
    static let shared = DesktopLyricsController()

    private var window: NSWindow?
    private var windowIgnoresMouse = false
    private var observers: [NSObjectProtocol] = []
    private var lockObserver: AnyCancellable?

    private init() {}

    var isVisible: Bool { window?.isVisible ?? false }

    func show() {
        let locked = SettingsManager.shared.desktopLyricsLocked
        if window == nil {
            installObservers()
            createWindow(locked: locked)
        } else {
            applyLockState(locked)
        }
        updateFrame()
        window?.orderFrontRegardless()
    }

    func hide() {
        lockObserver?.cancel()
        lockObserver = nil
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        observers.removeAll()
        tearDownWindow()
    }

    func sync(with enabled: Bool) {
        enabled ? show() : hide()
    }

    private func installObservers() {
        guard lockObserver == nil, observers.isEmpty else { return }
        lockObserver = SettingsManager.shared.$desktopLyricsLocked
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] locked in
                MainActor.assumeIsolated {
                    self?.applyLockState(locked)
                }
            }

        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.updateFrame() }
        })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.updateFrame() }
        })
    }

    private func createWindow(locked: Bool) {
        let window = KeylessWindow(
            contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true
        )
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        window.sharingType = .none // keep lyrics out of screenshots/recordings
        window.isReleasedWhenClosed = false
        // CRITICAL: Never explicitly assign `window.ignoresMouseEvents = false` on a
        // transparent full-screen NSWindow. Leaving it untouched preserves AppKit's
        // automatic alpha-based click-through (transparent pixels pass clicks through);
        // assigning `false` disables alpha pass-through and blocks clicks screen-wide.
        if locked {
            window.ignoresMouseEvents = true
        }

        let host = NSHostingView(rootView: DesktopLyricsSurface())
        host.layer?.backgroundColor = .clear
        window.contentView = host
        self.window = window
        self.windowIgnoresMouse = locked
    }

    private func tearDownWindow() {
        window?.orderOut(nil)
        window?.contentView = nil
        window = nil
        windowIgnoresMouse = false
    }

    private func applyLockState(_ locked: Bool) {
        guard let existing = window, locked != windowIgnoresMouse else { return }
        if locked {
            existing.ignoresMouseEvents = true
            windowIgnoresMouse = true
        } else {
            // Recreate the window instead of assigning `ignoresMouseEvents = false`,
            // which permanently disables AppKit's transparent-region click-through.
            tearDownWindow()
            createWindow(locked: false)
            updateFrame()
            window?.orderFrontRegardless()
        }
    }

    private func updateFrame() {
        guard let window else { return }
        let screen = window.screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }
        window.setFrame(screen.visibleFrame, display: true)
    }
}

/// A borderless window that never steals focus.
private final class KeylessWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - Content

/// Observes only lyrics & playback visibility flags so the screen-sized
/// overlay never re-evaluates on every playback progress tick.
@MainActor
private final class DesktopLyricsModel: ObservableObject {
    @Published private(set) var lyrics: ParsedLyrics?
    @Published private(set) var hasActivePlayback: Bool

    init() {
        let player = PlayerService.shared
        lyrics = player.lyrics
        hasActivePlayback = player.isPlaying || player.progress > 0
        player.$lyrics.removeDuplicates().assign(to: &$lyrics)
        Publishers.CombineLatest3(
            player.$isPlaying.removeDuplicates(),
            player.$currentTrack.map { $0 != nil }.removeDuplicates(),
            player.lyricsCursor.$activeIndex.map { $0 != nil }.removeDuplicates()
        )
        .map { isPlaying, hasTrack, _ in
            isPlaying || (hasTrack && PlayerService.shared.progress > 0)
        }
        .removeDuplicates()
        .assign(to: &$hasActivePlayback)
    }
}

/// Screen-sized transparent surface positioning the lyric box by two 0…1
/// factors (x from left, y from top), draggable with an 8pt center snap.
private struct DesktopLyricsSurface: View {
    @StateObject private var model = DesktopLyricsModel()
    @ObservedObject private var settings = SettingsManager.shared

    @AppStorage("desktopLyrics.xFactor") private var xFactor = 0.5
    @AppStorage("desktopLyrics.yFactor") private var yFactor = 0.9
    @State private var dragOffset: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            let centered = settings.desktopLyricsCentered
            let locked = settings.desktopLyricsLocked
            let effectiveX = centered ? 0.5 : xFactor
            let base = CGPoint(x: geo.size.width * effectiveX, y: geo.size.height * yFactor)
            DesktopLyricsBox(model: model)
                .position(x: base.x + (centered ? 0 : dragOffset.width),
                          y: base.y + dragOffset.height)
                .gesture(
                    // Global coordinate space: measuring the drag in the box's
                    // own (moving) space feedback-loops and flings it off screen.
                    DragGesture(coordinateSpace: .global)
                        .onChanged { value in
                            guard !locked else { return }
                            // When centred, only vertical movement matters.
                            dragOffset = centered
                                ? CGSize(width: 0, height: value.translation.height)
                                : value.translation
                        }
                        .onEnded { value in
                            guard !locked else {
                                dragOffset = .zero
                                return
                            }
                            if !centered {
                                var x = (base.x + value.translation.width) / geo.size.width
                                if abs(x - 0.5) * geo.size.width < 8 { x = 0.5 }
                                xFactor = min(max(x, 0.02), 0.98)
                            }
                            var y = (base.y + value.translation.height) / geo.size.height
                            if abs(y - 0.5) * geo.size.height < 8 { y = 0.5 }
                            yFactor = min(max(y, 0.02), 0.98)
                            dragOffset = .zero
                        }
                )
        }
        .onChange(of: settings.desktopLyricsLocked) { locked in
            if locked { dragOffset = .zero }
        }
        .environmentObject(settings)
    }
}

private struct DesktopLyricsBox: View {
    @ObservedObject var model: DesktopLyricsModel
    @ObservedObject private var lyricsCursor = PlayerService.shared.lyricsCursor
    @EnvironmentObject private var settings: SettingsManager
    @State private var isHovering = false

    private var currentLine: LyricLine? {
        guard model.hasActivePlayback,
              let lyrics = model.lyrics, !lyrics.isEmpty,
              let index = lyricsCursor.activeIndex,
              lyrics.lines.indices.contains(index) else { return nil }
        return lyrics.lines[index]
    }

    private var showsHoverControls: Bool {
        !settings.desktopLyricsLocked && isHovering
    }

    var body: some View {
        Group {
            if let line = currentLine, !line.text.isEmpty {
                VStack(spacing: 0) {
                    hoverActionBar
                        .frame(height: 30)
                        .opacity(showsHoverControls ? 1 : 0)
                        .allowsHitTesting(showsHoverControls)

                    // The box itself stays put; only the text crossfades and the
                    // capsule width eases to the new line's size.
                    VStack(spacing: 5) {
                        if settings.lyricsAnnotation == .romaji, let romaji = line.romaji {
                            Text(romaji)
                                .font(.system(size: 15, weight: .semibold, design: .rounded))
                                .foregroundStyle(.white.opacity(0.78))
                                .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
                                .contentTransition(.opacity)
                        }
                        LyricText(
                            line: line,
                            size: 26,
                            weight: .bold,
                            color: .white,
                            alignment: .center,
                            rounded: true
                        )
                        .shadow(color: .black.opacity(0.5), radius: 3, y: 1)
                        .contentTransition(.opacity)
                        if settings.showLyricsTranslation, let translation = line.translation {
                            Text(translation)
                                .font(.system(size: 16, weight: .semibold, design: .rounded))
                                .foregroundStyle(.white.opacity(0.78))
                                .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
                                .contentTransition(.opacity)
                        }
                    }
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .padding(.horizontal, 26)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(.black.opacity(0.42))
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(.white.opacity(0.1), lineWidth: 0.5)
                            )
                    )

                    // Symmetric spacer keeps the lyrics capsule centered at yFactor
                    // with zero vertical shift when the top hover bar fades in.
                    Color.clear
                        .frame(height: 30)
                        .allowsHitTesting(false)
                }
                .onHover { hovering in
                    guard !settings.desktopLyricsLocked else {
                        isHovering = false
                        return
                    }
                    withAnimation(.easeOut(duration: 0.16)) {
                        isHovering = hovering
                    }
                }
                .transition(.opacity)
            }
        }
        .onChange(of: settings.desktopLyricsLocked) { locked in
            if locked { isHovering = false }
        }
        .animation(.easeInOut(duration: 0.3), value: currentLine?.id)
        .animation(.easeInOut(duration: 0.25), value: currentLine == nil)
        .fixedSize()
    }

    private var hoverActionBar: some View {
        HStack(spacing: 6) {
            Button {
                isHovering = false
                settings.desktopLyricsLocked = true
            } label: {
                Label("锁定", systemImage: "lock")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(.white.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)
            .help("锁定桌面歌词（鼠标穿透）")

            Button {
                isHovering = false
                settings.showDesktopLyrics = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 21, height: 21)
                    .background(.white.opacity(0.14), in: Circle())
            }
            .buttonStyle(.plain)
            .help("关闭桌面歌词")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(
            Capsule()
                .fill(.black.opacity(0.56))
                .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
        )
        // Tiny alpha bridge (active only while hovered) keeps AppKit hover continuous
        // between the lyrics capsule and the lock pill on the transparent NSWindow.
        .padding(.bottom, 4)
        .background(showsHoverControls ? Color.black.opacity(0.055) : Color.clear)
    }
}

#else
import SwiftUI

@MainActor
final class DesktopLyricsController {
    static let shared = DesktopLyricsController()
    private init() {}
    var isVisible: Bool { false }
    func show() {}
    func hide() {}
    func sync(with enabled: Bool) {}
}
#endif

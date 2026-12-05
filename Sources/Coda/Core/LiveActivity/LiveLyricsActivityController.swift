#if os(iOS)
import ActivityKit
import CodaLiveActivity
import Combine
import Foundation
import UIKit

/// Which now-playing UI the Dynamic Island and lock screen show
/// (Settings ▸ 灵动岛与锁屏). Exactly one of the two appears.
enum LiveLyricsMode: String, CaseIterable, Identifiable {
    /// The system now-playing UI only; no Live Activity.
    case off
    /// Coda's lyrics Live Activity (no buttons); the system UI is hidden.
    case lyrics
    /// Coda's lyrics Live Activity with previous / play-pause / next / like
    /// buttons (iOS 17+); the system UI is hidden.
    case lyricsAndControls

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .off: String(localized: "系统播放器")
        case .lyrics: String(localized: "Coda 歌词")
        case .lyricsAndControls: String(localized: "Coda 歌词与控制按钮")
        }
    }
}

/// Drives the lyrics Live Activity (Dynamic Island + lock screen) from the
/// player's state.
///
/// Lifecycle
/// - Start: only while the app is in the foreground (ActivityKit refuses to
///   start an activity from the background), when playing a track with the
///   mode not `.off`. Checked on play, on becoming active and on setting changes.
/// - Update: when the lyric line, track, play state, like state, artwork or a
///   setting changes — not per frame. Progress between updates is animated by
///   the widget's timer views from the dates in the state. Updates are
///   coalesced (`scheduleUpdate`) and identical states are skipped.
/// - End: when playback has no track any more, the mode is turned off, or
///   the app terminates. Activities left over from a previous run are ended
///   at attach. If the user swipes the activity away it is dropped and comes
///   back the next time the app is opened while playing.
///
/// Background updates work because the app keeps running while audio plays
/// (UIBackgroundModes audio).
@MainActor
public final class LiveLyricsActivityController {
    public static let shared = LiveLyricsActivityController()

    /// An instrumental gap at least this long (seconds) shows the interlude
    /// countdown instead of keeping the finished line on screen.
    private static let interludeThreshold: TimeInterval = 6
    /// Max characters per text field, to stay inside ActivityKit's 4 KB cap.
    private static let maxTextLength = 60
    /// Encoded-state budget in bytes (the hard cap is 4096 incl. overhead).
    private static let stateByteBudget = 3600

    private weak var player: PlayerService?
    private var cancellables: Set<AnyCancellable> = []
    /// The running `Activity<CodaLyricsActivityAttributes>`, type-erased so
    /// the stored property needs no availability annotation (iOS 16.0 target).
    private var activityBox: AnyObject?
    /// Last state pushed, to skip no-op updates. Type-erased for the same
    /// reason as `activityBox`: the ContentState type needs iOS 16.1, and a
    /// stored property cannot carry an availability annotation.
    private var lastState: AnyHashable?
    /// Pending coalesced update; non-nil means one is already scheduled.
    private var pendingUpdate: Task<Void, Never>?
    /// Fires an update when the current line ends and an interlude begins
    /// (no lyric-line change happens at that moment to trigger one).
    private var interludeTask: Task<Void, Never>?
    /// Loads the artwork thumbnail and tint for the current track.
    private var artworkTask: Task<Void, Never>?
    /// Watches the activity for being dismissed / ended by the system or user.
    private var stateWatchTask: Task<Void, Never>?
    /// Track whose artwork `artworkData` / `tint` belong to.
    private var artworkTrackID: Int?
    /// JPEG thumbnail of the current track's artwork (≈64 px).
    private var artworkData: Data?
    /// Dominant artwork color, 0xRRGGBB.
    private var tint: UInt32?

    private init() {}

    /// Whether Coda's lyrics Live Activity takes the place of the system
    /// now-playing UI (Dynamic Island pill, lock-screen and Control Center card).
    ///
    /// With both present iOS shows two lock-screen cards with the same song and
    /// squeezes the island into two minimal dots, so only one may appear. When
    /// this is true PlayerService makes the audio session mixable, which is
    /// the only way to keep iOS from treating Coda as the Now Playing app.
    /// False on iOS 16.0 and when the user disabled Live Activities for Coda,
    /// so there is always one of the two.
    static var replacesSystemNowPlaying: Bool {
        guard SettingsManager.shared.liveLyricsMode != .off else { return false }
        guard #available(iOS 16.1, *) else { return false }
        return ActivityAuthorizationInfo().areActivitiesEnabled
    }

    // MARK: - Wiring

    /// Subscribes to the player and settings. Called once from PlayerService.init.
    func attach(to player: PlayerService) {
        self.player = player
        cancellables.removeAll()
        guard #available(iOS 16.1, *) else { return }
        endStaleActivities()

        // @Published fires in willSet, so every sink only schedules an
        // asynchronous rebuild that reads the settled values.
        player.$currentTrack
            .removeDuplicates { $0?.id == $1?.id }
            .sink { [weak self] track in
                // Use the emitted value: the property itself is not set yet.
                self?.reloadArtwork(for: track)
                self?.scheduleUpdate()
            }
            .store(in: &cancellables)
        player.$isPlaying
            .removeDuplicates()
            .sink { [weak self] _ in self?.scheduleUpdate() }
            .store(in: &cancellables)
        player.$lyrics
            .sink { [weak self] _ in self?.scheduleUpdate() }
            .store(in: &cancellables)
        player.lyricsCursor.$activeIndex
            .removeDuplicates()
            .sink { [weak self] _ in self?.scheduleUpdate() }
            .store(in: &cancellables)
        // Seeks and lyric-timing changes move the line dates without
        // necessarily changing the active index.
        player.lyricsCursor.$seekRevision
            .sink { [weak self] _ in self?.scheduleUpdate() }
            .store(in: &cancellables)
        AccountStore.shared.$likedTrackIDs
            .sink { [weak self] _ in self?.scheduleUpdate() }
            .store(in: &cancellables)
        SettingsManager.shared.$liveLyricsMode
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleUpdate() }
            .store(in: &cancellables)
        SettingsManager.shared.$liveLyricsTranslation
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleUpdate() }
            .store(in: &cancellables)

        // The only moment an activity can be (re)started is in the foreground.
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.scheduleUpdate() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)
            .sink { [weak self] _ in self?.endActivity() }
            .store(in: &cancellables)
    }

    /// Entry point for the Live Activity buttons (LiveLyricsControlIntent,
    /// running in the app process). Hops to the main actor.
    public nonisolated static func perform(rawCommand: String) async {
        await MainActor.run {
            shared.handle(rawCommand: rawCommand)
        }
    }

    private func handle(rawCommand: String) {
        guard let player, let command = LiveLyricsCommand(rawValue: rawCommand) else { return }
        switch command {
        case .playPause:
            player.togglePlayPause()
        case .next:
            player.next()
        case .previous:
            player.previous()
        case .like:
            guard let track = player.currentTrack else { return }
            Task { @MainActor in
                await AccountStore.shared.toggleLike(trackID: track.id)
                // Keep the Control Center / CarPlay like button in step too.
                NowPlayingManager.shared.refreshLikeState()
            }
        }
        scheduleUpdate()
    }

    // MARK: - Update loop

    /// Coalesces bursts of changes (a track change publishes several
    /// properties at once) into one rebuild ~150 ms later.
    private func scheduleUpdate() {
        guard pendingUpdate == nil else { return }
        pendingUpdate = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self else { return }
            self.pendingUpdate = nil
            if #available(iOS 16.1, *) { self.apply() }
        }
    }

    @available(iOS 16.1, *)
    private var activity: Activity<CodaLyricsActivityAttributes>? {
        get { activityBox as? Activity<CodaLyricsActivityAttributes> }
        set { activityBox = newValue }
    }

    /// Reconciles the activity with the current player state: start, update or end.
    @available(iOS 16.1, *)
    private func apply() {
        let mode = SettingsManager.shared.liveLyricsMode
        guard mode != .off, let state = buildState(mode: mode) else {
            endActivity()
            return
        }
        if let activity {
            guard AnyHashable(state) != lastState else { return }
            lastState = AnyHashable(state)
            Task {
                if #available(iOS 16.2, *) {
                    await activity.update(ActivityContent(state: state, staleDate: nil))
                } else {
                    await activity.update(using: state)
                }
            }
        } else {
            startActivity(with: state)
        }
    }

    @available(iOS 16.1, *)
    private func startActivity(with state: CodaLyricsActivityAttributes.ContentState) {
        // Start only for actual playback, only in the foreground, and only
        // when the user has not disabled Live Activities for Coda.
        guard state.isPlaying,
              UIApplication.shared.applicationState != .background,
              ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        do {
            let started: Activity<CodaLyricsActivityAttributes>
            if #available(iOS 16.2, *) {
                started = try Activity.request(attributes: CodaLyricsActivityAttributes(),
                                               content: ActivityContent(state: state, staleDate: nil),
                                               pushType: nil)
            } else {
                started = try Activity.request(attributes: CodaLyricsActivityAttributes(),
                                               contentState: state, pushType: nil)
            }
            activity = started
            lastState = AnyHashable(state)
            watch(started)
        } catch {
            print("Live Activity request failed: \(error)")
        }
    }

    /// Drops our reference when the user swipes the activity away or the
    /// system ends it, so the next foreground visit can start a new one.
    @available(iOS 16.1, *)
    private func watch(_ activity: Activity<CodaLyricsActivityAttributes>) {
        stateWatchTask?.cancel()
        stateWatchTask = Task { @MainActor [weak self] in
            for await state in activity.activityStateUpdates {
                guard state == .dismissed || state == .ended else { continue }
                guard let self, self.activity?.id == activity.id else { return }
                self.activity = nil
                self.lastState = nil
                return
            }
        }
    }

    private func endActivity() {
        interludeTask?.cancel()
        interludeTask = nil
        guard #available(iOS 16.1, *) else { return }
        guard let activity else { return }
        self.activity = nil
        lastState = nil
        stateWatchTask?.cancel()
        Task {
            if #available(iOS 16.2, *) {
                await activity.end(nil, dismissalPolicy: .immediate)
            } else {
                await activity.end(dismissalPolicy: .immediate)
            }
        }
    }

    /// Activities survive an app kill; the previous run's one can no longer
    /// be driven, so end it at launch.
    @available(iOS 16.1, *)
    private func endStaleActivities() {
        for stale in Activity<CodaLyricsActivityAttributes>.activities {
            Task {
                if #available(iOS 16.2, *) {
                    await stale.end(nil, dismissalPolicy: .immediate)
                } else {
                    await stale.end(dismissalPolicy: .immediate)
                }
            }
        }
    }

    // MARK: - State

    /// Builds the widget state from the player. Lyric times are converted to
    /// wall-clock dates at playback rate 1, so the widget's timer views keep
    /// moving correctly until the next update. Returns nil without a track.
    @available(iOS 16.1, *)
    private func buildState(mode: LiveLyricsMode) -> CodaLyricsActivityAttributes.ContentState? {
        guard let player, let track = player.currentTrack else { return nil }
        let now = Date()
        let playing = player.isPlaying
        // Lyric clock time (media time + the user's per-song lyric offset).
        let lyricTime = player.lyricsCursor.playbackTime
        let mediaTime = max(lyricTime - player.lyricsTimeOffset, 0)
        let duration = player.duration > 0 ? player.duration : max(mediaTime, 1)
        let date = { (time: TimeInterval) in now.addingTimeInterval(time - lyricTime) }

        var line: String?
        var translation: String?
        var nextLine: String?
        var voice = 0
        var lineStart: Date?
        var lineEnd: Date?
        var interludeEnd: Date?
        var lineFraction = 0.0

        interludeTask?.cancel()
        interludeTask = nil
        let lines = player.lyrics?.synchronizedLines ?? []
        if let index = player.lyricsCursor.activeIndex, lines.indices.contains(index) {
            let current = lines[index]
            let next = lines.indices.contains(index + 1) ? lines[index + 1] : nil
            let start = current.time
            // A line without authored duration lasts until the next one.
            let end = current.duration.map { start + $0 } ?? next?.time ?? (start + 5)
            if let next, next.time - end >= Self.interludeThreshold, lyricTime >= end {
                // Long instrumental gap after a finished line.
                interludeEnd = date(next.time)
                nextLine = Self.clip(next.text)
            } else {
                line = Self.clip(current.text)
                if SettingsManager.shared.liveLyricsTranslation,
                   let text = current.translation, !text.isEmpty {
                    translation = Self.clip(text)
                }
                nextLine = next.map { Self.clip($0.text) }
                voice = Self.voice(of: current)
                lineStart = date(start)
                lineEnd = date(max(end, start + 0.5))
                lineFraction = min(max((lyricTime - start) / max(end - start, 0.5), 0), 1)
                // Schedule a refresh for when this line ends and a gap begins.
                if playing, let next, next.time - end >= Self.interludeThreshold, end > lyricTime {
                    scheduleInterlude(after: end - lyricTime)
                }
            }
        } else if let first = lines.first, first.time - lyricTime >= Self.interludeThreshold * 0.5 {
            // Intro before the first line.
            interludeEnd = date(first.time)
            nextLine = Self.clip(first.text)
        }

        let state = CodaLyricsActivityAttributes.ContentState(
            title: Self.clip(track.name),
            artist: Self.clip(track.artistNames),
            line: line,
            translation: translation,
            nextLine: nextLine,
            voice: voice,
            lineStart: lineStart,
            lineEnd: lineEnd,
            interludeEnd: interludeEnd,
            songStart: now.addingTimeInterval(-mediaTime),
            songEnd: now.addingTimeInterval(duration - mediaTime),
            isPlaying: playing,
            songFraction: min(max(mediaTime / duration, 0), 1),
            lineFraction: lineFraction,
            isLiked: AccountStore.shared.isLiked(track.id),
            showsControls: mode == .lyricsAndControls,
            artwork: artworkTrackID == track.id ? artworkData : nil,
            tint: artworkTrackID == track.id ? tint : nil
        )
        return Self.fitted(state)
    }

    /// Re-runs the update when the current line ends, so the interlude
    /// countdown replaces the finished line on time.
    private func scheduleInterlude(after seconds: TimeInterval) {
        interludeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds + 0.05))
            guard !Task.isCancelled else { return }
            self?.scheduleUpdate()
        }
    }

    /// Duet coloring: 1 for a singer drawn on the opposite side (second
    /// voice), 2 for a group line, 0 for the main / unspecified voice.
    private static func voice(of line: TimedLyricLine) -> Int {
        guard let agent = line.agent else { return 0 }
        if agent.kind == .group { return 2 }
        return agent.alignment == .flipped ? 1 : 0
    }

    /// Trims whitespace and caps the length (ActivityKit's 4 KB budget).
    private static func clip(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > maxTextLength ? String(trimmed.prefix(maxTextLength - 1)) + "…" : trimmed
    }

    /// Keeps the encoded state under budget: drop the artwork first, then the
    /// next line and translation.
    @available(iOS 16.1, *)
    private static func fitted(
        _ state: CodaLyricsActivityAttributes.ContentState
    ) -> CodaLyricsActivityAttributes.ContentState {
        var state = state
        let encoder = JSONEncoder()
        func size() -> Int { (try? encoder.encode(state).count) ?? Int.max }
        if size() > stateByteBudget { state.artwork = nil }
        if size() > stateByteBudget { state.nextLine = nil }
        if size() > stateByteBudget { state.translation = nil }
        return state
    }

    // MARK: - Artwork

    /// Loads a small thumbnail and the dominant color for `track`, then pushes
    /// an update. Cleared immediately so the previous song's art never shows
    /// next to the new title.
    ///
    /// The track comes from the `$currentTrack` publisher value, not from
    /// `player.currentTrack`: @Published emits in willSet, so reading the
    /// property inside the sink still returned the previous track and the
    /// artwork never matched the song being shown.
    private func reloadArtwork(for track: Track?) {
        artworkTask?.cancel()
        artworkData = nil
        tint = nil
        artworkTrackID = track?.id
        guard let track,
              let url = track.album.picUrl?.resizedImageURL(200) else { return }
        artworkTask = Task { @MainActor [weak self] in
            guard let image = await ImageCache.shared.image(for: url),
                  !Task.isCancelled, let self, self.artworkTrackID == track.id else { return }
            self.artworkData = Self.thumbnail(of: image)
            self.tint = Self.averageColor(of: image)
            self.scheduleUpdate()
        }
    }

    /// A ≈64 px JPEG, stepping quality / size down to stay under ~1.5 KB.
    private static func thumbnail(of image: UIImage) -> Data? {
        for (side, quality) in [(64.0, 0.6), (56.0, 0.45), (48.0, 0.35)] {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let size = CGSize(width: side, height: side)
            let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero, size: size))
            }
            if let data = resized.jpegData(compressionQuality: quality), data.count <= 1500 {
                return data
            }
        }
        return nil
    }

    /// Average color of the artwork (drawn into a 1×1 bitmap), as 0xRRGGBB.
    private static func averageColor(of image: UIImage) -> UInt32? {
        guard let cgImage = image.cgImage else { return nil }
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return UInt32(pixel[0]) << 16 | UInt32(pixel[1]) << 8 | UInt32(pixel[2])
    }
}
#endif

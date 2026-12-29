#if os(iOS)
import AVFoundation
import UIKit
#endif
import Combine
import Foundation
import MediaPlayer

/// System Now Playing integration: media keys, Control Center, lock-screen metadata.
@MainActor
final class NowPlayingManager {
    static let shared = NowPlayingManager()

    private weak var player: PlayerService?
    private var artworkTask: Task<Void, Never>?
    #if os(iOS)
    private var animatedArtworkTask: Task<Void, Never>?
    #endif
    private var playbackStateCancellables: Set<AnyCancellable> = []
    private var info: [String: Any] = [:]
    private var elapsedAnchor: (elapsed: TimeInterval, rate: Double, uptime: TimeInterval)?
    #if os(iOS)
    private var baseTitle: String = ""
    private var baseArtist: String = ""
    private var baseAlbum: String = ""
    private var appliedLyricLine: String?
    #endif

    private init() {}

    func attach(to player: PlayerService) {
        self.player = player
        playbackStateCancellables.removeAll()
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote play playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if !player.isPlaying { player.togglePlayPause() }
            return .success
        }
        center.pauseCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote pause playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if player.isPlaying { player.togglePlayPause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote togglePlayPause playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            player.togglePlayPause()
            return .success
        }
        center.nextTrackCommand.addTarget { [weak player] _ in
            player?.next()
            return .success
        }
        center.previousTrackCommand.addTarget { [weak player] _ in
            player?.previous()
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak player] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            player?.seek(to: event.positionTime)
            return .success
        }

        // Like feedback (Control Center long-press / CarPlay; isActive = hearted)
        center.likeCommand.isEnabled = true
        center.likeCommand.localizedTitle = String(localized: "喜欢")
        center.likeCommand.localizedShortTitle = String(localized: "喜欢")
        center.likeCommand.addTarget { [weak player] _ in
            guard let track = player?.currentTrack else { return .noActionableNowPlayingItem }
            Task { @MainActor in
                await AccountStore.shared.toggleLike(trackID: track.id)
                NowPlayingManager.shared.refreshLikeState()
            }
            return .success
        }

        // NB: we deliberately do NOT register skipForward/skipBackward (±15s).
        // Enabling those commands makes iOS show "back 15s / forward 15s" on the
        // lock screen and Dynamic Island *instead of* previous/next track — a
        // podcast-style layout that's wrong for a music player and hid the
        // skip-track buttons (#83, #87). Previous/next above stay the system
        // media buttons everywhere, including CarPlay.

        // Shuffle / Repeat — backs the shuffle and repeat buttons on the CarPlay Now Playing screen.
        center.changeShuffleModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeShuffleModeCommandEvent else { return .commandFailed }
            let wantOn = event.shuffleType != .off
            if player.shuffleEnabled != wantOn { player.toggleShuffle() }
            return .success
        }
        center.changeRepeatModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeRepeatModeCommandEvent else { return .commandFailed }
            // MPRepeatType: .off / .one / .all → RepeatMode: .off / .one / .all
            let target: RepeatMode? = switch event.repeatType {
                case .off:  .off
                case .one:  .one
                case .all:  .all
                default:    nil
            }
            if let target, player.repeatMode != target { player.repeatMode = target }
            return .success
        }

        #if os(macOS)
        // Shuffle is one of the queue orders on macOS (`shuffleEnabled` is
        // derived), so observe the order and map it back to on/off.
        player.$queueOrder
            .map { $0 == .shuffled }
            .removeDuplicates()
            .sink { enabled in
                center.changeShuffleModeCommand.currentShuffleType = enabled ? .items : .off
            }
            .store(in: &playbackStateCancellables)
        #else
        player.$shuffleEnabled
            .removeDuplicates()
            .sink { enabled in
                center.changeShuffleModeCommand.currentShuffleType = enabled ? .items : .off
            }
            .store(in: &playbackStateCancellables)
        #endif

        player.$repeatMode
            .removeDuplicates()
            .sink { mode in
                center.changeRepeatModeCommand.currentRepeatType = switch mode {
                case .off: .off
                case .one: .one
                case .all: .all
                }
            }
            .store(in: &playbackStateCancellables)

        #if os(iOS)
        Publishers.CombineLatest3(
            player.lyricsCursor.$activeIndex.removeDuplicates(),
            player.$lyrics,
            SettingsManager.shared.$showLockScreenLyrics.removeDuplicates()
        )
        .sink { [weak self] activeIndex, lyrics, enabled in
            self?.refreshLockScreenLyric(activeIndex: activeIndex, lyrics: lyrics, enabled: enabled)
        }
        .store(in: &playbackStateCancellables)
        #endif
    }

    /// Reflects the current track's hearted state on the like command.
    func refreshLikeState() {
        guard let track = player?.currentTrack else {
            MPRemoteCommandCenter.shared().likeCommand.isActive = false
            return
        }
        MPRemoteCommandCenter.shared().likeCommand.isActive =
            AccountStore.shared.isLiked(track.id)
    }

    func updateMetadata(for track: Track, duration: TimeInterval) {
        #if os(iOS)
        baseTitle = track.name
        baseArtist = track.artistNames
        baseAlbum = track.album.name
        appliedLyricLine = nil
        #endif
        let isPlaying = player?.isPlaying ?? false
        let rate = isPlaying ? 1.0 : 0.0
        let elapsed = player?.livePlaybackTime ?? 0.0
        info = [
            MPMediaItemPropertyTitle: track.name,
            MPMediaItemPropertyArtist: track.artistNames,
            MPMediaItemPropertyAlbumTitle: track.album.name,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: rate,
            // Declare the session as audio so system surfaces treat it as a
            // complete now-playing app (best-effort hardening for #36/#40).
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        #if os(iOS)
        if let line = lockScreenLyricLine(
            activeIndex: player?.lyricsCursor.activeIndex,
            lyrics: player?.lyrics,
            enabled: SettingsManager.shared.showLockScreenLyrics
        ) {
            appliedLyricLine = line
            applyLockScreenLyricFields(line)
        }
        #endif
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
        elapsedAnchor = (elapsed, rate, ProcessInfo.processInfo.systemUptime)
        refreshLikeState()

        artworkTask?.cancel()
        #if os(iOS)
        animatedArtworkTask?.cancel()
        animatedArtworkTask = nil
        if #available(iOS 26.0, *), SettingsManager.shared.motionCoverEnabled {
            startAnimatedArtworkTask(for: track)
        }
        #endif
        // 1024px: the lock screen's tap-to-fullscreen artwork presentation
        // needs high-resolution art to engage.
        guard let url = track.album.picUrl?.resizedImageURL(1024) else { return }
        artworkTask = Task { [weak self] in
            let apply: ImageCache.CachedImageHandler = { [weak self] image in
                guard let self, !Task.isCancelled else { return }
                let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                self.info[MPMediaItemPropertyArtwork] = artwork
                self.publishInfoWithFreshElapsed()
            }
            if let image = await ImageCache.shared.image(for: url, onCachedImage: apply) {
                apply(image)
            }
        }
    }

    func updateElapsed(_ elapsed: TimeInterval, rate: Double) {
        let now = ProcessInfo.processInfo.systemUptime
        if let anchor = elapsedAnchor, anchor.rate == rate {
            let projected = anchor.elapsed + max(0, now - anchor.uptime) * anchor.rate
            if abs(projected - elapsed) < 0.85 {
                return
            }
        }
        elapsedAnchor = (elapsed, rate, now)
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = rate > 0 ? .playing : .paused
    }

    private func publishInfoWithFreshElapsed() {
        if let player {
            let elapsed = player.livePlaybackTime
            let rate = player.isPlaying ? (elapsedAnchor?.rate ?? 1.0) : 0.0
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
            info[MPNowPlayingInfoPropertyPlaybackRate] = rate
            elapsedAnchor = (elapsed, rate, ProcessInfo.processInfo.systemUptime)
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    func clear() {
        artworkTask?.cancel()
        artworkTask = nil
        #if os(iOS)
        animatedArtworkTask?.cancel()
        animatedArtworkTask = nil
        baseTitle = ""
        baseArtist = ""
        baseAlbum = ""
        appliedLyricLine = nil
        #endif
        info = [:]
        elapsedAnchor = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        MPRemoteCommandCenter.shared().likeCommand.isActive = false
    }

    #if os(iOS)
    private func lockScreenLyricLine(activeIndex: Int?, lyrics: ParsedLyrics?, enabled: Bool) -> String? {
        guard enabled,
              let lines = lyrics?.lines,
              let index = activeIndex,
              lines.indices.contains(index) else {
            return nil
        }
        let text = lines[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private func applyLockScreenLyricFields(_ line: String?) {
        if let line {
            info[MPMediaItemPropertyTitle] = line
            info[MPMediaItemPropertyArtist] = baseArtist.isEmpty ? baseTitle : "\(baseTitle) — \(baseArtist)"
            info.removeValue(forKey: MPMediaItemPropertyAlbumTitle)
        } else {
            info[MPMediaItemPropertyTitle] = baseTitle
            info[MPMediaItemPropertyArtist] = baseArtist
            info[MPMediaItemPropertyAlbumTitle] = baseAlbum
        }
    }

    private func refreshLockScreenLyric(activeIndex: Int?, lyrics: ParsedLyrics?, enabled: Bool) {
        guard !info.isEmpty, let player else { return }
        let line = lockScreenLyricLine(activeIndex: activeIndex, lyrics: lyrics, enabled: enabled)
        guard line != appliedLyricLine else { return }
        appliedLyricLine = line
        applyLockScreenLyricFields(line)
        // Keep elapsed time fresh so reassigning nowPlayingInfo never jumps the lock-screen scrubber.
        publishInfoWithFreshElapsed()
    }

    @available(iOS 26.0, *)
    private func startAnimatedArtworkTask(for track: Track) {
        let supportedKeys = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
        guard supportedKeys.contains(MPNowPlayingInfoProperty3x4AnimatedArtwork)
                || supportedKeys.contains(MPNowPlayingInfoProperty1x1AnimatedArtwork) else {
            return
        }

        let cached = MotionCoverStore.shared.cached(for: track)
        animatedArtworkTask = Task { [weak self] in
            if cached == nil {
                // Skipping through songs should not trigger Apple Music lookups for each track.
                do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            }
            guard let videoURL = await MotionCoverStore.shared.video(for: track),
                  !Task.isCancelled else { return }

            let asset = AVURLAsset(url: videoURL)
            guard let videoTrack = try? await asset.loadTracks(withMediaType: .video).first,
                  !Task.isCancelled else { return }
            let naturalSize = (try? await videoTrack.load(.naturalSize)) ?? .zero
            let transform = (try? await videoTrack.load(.preferredTransform)) ?? .identity
            let transformed = naturalSize.applying(transform)
            let width = abs(transformed.width)
            let height = abs(transformed.height)
            guard width > 0, height > 0 else { return }

            let isTall = height > width * 1.15
            let key = isTall ? MPNowPlayingInfoProperty3x4AnimatedArtwork : MPNowPlayingInfoProperty1x1AnimatedArtwork
            guard supportedKeys.contains(key) else { return }

            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            let previewCGImage = try? await generator.image(at: .zero).image
            guard !Task.isCancelled else { return }
            let previewImage = previewCGImage.map { UIImage(cgImage: $0) }

            let artworkID = "\(track.album.id)-\(videoURL.lastPathComponent)"
            let animatedArtwork = MPMediaItemAnimatedArtwork(
                artworkID: artworkID,
                previewImageRequestHandler: { _, completion in
                    completion(previewImage)
                },
                videoAssetFileURLRequestHandler: { _, completion in
                    completion(FileManager.default.fileExists(atPath: videoURL.path) ? videoURL : nil)
                }
            )

            guard let self, !Task.isCancelled else { return }
            self.info[key] = animatedArtwork
            self.publishInfoWithFreshElapsed()
        }
    }
    #endif
}

#if os(iOS)
import Foundation

/// Lightweight value type exposed to the `CodaIOS` app target for `AppIntents`
/// playlist selection without leaking internal `CodaCore` models.
public struct ShortcutPlaylistSummary: Sendable, Equatable, Hashable {
    public let id: String
    public let playlistID: Int
    public let providerRawValue: String
    public let providerName: String
    public let name: String

    public init(playlistID: Int, providerRawValue: String, providerName: String, name: String) {
        self.id = "\(providerRawValue):\(playlistID)"
        self.playlistID = playlistID
        self.providerRawValue = providerRawValue
        self.providerName = providerName
        self.name = name
    }
}

/// Shared headless playback engine used by both SiriKit (`PlayMediaIntentHandler`)
/// and Shortcuts (`AppIntents`) so every background action works reliably even
/// after a cold start without creating any foreground UI.
@MainActor
public final class BackgroundPlaybackCoordinator {
    public static let shared = BackgroundPlaybackCoordinator()

    private init() {}

    /// Restores plugin registrations and saved platform sessions without
    /// blocking on full remote library refreshes.
    public func prepareHeadlessCredentialsIfNeeded() async {
        await DownloadManager.shared.start()
        if !AccountStore.shared.isBootstrapped {
            await PluginManager.shared.bootstrap()
            MusicAccountManager.shared.restoreInactiveSessions()
        }
    }

    @discardableResult
    public func resumeLastSession() async -> Bool {
        await prepareHeadlessCredentialsIfNeeded()
        return PlayerService.shared.resumeRestoredSessionForBackgroundIntent()
    }

    /// Toggles playback; if the app was cold-started with a restored session,
    /// activates the audio session and resumes from the saved position.
    public func togglePlayPause() async -> (isPlaying: Bool, trackName: String)? {
        await prepareHeadlessCredentialsIfNeeded()
        let player = PlayerService.shared
        guard let track = player.currentTrack else { return nil }
        if player.isPlaying {
            player.pause()
            return (false, track.name)
        } else {
            let started = player.resumeRestoredSessionForBackgroundIntent()
            return started ? (true, track.name) : nil
        }
    }

    public func nextTrack() async -> String? {
        await prepareHeadlessCredentialsIfNeeded()
        let player = PlayerService.shared
        guard player.currentTrack != nil else { return nil }
        player.activateAudioSessionForBackgroundIntent()
        player.next()
        return player.currentTrack?.name
    }

    public func previousTrack() async -> String? {
        await prepareHeadlessCredentialsIfNeeded()
        let player = PlayerService.shared
        guard player.currentTrack != nil else { return nil }
        player.activateAudioSessionForBackgroundIntent()
        player.previous()
        return player.currentTrack?.name
    }

    /// Plays the all-platform aggregated 「我喜欢的音乐」 queue, preferring
    /// local `PlaylistSnapshotStore` snapshots for instant cold-start playback.
    public func playAggregatedLikedSongs() async -> Int {
        let player = PlayerService.shared
        player.activateAudioSessionForBackgroundIntent()
        await prepareHeadlessCredentialsIfNeeded()

        let tracks = await resolveAggregatedFavoritesTracks()
        guard !tracks.isEmpty else { return 0 }
        player.play(tracks: tracks, source: .likedSongs)
        RecentCollectionHistory.shared.recordLikedSongs(trackCount: tracks.count)
        return tracks.count
    }

    public func playDailySongs() async -> Int {
        let player = PlayerService.shared
        player.activateAudioSessionForBackgroundIntent()
        await prepareHeadlessCredentialsIfNeeded()

        guard let resolved = try? await player.resolve(.daily), !resolved.tracks.isEmpty else {
            return 0
        }
        player.play(tracks: resolved.tracks, source: resolved.source, context: .daily)
        return resolved.tracks.count
    }

    public func startPersonalFM() async -> Bool {
        let player = PlayerService.shared
        player.activateAudioSessionForBackgroundIntent()
        await prepareHeadlessCredentialsIfNeeded()
        player.startFM()
        return true
    }

    public func toggleLikeCurrentTrack() async -> (trackName: String, isNowLiked: Bool)? {
        await prepareHeadlessCredentialsIfNeeded()
        guard let track = PlayerService.shared.currentTrack else { return nil }
        let account = AccountStore.shared
        let trackProvider = account.provider(for: track)
        guard trackProvider.supportsFavoriteChanges else { return nil }
        await account.toggleLike(trackID: track.id)
        return (track.name, account.isLiked(track.id))
    }

    public func playPlaylist(providerRawValue: String?, playlistID: Int, name: String?) async -> Int {
        let player = PlayerService.shared
        player.activateAudioSessionForBackgroundIntent()
        await prepareHeadlessCredentialsIfNeeded()

        let providerHint = providerRawValue.flatMap(MusicProvider.init(rawValue:))
        let resolvedProvider = providerHint
            ?? RecentCollectionHistory.shared.items.first(where: { $0.kind == .playlist && $0.itemID == playlistID })?.provider
            ?? PlatformCatalogStore.shared.provider(ofID: playlistID)
            ?? AccountStore.shared.provider
        let playlistName = name
            ?? RecentCollectionHistory.shared.items.first(where: { $0.kind == .playlist && $0.itemID == playlistID })?.name
            ?? AccountStore.shared.userPlaylists.first(where: { $0.id == playlistID })?.name
            ?? String(localized: "歌单")

        let tracks = await resolvePlaylistTracks(provider: resolvedProvider, playlistID: playlistID, name: playlistName)
        guard !tracks.isEmpty else { return 0 }
        player.play(
            tracks: tracks,
            source: .playlist(playlistID),
            context: .playlist(id: playlistID, name: playlistName)
        )
        return tracks.count
    }

    /// Returns playlists from recent history + all loaded user libraries for Shortcuts pickers.
    public func availablePlaylists(matching query: String? = nil) async -> [ShortcutPlaylistSummary] {
        await prepareHeadlessCredentialsIfNeeded()
        var results: [ShortcutPlaylistSummary] = []
        var seen: Set<String> = []

        func append(_ item: ShortcutPlaylistSummary) {
            if seen.insert(item.id).inserted {
                results.append(item)
            }
        }

        // 1. Recently played playlists first
        for recent in RecentCollectionHistory.shared.items where recent.kind == .playlist {
            append(ShortcutPlaylistSummary(
                playlistID: recent.itemID,
                providerRawValue: recent.provider.rawValue,
                providerName: recent.provider.name,
                name: recent.name
            ))
        }

        // 2. Primary account playlists
        let primaryProvider = AccountStore.shared.provider
        for playlist in AccountStore.shared.userPlaylists where !playlist.isLikedSongsList {
            append(ShortcutPlaylistSummary(
                playlistID: playlist.id,
                providerRawValue: primaryProvider.rawValue,
                providerName: primaryProvider.name,
                name: playlist.name
            ))
        }

        // 3. Secondary enabled platforms
        for provider in AggregateMode.shared.providers where provider != primaryProvider {
            for playlist in AggregateMode.shared.playlists(of: provider) where !playlist.isLikedSongsList {
                append(ShortcutPlaylistSummary(
                    playlistID: playlist.id,
                    providerRawValue: provider.rawValue,
                    providerName: provider.name,
                    name: playlist.name
                ))
            }
        }

        let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return results }
        return results.filter {
            $0.name.localizedStandardContains(trimmed) || $0.providerName.localizedStandardContains(trimmed)
        }
    }

    // MARK: - Internal resolution helpers

    private func resolveAggregatedFavoritesTracks() async -> [Track] {
        var targets: [(provider: MusicProvider, playlistID: Int, scope: String)] = []
        let account = AccountStore.shared
        let mode = AggregateMode.shared

        for provider in mode.providers {
            guard let liked = mode.likedPlaylist(of: provider) else { continue }
            let scope: String
            if provider == account.provider, let active = account.offlineScope {
                scope = active
            } else if let uid = mode.userID(of: provider) {
                scope = "\(provider.rawValue):\(uid)"
            } else {
                continue
            }
            targets.append((provider, liked.id, scope))
        }

        if targets.isEmpty, let saved = MediaSuggestionFavoritesIndex.load() {
            for entry in saved.entries {
                guard let provider = entry.provider, mode.isEnabled(provider) else { continue }
                targets.append((provider, entry.playlistID, entry.scope))
            }
        }

        if targets.isEmpty, let liked = account.likedSongsPlaylist, let scope = account.offlineScope {
            targets.append((account.provider, liked.id, scope))
        }

        guard !targets.isEmpty else { return [] }

        var orderedLists: [[Track]] = Array(repeating: [], count: targets.count)
        await withTaskGroup(of: (Int, [Track]).self) { group in
            for (idx, target) in targets.enumerated() {
                group.addTask {
                    if let snapshot = await PlaylistSnapshotStore.shared.load(id: target.playlistID, scope: target.scope),
                       !snapshot.detail.tracks.isEmpty {
                        return (idx, snapshot.detail.tracks)
                    }
                    return (idx, [])
                }
            }
            for await (idx, tracks) in group {
                orderedLists[idx] = tracks
            }
        }

        let localMerged = LikedSongsView.merge(orderedLists.filter { !$0.isEmpty })
        if !localMerged.isEmpty {
            return localMerged
        }

        await withTaskGroup(of: (Int, [Track]).self) { group in
            for (idx, target) in targets.enumerated() {
                group.addTask { @MainActor in
                    let resolved = try? await MusicProviderContext.scope(target.provider) {
                        try await PlayerService.shared.resolve(.playlist(id: target.playlistID, name: String(localized: "我喜欢")))
                    }
                    return (idx, resolved?.tracks ?? [])
                }
            }
            for await (idx, tracks) in group {
                orderedLists[idx] = tracks
            }
        }
        return LikedSongsView.merge(orderedLists.filter { !$0.isEmpty })
    }

    private func resolvePlaylistTracks(
        provider: MusicProvider,
        playlistID: Int,
        name: String
    ) async -> [Track] {
        let scope: String?
        if provider == AccountStore.shared.provider, let active = AccountStore.shared.offlineScope {
            scope = active
        } else if let uid = AggregateMode.shared.userID(of: provider) {
            scope = "\(provider.rawValue):\(uid)"
        } else if let liveUID = MusicAccountManager.shared.liveUserID(of: provider) {
            scope = "\(provider.rawValue):\(liveUID)"
        } else {
            scope = nil
        }

        if let scope,
           let snapshot = await PlaylistSnapshotStore.shared.load(id: playlistID, scope: scope),
           !snapshot.detail.tracks.isEmpty {
            return snapshot.detail.tracks
        }

        let resolved = try? await MusicProviderContext.scope(provider) {
            try await PlayerService.shared.resolve(.playlist(id: playlistID, name: name))
        }
        return resolved?.tracks ?? []
    }
}
#endif

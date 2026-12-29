#if os(iOS)
import Combine
import Foundation
import Intents
import UIKit

/// Drives iOS Control Center / Lock Screen media suggestion cards using
/// `INUpcomingMediaManager` (upcoming suggestions) and `INInteraction` (playback
/// donations) without any Intents Extension or App Group.
@MainActor
public final class ControlCenterMediaSuggestionService {
    public static let shared = ControlCenterMediaSuggestionService()

    private struct CardSpec: Equatable {
        let route: MediaSuggestionRoute
        let title: String
        let mediaType: INMediaItemType
        let coverURL: String?
        let fallback: MediaSuggestionArtworkPipeline.FallbackKind
        let resumePlayback: Bool
    }

    private var started = false
    private var cancellables: Set<AnyCancellable> = []
    private var debounceTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var lastSubmittedFingerprint: String?
    private var lastLibraryItemCount: Int?

    private let maxRecentPlaylists = 4
    private let debounceNanoseconds: UInt64 = 1_500_000_000

    private init() {}

    public func start() {
        guard !started else { return }
        started = true

        guard SiriCapabilityDiagnostics.shared.hasSiriEntitlement else {
            RunLog.info(.playback, "控制中心媒体建议已静默降级：当前签名未包含 Siri 权限")
            return
        }

        INUpcomingMediaManager.shared.setPredictionMode(.onlyPredictSuggestedIntents, for: .playlist)
        INUpcomingMediaManager.shared.setPredictionMode(.onlyPredictSuggestedIntents, for: .song)
        INUpcomingMediaManager.shared.setPredictionMode(.onlyPredictSuggestedIntents, for: .music)

        let player = PlayerService.shared
        let account = AccountStore.shared
        let recents = RecentCollectionHistory.shared
        let aggregate = AggregateMode.shared

        Publishers.MergeMany([
            player.$currentTrack.map { _ in () }.eraseToAnyPublisher(),
            player.$isPlaying.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            player.$source.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            recents.$items.map { _ in () }.eraseToAnyPublisher(),
            account.$profile.map { $0 != nil }.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            account.$userPlaylists.map { _ in () }.eraseToAnyPublisher(),
            account.$likedTrackIDs.map { _ in () }.eraseToAnyPublisher(),
            aggregate.$libraries.map { _ in () }.eraseToAnyPublisher()
        ])
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            self?.scheduleRefresh()
        }
        .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.flushForBackground()
            }
            .store(in: &cancellables)

        scheduleRefresh(immediate: true)
    }

    public func scheduleRefresh(immediate: Bool = false) {
        guard SiriCapabilityDiagnostics.shared.hasSiriEntitlement else { return }
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            if !immediate {
                try? await Task.sleep(nanoseconds: self?.debounceNanoseconds ?? 1_500_000_000)
            }
            guard !Task.isCancelled else { return }
            await self?.performRefresh()
        }
    }

    private func flushForBackground() {
        guard SiriCapabilityDiagnostics.shared.hasSiriEntitlement else { return }
        debounceTask?.cancel()
        var bgTaskID: UIBackgroundTaskIdentifier = .invalid
        bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "CodaControlCenterSuggestions") {
            if bgTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskID)
                bgTaskID = .invalid
            }
        }
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            defer {
                if bgTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTaskID)
                    bgTaskID = .invalid
                }
            }
            await self?.performRefresh()
        }
    }

    private func performRefresh() async {
        guard SiriCapabilityDiagnostics.shared.hasSiriEntitlement else { return }

        // Persist aggregated favorites index for fast headless cold start.
        let favoritesEntries = buildFavoritesIndexEntries()
        MediaSuggestionFavoritesIndex.save(favoritesEntries)

        updateMediaUserContextIfNeeded(favoritesEntries: favoritesEntries)

        let cards = buildCardSpecs(favoritesEntries: favoritesEntries)

        var resolvedIntents: [INPlayMediaIntent] = []
        var fingerprintParts: [String] = []
        var activeArtworkFiles: Set<String> = []

        for card in cards {
            let (artwork, artKey) = await MediaSuggestionArtworkPipeline.shared.artwork(
                for: card.coverURL,
                fallback: card.fallback
            )
            activeArtworkFiles.insert(artKey)
            fingerprintParts.append("\(card.route.identifier)|\(card.title)|\(artKey)")
            let intent = makeIntent(for: card, artwork: artwork)
            resolvedIntents.append(intent)
        }

        await MediaSuggestionArtworkPipeline.shared.pruneUnused(keeping: activeArtworkFiles)

        let fingerprint = fingerprintParts.joined(separator: "||")
        guard fingerprint != lastSubmittedFingerprint else { return }
        lastSubmittedFingerprint = fingerprint

        INUpcomingMediaManager.shared.setSuggestedMediaIntents(NSOrderedSet(array: resolvedIntents))
        RunLog.info(.playback, "已更新控制中心媒体建议（\(cards.count) 张：\(cards.map(\.title).joined(separator: "、"))）")

        // Reset previous INInteractions and donate the ordered cards with strictly
        // descending timestamps so both NSOrderedSet order and CoreDuet recency
        // ranking preserve the exact fixed sequence:
        // 继续播放 → 我喜欢的音乐 → 最近播放歌单 1~4.
        await Self.replaceDonationsInOrder(cards: cards, intents: resolvedIntents)
    }

    private func buildFavoritesIndexEntries() -> [MediaSuggestionFavoritesIndex.Entry] {
        let account = AccountStore.shared
        let mode = AggregateMode.shared
        var entries: [MediaSuggestionFavoritesIndex.Entry] = []

        for provider in mode.providers {
            guard let liked = mode.likedPlaylist(of: provider) else { continue }
            let scope: String
            if provider == account.provider, let activeScope = account.offlineScope {
                scope = activeScope
            } else if let uid = mode.userID(of: provider) {
                scope = "\(provider.rawValue):\(uid)"
            } else {
                continue
            }
            let count = max(liked.trackCount, provider == account.provider ? account.likedTrackIDs.count : (mode.libraries[provider]?.likedIDs.count ?? 0))
            entries.append(MediaSuggestionFavoritesIndex.Entry(
                providerRawValue: provider.rawValue,
                playlistID: liked.id,
                scope: scope,
                coverURL: liked.coverURL,
                trackCount: count
            ))
        }
        return entries
    }

    private func buildCardSpecs(favoritesEntries: [MediaSuggestionFavoritesIndex.Entry]) -> [CardSpec] {
        var cards: [CardSpec] = []

        // Slot 1: 继续播放
        if let currentTrack = PlayerService.shared.currentTrack {
            cards.append(CardSpec(
                route: .resumeLastSession,
                title: String(localized: "继续播放"),
                mediaType: .playlist,
                coverURL: currentTrack.album.picUrl,
                fallback: .resume,
                resumePlayback: true
            ))
        }

        // Slot 2: 我喜欢的音乐（全平台聚合）
        let totalLikedCount = favoritesEntries.reduce(0) { $0 + $1.trackCount }
            + (favoritesEntries.isEmpty ? AccountStore.shared.likedTrackIDs.count : 0)
        if totalLikedCount > 0 {
            let coverURL = favoritesEntries.first(where: { $0.coverURL?.isEmpty == false })?.coverURL
                ?? AccountStore.shared.likedSongsPlaylist?.coverURL
            cards.append(CardSpec(
                route: .favorites,
                title: String(localized: "我喜欢的音乐"),
                mediaType: .playlist,
                coverURL: coverURL,
                fallback: .favorites,
                resumePlayback: false
            ))
        }

        // Slot 3~6: 最近播放的歌单（剔除各平台「我喜欢」，最多 4 个）
        let likedPlaylistIDs = Set(favoritesEntries.map(\.playlistID))
            .union(AccountStore.shared.likedSongsPlaylist.map { [$0.id] } ?? [])
        let allKnownLikedIDs = Set(
            AccountStore.shared.userPlaylists.filter(\.isLikedSongsList).map(\.id)
                + AggregateMode.shared.libraries.values.flatMap(\.playlists).filter(\.isLikedSongsList).map(\.id)
        ).union(likedPlaylistIDs)

        var seenRecentKeys: Set<String> = []
        var recentCount = 0
        for item in RecentCollectionHistory.shared.items where item.kind == .playlist {
            guard recentCount < maxRecentPlaylists else { break }
            guard !allKnownLikedIDs.contains(item.itemID) else { continue }
            let dedupKey = "\(item.provider.rawValue):\(item.itemID)"
            guard seenRecentKeys.insert(dedupKey).inserted else { continue }

            cards.append(CardSpec(
                route: .playlist(provider: item.provider, id: item.itemID),
                title: Self.truncatedTitle(item.name, maxCharacters: 12),
                mediaType: .playlist,
                coverURL: item.coverURL,
                fallback: .playlist,
                resumePlayback: false
            ))
            recentCount += 1
        }

        // Fall back to user playlists when recent playlist history has fewer than 4 items
        // (e.g., right after logging in or when the user mostly listens to liked songs).
        if recentCount < maxRecentPlaylists {
            var candidatePlaylists: [(provider: MusicProvider, summary: PlaylistSummary)] = []
            for summary in AccountStore.shared.userPlaylists {
                candidatePlaylists.append((AccountStore.shared.provider, summary))
            }
            for provider in AggregateMode.shared.providers {
                for summary in AggregateMode.shared.playlists(of: provider) {
                    candidatePlaylists.append((provider, summary))
                }
            }
            for candidate in candidatePlaylists {
                guard recentCount < maxRecentPlaylists else { break }
                guard !candidate.summary.isLikedSongsList, !allKnownLikedIDs.contains(candidate.summary.id) else {
                    continue
                }
                let dedupKey = "\(candidate.provider.rawValue):\(candidate.summary.id)"
                guard seenRecentKeys.insert(dedupKey).inserted else { continue }
                cards.append(CardSpec(
                    route: .playlist(provider: candidate.provider, id: candidate.summary.id),
                    title: Self.truncatedTitle(candidate.summary.name, maxCharacters: 12),
                    mediaType: .playlist,
                    coverURL: candidate.summary.coverURL,
                    fallback: .playlist,
                    resumePlayback: false
                ))
                recentCount += 1
            }
        }

        return cards
    }

    private func makeIntent(for card: CardSpec, artwork: INImage) -> INPlayMediaIntent {
        let container = INMediaItem(
            identifier: card.route.identifier,
            title: card.title,
            type: card.mediaType,
            artwork: artwork
        )
        // Control Center / Lock Screen audio suggestions require the standalone
        // `mediaContainer` parameter combination with no extra parameters.
        // `playbackQueueLocation` is not part of any supported INPlayMediaIntent
        // combination and must stay `.unknown`.
        let intent = INPlayMediaIntent(
            mediaItems: nil,
            mediaContainer: container,
            playShuffled: nil,
            playbackRepeatMode: .unknown,
            resumePlayback: nil,
            playbackQueueLocation: .unknown,
            playbackSpeed: nil,
            mediaSearch: nil
        )
        intent.suggestedInvocationPhrase = card.title
        return intent
    }

    private static func replaceDonationsInOrder(
        cards: [CardSpec],
        intents: [INPlayMediaIntent]
    ) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            INInteraction.deleteAll { error in
                if let error {
                    RunLog.warning(.playback, "清理旧媒体捐赠失败：\(error.localizedDescription)")
                }
                continuation.resume()
            }
        }

        guard !cards.isEmpty, cards.count == intents.count else { return }

        // Donate from lowest priority to highest priority with strictly descending
        // timestamps (index 0 = newest) so both donation recency and dateInterval
        // match the exact NSOrderedSet order: 继续播放 → 我喜欢的音乐 → 最近播放歌单 1~4.
        let baseDate = Date()
        for index in stride(from: cards.count - 1, through: 0, by: -1) {
            let card = cards[index]
            let intent = intents[index]
            let response = INPlayMediaIntentResponse(code: .success, userActivity: nil)
            let interaction = INInteraction(intent: intent, response: response)
            interaction.identifier = card.route.identifier
            interaction.dateInterval = DateInterval(
                start: baseDate.addingTimeInterval(-Double(index) * 60),
                duration: 1
            )
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                interaction.donate { error in
                    if let error {
                        RunLog.warning(.playback, "捐赠媒体播放行为失败：\(error.localizedDescription)")
                    }
                    continuation.resume()
                }
            }
        }
        RunLog.info(.playback, "已按固定顺序重建媒体建议捐赠（\(cards.map(\.title).joined(separator: " → "))）")
    }

    private func updateMediaUserContextIfNeeded(favoritesEntries: [MediaSuggestionFavoritesIndex.Entry]) {
        let playlistCount = AccountStore.shared.userPlaylists.count
            + AggregateMode.shared.libraries.values.reduce(0) { $0 + $1.playlists.count }
        let likedCount = favoritesEntries.reduce(0) { $0 + $1.trackCount }
        let total = playlistCount + likedCount
        guard total > 0, total != lastLibraryItemCount else { return }
        lastLibraryItemCount = total

        let context = INMediaUserContext()
        context.numberOfLibraryItems = total
        let isLoggedIn = AccountStore.shared.isLoggedIn || !AggregateMode.shared.providers.isEmpty
        context.subscriptionStatus = isLoggedIn ? .subscribed : .notSubscribed
        context.becomeCurrent()
    }

    private static func truncatedTitle(_ title: String, maxCharacters: Int) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxCharacters else { return trimmed }
        return String(trimmed.prefix(maxCharacters - 1)) + "…"
    }
}
#endif

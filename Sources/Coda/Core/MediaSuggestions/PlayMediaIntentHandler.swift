#if os(iOS)
import Foundation
import Intents

/// Handles `INPlayMediaIntent` directly in the main app process (iOS 14+ In-App
/// Intent Handling) so tapping Control Center / Lock Screen suggestion cards
/// starts audio in the background even after a cold launch.
public final class PlayMediaIntentHandler: NSObject, INPlayMediaIntentHandling {
    public override init() {
        super.init()
    }

    public func resolveMediaItems(
        for intent: INPlayMediaIntent,
        with completion: @escaping ([INPlayMediaMediaItemResolutionResult]) -> Void
    ) {
        let identifier = intent.mediaContainer?.identifier ?? intent.mediaItems?.first?.identifier
        let requestedRoute = MediaSuggestionRoute(identifier: identifier)

        Task { @MainActor in
            let player = PlayerService.shared
            let route: MediaSuggestionRoute?
            if let requestedRoute {
                route = requestedRoute
            } else if identifier == nil || identifier?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
                route = player.currentTrack != nil ? .resumeLastSession : nil
            } else {
                RunLog.warning(.playback, "控制中心媒体建议解析失败，未知路由标识：\(identifier ?? "")")
                route = nil
            }
            guard let route else {
                completion([.unsupported()])
                return
            }

            let exists: Bool
            switch route {
            case .resumeLastSession:
                exists = player.currentTrack != nil
            case .favorites:
                let hasIndex = (MediaSuggestionFavoritesIndex.load()?.entries.isEmpty == false)
                let hasLive = !AccountStore.shared.likedTrackIDs.isEmpty
                    || AggregateMode.shared.providers.contains { AggregateMode.shared.likedPlaylist(of: $0) != nil }
                exists = hasIndex || hasLive || AccountStore.shared.hasAuthCookie
            case .playlist(_, let id):
                let hasRecent = RecentCollectionHistory.shared.items.contains { $0.kind == .playlist && $0.itemID == id }
                let hasLive = AccountStore.shared.userPlaylists.contains { $0.id == id }
                    || AggregateMode.shared.libraries.values.contains { lib in lib.playlists.contains { $0.id == id } }
                exists = hasRecent || hasLive || id != 0
            }

            guard exists else {
                completion([.unsupported()])
                return
            }

            if let container = intent.mediaContainer {
                completion([.success(with: container)])
            } else if let first = intent.mediaItems?.first {
                completion([.success(with: first)])
            } else {
                let fallbackItem = INMediaItem(
                    identifier: route.identifier,
                    title: String(localized: "继续播放"),
                    type: .music,
                    artwork: nil
                )
                completion([.success(with: fallbackItem)])
            }
        }
    }

    public func handle(
        intent: INPlayMediaIntent,
        completion: @escaping (INPlayMediaIntentResponse) -> Void
    ) {
        let identifier = intent.mediaContainer?.identifier ?? intent.mediaItems?.first?.identifier
        let requestedRoute = MediaSuggestionRoute(identifier: identifier)
        let titleHint = intent.mediaContainer?.title ?? intent.mediaItems?.first?.title

        Task { @MainActor in
            let response = await self.handleOnMainActor(
                identifier: identifier,
                route: requestedRoute,
                titleHint: titleHint
            )
            completion(response)
        }
    }

    @MainActor
    private func handleOnMainActor(
        identifier: String?,
        route requestedRoute: MediaSuggestionRoute?,
        titleHint: String?
    ) async -> INPlayMediaIntentResponse {
        let coordinator = BackgroundPlaybackCoordinator.shared
        let route: MediaSuggestionRoute?
        if let requestedRoute {
            route = requestedRoute
        } else if identifier == nil || identifier?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
            route = PlayerService.shared.currentTrack != nil ? .resumeLastSession : nil
        } else {
            RunLog.warning(.playback, "控制中心媒体建议处理失败，无法识别路由：\(identifier ?? "")")
            route = nil
        }
        guard let route else {
            return INPlayMediaIntentResponse(code: .failure, userActivity: nil)
        }

        switch route {
        case .resumeLastSession:
            if await coordinator.resumeLastSession() {
                RunLog.info(.playback, "控制中心卡片后台续播成功")
                return INPlayMediaIntentResponse(code: .success, userActivity: nil)
            }
            return INPlayMediaIntentResponse(code: .failure, userActivity: nil)

        case .favorites:
            let count = await coordinator.playAggregatedLikedSongs()
            guard count > 0 else {
                RunLog.warning(.playback, "控制中心「我喜欢」后台播放失败：无可用曲目")
                return INPlayMediaIntentResponse(code: .failure, userActivity: nil)
            }
            RunLog.info(.playback, "控制中心「我喜欢」全平台聚合后台开播（\(count) 首）")
            return INPlayMediaIntentResponse(code: .success, userActivity: nil)

        case .playlist(let providerHint, let playlistID):
            let count = await coordinator.playPlaylist(
                providerRawValue: providerHint?.rawValue,
                playlistID: playlistID,
                name: titleHint
            )
            guard count > 0 else {
                RunLog.warning(.playback, "控制中心歌单 \(playlistID) 后台播放失败：无可用曲目")
                return INPlayMediaIntentResponse(code: .failure, userActivity: nil)
            }
            RunLog.info(.playback, "控制中心歌单「\(titleHint ?? "\(playlistID)")」后台开播（\(count) 首）")
            return INPlayMediaIntentResponse(code: .success, userActivity: nil)
        }
    }
}
#endif

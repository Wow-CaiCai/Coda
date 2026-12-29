import AppIntents
import Intents
import SwiftUI
import CodaCore

@main
struct CodaIOSApp: App {
    @UIApplicationDelegateAdaptor(DownloadAppDelegate.self) private var downloadDelegate
    var body: some Scene {
        WindowGroup {
            IOSMainWindow()
        }
    }
}

final class DownloadAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        RunLog.recordLaunch()
        PerformanceMonitor.shared.start()
        ShakeOrientationController.shared.activate()
        ControlCenterMediaSuggestionService.shared.start()
        return true
    }

    func application(_ application: UIApplication, handlerFor intent: INIntent) -> Any? {
        if intent is INPlayMediaIntent {
            return PlayMediaIntentHandler()
        }
        return nil
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        OfflineDownloadEvents.handleBackgroundSession(identifier: identifier, completion: completionHandler)
    }

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        ShakeOrientationController.supportedOrientations
    }
}

// MARK: - CarPlay

import CarPlay
import UIKit

/// CarPlay template scene delegate — instantiated automatically by UIApplicationSceneManifest in Info.plist.
/// It just forwards the connect/disconnect callbacks into `CarPlayConnector` inside CodaCore;
/// the app target itself stays as a thin bridge and owns no CarPlay logic of its own.
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {}

extension CarPlaySceneDelegate {
    func templateApplicationScene(
        _ scene: CPTemplateApplicationScene,
        didConnect interfaceController: CPInterfaceController
    ) {
        CarPlayConnector.shared.didConnect(
            interfaceController: interfaceController,
            window: scene.carWindow
        )
    }

    func templateApplicationScene(
        _ scene: CPTemplateApplicationScene,
        didDisconnect interfaceController: CPInterfaceController
    ) {
        CarPlayConnector.shared.didDisconnect()
    }
}

// MARK: - App Intents (Shortcuts & Control Center Actions)

struct TogglePlayPauseIntent: AppIntent {
    static var title: LocalizedStringResource = "播放或暂停当前歌曲"
    static var description = IntentDescription("在后台切换 Coda 的播放与暂停状态。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let result = await BackgroundPlaybackCoordinator.shared.togglePlayPause() else {
            return .result(dialog: "当前没有可播放的歌曲")
        }
        return .result(dialog: result.isPlaying ? "正在播放 \(result.trackName)" : "已暂停 \(result.trackName)")
    }
}

struct ResumeLastPlaybackIntent: AppIntent {
    static var title: LocalizedStringResource = "继续播放"
    static var description = IntentDescription("在后台恢复上次未听完的队列与进度。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let resumed = await BackgroundPlaybackCoordinator.shared.resumeLastSession()
        return .result(dialog: resumed ? "已继续播放上次队列" : "没有可恢复的播放记录")
    }
}

struct NextTrackIntent: AppIntent {
    static var title: LocalizedStringResource = "播放下一首歌曲"
    static var description = IntentDescription("在后台切换到队列中的下一首歌曲。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let name = await BackgroundPlaybackCoordinator.shared.nextTrack() else {
            return .result(dialog: "当前没有正在播放的队列")
        }
        return .result(dialog: "已切换到 \(name)")
    }
}

struct PreviousTrackIntent: AppIntent {
    static var title: LocalizedStringResource = "播放上一首歌曲"
    static var description = IntentDescription("在后台切换到队列中的上一首歌曲。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let name = await BackgroundPlaybackCoordinator.shared.previousTrack() else {
            return .result(dialog: "当前没有正在播放的队列")
        }
        return .result(dialog: "已切换到 \(name)")
    }
}

struct PlayLikedSongsIntent: AppIntent {
    static var title: LocalizedStringResource = "播放我喜欢的音乐"
    static var description = IntentDescription("在后台播放全平台聚合的红心收藏歌单。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let count = await BackgroundPlaybackCoordinator.shared.playAggregatedLikedSongs()
        guard count > 0 else {
            return .result(dialog: "暂无可播放的喜欢歌曲，请先打开 Coda 登录并加载曲库")
        }
        return .result(dialog: "正在播放我喜欢的音乐（共 \(count) 首）")
    }
}

struct PlayDailySongsIntent: AppIntent {
    static var title: LocalizedStringResource = "播放每日推荐"
    static var description = IntentDescription("在后台加载并播放今日每日推荐歌曲。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let count = await BackgroundPlaybackCoordinator.shared.playDailySongs()
        guard count > 0 else {
            return .result(dialog: "未能加载每日推荐，请检查登录或网络状态")
        }
        return .result(dialog: "正在播放每日推荐（共 \(count) 首）")
    }
}

struct StartPersonalFMIntent: AppIntent {
    static var title: LocalizedStringResource = "开启私人漫游"
    static var description = IntentDescription("在后台开启私人漫游 / 私人 FM。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        _ = await BackgroundPlaybackCoordinator.shared.startPersonalFM()
        return .result(dialog: "已开启私人漫游")
    }
}

struct ToggleLikeCurrentTrackIntent: AppIntent {
    static var title: LocalizedStringResource = "喜欢或取消喜欢当前歌曲"
    static var description = IntentDescription("在后台切换当前播放歌曲的红心收藏状态。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let result = await BackgroundPlaybackCoordinator.shared.toggleLikeCurrentTrack() else {
            return .result(dialog: "当前没有可操作的播放歌曲")
        }
        return .result(dialog: result.isNowLiked ? "已喜欢 \(result.trackName)" : "已取消喜欢 \(result.trackName)")
    }
}

struct CodaPlaylistEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "歌单"
    static var defaultQuery = CodaPlaylistQuery()

    let id: String
    let playlistID: Int
    let providerRawValue: String
    let providerName: String
    let name: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(name)",
            subtitle: "\(providerName)"
        )
    }

    init(summary: ShortcutPlaylistSummary) {
        self.id = summary.id
        self.playlistID = summary.playlistID
        self.providerRawValue = summary.providerRawValue
        self.providerName = summary.providerName
        self.name = summary.name
    }
}

struct CodaPlaylistQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [CodaPlaylistEntity] {
        let all = await BackgroundPlaybackCoordinator.shared.availablePlaylists()
        let idSet = Set(identifiers)
        return all.filter { idSet.contains($0.id) }.map(CodaPlaylistEntity.init)
    }

    func entities(matching string: String) async throws -> [CodaPlaylistEntity] {
        let matched = await BackgroundPlaybackCoordinator.shared.availablePlaylists(matching: string)
        return matched.map(CodaPlaylistEntity.init)
    }

    func suggestedEntities() async throws -> [CodaPlaylistEntity] {
        let all = await BackgroundPlaybackCoordinator.shared.availablePlaylists()
        return Array(all.prefix(30)).map(CodaPlaylistEntity.init)
    }
}

struct PlayPlaylistIntent: AppIntent {
    static var title: LocalizedStringResource = "播放指定歌单"
    static var description = IntentDescription("在后台播放你收藏或最近收听过的歌单。")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "歌单")
    var playlist: CodaPlaylistEntity

    static var parameterSummary: some ParameterSummary {
        Summary("播放 \(\.$playlist)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let count = await BackgroundPlaybackCoordinator.shared.playPlaylist(
            providerRawValue: playlist.providerRawValue,
            playlistID: playlist.playlistID,
            name: playlist.name
        )
        guard count > 0 else {
            return .result(dialog: "未能加载歌单「\(playlist.name)」")
        }
        return .result(dialog: "正在播放「\(playlist.name)」（共 \(count) 首）")
    }
}

struct CodaAppShortcutsProvider: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: PlayLikedSongsIntent(),
            phrases: [
                "用 \(.applicationName) 播放我喜欢",
                "用 \(.applicationName) 播放红心歌单"
            ]
        )
        AppShortcut(
            intent: ResumeLastPlaybackIntent(),
            phrases: [
                "用 \(.applicationName) 继续播放"
            ]
        )
        AppShortcut(
            intent: PlayDailySongsIntent(),
            phrases: [
                "用 \(.applicationName) 播放每日推荐"
            ]
        )
        AppShortcut(
            intent: StartPersonalFMIntent(),
            phrases: [
                "用 \(.applicationName) 开启私人漫游"
            ]
        )
        AppShortcut(
            intent: TogglePlayPauseIntent(),
            phrases: [
                "用 \(.applicationName) 播放或暂停"
            ]
        )
    }
}

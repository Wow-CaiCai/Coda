import SwiftUI

/// Where playback looks for audio: automatic (the platforms and the custom
/// sources at once), official only, or the custom sources only. Shown only in
/// 音源优选.
struct PlaybackSourceModeSection: View {
    @ObservedObject private var settings = SettingsManager.shared
    @ObservedObject private var customSources = CustomSourceStore.shared

    var body: some View {
        Section {
            Picker("音源", selection: $settings.playbackSourceMode) {
                ForEach(PlaybackSourceMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("playbackSourceMode")
        } header: {
            Text("音源")
        } footer: {
            Text(footer)
        }
    }

    private var footer: String {
        var text = settings.playbackSourceMode.summary
        if settings.playbackSourceMode.usesCustom, !customSources.hasEnabledSources {
            text += settings.playbackSourceMode == .custom
                ? String(localized: "当前没有启用的自定义音源，歌曲将无法播放。")
                : String(localized: "当前没有启用的自定义音源，只会使用官方接口。")
        }
        return text + String(localized: "已下载和已缓存的歌曲优先从本地播放。")
    }
}

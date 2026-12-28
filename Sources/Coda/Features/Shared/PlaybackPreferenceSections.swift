import SwiftUI

/// Where playback looks for audio: automatic (the platforms and the custom
/// sources at once), official only, or the custom sources only. Shown only in
/// 音源优选.
struct PlaybackSourceModeSection: View {
    @ObservedObject private var settings = SettingsManager.shared
    @ObservedObject private var aggregate = AggregateMode.shared
    @ObservedObject private var customSources = CustomSourceStore.shared

    private var audioSourceStatusText: String {
        let mode = settings.playbackSourceMode
        let platforms = mode.usesOfficial ? aggregate.browsingProviders : []
        let custom = mode.usesCustom ? customSources.sources : []
        let total = platforms.count + custom.count
        let enabled = platforms.filter { settings.isAudioPlatformEnabled($0) }.count
            + custom.filter(\.isEnabled).count
        return "\(enabled)/\(total)"
    }

    var body: some View {
        Section {
            PlaybackSourceModeSegmentedControl(selection: $settings.playbackSourceMode)
                .padding(.vertical, 2)
                .accessibilityIdentifier("playbackSourceMode")

            SettingsPageLink(page: .audioSourcePreferences, title: "音源优先级与开关", systemImage: "waveform") {
                Text(audioSourceStatusText)
            }
        } header: {
            Text("音源")
        } footer: {
            Text(footer)
        }
    }

    private var footer: String {
        var text = settings.playbackSourceMode.summary
        if settings.playbackSourceMode.usesCustom, !customSources.hasEnabledSources {
            text = settings.playbackSourceMode == .custom
                ? String(localized: "当前无已启用的自定义音源，将无法播放。")
                : String(localized: "未启用自定义音源，当前仅用官方音源。")
        }
        return text + String(localized: "已下载或缓存的歌曲优先本地播放。")
    }
}

/// Taller, easy-to-tap segmented bar for choosing the playback source mode.
private struct PlaybackSourceModeSegmentedControl: View {
    @Binding var selection: PlaybackSourceMode
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var thumbNamespace

    private var barHeight: CGFloat {
        #if os(macOS)
        return 32
        #else
        return 42
        #endif
    }

    private var labelSize: CGFloat {
        #if os(macOS)
        return 13
        #else
        return 15
        #endif
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(PlaybackSourceMode.allCases) { mode in
                let isSelected = selection == mode
                Button {
                    guard selection != mode else { return }
                    if reduceMotion {
                        selection = mode
                    } else {
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                            selection = mode
                        }
                    }
                } label: {
                    Text(mode.title)
                        .font(.system(size: labelSize, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background {
                            if isSelected {
                                Capsule()
                                    .fill(colorScheme == .dark ? Color.white.opacity(0.18) : Color.white)
                                    .shadow(
                                        color: Color.black.opacity(colorScheme == .dark ? 0.25 : 0.08),
                                        radius: 2, x: 0, y: 1
                                    )
                                    .matchedGeometryEffect(id: "playbackSourceModeThumb", in: thumbNamespace)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(3)
        .frame(height: barHeight)
        .background(
            Capsule()
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.07))
        )
    }
}

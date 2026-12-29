import Combine
import SwiftUI

// MARK: - Lyrics panel

/// Observes only lyrics & track identity so playback-clock updates never rebuild
/// the scrolling mini lyrics list at 10–30 Hz.
@MainActor
private final class LyricsPanelModel: ObservableObject {
    @Published private(set) var lyrics: ParsedLyrics?
    @Published private(set) var trackID: Int?

    init() {
        let player = PlayerService.shared
        lyrics = player.lyrics
        trackID = player.currentTrack?.id
        player.$lyrics.removeDuplicates().assign(to: &$lyrics)
        player.$currentTrack.map(\.?.id).removeDuplicates().assign(to: &$trackID)
    }
}

struct LyricsPanel: View {
    @StateObject private var model = LyricsPanelModel()
    @ObservedObject private var lyricsCursor = PlayerService.shared.lyricsCursor
    @EnvironmentObject private var settings: SettingsManager

    @State private var activeIndex: Int?
    @State private var isUserScrolling = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.3)
            content
        }
        .frame(width: 320)
        .frame(maxHeight: .infinity)
        .blocksTouchPassThrough(in: RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
        // Non-interactive glass avoids per-mouse-move hover spotlight redraws while scrolling.
        .compatGlass(interactive: false, in: RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous)
                .strokeBorder(.primary.opacity(0.06), lineWidth: 0.5)
        )
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                Text("歌词")
                    .font(Theme.Typography.cardTitle)
                if let contributor = model.lyrics?.contributor {
                    Text("贡献者：\(contributor)")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer()
            Button {
                PlayerService.shared.activePanel = nil
            } label: {
                #if os(iOS)
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .background(.primary.opacity(0.08), in: Circle())
                    .frame(width: 40, height: 40)
                    .contentShape(Circle())
                    .padding(-6)
                #else
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .background(.primary.opacity(0.06), in: Circle())
                    .contentShape(Circle())
                #endif
            }
            .buttonStyle(.pressable)
            .accessibilityLabel("关闭")
        }
        .padding(.horizontal, Theme.Spacing.component)
        .padding(.vertical, Theme.Spacing.component)
    }

    @ViewBuilder
    private var content: some View {
        if let lyrics = model.lyrics, !lyrics.isEmpty {
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: Theme.Spacing.component) {
                        Color.clear.frame(height: 120)
                        ForEach(lyrics.lines) { line in
                            LyricsPanelRow(
                                line: line,
                                isActive: lyricsCursor.activeIndices.contains(line.id),
                                annotation: settings.lyricsAnnotation,
                                showTranslation: settings.showLyricsTranslation
                            )
                            .equatable()
                            .id(line.id)
                        }
                        Color.clear.frame(height: 160)
                    }
                    .padding(.horizontal, Theme.Spacing.page)
                }
                .onChange(of: lyricsCursor.activeIndex) { index in
                    guard index != activeIndex else { return }
                    activeIndex = index
                    guard !isUserScrolling, let index else { return }
                    withAnimation(.spring(response: 0.7, dampingFraction: 0.85)) {
                        proxy.scrollTo(index, anchor: .center)
                    }
                }
                .onAppear {
                    adoptCursor(proxy: proxy)
                }
                .onChange(of: model.trackID) { _ in
                    activeIndex = nil
                    proxy.scrollTo(0, anchor: .top)
                }
                .lyricsScrollTracking(isUserScrolling: $isUserScrolling) {
                    guard let index = lyricsCursor.activeIndex else { return }
                    activeIndex = index
                    withAnimation(.spring(response: 0.7, dampingFraction: 0.85)) {
                        proxy.scrollTo(index, anchor: .center)
                    }
                }
            }
        } else if model.lyrics?.isInstrumental == true {
            EmptyStateView(icon: "music.quarternote.3", title: "纯音乐", subtitle: "请欣赏")
        } else if model.trackID != nil {
            VStack(spacing: Theme.Spacing.control) {
                ProgressView().controlSize(.small)
                Text("歌词加载中…")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            EmptyStateView(icon: "quote.bubble", title: "暂无歌词")
        }
    }


    /// Jump straight to the line the song is on. Used when the view appears,
    /// where waiting for the next line change would leave the lyrics parked at
    /// the top. Scrolling is deferred a turn: the list has not laid out yet
    /// while `onAppear` runs, and `scrollTo` on an unlaid list does nothing.
    private func adoptCursor(proxy: ScrollViewProxy) {
        let index = lyricsCursor.activeIndex
        activeIndex = index
        guard let index else { return }
        DispatchQueue.main.async {
            proxy.scrollTo(index, anchor: .center)
        }
    }
}

private struct LyricsPanelRow: View, Equatable {
    let line: LyricLine
    let isActive: Bool
    let annotation: LyricsAnnotation
    let showTranslation: Bool

    var body: some View {
        Button {
            let player = PlayerService.shared
            player.seek(to: line.time - player.lyricsTimeOffset)
        } label: {
            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                if annotation == .romaji, let romaji = line.romaji {
                    Text(romaji)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                // Keep a single stable font across active/inactive states so line
                // wrapping never reflows or snaps `.medium -> .bold`; use a clear
                // GPU scale (1.0 vs 0.82) + opacity contrast for crisp hierarchy.
                LyricText(
                    line: line,
                    size: 17,
                    weight: .semibold,
                    color: .primary
                )
                if showTranslation, let translation = line.translation {
                    Text(translation)
                        .font(.system(size: 13.5))
                        .foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .opacity(isActive ? 1.0 : 0.36)
            .scaleEffect(isActive ? 1.0 : 0.82, anchor: .leading)
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.28), value: isActive)
    }
}

// MARK: - Queue panel

struct QueuePanel: View {
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore

    var body: some View {
        let upcoming = player.upcomingTracks
        let showsLikedIcon = !account.isLikedPlaylist(source: player.source)
        VStack(spacing: 0) {
            header(upcomingCount: upcoming.count)
            Divider().opacity(0.3)
            if let current = player.currentTrack {
                ScrollView(showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                        PlaybackHandoffList()
                            .padding(.bottom, Theme.Spacing.small)
                        sectionLabel("正在播放")
                        QueueRow(track: current, isCurrent: true, showsLikedIcon: showsLikedIcon)

                        if !upcoming.isEmpty {
                            sectionLabel("即将播放")
                                .padding(.top, Theme.Spacing.control)
                            ForEach(Array(upcoming.prefix(100).enumerated()),
                                    id: \.offset) { index, track in
                                QueueRow(track: track, isCurrent: false, upcomingIndex: index, showsLikedIcon: showsLikedIcon)
                            }
                        }
                    }
                    .padding(Theme.Spacing.control)
                }
            } else {
                ScrollView(showsIndicators: false) {
                    VStack(spacing: Theme.Spacing.control) {
                        PlaybackHandoffList()
                        EmptyStateView(icon: "list.bullet", title: "播放队列是空的",
                                       subtitle: "播放一些音乐吧")
                    }
                    .padding(Theme.Spacing.control)
                }
            }
        }
        .frame(width: 340)
        .frame(maxHeight: .infinity)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous)
                .strokeBorder(.primary.opacity(0.06), lineWidth: 0.5)
        )
    }

    private func header(upcomingCount: Int) -> some View {
        HStack {
            Text("播放队列")
                .font(Theme.Typography.cardTitle)
            Text("\(upcomingCount + (player.hasCurrentTrack ? 1 : 0)) 首")
                .font(Theme.Typography.caption)
                .foregroundStyle(.tertiary)
            Spacer()
            Button {
                player.activePanel = nil
            } label: {
                #if os(iOS)
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .background(.primary.opacity(0.08), in: Circle())
                    .frame(width: 40, height: 40)
                    .contentShape(Circle())
                    .padding(-6)
                #else
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .background(.primary.opacity(0.06), in: Circle())
                    .contentShape(Circle())
                #endif
            }
            .buttonStyle(.pressable)
            .accessibilityLabel("关闭")
        }
        .padding(.horizontal, Theme.Spacing.component)
        .padding(.vertical, Theme.Spacing.component)
    }

    private func sectionLabel(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(Theme.Typography.caption.weight(.semibold))
            .foregroundStyle(.tertiary)
            .padding(.horizontal, Theme.Spacing.small)
            .padding(.vertical, Theme.Spacing.tight)
    }
}

private struct QueueRow: View {
    let track: Track
    let isCurrent: Bool
    var upcomingIndex: Int? = nil
    var showsLikedIcon: Bool = true

    private var player: PlayerService { .shared }
    @State private var isHovering = false
    @ObservedObject private var downloadState: TrackDownloadState

    init(track: Track, isCurrent: Bool, upcomingIndex: Int? = nil, showsLikedIcon: Bool = true) {
        self.track = track
        self.isCurrent = isCurrent
        self.upcomingIndex = upcomingIndex
        self.showsLikedIcon = showsLikedIcon
        _downloadState = ObservedObject(wrappedValue: DownloadManager.shared.trackState(for: track))
    }

    private var needsNetwork: Bool { !isCurrent && downloadState.needsNetwork }

    var body: some View {
        HStack(spacing: Theme.Spacing.small) {
            Button {
                guard !isCurrent, !needsNetwork else { return }
                if let upcomingIndex { player.jumpToUpcoming(at: upcomingIndex, matching: track.id) }
                else { player.jumpTo(track) }
            } label: {
                HStack(spacing: Theme.Spacing.control) {
                    CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(96), animated: false)
                        .frame(width: 36, height: 36)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay {
                            if isCurrent {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(Color.black.opacity(0.45))
                                    PlayingIndicator(animating: player.isPlaying)
                                }
                                .accessibilityLabel(player.isPlaying ? "正在播放" : "已暂停")
                            }
                        }
                    VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                        Text(track.name)
                            .font(Theme.Typography.caption.weight(.medium))
                            .foregroundStyle(isCurrent ? Theme.accent : .primary)
                            .lineLimit(1)
                        Text(track.artistNames)
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(needsNetwork ? 0.38 : 1)
            .saturation(needsNetwork ? 0.25 : 1)
            .disabled(needsNetwork)
            .allowsHitTesting(!needsNetwork)

            #if os(macOS)
            QueueRowStatusIcons(track: track, downloadState: downloadState, showsLikedIcon: showsLikedIcon, showsDownloadedIcon: false)
            TrackDownloadButton(track: track, state: downloadState, isVisible: isHovering)
            #else
            QueueRowStatusIcons(track: track, downloadState: downloadState, showsLikedIcon: showsLikedIcon, showsDownloadedIcon: true)
            #endif

            ZStack {
                if !isCurrent && isHovering {
                    Button {
                        if let upcomingIndex { player.removeUpcoming(at: upcomingIndex, matching: track.id) }
                        else { player.removeFromUpcoming(track) }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.pressable)
                    .accessibilityLabel("移除")
                    .help("移除")
                } else {
                    Text(Formatters.duration(track.duration))
                        .font(Theme.Typography.caption.monospacedDigit())
                        .foregroundStyle(.quaternary)
                }
            }
            .frame(width: 32)
        }
        .padding(.horizontal, Theme.Spacing.small)
        .padding(.vertical, Theme.Spacing.tight)
        .background(.primary.opacity(isHovering ? 0.06 : 0), in: RoundedRectangle(cornerRadius: Theme.Radius.standard))
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
    }
}

private struct QueueRowStatusIcons: View {
    let track: Track
    @ObservedObject var downloadState: TrackDownloadState
    let showsLikedIcon: Bool
    let showsDownloadedIcon: Bool
    @EnvironmentObject private var account: AccountStore

    private var isLiked: Bool {
        account.provider(for: track).supportsFavoriteChanges && account.isLiked(track.id)
    }

    var body: some View {
        let showsLiked = showsLikedIcon && isLiked
        let showsDownloaded = showsDownloadedIcon && downloadState.isDownloaded
        let showsCached = !downloadState.isDownloaded && downloadState.isCached
        if showsLiked || showsDownloaded || showsCached {
            HStack(spacing: 5) {
                if showsLiked {
                    PlayerFavoriteIcon(liked: true, size: 12, tint: Theme.accent)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("已收藏")
                }
                if showsDownloaded {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("已下载")
                } else if showsCached {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("已缓存")
                }
            }
            .allowsHitTesting(false)
        }
    }
}

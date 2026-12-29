import SwiftUI
import Combine
#if os(macOS)
import AppKit
#endif

enum TrackRowStyle {
    /// Artwork + album column (playlists, search, daily).
    case full
    /// Track number, no artwork (album pages).
    case albumTrack
    /// Compact with artwork, no album column (artist hot songs, panels).
    case compact
    /// Spacious rows in the iPad liked music panel.
    case likedMusic

    var desktopRowHeight: CGFloat { Theme.Layout.trackRowHeight }
}

enum RecommendationContext {
    case daily
    case radar
}

/// Song rows need playback identity and indicator state, never the playback clock.
@MainActor
private final class TrackRowPlaybackState: ObservableObject {
    struct Snapshot: Equatable {
        var trackID: Int?
        var target: RecordingTarget?
        var isPlaying: Bool
        var showNowPlaying: Bool
    }

    static let shared = TrackRowPlaybackState()
    @Published private(set) var snapshot: Snapshot
    private var subscription: AnyCancellable?

    private init() {
        let player = PlayerService.shared
        snapshot = Snapshot(
            trackID: player.currentTrack?.id,
            target: player.currentTrack.map(RecordingTarget.init(track:)),
            isPlaying: player.isPlaying,
            showNowPlaying: player.showNowPlaying
        )
        subscription = Publishers.CombineLatest3(
            player.$currentTrack.removeDuplicates { $0?.id == $1?.id },
            player.$isPlaying.removeDuplicates(),
            player.$showNowPlaying.removeDuplicates()
        )
        .map { track, isPlaying, showNowPlaying in
            Snapshot(
                trackID: track?.id,
                target: track.map(RecordingTarget.init(track:)),
                isPlaying: isPlaying,
                showNowPlaying: showNowPlaying
            )
        }
        .removeDuplicates()
        .sink { [weak self] in self?.snapshot = $0 }
    }
}

/// Per-row playback filter so only the 1–2 rows whose playing/indicator status
/// actually changed invalidate on track skips, play/pause, or opening Now Playing.
@MainActor
private final class TrackRowPlaybackController: ObservableObject {
    private var track: Track?
    private var trackID: Int = 0
    private var titleKeys: Set<String> = []
    private var versionIDs: [Int] = []
    private(set) var isExactCurrent = false
    private(set) var isCurrent = false
    private(set) var isPlaying = false
    private(set) var isAnimating = false
    private var subscription: AnyCancellable?

    func bind(track: Track, versionIDs: [Int]) {
        let changed = self.trackID != track.id || self.versionIDs != versionIDs
        if changed {
            self.track = track
            self.trackID = track.id
            self.titleKeys = RecordingTitle(track.name).names(aliases: track.alias + track.transNames)
            self.versionIDs = versionIDs
            apply(TrackRowPlaybackState.shared.snapshot, notify: false)
        }
        if subscription == nil {
            apply(TrackRowPlaybackState.shared.snapshot, notify: false)
            subscription = TrackRowPlaybackState.shared.$snapshot
                .dropFirst()
                .sink { [weak self] snapshot in
                    self?.apply(snapshot, notify: true)
                }
        }
    }

    private func apply(_ snapshot: TrackRowPlaybackState.Snapshot, notify: Bool) {
        let nextExact = snapshot.trackID.map { $0 == trackID || versionIDs.contains($0) } ?? false
        let nextCurrent: Bool
        if nextExact {
            nextCurrent = true
        } else if let target = snapshot.target, let track, !titleKeys.isEmpty,
                  !target.names.isDisjoint(with: titleKeys) {
            nextCurrent = AudioCacheRecording.matches(
                title: track.name,
                artists: track.artists.map(\.name),
                album: track.album.name,
                duration: track.duration,
                aliases: track.alias + track.transNames,
                target: target
            ) != nil
        } else {
            nextCurrent = false
        }
        let nextPlaying = nextCurrent && snapshot.isPlaying
        let nextAnimating = nextPlaying && !snapshot.showNowPlaying
        guard nextExact != isExactCurrent || nextCurrent != isCurrent
                || nextPlaying != isPlaying || nextAnimating != isAnimating else {
            return
        }
        if notify { objectWillChange.send() }
        isExactCurrent = nextExact
        isCurrent = nextCurrent
        isPlaying = nextPlaying
        isAnimating = nextAnimating
    }
}

// MARK: - Row

private struct DenseTrackRowsKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// Song rows use the compact home metrics.
    var denseTrackRows: Bool {
        get { self[DenseTrackRowsKey.self] }
        set { self[DenseTrackRowsKey.self] = newValue }
    }
}

private struct TrackVersionsKey: EnvironmentKey {
    static let defaultValue: [Int: [AggregateSearch.Hit<Track>]] = [:]
}
extension EnvironmentValues {
    /// The platforms offering each listed song, the listed one first.
    var trackVersions: [Int: [AggregateSearch.Hit<Track>]] {
        get { self[TrackVersionsKey.self] }
        set { self[TrackVersionsKey.self] = newValue }
    }
}

private struct ShowsTrackPlatformMarksKey: EnvironmentKey {
    static let defaultValue = true
}
extension EnvironmentValues {
    /// Whether rows mark the platforms in `trackVersions`; the versions still
    /// drive the playing state and the version menu when hidden.
    var showsTrackPlatformMarks: Bool {
        get { self[ShowsTrackPlatformMarksKey.self] }
        set { self[ShowsTrackPlatformMarksKey.self] = newValue }
    }
}

struct TrackRow: View {
    /// Shared with the home chart header to keep its disclosure on the rank centerline.
    static let chartRankColumnWidth: CGFloat = 52
    /// Fixed so download and favorite icons never move between rows.
    static let durationColumnWidth: CGFloat = 36

    let track: Track
    let index: Int
    var style: TrackRowStyle = .full
    var showsLikeButton = true
    var highlightsTopRanks = false
    var chartRank: Int?
    var chartGrowthRatio: Double?
    var previousChartRank: Int?
    var showsDuration = true
    var showsTrailingActions = true
    var showsAlbumSubtitle = false
    var customSubtitle: String? = nil
    var showsMoreMenu = false
    var omittedArtistName: String? = nil
    var playability: TrackPlayability = .playable
    /// Extra trailing text (e.g. play count for recents).
    var trailingText: String?
    /// Set when the row lives inside a user's own playlist (enables 删除).
    var removableFromPlaylistID: Int?
    var onRemoved: (() -> Void)?
    var onRecommendationReduced: ((Track) -> Void)?
    var onDeleteFromCloud: ((Track) -> Void)?
    var onUnlike: ((Track) -> Void)?
    let onPlay: () -> Void

    private let player = PlayerService.shared
    @StateObject private var rowPlayback = TrackRowPlaybackController()
    @Environment(\.openDestination) private var openDestination
    @Environment(\.colorScheme) private var colorScheme
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @ScaledMetric(relativeTo: .body) private var compactArtworkSize: CGFloat = Theme.Layout.trackArtworkSize
    @ScaledMetric(relativeTo: .body) private var compactRowHeight: CGFloat = Theme.Layout.trackRowHeight
    @ScaledMetric(relativeTo: .body) private var denseArtworkSize: CGFloat = Theme.Layout.denseTrackArtworkSize
    @ScaledMetric(relativeTo: .body) private var denseRowHeight: CGFloat = Theme.Layout.denseTrackRowHeight
    @Environment(\.denseTrackRows) private var denseRows
    @Environment(\.trackVersions) private var trackVersions
    @Environment(\.showsTrackPlatformMarks) private var showsPlatformMarks
    @ScaledMetric(relativeTo: .body) private var compactAlbumRowHeight: CGFloat = 50
    // Native cells retain this view graph when rebound to another song. Scope
    // transient state and asynchronous completions to the song they belong to.
    @State private var hoveredTrackID: Int?
    #if os(iOS)
    /// The song whose row is showing the tap highlight (cell-reuse safe).
    @State private var tapHighlightTrackID: Int?
    @State private var tapHighlightTask: Task<Void, Never>?
    #endif
    @State private var reducingRecommendationIDs: Set<Int> = []
    /// Only this track's download state, so another row's transfer cannot
    /// re-evaluate this body four times a second.
    @ObservedObject private var downloadState: TrackDownloadState

    init(track: Track, index: Int, style: TrackRowStyle = .full, playability: TrackPlayability = .playable,
         highlightsTopRanks: Bool = false, showsDuration: Bool = true, showsTrailingActions: Bool = true, showsLikeButton: Bool = true, showsAlbumSubtitle: Bool = false,
         customSubtitle: String? = nil,
         showsMoreMenu: Bool = false, omittedArtistName: String? = nil,
         chartRank: Int? = nil, previousChartRank: Int? = nil, chartGrowthRatio: Double? = nil,
         trailingText: String? = nil, removableFromPlaylistID: Int? = nil, onRemoved: (() -> Void)? = nil,
         onRecommendationReduced: ((Track) -> Void)? = nil, onDeleteFromCloud: ((Track) -> Void)? = nil,
         onUnlike: ((Track) -> Void)? = nil, onPlay: @escaping () -> Void) {
        self.chartGrowthRatio = chartGrowthRatio
        self.chartRank = chartRank
        self.previousChartRank = previousChartRank
        self.onDeleteFromCloud = onDeleteFromCloud
        self.onUnlike = onUnlike
        self.track = track
        self.index = index
        self.style = style
        self.showsTrailingActions = showsTrailingActions
        self.showsDuration = showsDuration
        self.highlightsTopRanks = highlightsTopRanks
        self.showsLikeButton = showsLikeButton
        self.showsAlbumSubtitle = showsAlbumSubtitle
        self.customSubtitle = customSubtitle
        self.showsMoreMenu = showsMoreMenu
        self.omittedArtistName = omittedArtistName
        self.playability = playability
        self.trailingText = trailingText
        self.removableFromPlaylistID = removableFromPlaylistID
        self.onRemoved = onRemoved
        self.onRecommendationReduced = onRecommendationReduced
        self.onPlay = onPlay
        _downloadState = ObservedObject(wrappedValue: DownloadManager.shared.trackState(for: track))
    }

    private var versions: [AggregateSearch.Hit<Track>] { trackVersions[track.id] ?? [] }
    private var isCurrent: Bool { rowPlayback.isCurrent }
    private var isHovering: Bool { hoveredTrackID == track.id }
    private var isReducingRecommendation: Bool { reducingRecommendationIDs.contains(track.id) }
    private var hasOfflineVersion: Bool {
        downloadState.isOffline || versions.contains { DownloadManager.shared.isAvailableOffline(trackID: $0.item.id) }
    }
    private var isOffline: Bool { hasOfflineVersion }
    private var isPlayable: Bool { playability == .playable || isOffline }
    private var needsNetwork: Bool { downloadState.needsNetwork && !hasOfflineVersion }
    private var showsArtwork: Bool {
        style != .albumTrack
    }

    private var hidesLeadingIndex: Bool {
        if chartRank != nil { return true }
        if style == .albumTrack { return false }
        return !highlightsTopRanks
    }

    private var showsSubtitleLine: Bool {
        guard style == .albumTrack else { return true }
        if showsPlatformMarks && !versions.isEmpty { return true }
        let trackArtist = track.artistNames.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trackArtist.isEmpty else { return false }
        if track.artists.count > 1 { return true }
        guard let albumArtist = omittedArtistName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !albumArtist.isEmpty else {
            return true
        }
        return trackArtist.caseInsensitiveCompare(albumArtist) != .orderedSame
    }

    private var isCompact: Bool { true }
    private var titleSubtitleSpacing: CGFloat {
        Theme.Spacing.micro
    }

    private var rowVerticalPadding: CGFloat {
        #if os(iOS)
        if Theme.Layout.usesCompactPhoneTrackRows && style != .albumTrack {
            return 3
        }
        return (denseRows || style != .albumTrack) ? Theme.Spacing.tight : Theme.Spacing.small
        #else
        denseRows ? Theme.Spacing.tight : Theme.Spacing.small
        #endif
    }

    private var displaysAlbumSubtitle: Bool {
        guard showsAlbumSubtitle, !track.album.name.isEmpty else { return false }
        #if os(iOS)
        return horizontalSizeClass == .regular
        #else
        return true
        #endif
    }

    var body: some View {
        let _ = rowPlayback.bind(track: track, versionIDs: versions.map(\.item.id))
        HStack(spacing: Theme.Spacing.control) {
            if !hidesLeadingIndex {
                leadingIndicator
            }

            if showsArtwork {
                artwork
            }

            VStack(alignment: .leading, spacing: titleSubtitleSpacing) {
                HStack(spacing: 5) {
                    songTitle
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                if showsSubtitleLine {
                    HStack(spacing: Theme.Spacing.tight + 2) {
                        if showsPlatformMarks { PlatformMarkRow(providers: versions.map(\.provider), size: 14) }
                        if let customSubtitle, !customSubtitle.isEmpty {
                            Text(customSubtitle)
                                .font(Theme.Typography.trackRowSubtitle)
                                .foregroundStyle(.secondary)
                                .detailVibrantSecondary()
                                .lineLimit(1)
                        } else if displaysAlbumSubtitle {
                            Text("\(track.artistNames)\(!isCompact && style == .likedMusic ? " · " : " - ")\(track.album.name)")
                                .font(Theme.Typography.trackRowSubtitle)
                                .foregroundStyle(.secondary)
                                .detailVibrantSecondary()
                                .lineLimit(1)
                        } else {
                            artistLinks
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if style == .full && !isCompact {
                if LocalImportedMusic.canOpenAlbum(for: track), !track.album.name.isEmpty {
                    Button {
                        LocalImportedMusic.shared.openAlbum(for: track) { openDestination($0) }
                    } label: {
                        Text(track.album.name)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("打开专辑：\(track.album.name)")
                    .frame(maxWidth: 220, alignment: .leading)
                } else {
                    Text(track.album.name)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: 220, alignment: .leading)
                }
            }

            if let reason = playability.reason, !isOffline {
                Text(reason)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .detailVibrantSecondary()
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 4))
            }

            if let trailingText {
                Text(trailingText)
                    .font(Theme.Typography.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .detailVibrantSecondary()
            }

            if showsTrailingActions {
                likeAndDuration
            }
        }
        .padding(.horizontal, Theme.Layout.trackRowHorizontalInset)
        .padding(.vertical, rowVerticalPadding)
        // Keep the row and its virtual scroll extent in agreement (#3).
        .frame(height: style == .albumTrack ? nil : rowHeight)
        .modifier(TrackRowAvailabilityEffect(needsNetwork: needsNetwork, isPlayable: isPlayable))
        #if os(iOS)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                .fill(.primary.opacity(!needsNetwork && tapHighlightTrackID == track.id ? 0.08 : 0))
        )
        #endif
        .contentShape(Rectangle())
        .scrollAwareHover { hovering in
            // Scrolling moves many rows beneath the pointer. Avoid starting a
            // new implicit animation for every row crossed during a scroll.
            hoveredTrackID = hovering && !needsNetwork ? track.id : nil
        }
        #if os(macOS)
        .onTapGesture(count: 2) {
            playSelectedTrack()
        }
        #else
        .onTapGesture {
            guard !needsNetwork, isPlayable else { return }
            flashTapHighlight()
            playSelectedTrack()
        }
        #endif
        .contextMenu { TrackRowContextMenuContent(payload: menuPayload).tint(.primary) }
        .disabled(needsNetwork)
        .allowsHitTesting(!needsNetwork)
        .onChange(of: needsNetwork) { offlineBlocked in
            guard offlineBlocked else { return }
            hoveredTrackID = nil
            #if os(iOS)
            tapHighlightTask?.cancel()
            tapHighlightTask = nil
            tapHighlightTrackID = nil
            #endif
        }
        .onChange(of: track.id) { _ in
            hoveredTrackID = nil
            #if os(iOS)
            tapHighlightTask?.cancel()
            tapHighlightTask = nil
            tapHighlightTrackID = nil
            #endif
        }
    }

    #if os(iOS)
    /// Table-cell style select-then-fade, since the row is a tap gesture and
    /// has no pressed state of its own.
    private func flashTapHighlight() {
        let id = track.id
        tapHighlightTask?.cancel()
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { tapHighlightTrackID = id }
        tapHighlightTask = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            withAnimation(.easeOut(duration: 0.4)) {
                if tapHighlightTrackID == id { tapHighlightTrackID = nil }
            }
        }
    }
    #endif

    private func playSelectedTrack() {
        guard !needsNetwork, isPlayable else { return }
        if rowPlayback.isCurrent && !rowPlayback.isExactCurrent,
           let currentProvider = player.currentTrack?.provider,
           currentProvider != track.provider {
            ToastCenter.shared.show(String(localized: "已切换至 \(track.provider.name)"))
        }
        onPlay()
    }

    @ViewBuilder
    private var artwork: some View {
        #if os(iOS)
        Button(action: playSelectedTrack) {
            artworkImage
        }
        .buttonStyle(PressableButtonStyle(pressScale: 0.92))
        .disabled(needsNetwork || !isPlayable)
        .accessibilityLabel("播放：\(track.name)")
        #else
        if LocalImportedMusic.canOpenAlbum(for: track), !track.album.name.isEmpty {
            Button {
                LocalImportedMusic.shared.openAlbum(for: track) { openDestination($0) }
            } label: {
                artworkImage
            }
            .buttonStyle(.plain)
            .accessibilityLabel("打开专辑：\(track.album.name)")
        } else {
            artworkImage
        }
        #endif
    }

    private var showsArtworkPlayingOverlay: Bool {
        isCurrent && showsArtwork
    }

    @ViewBuilder
    private var artworkImage: some View {
        let base = Group {
            if isCompact {
                CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(128), animated: false)
                    .frame(width: artworkSize, height: artworkSize)
            } else {
                CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(96), animated: false)
                    .frame(width: style == .likedMusic ? 48 : 42, height: style == .likedMusic ? 48 : 42)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))

        if showsArtworkPlayingOverlay {
            base
                .overlay {
                    ZStack {
                        RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
                            .fill(Color.black.opacity(0.45))
                        PlayingIndicator(animating: rowPlayback.isAnimating)
                    }
                    .accessibilityLabel(rowPlayback.isPlaying ? "正在播放" : "已暂停")
                }
        } else {
            base
        }
    }

    @ViewBuilder
    private var artistLinks: some View {
        #if os(iOS)
        Text(track.artistNames)
            .font(Theme.Typography.trackRowSubtitle)
            .foregroundStyle(.secondary)
            .detailVibrantSecondary()
            .lineLimit(1)
        #else
        let artists = LocalImportedMusic.navigableArtists(for: track)
        if artists.count == 1, let artist = artists.first {
            Button {
                LocalImportedMusic.shared.openArtist(artist, for: track) { openDestination($0) }
            } label: {
                Text(artist.name)
            }
            .buttonStyle(.plain)
            .font(Theme.Typography.secondary)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .accessibilityLabel("打开歌手：\(artist.name)")
        } else if artists.isEmpty {
            Text(track.artistNames)
                .font(Theme.Typography.secondary)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        } else {
            HStack(spacing: 0) {
                ForEach(Array(artists.enumerated()), id: \.offset) { index, artist in
                    if index > 0 {
                        Text(" / ")
                    }
                    Button {
                        LocalImportedMusic.shared.openArtist(artist, for: track) { openDestination($0) }
                    } label: {
                        Text(artist.name)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("打开歌手：\(artist.name)")
                }
            }
            .font(Theme.Typography.secondary)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        #endif
    }

    private var artworkSize: CGFloat { denseRows ? denseArtworkSize : compactArtworkSize }

    private var rowHeight: CGFloat {
        if style == .albumTrack {
            return showsSubtitleLine ? compactRowHeight : compactAlbumRowHeight
        }
        if denseRows { return denseRowHeight }
        if isCompact { return compactRowHeight }
        if style == .likedMusic { return 64 }
        return isCompact ? compactRowHeight : style.desktopRowHeight
    }

    @ViewBuilder
    private var leadingIndicator: some View {
        ZStack {
            if isCurrent && !highlightsTopRanks && !showsArtworkPlayingOverlay {
                PlayingIndicator(animating: rowPlayback.isAnimating)
                    .foregroundStyle(Theme.accent)
                    .accessibilityLabel(rowPlayback.isPlaying ? "正在播放" : "已暂停")
            } else if isHovering, isPlayable, !highlightsTopRanks {
                Button(action: playSelectedTrack) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.primary)
                }
                .buttonStyle(.pressable)
            } else {
                let isTopRank = highlightsTopRanks && index <= 3
                Text(String(index))
                    .font(style == .albumTrack ? Theme.Typography.trackRowSubtitle.monospacedDigit() : .system(size: 12).monospacedDigit())
                    .foregroundStyle(isTopRank ? AnyShapeStyle(Color.red) : (style == .likedMusic || style == .albumTrack ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary)))
                    .detailVibrantSecondary(!isTopRank)
            }
        }
        .frame(width: 28)
    }

    private var songTitle: Text {
        let title = Text(track.name)
            .font(Theme.Typography.trackRowTitle)
            .foregroundColor(isCurrent ? (!isCompact && style == .likedMusic ? Theme.LikedMusic.accent(colorScheme) : Theme.accent) : .primary)
        guard let subtitle = track.subtitle, !subtitle.isEmpty, !isCompact else { return title }
        // One text run truncates once, after giving the main title its full width.
        return title + Text("  (\(subtitle))")
            .font(.system(size: 12))
            .foregroundColor(Color.secondary.opacity(0.6))
    }

    private var likeAndDuration: some View {
        HStack(spacing: 8) {
            #if os(macOS)
            if isHovering || isCurrent {
                let showsPause = rowPlayback.isExactCurrent && rowPlayback.isPlaying
                Button {
                    if rowPlayback.isExactCurrent {
                        PlayerService.shared.togglePlayPause()
                    } else {
                        playSelectedTrack()
                    }
                } label: {
                    Image(systemName: showsPause ? "pause.fill" : "play.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isCurrent ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.secondary))
                        .detailVibrantSecondary(!isCurrent)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(showsPause ? "暂停" : "播放")
                .help(showsPause ? "暂停" : "播放")
            }
            if !showsMoreMenu && showsLikeButton {
                TrackRowFavoriteIcon(track: track)
            }
            if !downloadState.isDownloaded && downloadState.isCached {
                localAudioStatusIcon
            }
            #else
            TrackDownloadButton(track: track, state: downloadState, isVisible: false, showsCompleted: false, reservesSpace: false)
            if !showsMoreMenu && showsLikeButton {
                TrackRowFavoriteIcon(track: track)
            }
            if !showsMoreMenu {
                localAudioStatusIcon
            }
            #endif

            if let chartRank {
                ZStack(alignment: .center) {
                    if isCurrent && !showsArtworkPlayingOverlay {
                        PlayingIndicator(animating: rowPlayback.isAnimating)
                            .foregroundStyle(Theme.accent)
                            .accessibilityLabel(rowPlayback.isPlaying ? "正在播放" : "已暂停")
                    } else {
                        VStack(alignment: .center, spacing: 3) {
                            Text(String(chartRank))
                                .font(.system(size: 13, weight: .medium).monospacedDigit())
                                .foregroundStyle(chartRank <= 3 ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary))
                                .detailVibrantSecondary(chartRank > 3)
                            chartMovement(rank: chartRank)
                        }
                    }
                }
                .frame(width: Self.chartRankColumnWidth, alignment: .center)
            } else if showsMoreMenu {
                if isCurrent && style != .albumTrack && !showsArtworkPlayingOverlay {
                    PlayingIndicator(animating: rowPlayback.isAnimating)
                        .foregroundStyle(Theme.accent)
                        .accessibilityLabel(rowPlayback.isPlaying ? "正在播放" : "已暂停")
                }
                if showsLikeButton {
                    TrackRowFavoriteIcon(track: track)
                }
                #if os(iOS)
                localAudioStatusIcon
                #endif
                moreMenuButton
            } else if showsDuration {
                // End the duration and its playback replacement on the row's
                // trailing inset, mirroring the artwork on the leading inset,
                // so both columns of a two-column list look the same width.
                let showsTrailingPlayingIndicator = isCompact && isCurrent && !showsArtworkPlayingOverlay
                ZStack {
                    Text(Formatters.duration(track.duration))
                        .font(Theme.Typography.caption.monospacedDigit())
                        .foregroundStyle(!isCompact && style == .likedMusic ? .secondary : .tertiary)
                        .detailVibrantSecondary()
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .opacity(showsTrailingPlayingIndicator ? 0 : 1)
                        .accessibilityHidden(showsTrailingPlayingIndicator)
                    if showsTrailingPlayingIndicator {
                        PlayingIndicator(animating: rowPlayback.isAnimating)
                            .foregroundStyle(Theme.accent)
                            .accessibilityLabel(rowPlayback.isPlaying ? "正在播放" : "已暂停")
                    }
                }
                .frame(width: Self.durationColumnWidth)
            }
        }
    }

    @ViewBuilder
    private var localAudioStatusIcon: some View {
        if downloadState.isDownloaded {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .detailVibrantSecondary()
                .accessibilityLabel("已下载")
        } else if downloadState.isCached {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .detailVibrantSecondary()
                .accessibilityLabel("已缓存")
        }
    }

    private var menuPayload: TrackRowMenuPayload {
        TrackRowMenuPayload(
            track: track,
            versions: versions,
            needsNetwork: needsNetwork,
            isPlayable: isPlayable,
            removableFromPlaylistID: removableFromPlaylistID,
            isReducingRecommendation: isReducingRecommendation,
            openDestination: openDestination,
            onPlay: onPlay,
            onRemoved: onRemoved,
            onDeleteFromCloud: onDeleteFromCloud,
            onUnlike: onUnlike,
            onReduceRecommendation: onRecommendationReduced.map { handler in
                {
                    guard !isReducingRecommendation else { return }
                    let trackID = track.id
                    reducingRecommendationIDs.insert(trackID)
                    Task {
                        defer { reducingRecommendationIDs.remove(trackID) }
                        do {
                            let replacement = try await MusicLibrary.dislikeRecommendedSong(id: track.id)
                            handler(replacement)
                            ToastCenter.shared.show(String(localized: "已减少推荐"))
                        } catch {
                            ToastCenter.shared.show(error.localizedDescription)
                        }
                    }
                }
            }
        )
    }

    @ViewBuilder
    private var moreMenuButton: some View {
        #if os(macOS)
        // Build the macOS row menu lazily as a native NSMenu on click so hundreds
        // of visible/scrolled TrackRows never instantiate eager SwiftUI Menu trees.
        Button {
            TrackRowMacMenu.present(payload: menuPayload)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)
                .detailVibrantSecondary()
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("更多操作")
        #else
        Menu {
            TrackRowContextMenuContent(payload: menuPayload)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)
                .detailVibrantSecondary()
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .tint(.primary)
        .accessibilityLabel("更多操作")
        #endif
    }

    @ViewBuilder
    private func chartMovement(rank: Int) -> some View {
        if let ratio = chartGrowthRatio, ratio.isFinite {
            HStack(spacing: 2) {
                if ratio != 0 {
                    Image(systemName: ratio > 0 ? "arrowtriangle.up.fill" : "arrowtriangle.down.fill")
                        .font(.system(size: 7))
                }
                Text("\(abs(ratio).formatted(.number.precision(.fractionLength(0...1))))%")
                    .font(.system(size: 10).monospacedDigit())
            }
            .foregroundStyle(ratio > 0 ? Color.red : ratio < 0 ? Color.green : Color.secondary)
            .accessibilityLabel("涨跌幅 \(ratio.formatted())%")
        } else if let previousChartRank {
            if previousChartRank <= 0 {
                Text("NEW")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .accessibilityLabel("新上榜")
            } else {
                let change = previousChartRank - rank
                HStack(spacing: 2) {
                    if change != 0 {
                        Image(systemName: change > 0 ? "arrowtriangle.up.fill" : "arrowtriangle.down.fill")
                            .font(.system(size: 7))
                    }
                    Text(change == 0 ? "—" : String(abs(change)))
                        .font(.system(size: 10).monospacedDigit())
                }
                .foregroundStyle(change > 0 ? Color.red : change < 0 ? Color.green : Color.secondary)
                .accessibilityLabel(change == 0 ? "排名不变" : "\(change > 0 ? "上升" : "下降") \(abs(change)) 名")
            }
        } else {
            Text("—")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .accessibilityLabel("暂无排名变化数据")
        }
    }
}

private struct TrackRowAvailabilityEffect: ViewModifier {
    let needsNetwork: Bool
    let isPlayable: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if needsNetwork {
            content
                .opacity(0.38)
                .saturation(0.25)
        } else if !isPlayable {
            content
                .opacity(0.45)
        } else {
            content
        }
    }
}

private struct TrackRowMenuPayload {
    let track: Track
    let versions: [AggregateSearch.Hit<Track>]
    let needsNetwork: Bool
    let isPlayable: Bool
    let removableFromPlaylistID: Int?
    let isReducingRecommendation: Bool
    let openDestination: OpenDestinationAction
    let onPlay: () -> Void
    let onRemoved: (() -> Void)?
    let onDeleteFromCloud: ((Track) -> Void)?
    let onUnlike: ((Track) -> Void)?
    let onReduceRecommendation: (() -> Void)?
}

/// Extracted from `TrackRow` so SwiftUI keeps a tiny nominal type in
/// `.contextMenu` and only builds the 14-item menu hierarchy on demand.
private struct TrackRowContextMenuContent: View {
    let payload: TrackRowMenuPayload

    var body: some View {
        let track = payload.track
        let account = AccountStore.shared
        let player = PlayerService.shared
        Button { payload.onPlay() } label: {
            Label("播放", systemImage: "play")
        }
        .disabled(payload.needsNetwork || !payload.isPlayable)
        TrackDownloadActions(track: track, showsIcons: true)
        Button {
            player.addToPlayNext(track)
        } label: {
            Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
        }
        .disabled(payload.needsNetwork || !payload.isPlayable)
        if payload.versions.count > 1 {
            Menu {
                ForEach(payload.versions, id: \.provider) { version in
                    Button(version.provider.name) { player.play(tracks: [version.item], source: .none) }
                }
            } label: {
                Label("播放平台", systemImage: "square.stack")
            }
        }
        Divider()
        if account.provider(for: track).descriptor.offersSongRelatedPage {
            Button {
                payload.openDestination(.qqBrowse(.songRelated(track.id)))
            } label: {
                Label("歌曲相关内容", systemImage: "sparkles")
            }
        }
        let trackProvider = account.provider(for: track)
        if trackProvider.supportsFavoriteChanges || trackProvider.supports(.playlistTrackAddition) {
            Button {
                AddToPlaylistPresenter.shared.track = track
            } label: {
                Label("收藏…", systemImage: "text.badge.plus")
            }
        }
        if let onDeleteFromCloud = payload.onDeleteFromCloud {
            Button(role: .destructive) {
                onDeleteFromCloud(track)
            } label: {
                Label("从云盘中删除", systemImage: "trash")
            }
        }
        #if os(iOS)
        if let onUnlike = payload.onUnlike, trackProvider.supportsFavoriteChanges {
            Button(role: .destructive) {
                onUnlike(track)
            } label: {
                Label(String(localized: "移除\(trackProvider.name)喜欢"), systemImage: "heart.slash")
            }
        }
        #endif
        if let pid = payload.removableFromPlaylistID {
            Button(role: .destructive) {
                Task {
                    do {
                        try await MusicLibrary.playlistTracks(op: "del", playlistID: pid, trackIDs: [track.id])
                        payload.onRemoved?()
                        ToastCenter.shared.show(String(localized: "已从歌单中删除"))
                    } catch {
                        ToastCenter.shared.show(error.localizedDescription)
                    }
                }
            } label: {
                Label("从歌单中删除", systemImage: "trash")
            }
        }
        #if os(macOS)
        if !account.isLiked(track.id), let onReduce = payload.onReduceRecommendation {
            Button(role: .destructive, action: onReduce) {
                Label(String(localized: "减少推荐"), systemImage: "hand.thumbsdown")
            }
            .disabled(payload.isReducingRecommendation)
        }
        #endif
        Divider()
        if LocalImportedMusic.canOpenAlbum(for: track) {
            Button {
                LocalImportedMusic.shared.openAlbum(for: track) { payload.openDestination($0) }
            } label: {
                Label("查看专辑", systemImage: "music.note.list")
            }
        }
        let validArtists = LocalImportedMusic.navigableArtists(for: track)
        if validArtists.count == 1, let artist = validArtists.first {
            Button {
                LocalImportedMusic.shared.openArtist(artist, for: track) { payload.openDestination($0) }
            } label: {
                Label("查看歌手", systemImage: "music.mic")
            }
        } else if !validArtists.isEmpty {
            Menu {
                ForEach(Array(validArtists.enumerated()), id: \.offset) { _, artist in
                    Button {
                        LocalImportedMusic.shared.openArtist(artist, for: track) { payload.openDestination($0) }
                    } label: {
                        #if os(iOS)
                        Label(artist.name, systemImage: "music.mic")
                        #else
                        Text(artist.name)
                        #endif
                    }
                }
            } label: {
                Label("查看歌手", systemImage: "music.mic")
            }
        }
        if LocalImportedMusic.shared.isLocalImport(track.id) {
            Divider()
            LocalImportedTrackMenuItems(track: track)
        } else {
            #if os(macOS)
            Divider()
            Button {
                Platform.copyToPasteboard(string: "https://music.163.com/#/song?id=\(track.id)")
                ToastCenter.shared.show(String(localized: "链接已复制"))
            } label: {
                Label("复制链接", systemImage: "link")
            }
            #endif
        }
    }
}

#if os(macOS)
/// On-demand native `NSMenu` for macOS track-row `...` buttons: zero permanent
/// SwiftUI menu nodes or closures retained per row.
@MainActor
private enum TrackRowMacMenu {
    private final class ActionItem: NSMenuItem {
        private let handler: () -> Void

        init(title: String, systemImage: String? = nil, enabled: Bool = true, handler: @escaping () -> Void) {
            self.handler = handler
            super.init(title: title, action: #selector(invoke), keyEquivalent: "")
            self.target = self
            self.isEnabled = enabled
            if let systemImage {
                self.image = NSImage(systemSymbolName: systemImage, accessibilityDescription: nil)
            }
        }

        @available(*, unavailable)
        required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

        @objc private func invoke() {
            handler()
        }
    }

    static func present(payload: TrackRowMenuPayload) {
        let menu = buildMenu(for: payload)
        if let event = NSApp.currentEvent,
           let window = event.window ?? NSApp.keyWindow,
           let contentView = window.contentView {
            let point = contentView.convert(event.locationInWindow, from: nil)
            let dy: CGFloat = contentView.isFlipped ? 6 : -6
            menu.popUp(positioning: nil, at: NSPoint(x: point.x, y: point.y + dy), in: contentView)
        } else if let window = NSApp.keyWindow, let contentView = window.contentView {
            let mouse = window.convertPoint(fromScreen: NSEvent.mouseLocation)
            let point = contentView.convert(mouse, from: nil)
            menu.popUp(positioning: nil, at: point, in: contentView)
        }
    }

    private static func buildMenu(for payload: TrackRowMenuPayload) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let track = payload.track
        let account = AccountStore.shared
        let player = PlayerService.shared
        let canPlay = !payload.needsNetwork && payload.isPlayable

        menu.addItem(ActionItem(title: String(localized: "播放"), systemImage: "play", enabled: canPlay) {
            payload.onPlay()
        })

        appendDownloadItems(to: menu, track: track, openDestination: payload.openDestination)

        menu.addItem(ActionItem(title: String(localized: "下一首播放"),
                                systemImage: "text.line.first.and.arrowtriangle.forward",
                                enabled: canPlay) {
            player.addToPlayNext(track)
        })

        if payload.versions.count > 1 {
            let sub = NSMenu()
            sub.autoenablesItems = false
            for version in payload.versions {
                sub.addItem(ActionItem(title: version.provider.name) {
                    player.play(tracks: [version.item], source: .none)
                })
            }
            let item = NSMenuItem(title: String(localized: "播放平台"), action: nil, keyEquivalent: "")
            item.image = NSImage(systemSymbolName: "square.stack", accessibilityDescription: nil)
            item.submenu = sub
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let trackProvider = account.provider(for: track)
        if trackProvider.descriptor.offersSongRelatedPage {
            menu.addItem(ActionItem(title: String(localized: "歌曲相关内容"), systemImage: "sparkles") {
                payload.openDestination(.qqBrowse(.songRelated(track.id)))
            })
        }
        if trackProvider.supportsFavoriteChanges || trackProvider.supports(.playlistTrackAddition) {
            menu.addItem(ActionItem(title: String(localized: "收藏…"), systemImage: "text.badge.plus") {
                AddToPlaylistPresenter.shared.track = track
            })
        }
        if let onDeleteFromCloud = payload.onDeleteFromCloud {
            menu.addItem(ActionItem(title: String(localized: "从云盘中删除"), systemImage: "trash") {
                onDeleteFromCloud(track)
            })
        }
        if let pid = payload.removableFromPlaylistID {
            menu.addItem(ActionItem(title: String(localized: "从歌单中删除"), systemImage: "trash") {
                Task {
                    do {
                        try await MusicLibrary.playlistTracks(op: "del", playlistID: pid, trackIDs: [track.id])
                        payload.onRemoved?()
                        ToastCenter.shared.show(String(localized: "已从歌单中删除"))
                    } catch {
                        ToastCenter.shared.show(error.localizedDescription)
                    }
                }
            })
        }
        if !account.isLiked(track.id), let onReduce = payload.onReduceRecommendation {
            menu.addItem(ActionItem(title: String(localized: "减少推荐"),
                                    systemImage: "hand.thumbsdown",
                                    enabled: !payload.isReducingRecommendation,
                                    handler: onReduce))
        }

        menu.addItem(.separator())

        if LocalImportedMusic.canOpenAlbum(for: track) {
            menu.addItem(ActionItem(title: String(localized: "查看专辑"), systemImage: "music.note.list") {
                LocalImportedMusic.shared.openAlbum(for: track) { payload.openDestination($0) }
            })
        }
        let validArtists = LocalImportedMusic.navigableArtists(for: track)
        if validArtists.count == 1, let artist = validArtists.first {
            menu.addItem(ActionItem(title: String(localized: "查看歌手"), systemImage: "music.mic") {
                LocalImportedMusic.shared.openArtist(artist, for: track) { payload.openDestination($0) }
            })
        } else if !validArtists.isEmpty {
            let sub = NSMenu()
            sub.autoenablesItems = false
            for artist in validArtists {
                sub.addItem(ActionItem(title: artist.name) {
                    LocalImportedMusic.shared.openArtist(artist, for: track) { payload.openDestination($0) }
                })
            }
            let item = NSMenuItem(title: String(localized: "查看歌手"), action: nil, keyEquivalent: "")
            item.image = NSImage(systemSymbolName: "music.mic", accessibilityDescription: nil)
            item.submenu = sub
            menu.addItem(item)
        }

        menu.addItem(.separator())

        if LocalImportedMusic.shared.isLocalImport(track.id) {
            let local = LocalImportedMusic.shared
            let isBusy = local.busyTrackIDs.contains(track.id)
            menu.addItem(ActionItem(
                title: isBusy ? String(localized: "正在处理…") : String(localized: "匹配媒体信息"),
                systemImage: "wand.and.stars",
                enabled: !isBusy
            ) {
                local.matchMetadata(for: track.id)
            })
            menu.addItem(ActionItem(title: String(localized: "移除媒体信息"), systemImage: "tag.slash", enabled: !isBusy) {
                local.stripMetadata(for: track.id)
            })
            menu.addItem(ActionItem(title: String(localized: "重命名文件"), systemImage: "pencil", enabled: !isBusy) {
                local.presentRenameAlert(for: track.id)
            })
            menu.addItem(ActionItem(title: String(localized: "移除文件"), systemImage: "trash", enabled: !isBusy) {
                Task {
                    let removed = await DownloadManager.shared.deleteLocalAudio(trackIDs: [track.id])
                    ToastCenter.shared.show(removed ? String(localized: "已移除本地文件") : String(localized: "移除文件失败"))
                }
            })
        } else {
            menu.addItem(ActionItem(title: String(localized: "复制链接"), systemImage: "link") {
                Platform.copyToPasteboard(string: "https://music.163.com/#/song?id=\(track.id)")
                ToastCenter.shared.show(String(localized: "链接已复制"))
            })
        }

        return menu
    }

    private static func appendDownloadItems(
        to menu: NSMenu,
        track: Track,
        openDestination: OpenDestinationAction
    ) {
        guard !LocalImportedMusic.shared.isLocalImport(track.id),
              track.platformSong?.kugou?.cloud == nil else { return }
        let downloads = DownloadManager.shared
        let state = downloads.trackState(for: track)
        let activeStatuses: [DownloadStatus] = [.queued, .resolving, .downloading, .verifying, .waitingNetwork]

        if state.isDownloaded {
            let sub = NSMenu()
            sub.autoenablesItems = false
            if let jobID = state.jobID, let status = state.status, activeStatuses.contains(status) {
                if status != .verifying {
                    sub.addItem(ActionItem(title: String(localized: "暂停下载"), systemImage: "pause") {
                        Task { await downloads.pause(jobID) }
                    })
                }
                sub.addItem(ActionItem(title: String(localized: "取消下载"), systemImage: "xmark") {
                    Task { await downloads.cancel(jobID) }
                })
                sub.addItem(.separator())
            }
            sub.addItem(ActionItem(title: String(localized: "下载其他音质"), systemImage: "arrow.down.circle") {
                MeteredDownloadCenter.shared.chooseSource(for: track)
            })
            sub.addItem(ActionItem(title: String(localized: "查看下载"), systemImage: "arrow.down.circle.fill") {
                openDestination(.downloaded)
            })
            sub.addItem(.separator())
            if state.downloadedAssets.count > 1 {
                for asset in state.downloadedAssets {
                    let title = String(localized: "移除\(asset.displayQuality)（\(asset.formattedSize)）")
                    sub.addItem(ActionItem(title: title, systemImage: "trash") {
                        Task { await downloads.deleteLocalAudio(assetID: asset.id, trackID: asset.trackID) }
                    })
                }
            } else {
                sub.addItem(ActionItem(title: String(localized: "移除下载"), systemImage: "trash") {
                    Task {
                        let ids = Set(downloads.matchingOfflineTrackIDs(for: track, downloadedOnly: true))
                        _ = await downloads.deleteLocalAudio(trackIDs: ids)
                    }
                })
            }
            let item = NSMenuItem(title: String(localized: "下载…"), action: nil, keyEquivalent: "")
            item.image = NSImage(systemSymbolName: "arrow.down.circle.fill", accessibilityDescription: nil)
            item.submenu = sub
            menu.addItem(item)
        } else if let jobID = state.jobID, let status = state.status, activeStatuses.contains(status) {
            if status != .verifying {
                menu.addItem(ActionItem(title: String(localized: "暂停下载"), systemImage: "pause") {
                    Task { await downloads.pause(jobID) }
                })
            }
            menu.addItem(ActionItem(title: String(localized: "取消下载"), systemImage: "xmark") {
                Task { await downloads.cancel(jobID) }
            })
        } else if state.jobID != nil, let status = state.status, status.canResume {
            menu.addItem(ActionItem(title: String(localized: "查看下载"), systemImage: "arrow.down.circle") {
                openDestination(.downloaded)
            })
        } else {
            menu.addItem(ActionItem(title: String(localized: "下载…"), systemImage: "arrow.down.circle") {
                MeteredDownloadCenter.shared.chooseSource(for: track)
            })
        }
    }
}
#endif

/// Observes `AccountStore` only for rows that actually display the favorite icon,
/// so shelves with `showsLikeButton == false` never rebuild on library refreshes.
private struct TrackRowFavoriteIcon: View {
    let track: Track
    @EnvironmentObject private var account: AccountStore

    var body: some View {
        if account.provider(for: track).supportsFavoriteChanges, account.isLiked(track.id) {
            PlayerFavoriteIcon(liked: true, size: 16, tint: Theme.accent)
                .frame(width: 20, height: 20)
                .allowsHitTesting(false)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("已收藏")
        }
    }
}

// MARK: - Playing indicator

/// The four bars beside the row that's playing.
///
/// Deliberately not a SwiftUI animation. Driving these from `TimelineView` —
/// as this did for a long time — makes SwiftUI re-evaluate and re-lay-out the
/// enclosing tree on every tick, and with the now-playing page presented as an
/// overlay that tree is the entire window. Profiling put the cost at roughly
/// 30% of a core, for four 14pt bars.
///
/// Scaling plain `CALayer`s instead is a compositing change: no `draw`, no
/// layout invalidation, nothing above it in the tree ever learns a frame
/// happened.
struct PlayingIndicator: View {
    var animating: Bool
    var color: Color
    @Environment(\.isMainTabVisible) private var isMainTabVisible
    @Environment(\.tabVisibility) private var tabVisibility

    init(animating: Bool, color: Color = Theme.accent) {
        self.animating = animating
        self.color = color
    }

    var body: some View {
        SpectrumBars(animating: animating && isMainTabVisible, color: color, tabVisibility: tabVisibility)
            .frame(width: SpectrumBarsView.width, height: SpectrumBarsView.maxHeight)
    }
}

#if os(macOS)
private struct SpectrumBars: NSViewRepresentable {
    var animating: Bool
    let color: Color
    let tabVisibility: TabVisibility?
    func makeNSView(context: Context) -> SpectrumBarsView { SpectrumBarsView(color: color) }
    func updateNSView(_ view: SpectrumBarsView, context: Context) {
        view.update(animating: animating, color: color, tabVisibility: tabVisibility)
    }
    static func dismantleNSView(_ view: SpectrumBarsView, coordinator: ()) {
        view.update(animating: false, tabVisibility: nil)
    }
}
#else
private struct SpectrumBars: UIViewRepresentable {
    var animating: Bool
    let color: Color
    let tabVisibility: TabVisibility?
    func makeUIView(context: Context) -> SpectrumBarsView { SpectrumBarsView(color: color) }
    func updateUIView(_ view: SpectrumBarsView, context: Context) {
        view.update(animating: animating, color: color, tabVisibility: tabVisibility)
    }
    static func dismantleUIView(_ view: SpectrumBarsView, coordinator: ()) {
        view.update(animating: false, tabVisibility: nil)
    }
}
#endif

final class SpectrumBarsView: PlatformView {
    static let minHeight: CGFloat = 3
    static let maxHeight: CGFloat = 14
    static let barWidth: CGFloat = 2.5
    static let spacing: CGFloat = 2
    static let width =
        CGFloat(AudioSpectrum.bandCount) * barWidth
        + CGFloat(AudioSpectrum.bandCount - 1) * spacing

    private var bars: [CALayer] = []
    private var currentColor: Color = Theme.accent
    private var timer: Timer?
    private var startedAt = CACurrentMediaTime()
    private let spectrumConsumerID = UUID()
    private var isConsumerActive = false
    private var tabVisibility: TabVisibility?
    private var tabObserver: AnyCancellable?
    private var isTabVisible: Bool { tabVisibility?.isVisible.value ?? true }
    #if os(macOS)
    private var visibilityObserver: AnyCancellable?
    private var nowPlayingObserver: AnyCancellable?
    private var windowObservers: [NSObjectProtocol] = []
    #else
    private var backgroundObservers: [NSObjectProtocol] = []
    #endif

    var animating = false {
        didSet {
            guard animating != oldValue else { return }
            syncTimerState()
        }
    }

    func update(animating: Bool, color: Color? = nil, tabVisibility: TabVisibility?) {
        if let color, color != currentColor {
            currentColor = color
            let cgColor = PlatformColor(color).cgColor
            for bar in bars {
                bar.backgroundColor = cgColor
            }
        }
        var needsSync = false
        if tabVisibility !== self.tabVisibility {
            self.tabVisibility = tabVisibility
            tabObserver = tabVisibility?.isVisible.dropFirst().sink { [weak self] _ in
                MainActor.assumeIsolated { self?.syncTimerState() }
            }
            needsSync = true
        }
        if animating != self.animating {
            self.animating = animating
            needsSync = false
        }
        if needsSync {
            syncTimerState()
        }
    }

    init(color: Color = Theme.accent) {
        super.init(frame: CGRect(x: 0, y: 0, width: Self.width, height: Self.maxHeight))
        #if os(macOS)
        wantsLayer = true
        visibilityObserver = MainWindowVisibility.shared.$isVisible
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.syncTimerState() }
            }
        nowPlayingObserver = PlayerChromeState.shared.$showNowPlaying
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.syncTimerState() }
            }
        #else
        let center = NotificationCenter.default
        backgroundObservers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.syncTimerState() }
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.syncTimerState() }
            },
        ]
        #endif
        buildBars(color: color)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        timer?.invalidate()
        AudioSpectrum.setConsumer(spectrumConsumerID, active: false)
        let center = NotificationCenter.default
        #if os(macOS)
        for observer in windowObservers { center.removeObserver(observer) }
        #else
        for observer in backgroundObservers { center.removeObserver(observer) }
        #endif
    }

    #if os(macOS)
    private func refreshMacObservers() {
        let center = NotificationCenter.default
        for observer in windowObservers { center.removeObserver(observer) }
        windowObservers.removeAll()
        guard let window else { return }
        for name in [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.didResizeNotification
        ] {
            windowObservers.append(center.addObserver(
                forName: name,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.syncTimerState() }
            })
        }
        var ancestor = superview
        while let view = ancestor {
            if let scroll = view as? NSScrollView {
                let clip = scroll.contentView
                clip.postsBoundsChangedNotifications = true
                windowObservers.append(center.addObserver(
                    forName: NSView.boundsDidChangeNotification,
                    object: clip,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.syncTimerState() }
                })
            }
            ancestor = view.superview
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshMacObservers()
        syncTimerState()
        if window != nil {
            // Re-check once after SwiftUI finishes positioning the hosting subtree
            // inside its enclosing scroll view so newly attached rows never stay
            // stuck in an empty initial visibleRect.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil else { return }
                self.refreshMacObservers()
                self.syncTimerState()
            }
        }
    }

    override func viewDidHide() {
        super.viewDidHide()
        syncTimerState()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        syncTimerState()
    }
    #else
    override func didMoveToWindow() {
        super.didMoveToWindow()
        syncTimerState()
    }
    #endif

    private func syncTimerState() {
        #if os(macOS)
        let coveredByNowPlaying = tabVisibility != nil && PlayerChromeState.shared.showNowPlaying
        let windowVisible = window.map {
            $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible)
        } ?? false
        let onScreen = !isHiddenOrHasHiddenAncestor && !bounds.isEmpty && !visibleRect.isEmpty
        let visible = windowVisible && MainWindowVisibility.shared.isVisible
            && isTabVisible && !coveredByNowPlaying && onScreen
        #else
        let visible = window != nil && UIApplication.shared.applicationState != .background && isTabVisible
        #endif
        let shouldRun = animating && visible
        if shouldRun != isConsumerActive {
            isConsumerActive = shouldRun
            AudioSpectrum.setConsumer(spectrumConsumerID, active: shouldRun)
        }
        if shouldRun {
            start()
        } else {
            stop()
        }
    }

    /// `NSView.layer` is optional; `UIView.layer` is not.
    private var hostLayer: CALayer? { layer }

    private func buildBars(color: Color) {
        guard let host = hostLayer else { return }
        currentColor = color
        let color = PlatformColor(color).cgColor
        for _ in 0..<AudioSpectrum.bandCount {
            let bar = CALayer()
            bar.backgroundColor = color
            bar.cornerRadius = 1
            // Centered anchor so a scale grows the bar symmetrically.
            bar.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            bar.bounds = CGRect(x: 0, y: 0, width: Self.barWidth, height: Self.maxHeight)
            host.addSublayer(bar)
            bars.append(bar)
        }
        apply(scaleForAll: Self.minHeight / Self.maxHeight)
    }

    #if os(macOS)
    override func layout() {
        super.layout()
        positionBars()
        syncTimerState()
    }
    #else
    override func layoutSubviews() {
        super.layoutSubviews()
        positionBars()
    }
    #endif

    private func positionBars() {
        for (i, bar) in bars.enumerated() {
            bar.position = CGPoint(
                x: CGFloat(i) * (Self.barWidth + Self.spacing) + Self.barWidth / 2,
                y: bounds.midY)
        }
    }

    private func start() {
        guard timer == nil else { return }
        startedAt = CACurrentMediaTime()
        // Common mode so the bars keep moving while a list is being scrolled.
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stop() {
        guard timer != nil else { return }
        timer?.invalidate()
        timer = nil
        apply(scaleForAll: Self.minHeight / Self.maxHeight)
    }

    @MainActor
    private func tick() {
        let spectrum = AudioSpectrum.shared
        let live: Bool
        switch spectrum.tapState {
        case .tapped:
            // Samples may still be a few hundred milliseconds out while the
            // source buffers. Hold still through that rather than animating,
            // which reads as a glitch right as a song starts.
            live = spectrum.isLive
            guard live else {
                apply(scaleForAll: Self.minHeight / Self.maxHeight)
                return
            }
        case .untappable:
            live = false
        case .idle, .preparing:
            // Not yet known whether this source can be tapped.
            apply(scaleForAll: Self.minHeight / Self.maxHeight)
            return
        }

        let elapsed = CACurrentMediaTime() - startedAt
        let span = Self.maxHeight - Self.minHeight

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, bar) in bars.enumerated() {
            // Real band levels when the tap is feeding us; otherwise the old
            // decorative sine, so untappable sources still look alive.
            let level = live
                ? CGFloat(spectrum.level(at: i))
                : CGFloat(abs(sin(elapsed * 2.4 + Double(i) * 0.9)))
            let height = Self.minHeight + span * level
            bar.transform = CATransform3DMakeScale(1, height / Self.maxHeight, 1)
        }
        CATransaction.commit()
    }

    private func apply(scaleForAll scale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for bar in bars {
            bar.transform = CATransform3DMakeScale(1, scale, 1)
        }
        CATransaction.commit()
    }
}

// MARK: - Track list

struct TrackListView: View {
    struct HorizontalLayout {
        let rows: Int
        let columnWidth: CGFloat
        let rowHeight: CGFloat
    }

    enum Layout {
        case stack
        #if os(macOS)
        /// One reusable native table cell, retaining the complete playback queue.
        case singleRow(Int)
        #endif
    }

    private let rowSpacing: CGFloat = 1

    let tracks: [Track]
    var displayLimit: Int?
    /// History can contain the same song more than once; retain each record's identity.
    var rowIDs: [String]? = nil
    var style: TrackRowStyle = .full
    var showsLikeButton = true
    var showsAlbumSubtitle = false
    var customSubtitle: ((Track) -> String?)? = nil
    var showsMoreMenu = false
    var omittedArtistName: String? = nil
    var columns = 1
    /// Defaults to the shared iPad library style, including horizontal song shelves.
    var showsRowSeparators: Bool? = nil
    var source: PlaySource = .none
    /// The place this list belongs to, for the Dock menu's recents.
    var context: PlayContext?
    /// Queue started by tapping a row; defaults to the displayed tracks, so a
    /// filtered list can still play its whole collection.
    var playbackQueue: [Track]?
    var removableFromPlaylistID: Int?
    var onRemoved: ((Track) -> Void)?
    var onDeleteFromCloud: ((Track) -> Void)?
    var onUnlike: ((Track) -> Void)?
    var recommendationContext: RecommendationContext?
    var onRecommendationReduced: ((Track, Track) -> Void)?
    var trailingText: ((Track) -> String?)?
    var onLastTrackAppear: (() -> Void)?
    var selection: Binding<Set<Int>>?
    var layout: Layout = .stack
    var horizontalLayout: HorizontalLayout?
    var alphabetSections: [AlphabetSection]? = nil
    var onPlayTrack: (() -> Void)? = nil

    // Playback state belongs to TrackRow; the list only starts playback.
    private let player = PlayerService.shared
    var libraryLayout = MusicLibraryTrackLayout()
    @Environment(\.colorScheme) private var colorScheme
    #if os(iOS)
    private static let bodyFontMetrics = UIFontMetrics(forTextStyle: .body)
    #endif

    private var showsColumnSeparator: Bool {
        libraryLayout.usesPanel && (style == .likedMusic || style == .albumTrack) && columns == 2 && tracks.count > 1
    }

    @ViewBuilder
    var body: some View {
        if let horizontalLayout {
            let rows = max(1, horizontalLayout.rows)
            let count = min(tracks.count, displayLimit ?? tracks.count)
            let columns = (count + rows - 1) / rows
            LazyHStack(alignment: .top, spacing: Theme.Spacing.group) {
                ForEach(0..<columns, id: \.self) { column in
                    let start = column * rows
                    let end = min(start + rows, count)
                    VStack(alignment: .leading, spacing: rowSpacing) {
                        ForEach(start..<end, id: \.self) { index in
                            row(at: index)
                        }
                    }
                    .frame(width: horizontalLayout.columnWidth, alignment: .topLeading)
                }
            }
            .compatScrollTargetLayout()
        } else {
            switch layout {
            case .stack:
                if columns > 1 {
                    // One column geometry for every multi-column song list and
                    // its loading skeleton, whatever the track count.
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: MusicLibraryTrackLayout.dividedColumnSpacing), count: columns),
                              alignment: .leading, spacing: rowSpacing) {
                        rows(in: tracks.indices)
                    }
                    .overlay {
                        if showsColumnSeparator {
                            // Keep the divider inside the scrolling song grid, away from the header.
                            // Rows are symmetric, so the gap's center is also the visual center.
                            Rectangle()
                                .fill(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.12))
                                .blendMode(colorScheme == .dark ? .plusLighter : .plusDarker)
                                .frame(width: 0.5)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                } else if let alphabetSections, !alphabetSections.isEmpty {
                    LazyVStack(alignment: .leading, spacing: rowSpacing) {
                        ForEach(alphabetSections) { section in
                            Text(section.letter)
                                .font(Theme.Typography.secondary.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .detailVibrantSecondary()
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, Theme.Layout.trackRowHorizontalInset)
                                .padding(.top, section.range.lowerBound == 0 ? 4 : 14)
                                .padding(.bottom, 4)
                                .id(AlphabetScrollAnchor.section(section.letter))
                            rows(in: section.range)
                        }
                    }
                } else {
                    LazyVStack(spacing: rowSpacing) { rows(in: tracks.indices) }
                }
            #if os(macOS)
            case .singleRow(let index):
                // The native table already provides one reusable cell. A keyed
                // ForEach here would discard the entire row graph on every reuse.
                row(at: index)
            #endif
            }
        }
    }

    private struct LazyIndexedRows: RandomAccessCollection {
        struct Element: Identifiable {
            let index: Int
            let id: TrackListRowID
        }
        let tracks: [Track]
        let rowIDs: [String]?
        let range: Range<Int>
        var startIndex: Int { range.lowerBound }
        var endIndex: Int { range.upperBound }
        subscript(position: Int) -> Element {
            if let custom = rowIDs?[position] {
                return Element(index: position, id: TrackListRowID(custom: custom, trackID: 0))
            }
            return Element(index: position, id: TrackListRowID(custom: nil, trackID: tracks[position].id))
        }
    }

    private func rows(in range: Range<Int>) -> some View {
        ForEach(LazyIndexedRows(tracks: tracks, rowIDs: rowIDs, range: range)) { element in
            row(at: element.index)
        }
    }

    private func row(at index: Int) -> some View {
        let track = tracks[index]
        let recommendationHandler = onRecommendationReduced
        let row = TrackRow(
            track: track,
            index: style == .albumTrack ? (track.trackNo > 0 ? track.trackNo : index + 1) : index + 1,
            style: style,
            showsLikeButton: showsLikeButton,
            showsAlbumSubtitle: showsAlbumSubtitle,
            customSubtitle: customSubtitle?(track),
            showsMoreMenu: showsMoreMenu,
            omittedArtistName: omittedArtistName,
            trailingText: trailingText?(track),
            removableFromPlaylistID: removableFromPlaylistID,
            onRemoved: { onRemoved?(track) },
            onRecommendationReduced: recommendationContext == nil || recommendationHandler == nil
                ? nil
                : { replacement in recommendationHandler?(track, replacement) },
            onDeleteFromCloud: onDeleteFromCloud,
            onUnlike: onUnlike
        ) {
            player.play(tracks: playbackQueue ?? tracks, source: source, startAt: track,
                        context: context)
            onPlayTrack?()
        }
        return VStack(spacing: 0) {
            if let selection {
                let selected = selection.wrappedValue.contains(track.id)
                Button {
                    if selected { selection.wrappedValue.remove(track.id) }
                    else { selection.wrappedValue.insert(track.id) }
                } label: {
                    HStack(spacing: 0) {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 20))
                            .foregroundStyle(selected ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.secondary))
                            .detailVibrantSecondary(!selected)
                            .frame(width: 32)
                        row.disabled(true).allowsHitTesting(false).accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("\(track.name), \(track.artistNames)"))
                .accessibilityValue(selected ? Text("已选择") : Text("未选择"))
                .accessibilityIdentifier("select-download-\(track.id)")
            } else { row }
        }
        .onAppear {
            if index == tracks.count - 1 { onLastTrackAppear?() }
        }
        .overlay(alignment: .bottom) {
            if (showsRowSeparators ?? (libraryLayout.usesPanel && (style == .likedMusic || style == .albumTrack))),
               hasFollowingRow(at: index) {
                MusicLibrarySeparator(
                    leadingInset: separatorLeadingInset + (selection == nil ? 0 : 32),
                    trailingInset: Theme.Layout.trackRowHorizontalInset)
            }
        }
    }

    private var separatorLeadingInset: CGFloat {
        if style == .albumTrack {
            return Theme.Layout.trackRowHorizontalInset + 28 + Theme.Spacing.control
        }
        #if os(iOS)
        return Theme.Layout.trackRowHorizontalInset + Theme.Layout.trackArtworkSize * Self.bodyFontMetrics.scaledValue(for: 1) + Theme.Spacing.control
        #else
        return 10 + 48 + 12
        #endif
    }

    private func hasFollowingRow(at index: Int) -> Bool {
        if let horizontalLayout {
            // A horizontal grid fills each column from top to bottom.
            let rows = max(1, horizontalLayout.rows)
            return index % rows < rows - 1 && index + 1 < tracks.count
        }
        if columns == 1, let alphabetSections, !alphabetSections.isEmpty {
            if alphabetSections.contains(where: { $0.range.upperBound == index + 1 }) {
                return false
            }
        }
        return index + max(1, columns) < tracks.count
    }

}

// MARK: - Add to playlist

/// One window-level sheet for every song row. A `.sheet` on each row gives
/// dozens of on-screen rows their own presentation host.
@MainActor
final class AddToPlaylistPresenter: ObservableObject {
    static let shared = AddToPlaylistPresenter()
    @Published var track: Track?
}

struct AddToPlaylistPresentation: ViewModifier {
    @ObservedObject private var presenter = AddToPlaylistPresenter.shared

    func body(content: Content) -> some View {
        content.sheet(item: $presenter.track) { track in
            AddToPlaylistSheet(track: track)
        }
    }
}

struct AddToPlaylistSheet: View {
    let track: Track
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        sheetContent
            #if os(iOS)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            #endif
    }

    @ViewBuilder
    private var sheetContent: some View {
        #if os(iOS)
        if #available(iOS 16.4, *) {
            content.presentationBackground(Theme.barMaterial)
        } else {
            content.background(Theme.barMaterial)
        }
        #else
        content.background(Theme.barMaterial)
        #endif
    }

    private var content: some View {
        AddToPlaylistContent(track: track) { dismiss() }
            #if os(iOS)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            #else
            .frame(width: 440, height: 540)
            #endif
    }
}

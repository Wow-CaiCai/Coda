import SwiftUI
#if os(iOS)
import ObjectiveC
import UIKit
#endif

/// The iPad queue shares the player's backdrop and replaces its lyric column.
/// There is no navigation container, sheet chrome, or separate background.
struct IOSInlinePlaybackQueueView: View {
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @Environment(\.nowPlayingFlushPanelEdges) private var flushPanelEdges
    @Environment(\.nowPlayingHeaderSpacing) private var headerSpacing
    @State private var rows: [InlineQueueItem] = []

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.component) {
            HStack(alignment: .lastTextBaseline, spacing: Theme.Spacing.small) {
                Text("待播清单")
                    .font(Theme.Typography.sectionTitle.weight(.bold))
                Spacer(minLength: 8)
                Text("\(player.upcomingTracks.count) 首歌曲")
                    .font(Theme.Typography.secondary.weight(.medium))
                    .foregroundStyle(.white.opacity(0.55))
            }
            .frame(minHeight: 32, alignment: .center)
            .padding(.horizontal, flushPanelEdges ? 0 : Theme.Spacing.small)

            let showsLikedIcon = !account.isLikedPlaylist(source: player.source)
            List {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, item in
                    InlineQueueTrackRow(
                        track: item.track,
                        upcomingIndex: index,
                        showsLikedIcon: showsLikedIcon,
                        canMoveUp: index > 0,
                        canMoveDown: index + 1 < rows.count,
                        onJump: { player.jumpToUpcoming(at: index, matching: item.track.id) },
                        onRemove: { player.removeUpcoming(at: index, matching: item.track.id) },
                        onMoveUp: { moveRow(at: index, to: index - 1) },
                        onMoveDown: { moveRow(at: index, to: index + 2) }
                    )
                        .overlay(alignment: .bottom) {
                            if index + 1 < rows.count {
                                Rectangle()
                                    .fill(Color.white.opacity(0.14))
                                    .frame(height: 0.5)
                                    .padding(.leading, 48 + Theme.Spacing.control)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                        }
                        .listRowInsets(EdgeInsets(top: 0, leading: flushPanelEdges ? 0 : 8, bottom: 0, trailing: flushPanelEdges ? 0 : 8))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        #if os(iOS)
                        .contentShape(.dragPreview, Rectangle())
                        .background(QueueReorderCellAppearance())
                        #endif
                }
                .onMove { offsets, destination in
                    if player.moveUpcoming(from: offsets, to: destination, matching: rows.map { $0.track.id }) {
                        rows.move(fromOffsets: offsets, toOffset: destination)
                    } else {
                        reconcile(player.upcomingTracks)
                    }
                }
                if rows.isEmpty {
                    Text(player.currentTrack == nil ? "播放队列是空的" : "没有待播歌曲")
                        .font(Theme.Typography.body)
                        .foregroundStyle(.white.opacity(0.55))
                        .frame(maxWidth: .infinity, minHeight: 140)
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
                PlaybackHandoffList()
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .mask {
                LinearGradient(stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black, location: 0.025),
                    .init(color: .black, location: 0.91),
                    .init(color: .clear, location: 1)
                ], startPoint: .top, endPoint: .bottom)
            }
            #if os(iOS)
            .environment(\.editMode, .constant(.active))
            #endif
        }
        .foregroundStyle(.white)
        .padding(.horizontal, flushPanelEdges ? 0 : Theme.Layout.trackListInset)
        .padding(.top, titleTopPadding)
        .accessibilityIdentifier("inlinePlaybackQueue")
        .onAppear { reconcile(player.upcomingTracks) }
        .onChange(of: player.upcomingTracks) { reconcile($0) }
    }

    private var titleTopPadding: CGFloat {
        if let headerSpacing {
            return max(0, Theme.Spacing.component + Theme.Spacing.control - headerSpacing)
        }
        return flushPanelEdges ? 0 : Theme.Spacing.component
    }

    /// Keep a distinct identity per occurrence, including duplicate songs,
    /// so native drag reordering moves the same row throughout the gesture.
    private func reconcile(_ tracks: [Track]) {
        var available = Dictionary(grouping: rows, by: { $0.track.id })
        rows = tracks.map { track in
            if var matches = available[track.id], !matches.isEmpty {
                var item = matches.removeFirst()
                available[track.id] = matches
                item.track = track
                return item
            }
            return InlineQueueItem(track: track)
        }
    }

    private func moveRow(at index: Int, to destination: Int) {
        let offsets = IndexSet(integer: index)
        if player.moveUpcoming(from: offsets, to: destination, matching: rows.map { $0.track.id }) {
            withAnimation(.easeInOut(duration: 0.2)) {
                rows.move(fromOffsets: offsets, toOffset: destination)
            }
        }
    }
}

private struct InlineQueueTrackRow: View {
    let track: Track
    let upcomingIndex: Int
    let showsLikedIcon: Bool
    let canMoveUp: Bool
    let canMoveDown: Bool
    let onJump: () -> Void
    let onRemove: () -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void

    @ObservedObject private var downloadState: TrackDownloadState

    init(track: Track, upcomingIndex: Int, showsLikedIcon: Bool, canMoveUp: Bool, canMoveDown: Bool,
         onJump: @escaping () -> Void, onRemove: @escaping () -> Void,
         onMoveUp: @escaping () -> Void, onMoveDown: @escaping () -> Void) {
        self.track = track
        self.upcomingIndex = upcomingIndex
        self.showsLikedIcon = showsLikedIcon
        self.canMoveUp = canMoveUp
        self.canMoveDown = canMoveDown
        self.onJump = onJump
        self.onRemove = onRemove
        self.onMoveUp = onMoveUp
        self.onMoveDown = onMoveDown
        _downloadState = ObservedObject(wrappedValue: DownloadManager.shared.trackState(for: track))
    }

    private var needsNetwork: Bool { downloadState.needsNetwork }

    var body: some View {
        Button {
            guard !needsNetwork else { return }
            onJump()
        } label: {
            HStack(spacing: Theme.Spacing.control) {
                CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(144), animated: false)
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                    Text(track.name)
                        .font(Theme.Typography.body.weight(.medium))
                        .foregroundStyle(.white.opacity(0.95))
                    Text(track.artistNames)
                        .font(Theme.Typography.secondary)
                        .foregroundStyle(.white.opacity(0.55))
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

                InlineQueueStatusIcons(track: track, downloadState: downloadState, showsLikedIcon: showsLikedIcon)
            }
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(InlineQueueOfflineEffect(needsNetwork: needsNetwork))
        .disabled(needsNetwork)
        .allowsHitTesting(!needsNetwork)
        .contextMenu {
            Button(role: .destructive, action: onRemove) {
                Label("从待播清单移除", systemImage: "minus.circle")
            }
        }
        .accessibilityAction(named: Text("上移")) {
            if canMoveUp { onMoveUp() }
        }
        .accessibilityAction(named: Text("下移")) {
            if canMoveDown { onMoveDown() }
        }
    }
}

private struct InlineQueueStatusIcons: View {
    let track: Track
    @ObservedObject var downloadState: TrackDownloadState
    let showsLikedIcon: Bool
    @EnvironmentObject private var account: AccountStore

    private var isLiked: Bool {
        account.provider(for: track).supportsFavoriteChanges && account.isLiked(track.id)
    }

    var body: some View {
        let showsLiked = showsLikedIcon && isLiked
        let showsDownloaded = downloadState.isDownloaded
        let showsCached = !showsDownloaded && downloadState.isCached
        if showsLiked || showsDownloaded || showsCached {
            HStack(spacing: 10) {
                if showsLiked {
                    PlayerFavoriteIcon(liked: true, size: 13, tint: .white.opacity(0.65))
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("已收藏")
                }
                if showsDownloaded {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.55))
                        .accessibilityLabel("已下载")
                } else if showsCached {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.55))
                        .accessibilityLabel("已缓存")
                }
            }
            .padding(.trailing, 10)
            .allowsHitTesting(false)
        }
    }
}

private struct InlineQueueOfflineEffect: ViewModifier {
    let needsNetwork: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if needsNetwork {
            content
                .opacity(0.38)
                .saturation(0.25)
        } else {
            content
        }
    }
}

private struct InlineQueueItem: Identifiable {
    let id = UUID()
    var track: Track
}

#if os(iOS)
/// Replaces UIKit's default opaque dark-gray lift/reorder cell backdrop and
/// shadow inside `List` with a flat, sharp-cornered, shadowless translucent
/// highlight that blends cleanly with the Now Playing artwork background.
private struct QueueReorderCellAppearance: UIViewRepresentable {
    func makeUIView(context: Context) -> ProbeView { ProbeView() }
    func updateUIView(_ uiView: ProbeView, context: Context) { uiView.configureCellIfNeeded() }

    final class ProbeView: UIView {
        private weak var configuredCell: UICollectionViewCell?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            backgroundColor = .clear
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            configureCellIfNeeded()
        }

        func configureCellIfNeeded() {
            var current: UIView? = superview
            while let view = current {
                if let cell = view as? UICollectionViewCell {
                    if configuredCell !== cell {
                        configuredCell = cell
                        cell.backgroundColor = .clear
                        cell.layer.cornerRadius = 0
                        cell.layer.shadowOpacity = 0
                        cell.layer.shadowRadius = 0
                        cell.layer.shadowColor = nil
                        cell.layer.shadowPath = nil
                        cell.configurationUpdateHandler = { cell, state in
                            var bg = UIBackgroundConfiguration.clear()
                            bg.cornerRadius = 0
                            if state.isReordering || state.isSwiped {
                                bg.backgroundColor = UIColor.white.withAlphaComponent(0.16)
                            } else {
                                bg.backgroundColor = .clear
                            }
                            cell.backgroundConfiguration = bg
                            cell.layer.cornerRadius = 0
                            cell.layer.shadowOpacity = 0
                            cell.layer.shadowRadius = 0
                            cell.layer.shadowColor = nil
                            cell.layer.shadowPath = nil
                        }
                    }
                    configureDragDelegateIfNeeded(for: cell)
                    return
                }
                current = view.superview
            }
        }

        private func configureDragDelegateIfNeeded(for cell: UICollectionViewCell) {
            var current: UIView? = cell.superview
            while let view = current {
                if let collectionView = view as? UICollectionView {
                    guard let existing = collectionView.dragDelegate,
                          !(existing is QueueDragDelegateProxy) else { return }
                    let proxy = QueueDragDelegateProxy(original: existing)
                    objc_setAssociatedObject(
                        collectionView,
                        &QueueDragDelegateProxy.associatedKey,
                        proxy,
                        .OBJC_ASSOCIATION_RETAIN_NONATOMIC
                    )
                    collectionView.dragDelegate = proxy
                    return
                }
                current = view.superview
            }
        }
    }
}

private final class QueueDragDelegateProxy: NSObject, UICollectionViewDragDelegate {
    static var associatedKey: UInt8 = 0
    weak var original: (any UICollectionViewDragDelegate)?

    init(original: any UICollectionViewDragDelegate) {
        self.original = original
        super.init()
    }

    override func responds(to aSelector: Selector!) -> Bool {
        if aSelector == #selector(UICollectionViewDragDelegate.collectionView(_:dragPreviewParametersForItemAt:)) {
            return true
        }
        return super.responds(to: aSelector) || (original?.responds(to: aSelector) ?? false)
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        original
    }

    func collectionView(_ collectionView: UICollectionView,
                        itemsForBeginning session: any UIDragSession,
                        at indexPath: IndexPath) -> [UIDragItem] {
        original?.collectionView(collectionView, itemsForBeginning: session, at: indexPath) ?? []
    }

    func collectionView(_ collectionView: UICollectionView,
                        dragPreviewParametersForItemAt indexPath: IndexPath) -> UIDragPreviewParameters? {
        let params = original?.collectionView?(collectionView, dragPreviewParametersForItemAt: indexPath)
            ?? UIDragPreviewParameters()
        params.backgroundColor = .clear
        params.shadowPath = UIBezierPath()
        if let cell = collectionView.cellForItem(at: indexPath) {
            params.visiblePath = UIBezierPath(rect: cell.bounds)
        }
        return params
    }
}
#endif

import SwiftUI

extension AggregateMode {
    /// 「我喜欢」 leads, then the lists the user made, then the saved ones.
    func orderedPlaylists(of provider: MusicProvider, likedID: Int?) -> [PlaylistSummary] {
        let all = playlists(of: provider)
        let isLiked = { (playlist: PlaylistSummary) in playlist.isLikedSongsList || playlist.id == likedID }
        let rest = all.filter { !isLiked($0) }
        return all.filter(isLiked) + rest.filter { isCreated($0, on: provider) } + rest.filter { !isCreated($0, on: provider) }
    }
}

/// The order the user dragged the library's playlists into, kept on this device.
enum LibraryPlaylistOrder {
    static let storageKey = "libraryPlaylistOrder"
    static let coverFlowStorageKey = "coverFlowPlaylistOrder"

    static func decode(_ stored: String) -> [String] {
        stored.split(separator: "\n").map(String.init)
    }

    static func encode(_ ids: [String]) -> String { ids.joined(separator: "\n") }

    /// Lists the user has not placed yet (new ones, or a platform signed in later)
    /// lead in the default order; the rest follow the saved order.
    static func apply(_ stored: [String], to entries: [LibraryPlaylistEntry]) -> [LibraryPlaylistEntry] {
        guard !stored.isEmpty else { return entries }
        let rank = Dictionary(stored.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let unplaced = entries.filter { rank[$0.id] == nil }
        let placed = entries.filter { rank[$0.id] != nil }.sorted { rank[$0.id]! < rank[$1.id]! }
        return unplaced + placed
    }

    /// Replaces only one platform's saved order while keeping other platforms intact.
    static func replacing(provider: MusicProvider, with orderedIDs: [String]?, in stored: [String]) -> [String] {
        let prefix = "\(provider.rawValue):"
        let others = stored.filter { !$0.hasPrefix(prefix) }
        guard let orderedIDs else { return others }
        return others + orderedIDs
    }
}

/// Every playlist of one platform, as a grid.
struct PlatformPlaylistsView: View {
    let provider: MusicProvider
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var mode = AggregateMode.shared
    @AppStorage(LibraryPlaylistOrder.storageKey) private var storedOrder = ""

    @State private var isReordering = false
    @State private var isCreating = false
    @State private var newPlaylistName = ""
    @State private var renaming: PlaylistSummary?
    @State private var renameText = ""
    @State private var removing: PlaylistSummary?
    @State private var isSelecting = false
    @State private var selectedIDs: Set<Int> = []
    @State private var confirmsBatchRemove = false
    @State private var isBatchRemoving = false

    var body: some View {
        let likedID = provider == account.provider ? account.likedSongsPlaylist?.id : nil
        let rawEntries = mode.orderedPlaylists(of: provider, likedID: likedID)
            .map { LibraryPlaylistEntry(playlist: $0, provider: provider) }
        // The order the user set for this platform.
        let orderedEntries = LibraryPlaylistOrder.apply(LibraryPlaylistOrder.decode(storedOrder), to: rawEntries)
        let playlists = orderedEntries.map(\.playlist)
        let removableIDs = Set(playlists.filter { canDelete($0) || canUnsubscribe($0) }.map(\.id))

        ScenePreservingScrollView {
            VStack(spacing: Theme.Spacing.section) {
                #if os(macOS)
                macPlatformHeader(playlistCount: playlists.count, hasRemovable: !removableIDs.isEmpty)
                #endif

                if playlists.isEmpty && mode.loadingProviders.contains(provider) {
                    MusicLibraryCardLoadingView()
                } else if let error = mode.libraries[provider]?.error, playlists.isEmpty {
                    ErrorStateView(message: error) { Task { await mode.refresh(force: true) } }
                } else if playlists.isEmpty {
                    EmptyStateView(icon: "music.note.list", title: "暂无歌单")
                        .frame(maxWidth: .infinity, minHeight: 300)
                } else {
                    #if os(iOS)
                    CardGrid(minWidth: 140, fixedColumnWidth: false, compactColumns: 3) {
                        ForEach(playlists) { playlist in
                            if isSelecting {
                                selectablePlaylistCard(playlist, removable: removableIDs.contains(playlist.id))
                            } else {
                                NavigationLink(value: Destination.playlist(playlist.id)) {
                                    PlaylistCoverCard(playlist: playlist, cornerRadius: Theme.Radius.compactCover,
                                                      badge: provider,
                                                      badgeLabel: String(localized: "\(playlist.trackCount) 首"),
                                                      showsPlayCount: false)
                                }
                                .buttonStyle(.interactiveCard)
                                .contextMenu { playlistContextMenu(playlist).tint(.primary) }
                            }
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                    #else
                    CardGrid {
                        ForEach(playlists) { playlist in
                            if isSelecting {
                                selectablePlaylistCard(playlist, removable: removableIDs.contains(playlist.id))
                            } else {
                                NavigationLink(value: Destination.playlist(playlist.id)) {
                                    PlaylistCoverCard(playlist: playlist,
                                                      badge: provider,
                                                      badgeLabel: String(localized: "\(playlist.trackCount) 首"),
                                                      showsPlayCount: false)
                                }
                                .buttonStyle(.interactiveCard)
                                .contextMenu { playlistContextMenu(playlist).tint(.primary) }
                            }
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                    #endif
                }
                PlayerClearanceSpacer()
            }
            .padding(.top, Theme.Spacing.component)
        }
        .loadingCrossfade(playlists.isEmpty && mode.loadingProviders.contains(provider))
        .navigationTitle(provider.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if isSelecting {
                    Button("完成") {
                        withAnimation(AppAnimation.quick) {
                            isSelecting = false
                            selectedIDs.removeAll()
                        }
                    }
                    .disabled(isBatchRemoving)
                } else {
                    Menu {
                        playlistManagementMenuItems(playlistCount: playlists.count, hasRemovable: !removableIDs.isEmpty)
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .tint(.primary)
                    .accessibilityLabel("歌单操作")
                }
            }
        }
        #endif
        .safeAreaInset(edge: .top, spacing: 0) {
            if isSelecting {
                let validSelected = selectedIDs.intersection(removableIDs)
                SelectionBatchActionBar(
                    allSelected: !removableIDs.isEmpty && validSelected.count == removableIDs.count,
                    selectedCount: validSelected.count,
                    destructiveTitle: String(localized: "移除"),
                    isBusy: isBatchRemoving,
                    onToggleSelectAll: {
                        if validSelected.count == removableIDs.count {
                            selectedIDs.removeAll()
                        } else {
                            selectedIDs = removableIDs
                        }
                    },
                    onDelete: { confirmsBatchRemove = true }
                )
            }
        }
        .sheet(isPresented: $isReordering) {
            LibraryPlaylistOrderSheet(entries: orderedEntries, showsPlatform: false) { ordered in
                let current = LibraryPlaylistOrder.decode(storedOrder)
                let updated = LibraryPlaylistOrder.replacing(
                    provider: provider,
                    with: ordered?.map(\.id),
                    in: current
                )
                storedOrder = LibraryPlaylistOrder.encode(updated)
            }
        }
        .alert("新建歌单", isPresented: $isCreating) {
            TextField("歌单名称", text: $newPlaylistName)
            Button("创建") { createPlaylist() }
            Button("取消", role: .cancel) { newPlaylistName = "" }
        } message: {
            Text(provider.name)
        }
        .alert("重命名歌单", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("歌单名称", text: $renameText)
            Button("保存") { if let playlist = renaming { rename(playlist) } }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog(removing.map { isOwn($0) ? String(localized: "删除歌单？") : String(localized: "取消收藏歌单？") } ?? "",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible,
                            presenting: removing) { playlist in
            Button(isOwn(playlist) ? "删除歌单" : "取消收藏", role: .destructive) { remove(playlist) }
            Button("取消", role: .cancel) {}
        } message: { playlist in
            Text(isOwn(playlist) ? "「\(playlist.name)」将从\(provider.name)账号中删除。"
                                 : "「\(playlist.name)」将从\(provider.name)的收藏中移除。")
        }
        .confirmationDialog("移除选中的 \(selectedIDs.intersection(removableIDs).count) 个歌单？",
                            isPresented: $confirmsBatchRemove,
                            titleVisibility: .visible) {
            Button("确认移除", role: .destructive) {
                let targets = playlists.filter { selectedIDs.contains($0.id) && removableIDs.contains($0.id) }
                batchRemove(targets)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("自建歌单将被删除，收藏歌单将被取消收藏。")
        }
    }

    @ViewBuilder
    private func playlistManagementMenuItems(playlistCount: Int, hasRemovable: Bool) -> some View {
        if playlistCount > 1 {
            Button { isReordering = true } label: {
                Label("调整歌单顺序…", systemImage: "arrow.up.arrow.down")
            }
        }
        if provider.supports(.playlistCreation) {
            Button {
                newPlaylistName = ""
                isCreating = true
            } label: {
                Label("新建歌单", systemImage: "plus")
            }
        }
        if hasRemovable {
            Button(role: .destructive) {
                withAnimation(AppAnimation.quick) {
                    isSelecting = true
                    selectedIDs.removeAll()
                }
            } label: {
                Label("删除 / 取消收藏歌单", systemImage: "trash")
            }
        }
    }

    #if os(macOS)
    private func macPlatformHeader(playlistCount: Int, hasRemovable: Bool) -> some View {
        let hasMenuActions = playlistCount > 1 || provider.supports(.playlistCreation) || hasRemovable
        let buttonDiameter = FloatingGlassCircleButton.defaultDiameter
        return HStack(spacing: 10) {
            PlatformMark(provider: provider, size: 22)
            Text(provider.name)
                .font(Theme.Typography.pageTitle)
                .foregroundStyle(.primary)
            if playlistCount > 0 {
                Text("\(playlistCount) 个歌单")
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer(minLength: 12)
            if isSelecting {
                Button {
                    withAnimation(AppAnimation.quick) {
                        isSelecting = false
                        selectedIDs.removeAll()
                    }
                } label: {
                    Text("完成")
                        .font(Theme.Typography.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 14)
                        .frame(height: buttonDiameter)
                        .libraryGlass(in: Capsule(), interactive: true)
                        .contentShape(Capsule())
                }
                .buttonStyle(.pressable)
                .disabled(isBatchRemoving)
            } else if hasMenuActions {
                Menu {
                    playlistManagementMenuItems(playlistCount: playlistCount, hasRemovable: hasRemovable)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: FloatingGlassCircleButton.defaultIconSize, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: buttonDiameter, height: buttonDiameter)
                        .libraryGlass(in: Circle(), interactive: true)
                        .contentShape(Circle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("歌单操作")
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }
    #endif

    private func isLiked(_ playlist: PlaylistSummary) -> Bool {
        playlist.isLikedSongsList || (provider == account.provider && playlist.id == account.likedSongsPlaylist?.id)
    }

    private func isOwn(_ playlist: PlaylistSummary) -> Bool {
        mode.isCreated(playlist, on: provider)
    }

    private func canRename(_ playlist: PlaylistSummary) -> Bool {
        isOwn(playlist) && !isLiked(playlist) && provider.supportsPlaylistRename
    }

    private func canDelete(_ playlist: PlaylistSummary) -> Bool {
        isOwn(playlist) && !isLiked(playlist) && provider.supports(.playlistDeletion)
    }

    private func canUnsubscribe(_ playlist: PlaylistSummary) -> Bool {
        !isOwn(playlist) && provider.supports(.playlistSubscriptions)
    }

    private func selectablePlaylistCard(_ playlist: PlaylistSummary, removable: Bool) -> some View {
        let isSelected = selectedIDs.contains(playlist.id)
        #if os(iOS)
        let cornerRadius = Theme.Radius.compactCover
        #else
        let cornerRadius = Theme.Radius.cover
        #endif
        return Button {
            guard removable else { return }
            if isSelected { selectedIDs.remove(playlist.id) } else { selectedIDs.insert(playlist.id) }
        } label: {
            PlaylistCoverCard(playlist: playlist, cornerRadius: cornerRadius,
                              badge: provider,
                              badgeLabel: String(localized: "\(playlist.trackCount) 首"),
                              showsPlayCount: false)
                .opacity(removable ? 1 : 0.45)
                .overlay(alignment: .topTrailing) {
                    if removable {
                        SelectionCheckmarkBadge(isSelected: isSelected)
                    }
                }
        }
        .buttonStyle(.interactiveCard)
        .disabled(!removable)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private func playlistContextMenu(_ playlist: PlaylistSummary) -> some View {
        Button {
            CoverFlowPlayback.shared.play(.playlist(playlist.id, name: playlist.name))
        } label: { Label("播放", systemImage: "play") }
        if canRename(playlist) || canDelete(playlist) || canUnsubscribe(playlist) { Divider() }
        if canRename(playlist) {
            Button {
                renameText = playlist.name
                renaming = playlist
            } label: { Label("重命名", systemImage: "pencil") }
        }
        if canDelete(playlist) {
            Button(role: .destructive) { removing = playlist } label: {
                Label("删除歌单", systemImage: "trash")
            }
        } else if canUnsubscribe(playlist) {
            Button(role: .destructive) { removing = playlist } label: {
                Label("取消收藏", systemImage: "star.slash")
            }
        }
    }

    private func createPlaylist() {
        let name = newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines)
        newPlaylistName = ""
        guard !name.isEmpty else { return }
        Task {
            do {
                _ = try await MusicProviderContext.scope(provider) {
                    try await MusicLibrary.createPlaylist(name: name, isPrivate: false)
                }
                ToastCenter.shared.show(String(localized: "歌单已创建"))
                await reloadLibrary()
            } catch is CancellationError {
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private func rename(_ playlist: PlaylistSummary) {
        let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != playlist.name else { return }
        Task {
            do {
                _ = try await MusicProviderContext.scope(provider) {
                    try await PlatformCatalogStore.shared.renamePlaylist(id: playlist.id, name: name)
                }
                ToastCenter.shared.show(String(localized: "歌单已重命名"))
            } catch is CancellationError {
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private func remove(_ playlist: PlaylistSummary) {
        let deleting = isOwn(playlist)
        Task {
            do {
                try await MusicProviderContext.scope(provider) {
                    if deleting {
                        try await MusicLibrary.deletePlaylist(id: playlist.id)
                    } else {
                        try await MusicLibrary.subscribePlaylist(id: playlist.id, subscribe: false)
                    }
                }
                ToastCenter.shared.show(deleting ? String(localized: "歌单已删除") : String(localized: "已取消收藏"))
                await reloadLibrary()
            } catch is CancellationError {
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private func batchRemove(_ targets: [PlaylistSummary]) {
        guard !targets.isEmpty else { return }
        isBatchRemoving = true
        Task {
            defer { isBatchRemoving = false }
            var removedCount = 0
            for playlist in targets {
                let deleting = isOwn(playlist)
                do {
                    try await MusicProviderContext.scope(provider) {
                        if deleting {
                            try await MusicLibrary.deletePlaylist(id: playlist.id)
                        } else {
                            try await MusicLibrary.subscribePlaylist(id: playlist.id, subscribe: false)
                        }
                    }
                    removedCount += 1
                } catch is CancellationError {
                    break
                } catch {
                    ToastCenter.shared.show(error.localizedDescription)
                }
            }
            if removedCount > 0 {
                ToastCenter.shared.show(String(localized: "已移除 \(removedCount) 个歌单"))
                await reloadLibrary()
            }
            withAnimation(AppAnimation.quick) {
                isSelecting = false
                selectedIDs.removeAll()
            }
        }
    }

    private func reloadLibrary() async {
        if provider == account.provider {
            await account.refreshLibrary(force: true)
        } else {
            await mode.refresh(force: true)
        }
    }
}

/// Renders a recent collection item: aggregated 「我喜欢的音乐」 uses a red gradient
/// card with a top-left heart + song count badge (only outside, never inside LikedSongsView).
@ViewBuilder
private func recentCollectionCard(_ item: RecentCollectionItem, size: CGFloat, cornerRadius: CGFloat,
                                  showsKindSubtitle: Bool = false) -> some View {
    let subtitle = showsKindSubtitle ? item.kindLabel : nil
    if item.kind == .likedSongs {
        AggregatedLikedCard(
            title: item.name,
            subtitle: subtitle,
            trackCount: item.trackCount,
            size: size,
            cornerRadius: cornerRadius
        )
    } else {
        CoverCardBody(
            coverURL: item.coverURL?.resizedImageURL(384),
            playlistID: item.kind == .playlist ? item.itemID : nil,
            title: item.name,
            subtitle: subtitle,
            size: size,
            cornerRadius: cornerRadius,
            badge: item.provider
        )
    }
}

/// Red-gradient cover card for the aggregated 「我喜欢的音乐」 entry inside 「继续播放」.
private struct AggregatedLikedCard: View {
    let title: String
    var subtitle: String? = nil
    let trackCount: Int?
    let size: CGFloat
    let cornerRadius: CGFloat

    @Environment(\.flexibleCardWidth) private var flexibleWidth
    @Environment(\.shelfCardWidth) private var shelfCardWidth
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    private var isCompactPhone: Bool {
        #if os(iOS)
        horizontalSizeClass == .compact
        #else
        false
        #endif
    }

    private var effectiveSize: CGFloat {
        isCompactPhone ? (shelfCardWidth ?? size) : size
    }

    private var effectiveCornerRadius: CGFloat {
        #if os(iOS)
        isCompactPhone && shelfCardWidth != nil ? Theme.Radius.shelfCover : cornerRadius
        #else
        cornerRadius
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            artwork
                .clipShape(RoundedRectangle(cornerRadius: effectiveCornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: effectiveCornerRadius, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                )
                .overlay(alignment: .topLeading) {
                    HStack(spacing: 4) {
                        Image(systemName: "heart.fill")
                            .font(.system(size: 10, weight: .semibold))
                        if let trackCount, trackCount > 0 {
                            Text("\(trackCount) 首")
                                .font(.system(size: 11, weight: .semibold))
                                .monospacedDigit()
                        }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                    .background(.black.opacity(0.28), in: Capsule())
                    .padding(Theme.Spacing.small)
                }

            VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                Text(title)
                    #if os(iOS)
                    .font(isCompactPhone && shelfCardWidth != nil ? Theme.Typography.shelfCardTitle : Theme.Typography.coverCardTitle)
                    #else
                    .font(Theme.Typography.coverCardTitle)
                    #endif
                    #if os(iOS)
                    .lineLimit(subtitle?.isEmpty == false ? 1 : 2, reservesSpace: subtitle?.isEmpty != false)
                    #else
                    .lineLimit(1)
                    #endif
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
                    .foregroundStyle(.primary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        #if os(iOS)
                        .font(isCompactPhone && shelfCardWidth != nil ? Theme.Typography.shelfCardSubtitle : Theme.Typography.secondary)
                        #else
                        .font(Theme.Typography.secondary)
                        #endif
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: flexibleWidth ? nil : effectiveSize, alignment: .leading)
        .frame(maxWidth: flexibleWidth ? .infinity : nil, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var artwork: some View {
        let content = ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.96, green: 0.24, blue: 0.36),
                    Color(red: 0.74, green: 0.09, blue: 0.24)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: "heart.fill")
                .font(.system(size: flexibleWidth ? 38 : max(32, effectiveSize * 0.36), weight: .semibold))
                .foregroundStyle(.white.opacity(0.26))
        }
        if flexibleWidth {
            content.aspectRatio(1, contentMode: .fit)
        } else {
            content.frame(width: effectiveSize, height: effectiveSize)
        }
    }
}

/// Expanded grid of recently played playlists and albums, with multi-select
/// batch removal of history records (never deletes the underlying playlists).
struct RecentCollectionsView: View {
    @ObservedObject private var recentCollections = RecentCollectionHistory.shared
    @State private var isSelecting = false
    @State private var selectedIDs: Set<String> = []
    @State private var confirmsRemove = false

    var body: some View {
        let items = recentCollections.items
        let allIDs = Set(items.map(\.id))
        ScenePreservingScrollView {
            VStack(spacing: Theme.Spacing.section) {
                #if os(macOS)
                macRecentHeader(itemCount: items.count)
                #endif

                if items.isEmpty {
                    EmptyStateView(icon: "clock", title: "暂无继续播放记录")
                        .frame(maxWidth: .infinity, minHeight: 300)
                } else {
                    #if os(iOS)
                    CardGrid(minWidth: 140, fixedColumnWidth: false, compactColumns: 3) {
                        ForEach(items) { item in
                            if isSelecting {
                                selectableCard(item)
                            } else {
                                NavigationLink(value: item.destination) {
                                    recentCollectionCard(item, size: Theme.Layout.cardSize, cornerRadius: Theme.Radius.compactCover,
                                                         showsKindSubtitle: true)
                                }
                                .buttonStyle(.interactiveCard)
                                .contextMenu {
                                    Button(role: .destructive) {
                                        recentCollections.remove(item)
                                    } label: {
                                        Label("从继续播放移除", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                    #else
                    CardGrid {
                        ForEach(items) { item in
                            if isSelecting {
                                selectableCard(item)
                            } else {
                                NavigationLink(value: item.destination) {
                                    recentCollectionCard(item, size: Theme.Layout.cardSize, cornerRadius: Theme.Radius.cover,
                                                         showsKindSubtitle: true)
                                }
                                .buttonStyle(.interactiveCard)
                                .contextMenu {
                                    Button(role: .destructive) {
                                        recentCollections.remove(item)
                                    } label: {
                                        Label("从继续播放移除", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                    #endif
                }
                PlayerClearanceSpacer()
            }
            .padding(.top, Theme.Spacing.component)
        }
        .navigationTitle("继续播放")
        .task { recentCollections.refreshCoversIfNeeded() }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !items.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button(isSelecting ? "完成" : "选择") {
                        withAnimation(AppAnimation.quick) {
                            isSelecting.toggle()
                            selectedIDs.removeAll()
                        }
                    }
                }
            }
        }
        #endif
        .safeAreaInset(edge: .top, spacing: 0) {
            if isSelecting {
                let allSelected = !allIDs.isEmpty && allIDs.isSubset(of: selectedIDs)
                SelectionBatchActionBar(
                    allSelected: allSelected,
                    selectedCount: selectedIDs.count,
                    destructiveTitle: String(localized: "移除记录"),
                    isBusy: false,
                    onToggleSelectAll: {
                        if allSelected {
                            selectedIDs.removeAll()
                        } else {
                            selectedIDs = allIDs
                        }
                    },
                    onDelete: { confirmsRemove = true }
                )
            }
        }
        .alert("移除选中的 \(selectedIDs.count) 条记录？", isPresented: $confirmsRemove) {
            Button("移除", role: .destructive) {
                let count = selectedIDs.count
                recentCollections.remove(ids: selectedIDs)
                withAnimation(AppAnimation.quick) {
                    isSelecting = false
                    selectedIDs.removeAll()
                }
                ToastCenter.shared.show(String(localized: "已移除 \(count) 条记录"))
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅从最近播放记录中移除，不会删除原歌单或专辑。")
        }
        .onChange(of: items.map(\.id)) { ids in
            selectedIDs.formIntersection(Set(ids))
            if ids.isEmpty, isSelecting { isSelecting = false }
        }
    }

    #if os(macOS)
    private func macRecentHeader(itemCount: Int) -> some View {
        let buttonDiameter = FloatingGlassCircleButton.defaultDiameter
        return HStack(spacing: 10) {
            Image(systemName: "play.circle")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.primary)
                .accessibilityHidden(true)
            Text("继续播放")
                .font(Theme.Typography.pageTitle)
                .foregroundStyle(.primary)
            if itemCount > 0 {
                Text("\(itemCount) 项")
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer(minLength: 12)
            if itemCount > 0 {
                Button {
                    withAnimation(AppAnimation.quick) {
                        isSelecting.toggle()
                        selectedIDs.removeAll()
                    }
                } label: {
                    Text(isSelecting ? "完成" : "选择")
                        .font(Theme.Typography.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 14)
                        .frame(height: buttonDiameter)
                        .libraryGlass(in: Capsule(), interactive: true)
                        .contentShape(Capsule())
                }
                .buttonStyle(.pressable)
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }
    #endif

    private func selectableCard(_ item: RecentCollectionItem) -> some View {
        let isSelected = selectedIDs.contains(item.id)
        return Button {
            if isSelected {
                selectedIDs.remove(item.id)
            } else {
                selectedIDs.insert(item.id)
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                #if os(iOS)
                recentCollectionCard(item, size: Theme.Layout.cardSize, cornerRadius: Theme.Radius.compactCover,
                                     showsKindSubtitle: true)
                #else
                recentCollectionCard(item, size: Theme.Layout.cardSize, cornerRadius: Theme.Radius.cover,
                                     showsKindSubtitle: true)
                #endif
                SelectionCheckmarkBadge(isSelected: isSelected)
            }
        }
        .buttonStyle(.interactiveCard)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Top selection header matching `DownloadedMusicView`'s batch-select bar:
/// selected count on the left, select-all and destructive action on the right,
/// seated cleanly under the navigation bar on all iOS versions (16–26) and macOS.
private struct SelectionBatchActionBar: View {
    let allSelected: Bool
    let selectedCount: Int
    let destructiveTitle: String
    let isBusy: Bool
    let onToggleSelectAll: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: Theme.Spacing.control) {
            Text("已选择 \(selectedCount) 项")
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer(minLength: 8)

            Button(allSelected ? String(localized: "取消全选") : String(localized: "全选"), action: onToggleSelectAll)
                .keyboardShortcut("a", modifiers: .command)
                .tint(Theme.accent)
                .contentShape(Rectangle())

            if isBusy {
                ProgressView()
                    .controlSize(.small)
            } else {
                Button(destructiveTitle, role: .destructive, action: onDelete)
                    .disabled(selectedCount == 0)
                    .contentShape(Rectangle())
            }
        }
        .font(Theme.Typography.body.weight(.medium))
        .buttonStyle(.borderless)
        .disabled(isBusy)
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }
}

/// One playlist of the merged library, with the platform it comes from.
struct LibraryPlaylistEntry: Identifiable {
    let playlist: PlaylistSummary
    let provider: MusicProvider
    var id: String { "\(provider.rawValue):\(playlist.id)" }
}

/// Every signed-in platform's playlists as one collapsible shelf per platform,
/// led by the collapsible 「继续播放」 shelf.
struct AggregateLibrarySections: View {
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var mode = AggregateMode.shared
    @ObservedObject private var recentCollections = RecentCollectionHistory.shared
    @Environment(\.openDestination) private var openDestination
    var sectionSpacing: CGFloat = Theme.Spacing.control
    /// The enclosing List already insets its section contents.
    var insetsHeaders = true
    @AppStorage(LibraryPlaylistOrder.storageKey) private var storedOrder = ""
    @State private var renaming: LibraryPlaylistEntry?
    @State private var renameText = ""
    @State private var removing: LibraryPlaylistEntry?
    @AppStorage("libraryCollapsedProviders") private var collapsedProvidersRaw = ""
    @AppStorage("libraryCollapsedRecents") private var isRecentsCollapsed = false
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var sectionWidth: CGFloat = 0
    #endif

    private var inset: CGFloat { insetsHeaders ? Theme.Layout.contentInset : 0 }

    /// ~2.15 cards across on compact iOS so the third card peeks in as a horizontal scroll cue;
    /// standard card size elsewhere.
    private var shelfCardWidth: CGFloat {
        #if os(iOS)
        horizontalSizeClass == .compact
            ? Theme.Layout.compactShelfCardWidth(in: sectionWidth, inset: inset)
            : Theme.Layout.cardSize
        #else
        Theme.Layout.cardSize
        #endif
    }

    var body: some View {
        if !recentCollections.items.isEmpty {
            recentCollectionsSection
                .task(id: recentCollections.items.map(\.id)) {
                    recentCollections.refreshCoversIfNeeded()
                }
        }
        playlistSection
    }

    private var recentCollectionsSection: some View {
        let cardWidth = shelfCardWidth
        let title: LocalizedStringKey = "继续播放"
        let removeLabel = "从继续播放移除"
        #if os(iOS)
        let coverRadius = Theme.Radius.shelfCover
        #else
        let coverRadius = Theme.Radius.cover
        #endif
        return VStack(alignment: .leading, spacing: sectionSpacing) {
            LibraryCollapsibleSectionHeader(
                icon: "play.circle",
                title: title,
                count: recentCollections.items.count,
                previewItems: recentCollections.items.prefix(3).map { item in
                    item.kind == .likedSongs
                        ? .liked
                        : .image(item.coverURL?.resizedImageURL(128))
                },
                isCollapsed: isRecentsCollapsed,
                collapseLabel: isRecentsCollapsed ? String(localized: "展开继续播放") : String(localized: "收起继续播放"),
                onToggleCollapse: {
                    withAnimation(AppAnimation.quick) {
                        isRecentsCollapsed.toggle()
                    }
                },
                action: {
                    openDestination(.recentCollections)
                }
            )
            .padding(.horizontal, insetsHeaders ? Theme.Layout.contentInset : 0)
            if !isRecentsCollapsed {
                HomeCoverShelf(items: recentCollections.items, cardWidth: cardWidth, rows: 1) { item in
                    Button { openDestination(item.destination) } label: {
                        recentCollectionCard(item, size: cardWidth, cornerRadius: coverRadius)
                    }
                    .buttonStyle(.interactiveCard)
                    .contextMenu {
                        Button(role: .destructive) {
                            recentCollections.remove(item)
                        } label: {
                            Label(removeLabel, systemImage: "trash")
                        }
                    }
                }
            }
        }
        #if os(iOS)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { sectionWidth = $0 }
        #endif
    }

    // MARK: - Playlists

    private var playlistSection: some View {
        let entries = LibraryPlaylistOrder.apply(LibraryPlaylistOrder.decode(storedOrder), to: defaultEntries)
        return VStack(alignment: .leading, spacing: sectionSpacing) {
            platformShelves(entries)
            .alert("重命名歌单", isPresented: Binding(get: { renaming != nil },
                                                 set: { if !$0 { renaming = nil } })) {
                TextField("歌单名称", text: $renameText)
                Button("保存") { if let entry = renaming { rename(entry) } }
                Button("取消", role: .cancel) {}
            }
            .confirmationDialog(removing.map { removalTitle($0) } ?? "",
                                isPresented: Binding(get: { removing != nil },
                                                     set: { if !$0 { removing = nil } }),
                                titleVisibility: .visible,
                                presenting: removing) { entry in
                Button(isOwn(entry) ? "删除歌单" : "取消收藏", role: .destructive) { remove(entry) }
                Button("取消", role: .cancel) {}
            } message: { entry in
                Text(isOwn(entry) ? "「\(entry.playlist.name)」将从\(entry.provider.name)账号中删除。"
                                  : "「\(entry.playlist.name)」将从\(entry.provider.name)的收藏中移除。")
            }
        }
        .accessibilityElement(children: .contain)
    }

    // MARK: - By platform

    /// Active platform leads right under 继续播放/最近播放; others keep their order.
    private var orderedProviders: [MusicProvider] {
        let active = account.provider
        guard mode.providers.contains(active) else { return mode.providers }
        return [active] + mode.providers.filter { $0 != active }
    }

    /// One shelf per signed-in platform, keeping the user's order within each.
    private func platformShelves(_ entries: [LibraryPlaylistEntry]) -> some View {
        let collapsed = collapsedProviders
        return VStack(alignment: .leading, spacing: Theme.Spacing.section) {
            ForEach(orderedProviders) { provider in
                platformShelf(provider, entries: entries.filter { $0.provider == provider },
                              isCollapsed: collapsed.contains(provider.rawValue))
            }
        }
        #if os(iOS)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { sectionWidth = $0 }
        #endif
    }

    private var collapsedProviders: Set<String> {
        Set(collapsedProvidersRaw.split(separator: "\n").map(String.init))
    }

    private func toggleProviderCollapsed(_ provider: MusicProvider) {
        var set = collapsedProviders
        if !set.insert(provider.rawValue).inserted {
            set.remove(provider.rawValue)
        }
        withAnimation(AppAnimation.quick) {
            collapsedProvidersRaw = set.sorted().joined(separator: "\n")
        }
    }

    private func platformShelf(_ provider: MusicProvider, entries: [LibraryPlaylistEntry], isCollapsed: Bool) -> some View {
        let error = mode.libraries[provider]?.error
        return VStack(alignment: .leading, spacing: sectionSpacing) {
            PlatformSectionHeader(
                provider: provider,
                count: entries.count,
                previewCovers: entries.prefix(3).map { .image($0.playlist.coverURL?.resizedImageURL(128)) },
                isCollapsed: isCollapsed,
                onToggleCollapse: { toggleProviderCollapsed(provider) }
            ) {
                openDestination(.platformPlaylists(provider))
            }
            .padding(.horizontal, inset)
            if !isCollapsed {
                if entries.isEmpty {
                    Group {
                        if mode.loadingProviders.contains(provider) {
                            ProgressView()
                        } else if let error {
                            HStack(spacing: Theme.Spacing.small) {
                                Text(error).lineLimit(2)
                                Button("重试") { Task { await mode.refresh(force: true) } }
                            }
                        } else {
                            Text("暂无歌单")
                        }
                    }
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
                } else {
                    let cardWidth = shelfCardWidth
                    HomeCoverShelf(items: entries, cardWidth: cardWidth, rows: 1) { entry in
                        Button { openDestination(.playlist(entry.playlist.id)) } label: {
                            #if os(iOS)
                            PlaylistCoverCard(playlist: entry.playlist, size: cardWidth,
                                              cornerRadius: Theme.Radius.shelfCover,
                                              badge: entry.provider,
                                              badgeLabel: String(localized: "\(entry.playlist.trackCount) 首"),
                                              showsPlayCount: false)
                            #else
                            PlaylistCoverCard(playlist: entry.playlist, badge: entry.provider,
                                              badgeLabel: String(localized: "\(entry.playlist.trackCount) 首"))
                            #endif
                        }
                        .buttonStyle(.interactiveCard)
                        .contextMenu { playlistMenu(entry).tint(.primary) }
                    }
                    if let error {
                        HStack(spacing: Theme.Spacing.small) {
                            Text(error).lineLimit(2).foregroundStyle(.secondary)
                            Button("重试") { Task { await mode.refresh(force: true) } }
                        }
                        .font(Theme.Typography.secondary)
                        .padding(.horizontal, inset)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    /// Every platform's 「我喜欢」, then the lists the user made, then the saved ones.
    private var defaultEntries: [LibraryPlaylistEntry] {
        var liked: [LibraryPlaylistEntry] = []
        var created: [LibraryPlaylistEntry] = []
        var saved: [LibraryPlaylistEntry] = []
        for provider in mode.providers {
            let providerLikedID = likedID(of: provider)
            for playlist in mode.orderedPlaylists(of: provider, likedID: providerLikedID) {
                let entry = LibraryPlaylistEntry(playlist: playlist, provider: provider)
                if playlist.isLikedSongsList || playlist.id == providerLikedID {
                    liked.append(entry)
                } else if mode.isCreated(playlist, on: provider) {
                    created.append(entry)
                } else {
                    saved.append(entry)
                }
            }
        }
        return liked + created + saved
    }

    private func likedID(of provider: MusicProvider) -> Int? {
        provider == account.provider ? account.likedSongsPlaylist?.id : nil
    }

    // MARK: - Long press

    private func isLiked(_ entry: LibraryPlaylistEntry) -> Bool {
        entry.playlist.isLikedSongsList || entry.playlist.id == likedID(of: entry.provider)
    }

    private func isOwn(_ entry: LibraryPlaylistEntry) -> Bool {
        mode.isCreated(entry.playlist, on: entry.provider)
    }

    private func canRename(_ entry: LibraryPlaylistEntry) -> Bool {
        isOwn(entry) && !isLiked(entry) && entry.provider.supportsPlaylistRename
    }

    private func canDelete(_ entry: LibraryPlaylistEntry) -> Bool {
        isOwn(entry) && !isLiked(entry) && entry.provider.supports(.playlistDeletion)
    }

    private func canUnsubscribe(_ entry: LibraryPlaylistEntry) -> Bool {
        !isOwn(entry) && entry.provider.supports(.playlistSubscriptions)
    }

    private func removalTitle(_ entry: LibraryPlaylistEntry) -> String {
        isOwn(entry) ? String(localized: "删除歌单？") : String(localized: "取消收藏歌单？")
    }

    @ViewBuilder
    private func playlistMenu(_ entry: LibraryPlaylistEntry) -> some View {
        Button {
            CoverFlowPlayback.shared.play(.playlist(entry.playlist.id, name: entry.playlist.name))
        } label: { Label("播放", systemImage: "play") }
        Button { openDestination(.playlist(entry.playlist.id)) } label: {
            Label("打开歌单", systemImage: "music.note.list")
        }
        if canRename(entry) || canDelete(entry) || canUnsubscribe(entry) { Divider() }
        if canRename(entry) {
            Button {
                renameText = entry.playlist.name
                renaming = entry
            } label: { Label("重命名", systemImage: "pencil") }
        }
        if canDelete(entry) {
            Button(role: .destructive) { removing = entry } label: {
                Label("删除歌单", systemImage: "trash")
            }
        } else if canUnsubscribe(entry) {
            Button(role: .destructive) { removing = entry } label: {
                Label("取消收藏", systemImage: "star.slash")
            }
        }
    }

    private func rename(_ entry: LibraryPlaylistEntry) {
        let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != entry.playlist.name else { return }
        Task {
            do {
                // The platform API updates the library list itself.
                _ = try await MusicProviderContext.scope(entry.provider) {
                    try await PlatformCatalogStore.shared.renamePlaylist(id: entry.playlist.id, name: name)
                }
                ToastCenter.shared.show(String(localized: "歌单已重命名"))
            } catch is CancellationError {
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private func remove(_ entry: LibraryPlaylistEntry) {
        let deleting = isOwn(entry)
        Task {
            do {
                try await MusicProviderContext.scope(entry.provider) {
                    if deleting {
                        try await MusicLibrary.deletePlaylist(id: entry.playlist.id)
                    } else {
                        try await MusicLibrary.subscribePlaylist(id: entry.playlist.id, subscribe: false)
                    }
                }
                ToastCenter.shared.show(deleting ? String(localized: "歌单已删除") : String(localized: "已取消收藏"))
                await reloadLibrary(of: entry.provider)
            } catch is CancellationError {
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    /// The current platform's lists live on the account; the others on the aggregate.
    private func reloadLibrary(of provider: MusicProvider) async {
        if provider == account.provider {
            await account.refreshLibrary(force: true)
        } else {
            await mode.refresh(force: true)
        }
    }
}

/// Shared selection checkmark badge for batch-selection cover grids on iOS.
private struct SelectionCheckmarkBadge: View {
    let isSelected: Bool

    var body: some View {
        ZStack {
            Circle()
                .fill(isSelected ? Color.white : Color.black.opacity(0.32))
                .frame(width: 24, height: 24)
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(isSelected ? Theme.accent : Color.white.opacity(0.92))
        }
        .padding(8)
    }
}

/// A platform's name opening its playlists, nudging its chevron on hover like `SectionHeader`.
private struct PlatformSectionHeader: View {
    let provider: MusicProvider
    let count: Int
    var previewCovers: [LibraryPreviewThumb] = []
    var isCollapsed: Bool = false
    var onToggleCollapse: (() -> Void)? = nil
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.small) {
            Button(action: action) {
                HStack(alignment: .center, spacing: Theme.Spacing.small) {
                    PlatformMark(provider: provider, size: 20)
                    HStack(spacing: Theme.Spacing.tight) {
                        Text(provider.name)
                            .font(Theme.Typography.sectionTitle.weight(.semibold))
                            .foregroundStyle(.primary)
                        DisclosureChevron()
                            .offset(x: isHovering ? 2 : 0)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.headerPress)
            .scrollAwareHover { hovering in
                withAnimation(AppAnimation.quick) { isHovering = hovering }
            }
            .accessibilityLabel(provider.name)
            .accessibilityValue(String(localized: "\(count) 个歌单"))
            Spacer()
            LibrarySectionTrailingControls(
                count: count,
                previewItems: previewCovers,
                isCollapsed: isCollapsed,
                collapseLabel: isCollapsed
                    ? String(localized: "展开\(provider.name)歌单")
                    : String(localized: "收起\(provider.name)歌单"),
                onToggleCollapse: onToggleCollapse
            )
        }
        // iOS 16: the shelf below widens its hit area over this row.
        .aboveHorizontalScroller()
    }
}

private enum LibraryPreviewThumb: Hashable {
    case liked
    case image(URL?)
}

/// Borderless library section header with red disclosure chevron and trailing preview/collapse controls.
private struct LibraryCollapsibleSectionHeader: View {
    var icon: String? = nil
    let title: LocalizedStringKey
    let count: Int
    let previewItems: [LibraryPreviewThumb]
    let isCollapsed: Bool
    let collapseLabel: String
    let onToggleCollapse: () -> Void
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.small) {
            Button(action: action) {
                HStack(alignment: .center, spacing: Theme.Spacing.small) {
                    if let icon {
                        Image(systemName: icon)
                            .font(.system(size: 18.5, weight: .medium))
                            .foregroundStyle(.primary)
                            .frame(width: 20, height: 20)
                            .accessibilityHidden(true)
                    }
                    HStack(spacing: Theme.Spacing.tight) {
                        Text(title)
                            .font(Theme.Typography.sectionTitle.weight(.semibold))
                            .foregroundStyle(.primary)
                        DisclosureChevron()
                            .offset(x: isHovering ? 2 : 0)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.headerPress)
            .scrollAwareHover { hovering in
                withAnimation(AppAnimation.quick) { isHovering = hovering }
            }

            Spacer()

            LibrarySectionTrailingControls(
                count: count,
                previewItems: previewItems,
                isCollapsed: isCollapsed,
                collapseLabel: collapseLabel,
                onToggleCollapse: onToggleCollapse
            )
        }
        .aboveHorizontalScroller()
    }
}

/// Trailing controls for collapsible library rows: overlapping mini covers when collapsed,
/// fixed-width count (2 monospaced digits so cover stacks align vertically), and collapse button.
private struct LibrarySectionTrailingControls: View {
    let count: Int
    let previewItems: [LibraryPreviewThumb]
    let isCollapsed: Bool
    let collapseLabel: String
    let onToggleCollapse: (() -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            if isCollapsed, !previewItems.isEmpty {
                LibraryCollapsedCoverStack(items: previewItems)
                    .allowsHitTesting(false)
            }

            Text("\(count)")
                .font(Theme.Typography.secondary.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 22, alignment: .trailing)
                .accessibilityHidden(true)

            if let onToggleCollapse {
                Button(action: onToggleCollapse) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isCollapsed ? 0 : 180))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .padding(.trailing, -8)
                .accessibilityLabel(collapseLabel)
            }
        }
    }
}

/// Up to 3 compact overlapping cover thumbnails shown on collapsed library rows.
private struct LibraryCollapsedCoverStack: View {
    let items: [LibraryPreviewThumb]

    var body: some View {
        HStack(spacing: -6) {
            ForEach(Array(items.prefix(3).enumerated()), id: \.offset) { index, item in
                thumbView(item)
                    .frame(width: 24, height: 24)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(.background, lineWidth: 1.5)
                    )
                    .zIndex(Double(items.count - index))
            }
        }
    }

    @ViewBuilder
    private func thumbView(_ item: LibraryPreviewThumb) -> some View {
        switch item {
        case .liked:
            ZStack {
                LinearGradient(
                    colors: [Color(red: 1.0, green: 0.30, blue: 0.43), Color(red: 0.73, green: 0.11, blue: 0.24)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Image(systemName: "heart.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
            }
        case .image(let url):
            CachedAsyncImage(url: url) {
                Rectangle().fill(.quaternary)
            }
        }
    }
}

/// Drag the library's playlists into the order the page shows them in.
struct LibraryPlaylistOrderSheet: View {
    let showsPlatform: Bool
    /// The new order, or nil to go back to the default one.
    let onSave: ([LibraryPlaylistEntry]?) -> Void
    @State private var entries: [LibraryPlaylistEntry]
    @Environment(\.dismiss) private var dismiss

    init(entries: [LibraryPlaylistEntry], showsPlatform: Bool, onSave: @escaping ([LibraryPlaylistEntry]?) -> Void) {
        _entries = State(initialValue: entries)
        self.showsPlatform = showsPlatform
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(entries) { row($0) }
                        .onMove { entries.move(fromOffsets: $0, toOffset: $1) }
                } footer: {
                    Text("拖动歌单调整在音乐库中的顺序，新歌单会排在最前。")
                }
                Section {
                    Button("恢复默认顺序") {
                        onSave(nil)
                        dismiss()
                    }
                }
            }
            #if os(iOS)
            .environment(\.editMode, .constant(.active))
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .navigationTitle("调整歌单顺序")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        onSave(entries)
                        dismiss()
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 520)
        #endif
    }

    private func row(_ entry: LibraryPlaylistEntry) -> some View {
        HStack(spacing: Theme.Spacing.control) {
            CachedAsyncImage(url: entry.playlist.coverURL?.resizedImageURL(128))
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.playlist.name)
                    .font(Theme.Typography.cardTitle)
                    .lineLimit(1)
                Text(showsPlatform ? "\(entry.provider.name) · \(String(localized: "\(entry.playlist.trackCount) 首歌曲"))"
                                   : String(localized: "\(entry.playlist.trackCount) 首歌曲"))
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            #if os(macOS)
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            #endif
        }
        .accessibilityElement(children: .combine)
    }
}

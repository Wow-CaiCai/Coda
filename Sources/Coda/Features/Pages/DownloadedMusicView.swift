import SwiftUI
#if os(iOS)
import UniformTypeIdentifiers
#endif

/// A music-library page, sharing the liked songs panel on iPad.
/// Only explicitly retained downloads belong here; automatic caches stay private.
struct DownloadedMusicView: View {
    @State private var refreshGate = PanelRefreshGate()
    var collectionID: String?
    @ObservedObject private var downloads = DownloadManager.shared
    private let player = PlayerService.shared
    @Environment(\.openDestination) private var openDestination
    private var trackLayout = MusicLibraryTrackLayout()
    private var phoneLayout = PhonePageLayout()
    @State private var filter = ""
    @State private var showSearch = false
    @State private var sort: MusicLibrarySort = .original
    @State private var isSelecting = false
    @State private var selectedIDs: Set<Int> = []
    @State private var confirmRemoval = false
    @State private var pendingRemoval: Set<Int> = []
    @State private var isRemoving = false
    @State private var isScanningLocal = false
    #if os(iOS)
    @StateObject private var filePicker = FilePicker()
    @State private var pendingImportURLs: [URL] = []
    @State private var pendingImportIsFolder = false
    @State private var showImportModeAlert = false
    @State private var isImportingLocal = false
    #endif
    #if os(macOS)
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var directoryController = MacDownloadDirectoryController()
    #endif

    init(collectionID: String? = nil) {
        self.collectionID = collectionID
        let savedSort = UserDefaults.standard.string(forKey: Self.sortStorageKey(for: collectionID))
            .flatMap(MusicLibrarySort.init(rawValue:)) ?? .original
        _sort = State(initialValue: savedSort)
    }

    private static func sortStorageKey(for collectionID: String?) -> String {
        "sort.downloads.\(collectionID ?? "all")"
    }

    private var collection: DownloadCollection? { downloads.collections.first { $0.id == collectionID } }
    private var tracks: [Track] { downloads.downloadedSongs(in: collectionID) }
    private var pendingCount: Int { downloads.pendingJobs.count }

    var body: some View {
        let displayed = trackLayout.usesPanel ? sort.tracks(tracks, matching: filter) : tracks
        let visible = !downloads.isReady && downloads.errorMessage == nil ? [] : displayed
        let alphabetIndex = sort.alphabetIndexData(
            for: visible,
            filter: filter,
            usesSectionHeaders: phoneLayout.isEnabled
        )
        SongCollectionSplitPage(alphabetIndex: alphabetIndex) {
            Group {
                if !downloads.isReady && downloads.errorMessage == nil {
                    MusicLibraryHeaderSkeleton(showsSaveButton: false)
                } else if isSelecting && phoneLayout.isEnabled {
                    EmptyView()
                } else {
                    MusicLibraryHeader(title: collection?.name ?? String(localized: "已下载 · 本地"),
                                       icon: "arrow.down.circle.fill", tracks: tracks,
                                       filter: $filter, sort: $sort, selectDownloads: {
                                           selectedIDs = []
                                           isSelecting = true
                                       }, scanLocal: localScanAction, isScanningLocal: localScanningState,
                                       importLocalFiles: importLocalFilesAction,
                                       importLocalFolder: importLocalFolderAction,
                                       isImportingLocal: localImportingState,
                                       openDownloadDirectory: openDownloadDirectoryAction,
                                       changeDownloadDirectory: changeDownloadDirectoryAction,
                                       isChangingDownloadDirectory: isChangingDownloadDirectoryState,
                                       downloadTaskCount: pendingCount, openDownloadTasks: {
                                           openDestination(.downloadTasks)
                                       }, movesMoreToTopBarOnPhone: true,
                                       showSearch: $showSearch,
                                       onShufflePlay: {
                                           player.playShuffled(tracks: displayed, source: .none)
                                       }) {
                        player.play(tracks: displayed, source: .none)
                    }
                }
            }
        } content: {
            if isSelecting && !phoneLayout.isEnabled {
                selectionHeader(tracks: displayed)
            }
            if !downloads.isReady, downloads.errorMessage == nil {
                MusicLibraryLoadingView()
            } else if let error = downloads.errorMessage, tracks.isEmpty {
                EmptyStateView(icon: "exclamationmark.triangle", title: "无法读取下载", subtitle: LocalizedStringKey(error))
                    .frame(minHeight: 300)
            } else if tracks.isEmpty {
                EmptyStateView(icon: "arrow.down.circle", title: "还没有下载歌曲")
                    .frame(minHeight: 300)
            } else if displayed.isEmpty {
                EmptyStateView(icon: "magnifyingglass", title: "没有匹配的歌曲",
                               subtitle: "试试其他歌名、歌手或专辑")
                    .frame(minHeight: 180)
            } else {
                MusicTrackPanel(
                    tracks: visible,
                    source: .none,
                    showsLikeButton: false,
                    showsAlbumSubtitle: trackLayout.usesPanel && !trackLayout.phoneLayout.isEnabled,
                    showsMoreMenu: !isSelecting,
                    selection: isSelecting ? $selectedIDs : nil,
                    alphabetSections: alphabetIndex?.usesSectionHeaders == true ? alphabetIndex?.sections : nil
                )
                .disabled(isRemoving)
            }
        }
        .onChange(of: sort) { newSort in
            UserDefaults.standard.set(newSort.rawValue, forKey: Self.sortStorageKey(for: collectionID))
        }
        #if os(iOS)
        .safeAreaInset(edge: .top, spacing: 0) {
            if isSelecting && phoneLayout.isEnabled {
                selectionHeader(tracks: displayed)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial)
                    .overlay(alignment: .bottom) { Divider() }
            }
        }
        #endif
        .modifier(SongCollectionPageChrome(
            title: collection?.name ?? String(localized: "已下载 · 本地"),
            artworkURL: tracks.first?.album.picUrl,
            usesPhoneHeader: trackLayout.phoneLayout.isEnabled,
            delaysTopScrollBlur: trackLayout.phoneLayout.isEnabled && !isSelecting,
            ignoresTopSafeArea: trackLayout.phoneLayout.isEnabled && !isSelecting,
            isLoading: !downloads.isReady && downloads.errorMessage == nil,
            coverFlowTracks: displayed,
            navigationTitleEnabled: trackLayout.usesPanel,
            inlineNavigationTitle: trackLayout.usesPanel || collectionID != nil,
            searchOverlayEnabled: trackLayout.phoneLayout.isEnabled && !isSelecting,
            showSearch: $showSearch,
            filter: $filter
        ))
        .panelRefresh(key: "downloads") { force in
            await downloads.start()
            #if os(iOS)
            if force, collectionID == nil {
                await runLocalScan(automatic: false, triggeredByPull: true)
            }
            #else
            if force, collectionID == nil, SettingsManager.shared.autoScanLocalMusic {
                await runLocalScan(automatic: true)
            }
            #endif
            guard let ticket = refreshGate.begin(key: "downloads", lifetime: 60, force: force) else { return }
            await downloads.refreshLibrary()
            refreshGate.finish(ticket, success: true)
        }
        #if os(macOS)
        .task(id: "\(collectionID ?? "all")|\(scenePhase == .active)") {
            guard scenePhase == .active, collectionID == nil,
                  SettingsManager.shared.autoScanLocalMusic else { return }
            await downloads.start()
            await runLocalScan(automatic: true)
        }
        #endif
        #if os(iOS)
        .toolbar {
            if !trackLayout.usesPanel || isSelecting {
                ToolbarItem(placement: .primaryAction) {
                    Button(isSelecting ? String(localized: "完成") : String(localized: "选择")) {
                        selectedIDs = []
                        isSelecting.toggle()
                    }
                    .disabled(isRemoving || (!isSelecting && displayed.isEmpty))
                    .accessibilityIdentifier("select-downloads")
                }
            } else if phoneLayout.isEnabled && (downloads.isReady || downloads.errorMessage != nil) {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        MusicLibraryMoreMenuItems(
                            tracks: tracks,
                            sort: $sort,
                            selectDownloads: {
                                selectedIDs = []
                                isSelecting = true
                            },
                            scanLocal: localScanAction,
                            isScanningLocal: localScanningState,
                            importLocalFiles: importLocalFilesAction,
                            importLocalFolder: importLocalFolderAction,
                            isImportingLocal: localImportingState,
                            openDownloadDirectory: openDownloadDirectoryAction,
                            changeDownloadDirectory: changeDownloadDirectoryAction,
                            isChangingDownloadDirectory: isChangingDownloadDirectoryState,
                            showSearch: $showSearch
                        )
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .tint(.primary)
                    .accessibilityLabel("更多操作")
                    .accessibilityIdentifier("downloadsMoreActions")
                }
            }
        }
        #else
        .toolbar {
            if phoneLayout.isEnabled && (!trackLayout.usesPanel || isSelecting) {
                ToolbarItem(placement: .primaryAction) {
                    Button(isSelecting ? String(localized: "完成") : String(localized: "选择")) {
                        selectedIDs = []
                        isSelecting.toggle()
                    }
                    .disabled(isRemoving || (!isSelecting && displayed.isEmpty))
                    .accessibilityIdentifier("select-downloads")
                }
            }
        }
        #endif
        .onChange(of: displayed.map(\.id)) { ids in
            selectedIDs.formIntersection(ids)
            if ids.isEmpty { isSelecting = false }
        }
        .alert("移除所选的 \(pendingRemoval.count) 首下载？", isPresented: $confirmRemoval) {
            Button("移除下载", role: .destructive) { removeSelection() }
            Button("取消", role: .cancel) {}
        } message: { Text("歌曲仍会保留在歌单中。") }
        #if os(iOS)
        .filePickerHost(filePicker)
        .alert("导入到 Coda 文件夹", isPresented: $showImportModeAlert) {
            Button("复制到 Coda 文件夹") {
                startExternalImport(mode: .copy)
            }
            Button("迁移到 Coda 文件夹") {
                startExternalImport(mode: .move)
            }
            Button("取消", role: .cancel) {
                pendingImportURLs = []
            }
        } message: {
            Text(pendingImportIsFolder
                ? String(localized: "选择将所选文件夹中的音频复制到「文件 - Coda/本地导入」，或从原位置迁移过去。")
                : String(localized: "选择将所选歌曲复制到「文件 - Coda/本地导入」，或从原位置迁移过去。"))
        }
        #endif
        #if os(macOS)
        .modifier(MacDownloadDirectoryAlertModifier(controller: directoryController))
        #endif
    }

    private func selectionHeader(tracks: [Track]) -> some View {
        HStack(spacing: Theme.Spacing.control) {
            Text("已选择 \(selectedIDs.count) 首")
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 8)
            let ids = Set(tracks.map(\.id))
            let allSelected = !ids.isEmpty && ids.isSubset(of: selectedIDs)
            Button(allSelected ? String(localized: "取消全选") : String(localized: "全选")) {
                selectedIDs = allSelected ? [] : ids
            }
            .keyboardShortcut("a", modifiers: .command)
            .accessibilityIdentifier("select-all-downloads")
            Button("移除下载", role: .destructive) {
                pendingRemoval = selectedIDs.intersection(ids)
                confirmRemoval = true
            }
            .disabled(selectedIDs.isEmpty)
            .accessibilityIdentifier("remove-selected-downloads")
            if !phoneLayout.isEnabled {
                Button("完成") {
                    selectedIDs = []
                    isSelecting = false
                }
                .accessibilityIdentifier("finish-select-downloads")
            }
        }
        .font(Theme.Typography.body.weight(.medium))
        .buttonStyle(.borderless)
        .disabled(isRemoving)
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.top, phoneLayout.isEnabled ? 0 : Theme.Spacing.control)
    }

    private var localScanAction: (() -> Void)? {
        #if os(macOS)
        guard collectionID == nil else { return nil }
        return { startLocalScan() }
        #else
        return nil
        #endif
    }

    private var localScanningState: Bool { isScanningLocal }

    private var importLocalFilesAction: (() -> Void)? {
        #if os(iOS)
        guard collectionID == nil else { return nil }
        return { pickExternalLocalAudio(folder: false) }
        #else
        return nil
        #endif
    }

    private var importLocalFolderAction: (() -> Void)? {
        #if os(iOS)
        guard collectionID == nil else { return nil }
        return { pickExternalLocalAudio(folder: true) }
        #else
        return nil
        #endif
    }

    private var localImportingState: Bool {
        #if os(iOS)
        isImportingLocal
        #else
        false
        #endif
    }

    private var openDownloadDirectoryAction: (() -> Void)? {
        #if os(macOS)
        guard collectionID == nil else { return nil }
        return { directoryController.openCurrentDirectory() }
        #else
        return nil
        #endif
    }

    private var changeDownloadDirectoryAction: (() -> Void)? {
        #if os(macOS)
        guard collectionID == nil else { return nil }
        return { directoryController.chooseDirectory() }
        #else
        return nil
        #endif
    }

    private var isChangingDownloadDirectoryState: Bool {
        #if os(macOS)
        directoryController.isMigrating
        #else
        false
        #endif
    }

    #if os(iOS)
    private func pickExternalLocalAudio(folder: Bool) {
        guard !isImportingLocal else { return }
        let types: [UTType] = folder ? [.folder] : LocalImportedMusic.importableAudioContentTypes
        filePicker.present(types, asCopy: false, allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                guard !urls.isEmpty else { return }
                pendingImportURLs = urls
                pendingImportIsFolder = folder
                showImportModeAlert = true
            case .failure(let error):
                ToastCenter.shared.show(String(localized: "无法读取所选内容：\(error.localizedDescription)"))
            }
        }
    }

    private func startExternalImport(mode: LocalImportedMusic.ExternalImportMode) {
        let urls = pendingImportURLs
        pendingImportURLs = []
        guard !urls.isEmpty, !isImportingLocal else { return }
        isImportingLocal = true
        ToastCenter.shared.show(mode == .move
            ? String(localized: "正在迁移到 Coda 文件夹…")
            : String(localized: "正在复制到 Coda 文件夹…"))
        Task {
            defer { isImportingLocal = false }
            await downloads.start()
            let (summary, _) = await downloads.importExternalLocalMusic(urls: urls, mode: mode)
            ToastCenter.shared.show(Self.externalImportToastMessage(summary: summary, mode: mode))
        }
    }

    private static func externalImportToastMessage(
        summary: LocalImportedMusic.ExternalImportSummary,
        mode: LocalImportedMusic.ExternalImportMode
    ) -> String {
        if summary.discoveredAudio == 0 {
            return String(localized: "未在所选内容中发现支持的音频文件")
        }
        if summary.imported == 0, summary.alreadyInCoda > 0, summary.skippedDuplicates == 0, summary.failed == 0 {
            return String(localized: "所选歌曲已在 Coda 文件夹中，已刷新列表")
        }
        if summary.imported == 0, summary.skippedDuplicates > 0, summary.failed == 0 {
            return String(localized: "所选 \(summary.skippedDuplicates) 首歌曲已存在，已跳过")
        }
        if summary.imported == 0, summary.failed > 0 {
            return String(localized: "导入失败（\(summary.failed) 首），请检查文件权限")
        }

        var parts: [String] = []
        if mode == .move {
            parts.append(String(localized: "已迁移 \(summary.imported) 首歌曲到 Coda 文件夹"))
        } else {
            parts.append(String(localized: "已复制 \(summary.imported) 首歌曲到 Coda 文件夹"))
        }
        if summary.copiedInsteadOfMoved > 0 {
            parts.append(String(localized: "其中 \(summary.copiedInsteadOfMoved) 首原文件无法删除，已改为复制"))
        }
        if summary.skippedDuplicates > 0 {
            parts.append(String(localized: "跳过 \(summary.skippedDuplicates) 首重复"))
        }
        if summary.alreadyInCoda > 0 {
            parts.append(String(localized: "\(summary.alreadyInCoda) 首已在 Coda 文件夹中"))
        }
        if summary.failed > 0 {
            parts.append(String(localized: "\(summary.failed) 首失败"))
        }
        let separator = Locale.preferredLanguages.first?.hasPrefix("zh") == true ? "，" : ", "
        return parts.joined(separator: separator)
    }
    #endif

    #if os(macOS)
    private func startLocalScan() {
        Task { await runLocalScan(automatic: false) }
    }
    #endif

    private func runLocalScan(automatic: Bool, triggeredByPull: Bool = false) async {
        guard !isScanningLocal else { return }
        #if os(iOS)
        guard !isImportingLocal else { return }
        #endif
        #if os(macOS)
        guard CodaPaths.publicDownloads != nil else {
            if !automatic {
                ToastCenter.shared.show(String(localized: "请先在「更改下载目录…」中选择自定义目录后再扫描本地音频"))
            }
            return
        }
        #endif
        isScanningLocal = true
        defer { isScanningLocal = false }
        let result = await downloads.scanLocalImportedMusic()
        if automatic {
            if result.added > 0 {
                ToastCenter.shared.show(String(localized: "已扫描本地，新增 \(result.added) 首"))
            }
        } else if triggeredByPull {
            if result.added > 0 {
                ToastCenter.shared.show(String(localized: "已扫描本地，新增 \(result.added) 首，共 \(result.total) 首"))
            } else if result.total > 0 {
                ToastCenter.shared.show(String(localized: "已扫描本地，共 \(result.total) 首，无新增"))
            } else {
                ToastCenter.shared.show(String(localized: "未在“文件 - Coda”中发现本地音频"))
            }
        } else {
            if result.total > 0 {
                ToastCenter.shared.show(String(localized: "已扫描本地，新增 \(result.added) 首，共 \(result.total) 首"))
            } else {
                #if os(iOS)
                ToastCenter.shared.show(String(localized: "未在“文件 - Coda”中发现本地音频"))
                #else
                ToastCenter.shared.show(String(localized: "未在自定义下载目录中发现本地音频"))
                #endif
            }
        }
    }

    private func removeSelection() {
        let ids = pendingRemoval
        guard !ids.isEmpty else { return }
        isRemoving = true
        Task {
            defer { isRemoving = false }
            let succeeded = await downloads.deleteLocalAudio(trackIDs: ids)
            selectedIDs.subtract(ids)
            pendingRemoval = []
            if !succeeded { ToastCenter.shared.show(String(localized: "部分下载未能移除，请重试")) }
        }
    }
}

/// Secondary download controls follow the music pages' spacing and row styling.
struct DownloadTasksView: View {
    @ObservedObject private var downloads = DownloadManager.shared
    @State private var confirmCancelAll = false

    private func displayedJobs(from pending: [DownloadJob]) -> [DownloadJob] {
        pending.filter { $0.status.isWorking } + pending.filter { !$0.status.isWorking }
    }

    var body: some View {
        let pending = downloads.pendingJobs
        ScenePreservingScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.component) {
                HStack(spacing: Theme.Spacing.small) {
                    Text("任务：\(pending.count)")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Spacer(minLength: 4)
                    taskButton("全部暂停", icon: "pause.fill", enabled: pending.contains { [.queued, .resolving, .downloading, .waitingNetwork].contains($0.status) }) {
                        Task { await downloads.pauseAll() }
                    }
                    taskButton("继续全部", icon: "play.fill", enabled: pending.contains { $0.status.canResume }) {
                        let count = pending.filter { $0.status.canResume }.count
                        MeteredDownloadCenter.shared.request(bulk: true, count: count, network: downloads.network) { metered in
                            Task { await downloads.resumeAll(allowsMetered: metered) }
                        }
                    }
                    Menu {
                        Button {
                            let count = pending.filter { [.failed, .unavailable].contains($0.status) }.count
                            MeteredDownloadCenter.shared.request(bulk: true, count: count, network: downloads.network) { metered in
                                Task { await downloads.resumeAll(failedOnly: true, allowsMetered: metered) }
                            }
                        } label: {
                            Label("重试失败任务", systemImage: "arrow.clockwise")
                        }
                        Button(role: .destructive) { confirmCancelAll = true } label: {
                            Label("取消未完成任务", systemImage: "xmark.circle")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(Theme.Typography.body.weight(.semibold))
                            .frame(width: 30, height: 30)
                            .background(.primary.opacity(0.06), in: Circle())
                            .contentShape(Circle())
                    }
                    #if os(macOS)
                    .menuStyle(.borderlessButton)
                    #else
                    .tint(.primary)
                    #endif
                    .fixedSize()
                    .accessibilityLabel("更多下载操作")
                    .disabled(pending.isEmpty)
                }
                .padding(.horizontal, Theme.Layout.contentInset)
                .pageHeaderTopPadding(Theme.Spacing.control)

                if pending.isEmpty {
                    EmptyStateView(icon: "arrow.down.circle", title: "暂无下载任务")
                        .frame(minHeight: 300)
                } else {
                    LazyVStack(spacing: Theme.Spacing.small) {
                        ForEach(displayedJobs(from: pending)) { job in
                            DownloadTaskRow(job: job, manager: downloads, progress: downloads.progress)
                        }
                    }
                    .padding(.horizontal, Theme.Layout.trackListInset)
                }
                PlayerClearanceSpacer()
            }
        }
        .navigationTitle("下载任务")
        .task { await downloads.start() }
        .alert("取消未完成的下载？", isPresented: $confirmCancelAll) {
            Button("取消下载", role: .destructive) {
                Task { await downloads.cancelAll() }
            }
            Button("保留任务", role: .cancel) {}
        } message: { Text("已完成的下载会保留。") }
    }

    private func taskButton(_ title: LocalizedStringKey, icon: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(Theme.Typography.caption.weight(.medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(.primary.opacity(0.06), in: Capsule())
            .contentShape(Capsule())
            .fixedSize()
        }
        .buttonStyle(.pressable)
        .disabled(!enabled)
    }
}

private struct DownloadTaskRow: View {
    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    let job: DownloadJob
    @ObservedObject var manager: DownloadManager
    @ObservedObject var progress: DownloadProgress
    @State private var isHovering = false
    @ScaledMetric(relativeTo: .body) private var artworkSize: CGFloat = 42
    private var waitsForWiFi: Bool {
        job.status == .waitingNetwork && manager.network.connected && !manager.network.permits(job)
    }

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Spacing.control) {
            CachedAsyncImage(url: job.track.album.picUrl?.resizedImageURL(160), animated: false)
                .frame(width: artworkSize, height: artworkSize)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                HStack(spacing: Theme.Spacing.small) {
                    VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                        Text(job.track.name).font(Theme.Typography.body.weight(.medium)).lineLimit(1)
                        Text(job.track.artistNames).font(Theme.Typography.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    if job.status.canResume {
                        control(job.status == .paused ? "play.fill" : "arrow.clockwise", title: "继续下载") {
                            MeteredDownloadCenter.shared.request(bulk: false, count: 1, network: manager.network) { metered in
                                Task { await manager.resume(job.id, allowsMetered: metered) }
                            }
                        }
                    } else if [.queued, .resolving, .downloading].contains(job.status) {
                        control("pause.fill", title: "暂停下载") { Task { await manager.pause(job.id) } }
                    }
                    control("xmark", title: "取消下载") { Task { await manager.cancel(job.id) } }
                }
                let value = progress.values[job.id]
                let received = value?.received ?? job.receivedBytes
                let expected = value?.expected ?? job.expectedBytes
                if [.downloading, .waitingNetwork, .paused].contains(job.status), expected > 0 {
                    ProgressView(value: min(1, Double(received) / Double(expected)))
                        .tint(Theme.accent).controlSize(.small)
                }
                HStack {
                    Text(job.errorMessage ?? (waitsForWiFi ? String(localized: "等待 Wi-Fi") : job.status.label))
                    Spacer(minLength: 8)
                    if expected > 0 {
                        Text("\(Self.byteFormatter.string(fromByteCount: received)) / \(Self.byteFormatter.string(fromByteCount: expected))")
                            .monospacedDigit()
                    }
                }.font(Theme.Typography.caption).foregroundStyle(.secondary)
                if waitsForWiFi {
                    Button("使用当前网络下载") { Task { await manager.resume(job.id, allowsMetered: true) } }
                        .font(Theme.Typography.caption).buttonStyle(.plain).foregroundStyle(Theme.accent)
                }
            }
        }
        .padding(Theme.Spacing.control)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
            .fill(isHovering ? Color.primary.opacity(0.06) : .clear))
        .onHover { isHovering = $0 }
        .accessibilityElement(children: .contain)
    }

    private func control(_ icon: String, title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.callout.weight(.medium))
                #if os(macOS)
                .frame(width: 28, height: 28)
                #else
                .frame(width: 44, height: 44)
                #endif
                // Without a shape only the glyph is tappable, which a finger misses.
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .foregroundStyle(.secondary)
        .accessibilityLabel(title)
    }
}

struct TrackDownloadActions: View {
    let track: Track
    var showsIcons = false
    var onOpenDestination: ((Destination) -> Void)? = nil
    @ObservedObject private var state: TrackDownloadState
    @Environment(\.openDestination) private var openDestination
    private var downloads: DownloadManager { .shared }

    init(track: Track, showsIcons: Bool = false, onOpenDestination: ((Destination) -> Void)? = nil) {
        self.track = track
        self.showsIcons = showsIcons
        self.onOpenDestination = onOpenDestination
        _state = ObservedObject(wrappedValue: DownloadManager.shared.trackState(for: track))
    }

    var body: some View {
        if LocalImportedMusic.shared.isLocalImport(track.id) {
            EmptyView()
        } else if track.platformSong?.kugou?.cloud == nil {
            downloadBody
        }
    }

    @ViewBuilder private var downloadBody: some View {
        if state.isDownloaded {
            Menu {
                if let jobID = state.jobID, let status = state.status,
                   [.queued, .resolving, .downloading, .verifying, .waitingNetwork].contains(status) {
                    if status != .verifying {
                        Button { Task { await downloads.pause(jobID) } } label: { actionLabel("暂停下载", systemImage: "pause") }
                    }
                    Button(role: .destructive) { Task { await downloads.cancel(jobID) } } label: {
                        actionLabel("取消下载", systemImage: "xmark")
                    }
                    Divider()
                }
                Button {
                    MeteredDownloadCenter.shared.chooseSource(for: track)
                } label: {
                    actionLabel("下载其他音质", systemImage: "arrow.down.circle")
                }
                Button {
                    if let onOpenDestination { onOpenDestination(.downloaded) }
                    else { openDestination(.downloaded) }
                } label: {
                    actionLabel("查看下载", systemImage: "arrow.down.circle.fill")
                }
                Divider()
                if state.downloadedAssets.count > 1 {
                    ForEach(state.downloadedAssets) { asset in
                        let title = String(localized: "移除\(asset.displayQuality)（\(asset.formattedSize)）")
                        Button(role: .destructive) {
                            Task { await downloads.deleteLocalAudio(assetID: asset.id, trackID: asset.trackID) }
                        } label: {
                            actionTextLabel(title, systemImage: "trash")
                        }
                    }
                } else {
                    Button(role: .destructive) {
                        Task {
                            let ids = Set(downloads.matchingOfflineTrackIDs(for: track, downloadedOnly: true))
                            _ = await downloads.deleteLocalAudio(trackIDs: ids)
                        }
                    } label: {
                        actionLabel("移除下载", systemImage: "trash")
                    }
                }
            } label: {
                actionLabel("下载…", systemImage: "arrow.down.circle.fill")
            }
        } else if let jobID = state.jobID, let status = state.status,
                  [.queued, .resolving, .downloading, .verifying, .waitingNetwork].contains(status) {
            if status != .verifying {
                Button { Task { await downloads.pause(jobID) } } label: { actionLabel("暂停下载", systemImage: "pause") }
            }
            Button(role: .destructive) { Task { await downloads.cancel(jobID) } } label: {
                actionLabel("取消下载", systemImage: "xmark")
            }
        } else if state.jobID != nil, let status = state.status, status.canResume {
            Button {
                if let onOpenDestination { onOpenDestination(.downloaded) }
                else { openDestination(.downloaded) }
            } label: {
                actionLabel("查看下载", systemImage: "arrow.down.circle")
            }
        } else {
            Button { MeteredDownloadCenter.shared.chooseSource(for: track) } label: {
                actionLabel("下载…", systemImage: "arrow.down.circle")
            }
        }
    }

    @ViewBuilder
    private func actionLabel(_ title: LocalizedStringKey, systemImage: String) -> some View {
        if showsIcons { Label(title, systemImage: systemImage) }
        else { Text(title) }
    }

    @ViewBuilder
    private func actionTextLabel(_ title: String, systemImage: String) -> some View {
        if showsIcons { Label(title, systemImage: systemImage) }
        else { Text(title) }
    }
}

/// Isolates the 4 Hz `DownloadProgress` subscription so `DownloadCollectionButton`
/// only wakes up on byte ticks when this specific collection has active jobs and
/// is actually rendering a progress ring (never for menu-only items).
private struct CollectionDownloadProgressIcon: View {
    let jobsByTrackID: [Int: DownloadJob]
    let savedWithoutJobCount: Int
    let totalTrackCount: Int
    let isActive: Bool
    let isComplete: Bool
    let compact: Bool
    @ObservedObject private var progress = DownloadManager.shared.progress

    init(jobsByTrackID: [Int: DownloadJob], savedWithoutJobCount: Int, totalTrackCount: Int,
         isActive: Bool, isComplete: Bool, compact: Bool) {
        self.jobsByTrackID = jobsByTrackID
        self.savedWithoutJobCount = savedWithoutJobCount
        self.totalTrackCount = totalTrackCount
        self.isActive = isActive
        self.isComplete = isComplete
        self.compact = compact
    }

    private var fraction: Double? {
        guard totalTrackCount > 0 else { return nil }
        var total = Double(savedWithoutJobCount)
        for job in jobsByTrackID.values {
            total += progress.fraction(for: job) ?? 0
        }
        return total > 0 ? total / Double(totalTrackCount) : nil
    }

    var body: some View {
        DownloadButtonIcon(
            isActive: isActive,
            isComplete: isComplete,
            progress: fraction,
            size: compact ? 21 : 19,
            symbolSize: compact ? 16 : 14,
            completedSymbol: "checkmark"
        )
    }
}

struct DownloadCollectionButton: View {
    let tracks: [Track]
    let owner: String
    let name: String
    var enabled = true
    var compact = false
    var menuPresentation = false
    var allowsRedownloadWhenComplete = false
    @ObservedObject private var downloads = DownloadManager.shared
    @EnvironmentObject private var settings: SettingsManager
    @State private var isSubmitting = false
    @State private var isRemoving = false

    private var collectionJobs: [DownloadJob] { downloads.jobs.filter { $0.owners.contains(owner) } }
    private var uniqueTrackIDs: Set<Int> { Set(tracks.map(\.id)) }
    private var downloadedIDs: Set<Int> {
        downloads.downloadedTrackIDs.intersection(uniqueTrackIDs)
    }
    private var isComplete: Bool {
        let ids = uniqueTrackIDs
        return !ids.isEmpty && ids.count == downloads.downloadedTrackIDs.intersection(ids).count
    }
    private var removalTitle: String {
        if owner.hasPrefix("album:") { return String(localized: "要移除此专辑的所有下载吗？") }
        if owner.hasPrefix("recents:") { return String(localized: "要移除最近播放的所有下载吗？") }
        return String(localized: "要移除此歌单的所有下载吗？")
    }
    private var removalAction: String {
        if owner.hasPrefix("album:") { return String(localized: "移除专辑下载") }
        if owner.hasPrefix("recents:") { return String(localized: "移除最近播放下载") }
        return String(localized: "移除歌单下载")
    }
    private var isActive: Bool { collectionJobs.contains { $0.status.isInProgress } }
    private var canResume: Bool { collectionJobs.contains { $0.status.canResume && $0.status != .waitingNetwork } }
    private var title: String {
        if isActive || isSubmitting { return String(localized: "停止下载") }
        if canResume { return String(localized: "继续下载") }
        if isComplete { return removalAction }
        return String(localized: "下载全部")
    }

    var body: some View {
        if !tracks.contains(where: { $0.platformSong?.kugou?.cloud != nil }) { downloadBody }
    }

    /// A fresh download, where a tier can be chosen; stop, resume and remove stay plain actions.
    private var offersQualityChoice: Bool {
        !isActive && !canResume && (!isComplete || allowsRedownloadWhenComplete)
            && enabled && !tracks.isEmpty && !isSubmitting && !isRemoving
    }

    @ViewBuilder private var downloadBody: some View {
        Group {
            if menuPresentation && offersQualityChoice {
                DownloadQualityMenu(title: "下载全部") { activate(quality: $0) }
                    .accessibilityIdentifier("collection-download-\(owner)")
            } else {
                actionButton
            }
            if menuPresentation { auxiliaryActions }
        }
    }

    private var actionButton: some View {
        Button(action: activate) {
            if menuPresentation {
                Label(title, systemImage: isActive ? "stop.circle" : (isComplete ? "checkmark.circle" : "arrow.down.circle"))
            } else {
                let ids = uniqueTrackIDs
                let jobs = Dictionary(collectionJobs.filter { ids.contains($0.track.id) }.map { ($0.track.id, $0) },
                                      uniquingKeysWith: { first, _ in first })
                let saved = downloads.downloadedTrackIDs.intersection(ids)
                let savedWithoutJob = saved.subtracting(jobs.keys).count
                Group {
                    if jobs.isEmpty {
                        let staticFraction = !ids.isEmpty && saved.count > 0 ? Double(saved.count) / Double(ids.count) : nil
                        DownloadButtonIcon(isActive: isActive || isSubmitting,
                                           isComplete: isComplete && !canResume && !isActive,
                                           progress: staticFraction,
                                           size: compact ? 21 : 19,
                                           symbolSize: compact ? 16 : 14,
                                           completedSymbol: "checkmark")
                    } else {
                        CollectionDownloadProgressIcon(
                            jobsByTrackID: jobs,
                            savedWithoutJobCount: savedWithoutJob,
                            totalTrackCount: ids.count,
                            isActive: isActive || isSubmitting,
                            isComplete: isComplete && !canResume && !isActive,
                            compact: compact
                        )
                    }
                }
                .foregroundStyle(Theme.accent)
                .frame(width: compact ? 38 : 34, height: compact ? 38 : 34)
                .background(.primary.opacity(0.06), in: Circle())
                .contentShape(Circle())
            }
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(title)
        .accessibilityIdentifier("collection-download-\(owner)")
        .help(title)
        .disabled(isSubmitting || isRemoving || (!isActive && !canResume && (!enabled || tracks.isEmpty)))
        .contextMenu {
            if !menuPresentation { auxiliaryActions }
        }
    }

    @ViewBuilder
    private var auxiliaryActions: some View {
        if !menuPresentation, offersQualityChoice {
            DownloadQualityMenu(title: "下载全部") { activate(quality: $0) }
        }
        if collectionJobs.contains(where: { [.queued, .resolving, .downloading, .waitingNetwork].contains($0.status) }) {
            Button {
                Task { await downloads.pauseCollection(owner) }
            } label: {
                #if os(iOS)
                Label("暂停下载", systemImage: "pause.circle")
                #else
                Text("暂停下载")
                #endif
            }
        }
        if canResume && !menuPresentation {
            Button {
                let count = collectionJobs.filter { $0.status.canResume }.count
                MeteredDownloadCenter.shared.request(bulk: true, count: count, network: downloads.network) { metered in
                    Task { await downloads.resumeCollection(owner, allowsMetered: metered) }
                }
            } label: {
                #if os(iOS)
                Label("继续下载", systemImage: "play.circle")
                #else
                Text("继续下载")
                #endif
            }
        }
        if canResume || (isActive && !menuPresentation) {
            Button(role: .destructive) {
                Task { await downloads.cancelCollection(owner) }
            } label: {
                #if os(iOS)
                Label("停止下载", systemImage: "xmark.circle")
                #else
                Text("停止下载")
                #endif
            }
        }
        if !downloadedIDs.isEmpty && (!menuPresentation || !isComplete || allowsRedownloadWhenComplete) {
            Button(role: .destructive) {
                requestRemoval()
            } label: {
                #if os(iOS)
                Label(removalAction, systemImage: "trash")
                #else
                Text(removalAction)
                #endif
            }
        }
    }

    private func activate() { activate(quality: nil) }

    private func activate(quality: AudioQuality?) {
        guard !isSubmitting, !isRemoving else { return }
        if quality == nil && !isActive && !canResume && isComplete { requestRemoval(); return }
        if isActive {
            isSubmitting = true
            Task {
                defer { isSubmitting = false }
                await downloads.cancelCollection(owner)
            }
            return
        }
        let level = (quality ?? settings.preferredDownloadQuality).rawValue
        MeteredDownloadCenter.shared.request(bulk: true, count: tracks.count, network: downloads.network) { metered in
            isSubmitting = true
            Task {
                defer { isSubmitting = false }
                await downloads.resumeCollection(owner, allowsMetered: metered)
                await downloads.enqueue(tracks: tracks, owner: owner, name: name,
                                        quality: level, allowsMetered: metered)
            }
        }
    }

    private func requestRemoval() {
        let ids = downloadedIDs
        guard !ids.isEmpty, !isRemoving else { return }
        MeteredDownloadCenter.shared.requestRemoval(
            title: removalTitle,
            message: String(localized: "其他歌单中的相同歌曲也会移除下载。")
        ) {
            removeDownloads(ids)
        }
    }

    private func removeDownloads(_ ids: Set<Int>) {
        guard !ids.isEmpty, !isRemoving else { return }
        isRemoving = true
        Task {
            defer { isRemoving = false }
            let succeeded = await downloads.deleteLocalAudio(trackIDs: ids)
            if !succeeded { ToastCenter.shared.show(String(localized: "部分下载未能移除，请重试")) }
        }
    }
}

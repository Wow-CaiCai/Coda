import SwiftUI

struct AccountDetailsView: View {
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var aggregate = AggregateMode.shared
    @Environment(\.openLogin) private var openLogin
    @Environment(\.openDestination) private var openDestination
    private var layout = ProfileDetailLayout()
    @State private var recordsRefresh = PanelRefreshGate()
    @State private var displayedAccount: String?
    @State private var displayedRecordsKey = ""
    @State private var statisticsRevision = 0
    @State private var week = true
    /// The period of a platform with its own ranking periods (`PlatformRankingPeriods`).
    @State private var rankPeriod = 2
    @State private var records: [PlayRecordItem] = []
    @State private var isLoadingRecords = false
    @State private var recordError: String?

    private let rankingOnly: Bool

    init(rankingOnly: Bool = false) { self.rankingOnly = rankingOnly }

    var body: some View {
        Group {
            if rankingOnly ? account.profile != nil : aggregate.hasLibrary {
                #if os(iOS)
                let backdropURL = rankingOnly
                    ? nil
                    : LibraryAccountEntry.activeAvatarURL(in: libraryEntries, activeProvider: account.provider)
                #else
                let backdropURL = rankingOnly ? nil : libraryEntries.first?.avatarURL
                #endif
                ProfileDetailPage(artworkBackdropURL: backdropURL,
                                  usesArtworkBackdrop: !rankingOnly) {
                    if !rankingOnly {
                        libraryHeader
                            .padding(.horizontal, layout.contentInset)
                            .padding(.top, Theme.Spacing.component)
                            .accessibilityIdentifier("accountPageHeader")
                    }
                    #if os(iOS)
                    if rankingOnly, account.provider.supports(.playRanking) {
                        rankingHeader.padding(.horizontal, layout.contentInset)
                        rankingSongs
                    }
                    #else
                    if account.provider.supports(.playRanking) {
                        rankingHeader.padding(.horizontal, layout.contentInset)
                        rankingSongs
                    }
                    #endif
                    if !rankingOnly {
                        AggregateLibrarySections(sectionSpacing: layout.sectionSpacing)
                    }
                    PlayerClearanceSpacer()
                }
                .id(rankingOnly ? account.profile.map { String($0.userId) } : libraryEntries.map(\.provider.rawValue).joined())
                .accessibilityIdentifier("accountProfileScroll")
            } else {
                #if os(iOS)
                ProfileDetailPage(usesArtworkBackdrop: true) {
                    PlaylistDetailHero(artworkURL: nil, title: String(localized: "音乐库"),
                                           subtitle: String(localized: "登录 Coda"), avatarURL: nil,
                                           metadataText: String(localized: "同步我喜欢的音乐、歌单与收藏"),
                                           circularArtwork: true, showsAvatar: false) {
                        profileActions
                    }
                    PlayerClearanceSpacer()
                }
                #else
                VStack(spacing: Theme.Spacing.section) {
                    Label(account.hasAuthCookie ? "启用账号后查看账户信息" : "登录后查看账户信息", systemImage: "person.crop.circle")
                        .foregroundStyle(.secondary)
                    if account.hasAuthCookie {
                        Button("前往设置启用账号") { openDestination(.sidebar(.settings)) }
                            .buttonStyle(.borderedProminent)
                    } else {
                        Button("登录 Coda", action: openLogin.callAsFunction)
                            .buttonStyle(.borderedProminent)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                #endif
            }
        }
        #if os(macOS)
        .navigationTitle("音乐库")
        #else
        .navigationTitle(rankingOnly ? "播放排行" : "")
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onReceive(NotificationCenter.default.publisher(for: .panelDataChanged)) { _ in
            // Playback reports invalidate statistics even inside their normal cache lifetime.
            statisticsRevision += 1
        }
        .panelRefresh(key: "account:\(week):\(rankPeriod):\(account.libraryRevision):\(statisticsRevision)") { force in
            if displayedAccount != MusicProviderContext.shared.authenticationKey {
                displayedAccount = MusicProviderContext.shared.authenticationKey
                records = []
                recordsRefresh.invalidate()
            }
            #if os(iOS)
            if rankingOnly {
                await loadRecords(force: force)
            } else {
                await account.refreshLibrary(force: force)
                await account.refreshSublists(force: force)
            }
            #else
            async let ranking: Void = loadRecords(force: force)
            await account.refreshLibrary(force: force)
            await account.refreshSublists(force: force)
            _ = await ranking
            #endif
        }
    }

    private var libraryEntries: [LibraryAccountEntry] { LibraryAccountEntry.enabled }

    /// Every enabled account side by side, in the user's platform order.
    private var libraryHeader: some View {
        #if os(iOS)
        LibraryAccountHeader(
            entries: libraryEntries,
            hasCollections: aggregate.providers.contains(where: { $0.supports(.collectionAlbums) || $0.supports(.collectionArtists) }),
            onLogin: openLogin.callAsFunction,
            onRecents: { openDestination(.recents) },
            onDownloads: { openDestination(.downloaded) },
            onCollections: { openDestination(.collections) },
            extras: iosLibraryExtras,
            activeProvider: account.provider,
            onSelectProvider: LibraryAccountEntry.switchPrimaryProvider,
            onLiked: { openDestination(.likedSongs) },
            hasLiked: aggregate.providers.contains(where: { $0.descriptor.likedSongsAlwaysAvailable || aggregate.likedPlaylist(of: $0) != nil }),
            menuExtras: iosLibraryMenuExtras
        )
        #else
        LibraryAccountHeader(
            entries: libraryEntries,
            hasCollections: aggregate.providers.contains(where: { $0.supports(.collectionAlbums) || $0.supports(.collectionArtists) }),
            onLogin: openLogin.callAsFunction,
            onRecents: { openDestination(.recents) },
            onDownloads: { openDestination(.downloaded) },
            onCollections: { openDestination(.collections) },
            extras: libraryExtras
        )
        #endif
    }

    #if os(iOS)
    private var iosLibraryExtras: [LibraryShortcut] {
        [
            LibraryShortcut(title: String(localized: "云盘"), icon: "icloud", isDisabled: !aggregate.hasCloud) {
                openDestination(.cloud)
            },
            LibraryShortcut(title: String(localized: "报告"), icon: "chart.pie") {
                openDestination(.listeningReport)
            }
        ]
    }

    private var iosLibraryMenuExtras: [LibraryShortcut] {
        guard aggregate.providers.contains(where: { $0.supports(.playRanking) }) else { return [] }
        return [
            LibraryShortcut(title: String(localized: "排行"), icon: "chart.bar") {
                openDestination(.playRanking)
            }
        ]
    }
    #else
    private var libraryExtras: [LibraryShortcut] {
        var extras: [LibraryShortcut] = [
            LibraryShortcut(title: String(localized: "云盘"), icon: "icloud", isDisabled: !aggregate.hasCloud) {
                openDestination(.cloud)
            }
        ]
        if aggregate.providers.contains(where: { $0.supports(.playRanking) }) {
            extras.append(LibraryShortcut(title: String(localized: "排行"), icon: "chart.bar") {
                openDestination(.playRanking)
            })
        }
        extras.append(LibraryShortcut(title: String(localized: "报告"), icon: "chart.pie") {
            openDestination(.listeningReport)
        })
        return extras
    }
    #endif

    private var profileActions: some View {
        let hasProfile = account.profile != nil
        return PlaylistPrimaryActions(
            isSaved: false, canSave: hasProfile && aggregate.hasCloud,
            canPlay: !hasProfile || account.likedSongsPlaylist != nil,
            isSaving: false,
            onToggleSaved: { openDestination(.cloud) },
            onPlayAll: {
                if !hasProfile { openLogin() }
                else if let liked = account.likedSongsPlaylist { openDestination(.playlist(liked.id)) }
            },
            leadingIcon: "icloud.fill",
            primaryTitle: hasProfile ? "我喜欢的音乐" : "登录",
            primaryIcon: hasProfile ? "play.fill" : "person.crop.circle",
            showsSaveButton: hasProfile && aggregate.hasCloud,
            saveAccessibilityLabel: String(localized: "云盘"),
            saveAccessibilityIdentifier: "accountCloud"
        ) {
            Menu {
                Button { openDestination(.recents) } label: {
                    Label("最近播放", systemImage: "clock")
                }
                if hasProfile && (account.provider.supports(.collectionAlbums) || account.provider.supports(.collectionArtists)) {
                    Button { openDestination(.collections) } label: {
                        Label("我的收藏", systemImage: "star")
                    }
                }
                Button { openDestination(.downloaded) } label: { Label("下载", systemImage: "arrow.down.circle") }
                if hasProfile && account.provider.supports(.playRanking) {
                    Button { openDestination(.playRanking) } label: { Label("播放排行", systemImage: "chart.bar") }
                }
                Button { openDestination(.listeningReport) } label: { Label("听歌报告", systemImage: "chart.pie") }
            } label: { PlaylistMoreLabel() }
            .tint(.primary)
            .accessibilityLabel("账户选项")
            .accessibilityIdentifier("accountMoreActions")
        }
    }

    private var usesVerticalRanking: Bool {
        #if os(iOS)
        true
        #else
        rankingOnly
        #endif
    }

    private var rankingHeader: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Spacing.component) {
                SectionHeader(title: "听歌排行")
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                rankingPeriodPicker
            }
            VStack(alignment: .leading, spacing: Theme.Spacing.control) {
                SectionHeader(title: "听歌排行")
                rankingPeriodPicker
            }
        }
    }

    /// A platform's own ranking periods; a plugin platform without any has none.
    private var ownRankingPeriods: (any PlatformRankingPeriods)? {
        (account.provider.platform as? any PlatformRankingPeriods).flatMap { $0.rankingPeriods.isEmpty ? nil : $0 }
    }

    @ViewBuilder
    private var rankingPeriodPicker: some View {
        if let ranking = ownRankingPeriods {
            Picker("排行时间", selection: $rankPeriod) {
                ForEach(ranking.rankingPeriods, id: \.value) { period in
                    Text(period.title).tag(period.value)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 180)
        } else {
            Picker("排行时间", selection: $week) {
                Text("最近一周").tag(true)
                Text("全部时间").tag(false)
            }
            .pickerStyle(.segmented)
            .frame(width: 180)
        }
    }

    /// Fades between periods and between the spinner and the loaded ranking.
    private var rankingSongs: some View {
        rankingSongsContent
            .contentCrossfade(on: "\(week)|\(rankPeriod)|\(isLoadingRecords)|\(recordError != nil)|\(records.isEmpty)")
    }

    @ViewBuilder
    private var rankingSongsContent: some View {
        if isLoadingRecords {
            ProgressView("正在加载排行")
                .frame(maxWidth: .infinity, minHeight: 220)
        } else if let recordError {
            ErrorStateView(message: recordError) { Task { await loadRecords() } }
                .frame(maxWidth: .infinity, minHeight: 220)
        } else if records.isEmpty {
            EmptyStateView(icon: "chart.bar.xaxis", title: "暂无听歌排行")
                .frame(maxWidth: .infinity, minHeight: 220)
        } else {
            let playCounts = Dictionary(records.map { ($0.song.id, $0.playCount) },
                                        uniquingKeysWith: { first, _ in first })
            MusicTrackPanel(tracks: records.map(\.song), scrollsHorizontally: !usesVerticalRanking,
                            context: .recents, showsRowSeparators: false, trailingText: { track in
                playCounts[track.id].map { String(localized: "\($0) 次") }
            })
            .accessibilityIdentifier("accountRankingScroll")
        }
    }

    @MainActor
    private func loadRecords(force: Bool = true) async {
        guard account.provider.supports(.playRanking), account.isLoggedIn, let uid = account.profile?.userId else {
            isLoadingRecords = false
            return
        }
        let requestedWeek = week
        let period = rankPeriod
        let binding = MusicProviderContext.shared.authenticationKey
        let key = "\(binding ?? "guest"):\(uid):\(week):\(period)"
        guard let ticket = recordsRefresh.begin(key: "\(key):\(SidebarResources.playbackRevision):\(statisticsRevision)", lifetime: 300, force: force) else { return }
        if displayedRecordsKey != key { records = []; displayedRecordsKey = key }
        recordError = nil
        isLoadingRecords = records.isEmpty
        var success = false
        defer {
            if recordsRefresh.isCurrent(ticket) { isLoadingRecords = false }
            recordsRefresh.finish(ticket, success: success)
        }
        do {
            let ranking = ownRankingPeriods
            let fetched = try await (ranking != nil ? ranking!.listeningRank(period: period)
                : MusicLibrary.playRecords(uid: uid, week: requestedWeek))
            guard recordsRefresh.accepts(ticket), MusicProviderContext.shared.authenticationKey == binding, week == requestedWeek, rankPeriod == period else { return }
            records = fetched
            success = true
            isLoadingRecords = false
        } catch is CancellationError {
            isLoadingRecords = false
        } catch {
            guard recordsRefresh.accepts(ticket), MusicProviderContext.shared.authenticationKey == binding, week == requestedWeek, rankPeriod == period else { return }
            recordError = "听歌排行加载失败，请重试"
            isLoadingRecords = false
        }
    }
}

/// Shared account/platform toggle list presented from the floating switcher pill (or sidebar).
struct AccountSwitcherPopover: View {
    @ObservedObject private var accountManager = MusicAccountManager.shared
    @ObservedObject private var aggregateMode = AggregateMode.shared
    @State private var contentHeight: CGFloat = 0

    private static let maxPopoverHeight: CGFloat = 480

    private var popoverWidth: CGFloat {
        #if os(iOS)
        return 340
        #else
        return 310
        #endif
    }

    /// Outer padding + inner card radius are paired to stay spacious and visually balanced.
    private var popoverPadding: CGFloat {
        #if os(iOS)
        return 14
        #else
        return 12
        #endif
    }

    private var cardCornerRadius: CGFloat {
        #if os(iOS)
        if #available(iOS 26.0, *) { return 22 }
        return 18
        #else
        return 14
        #endif
    }

    private var cardSpacing: CGFloat { 10 }

    var body: some View {
        let cards = VStack(spacing: cardSpacing) {
            // In the order set in account management; platforms without an
            // account are browsed as a guest, and signing in lives in settings.
            ForEach(AccountCardEntry.all) { entry in
                switch entry {
                case .account(let item):
                    switcherRow(AccountCardIdentity(item), isOn: aggregateMode.isUsing(item)) { toggle(item) }
                case .guest(let provider):
                    switcherRow(.guest(provider), isOn: aggregateMode.isUsingGuest(provider)) {
                        aggregateMode.toggleGuest(provider)
                    }
                }
            }
        }
        .padding(popoverPadding)

        // Keep the popover tightly sized to its cards; only switch to a capped
        // ScrollView when the list actually exceeds maxPopoverHeight.
        Group {
            if contentHeight > Self.maxPopoverHeight {
                ScrollView {
                    cards
                }
                .frame(height: Self.maxPopoverHeight)
            } else {
                cards
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .background {
            cards
                .hidden()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .frame(width: popoverWidth)
        .tint(Theme.accent)
        .task { await accountManager.refreshMemberships() }
        .modifier(PopoverOnCompact())
    }

    private func switcherRow(_ identity: AccountCardIdentity, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            SwitcherCard(identity: identity, isOn: isOn, cornerRadius: cardCornerRadius)
        }
        .buttonStyle(SwitcherCardButtonStyle())
        .disabled(accountManager.isSwitching)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(identity.accessibilityText)
        .accessibilityAddTraits(isOn ? [.isSelected] : [])
    }

    private func toggle(_ item: MusicAccount) {
        Task {
            do { try await aggregateMode.toggle(item) } catch { ToastCenter.shared.show(error.localizedDescription) }
        }
    }
}

/// Compact floating glass capsule in the top-left of Mac/iPad wide windows for switching platforms.
struct AccountSwitcherGlassPill: View {
    @ObservedObject private var accountManager = MusicAccountManager.shared
    @ObservedObject private var aggregateMode = AggregateMode.shared
    @State private var showPopover = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static var popoverArrowEdge: Edge {
        #if os(iOS)
        return .top
        #else
        return .bottom
        #endif
    }

    private var height: CGFloat { FloatingGlassCircleButton.defaultDiameter }

    private var currentAccount: MusicAccount? {
        guard let id = accountManager.currentID else { return nil }
        return accountManager.accounts.first { $0.id == id }
    }

    private var platformCount: String {
        let count = aggregateMode.browsingProviders.count
        return count == 0 ? String(localized: "未启用平台") : String(localized: "\(count) 个平台")
    }

    var body: some View {
        Button { showPopover = true } label: {
            HStack(spacing: 8) {
                AppIconImage(cornerRadius: 6)
                    .frame(width: height - 14, height: height - 14)
                    .accessibilityHidden(true)
                Text(platformCount)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if accountManager.isSwitching {
                    ProgressView().controlSize(.mini).frame(width: 12, height: 12)
                } else {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(showPopover ? 180 : 0))
                        .animation(reduceMotion ? nil : AppAnimation.snappy, value: showPopover)
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, 12)
            .frame(height: height)
            .modifier(FloatingGlassSurface(shape: Capsule(), interactive: true))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .blocksTouchPassThrough(in: Capsule())
        .disabled(accountManager.isSwitching)
        .accessibilityLabel("管理启用的账号")
        .accessibilityValue(Text("Coda，\(platformCount)"))
        .accessibilityIdentifier("sidebarPlatformMenu")
        .popover(isPresented: $showPopover, arrowEdge: Self.popoverArrowEdge) { AccountSwitcherPopover() }
        .task(id: "\(accountManager.currentID ?? "guest")|\(currentAccount?.credentials.hashValue ?? 0)") {
            try? accountManager.rememberCurrent()
            if let current = currentAccount { await accountManager.refreshStatus(of: current) }
        }
    }
}

/// Keeps the account switcher a popover in compact widths (iPad Slide Over/Split View).
private struct PopoverOnCompact: ViewModifier {
    func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 16.4, *) { content.presentationCompactAdaptation(.popover) } else { content }
        #else
        content
        #endif
    }
}

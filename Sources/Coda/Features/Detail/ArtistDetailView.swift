import SwiftUI

struct ArtistDetailView: View {
    let artistID: Int

    @State private var artist: ArtistSummary?
    @State private var hotSongs: [Track] = []
    @StateObject private var albumPages = HorizontalPageSource<AlbumSummary>(pageSize: 60)
    private var albums: [AlbumSummary] {
        albumPages.items.filter { !$0.isEPOrSingle }.sorted { $0.publishTime > $1.publishTime }
    }
    private var epsAndSingles: [AlbumSummary] {
        albumPages.items.filter { $0.isEPOrSingle }.sorted { $0.publishTime > $1.publishTime }
    }
    /// Most recent release across albums, EPs, and singles.
    private var latestRelease: AlbumSummary? {
        guard !albumPages.items.isEmpty else { return nil }
        return albumPages.items.enumerated().max { lhs, rhs in
            if lhs.element.publishTime != rhs.element.publishTime {
                return lhs.element.publishTime < rhs.element.publishTime
            }
            return lhs.offset > rhs.offset
        }?.element
    }
    @State private var similar: [ArtistSummary] = []
    @State private var isFollowed = false
    @State private var isUpdatingFollow = false
    @State private var isLoadingFollow = true
    @State private var isLoadingAlbums = true
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var refreshGate = PanelRefreshGate()
    @State private var authentication: String?
    #if os(iOS)
    @State private var motionCoverURL: URL?
    @State private var artistLogoURL: URL?
    @StateObject private var bioPresentation = ArtistBioPresentation()
    @ObservedObject private var settings = SettingsManager.shared
    @ObservedObject private var aggregateMode = AggregateMode.shared
    @ObservedObject private var platformPages = PlatformPages.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #endif

    private let player = PlayerService.shared
    @Environment(\.openDestination) private var openDestination
    @Environment(\.replaceDestination) private var replaceDestination
    @EnvironmentObject private var account: AccountStore
    private var layout = ProfileDetailLayout()

    private var isCompact: Bool { layout.isCompact }

    var phoneLayout = PhonePageLayout()
    private var usesPhoneHeader: Bool { phoneLayout.isEnabled }
    #if os(iOS)
    @Environment(\.phoneLandscapeChrome) private var phoneLandscapeChrome
    #endif
    private var usesFullBleedHero: Bool {
        #if os(iOS)
        usesPhoneHeader && !phoneLandscapeChrome
        #else
        usesPhoneHeader
        #endif
    }
    #if os(iOS)
    private var motionCoverEnabled: Bool {
        UIDevice.current.userInterfaceIdiom == .phone && usesFullBleedHero && settings.motionCoverEnabled && !reduceMotion
    }
    #endif

    init(artistID: Int) {
        self.artistID = artistID
    }

    var body: some View {
        Group {
            if let artist {
                SongCollectionSplitPage {
                    profileHeader(artist)
                } content: {
                    #if os(iOS)
                    if usesFullBleedHero {
                        Group {
                            if let latest = latestRelease {
                                ArtistLatestReleaseCard(album: latest)
                                    .padding(.horizontal, layout.contentInset)
                                    .transition(.opacity)
                            } else if isLoadingAlbums {
                                ArtistLatestReleaseCardSkeleton()
                                    .padding(.horizontal, layout.contentInset)
                                    .transition(.opacity)
                            }
                        }
                        .animation(
                            reduceMotion ? nil : .easeInOut(duration: 0.25),
                            value: "\(latestRelease?.id.description ?? "none"):\(isLoadingAlbums)"
                        )
                    }
                    #endif
                    if !hotSongs.isEmpty {
                        SectionHeader(title: "热门单曲", action: {
                            openDestination(.artistSection(artistID, .songs))
                        })
                        .padding(.horizontal, layout.contentInset)
                        .padding(.top, usesFullBleedHero ? 0 : Theme.Spacing.small)
                        hotSongsShelf
                    }
                    shelves
                }
            } else if isLoading {
                SongCollectionSplitPage {
                    loadingHeader
                } content: {
                    #if os(iOS)
                    if usesFullBleedHero {
                        ArtistLatestReleaseCardSkeleton()
                            .padding(.horizontal, layout.contentInset)
                    }
                    #endif
                    SkeletonView(cornerRadius: 4)
                        .frame(width: 100, height: 22)
                        .padding(.horizontal, layout.contentInset)
                        .padding(.top, usesFullBleedHero ? 0 : Theme.Spacing.small)
                        .accessibilityHidden(true)
                    MusicLibraryLoadingView(rowsPerColumn: 7,
                                            scrollsHorizontally: true,
                                            showsHorizontalPanel: false)
                }
            } else {
                ScenePreservingScrollView {
                    VStack(alignment: .leading, spacing: layout.sectionSpacing) {
                        if let errorMessage {
                            ErrorStateView(message: errorMessage) { Task { await load() } }
                                .frame(minHeight: 400)
                        }
                        PlayerClearanceSpacer()
                    }
                }
            }
        }
        #if os(iOS)
        .environment(\.hidesTopScrollEdgeGlass, usesFullBleedHero)
        .environment(\.delaysTopScrollBlurUntilHeroExits, usesFullBleedHero)
        #endif
        .ignoresSafeArea(edges: usesFullBleedHero ? .top : [])
        .loadingCrossfade(artist == nil && isLoading)
        #if os(iOS)
        .musicLibraryArtworkBackground(artist?.picUrl, motionCoverURL: motionCoverEnabled ? motionCoverURL : nil)
        #else
        .musicLibraryArtworkBackground(artist?.picUrl)
        #endif
        .musicLibraryNavigationTitle(artist?.name ?? String(localized: "歌手"), enabled: true)
        #if os(macOS)
        .preference(key: AppWindowTitleKey.self, value: artist?.name)
        #endif
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if usesPhoneHeader, let artist {
                let artistPage = page(artist)
                let showsPlatformSwitch = platformPages.providers(for: artistPage).contains(where: { $0 != artistPage.provider })
                ToolbarItem(placement: .topBarTrailing) {
                    if showsPlatformSwitch {
                        HStack(spacing: 4) {
                            PlatformSwitchToolbarMenu(page: artistPage, replace: replaceDestination)
                            artistMoreMenu(artist: artist, artistPage: artistPage, compact: true)
                        }
                    } else {
                        artistMoreMenu(artist: artist, artistPage: artistPage, compact: false)
                    }
                }
            }
        }
        #endif
        .panelRefresh(key: "artist:\(artistID):\(account.libraryRevision):\(MusicProviderContext.shared.authenticationKey ?? "guest")") {
            await load(force: $0)
        }
        #if os(iOS)
        // Host the sheet in a tiny isolated observer outside `.panelRefresh` so:
        // 1. Opening the bio sheet never invalidates/re-diffs `ArtistDetailView`
        //    (avoiding main-thread stutter and blur flicker).
        // 2. The sheet does not inherit `.refreshable` (which attaches a
        //    UIRefreshControl and blocks native pull-to-dismiss).
        .background {
            ArtistBioSheetHost(presentation: bioPresentation)
        }
        .task(id: "\(artistID):\(artist?.name ?? ""):\(motionCoverEnabled)") {
            guard motionCoverEnabled, let artist else {
                motionCoverURL = nil
                return
            }
            if let cached = MotionCoverStore.shared.cached(forArtist: artist.name) {
                motionCoverURL = cached
                return
            }
            motionCoverURL = nil
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            let url = await MotionCoverStore.shared.video(forArtist: artist.name, aliases: artist.alias)
            guard !Task.isCancelled else { return }
            motionCoverURL = url
        }
        .task(id: "logo:\(artistID):\(artist?.name ?? ""):\(usesFullBleedHero)") {
            guard UIDevice.current.userInterfaceIdiom == .phone, usesFullBleedHero, let artist else {
                artistLogoURL = nil
                return
            }
            if let cached = MotionCoverStore.shared.cachedLogo(forArtist: artist.name) {
                artistLogoURL = cached
                return
            }
            artistLogoURL = nil
            let url = await MotionCoverStore.shared.logo(forArtist: artist.name, aliases: artist.alias)
            guard !Task.isCancelled else { return }
            artistLogoURL = url
        }
        #endif
        .safeAreaInset(edge: .top) {
            PanelRefreshFailure(message: artist == nil ? nil : errorMessage) { Task { await load() } }
        }
    }

    /// Album, single, and similar-artist shelves below the hot songs.
    @ViewBuilder
    private var shelves: some View {
        if !albums.isEmpty {
            SectionHeader(title: "专辑", action: {
                openDestination(.artistSection(artistID, .albums))
            })
                .padding(.horizontal, layout.contentInset)
            ProfileDetailCoverShelf(itemCount: albums.count, resetKey: artistID, loading: albumLoading) { visibleCount in
                ForEach(albums.prefix(visibleCount)) { album in albumCard(album) }
            }
        }
        if !epsAndSingles.isEmpty {
            SectionHeader(title: "EP 与单曲", action: {
                openDestination(.artistSection(artistID, .singles))
            })
                .padding(.horizontal, layout.contentInset)
            ProfileDetailCoverShelf(itemCount: epsAndSingles.count, resetKey: artistID, loading: albumLoading) { visibleCount in
                ForEach(epsAndSingles.prefix(visibleCount)) { album in albumCard(album) }
            }
        }
        if !similar.isEmpty {
            SectionHeader(title: "相似歌手", action: {
                openDestination(.artistSection(artistID, .similar))
            })
                .padding(.horizontal, layout.contentInset)
            ProfileDetailCoverShelf(itemCount: similar.count, resetKey: similar.first?.id) { visibleCount in
                ForEach(similar.prefix(visibleCount)) { sim in
                    NavigationLink(value: Destination.artist(sim.id)) {
                        ProfileDetailArtistCardBody(artist: sim)
                    }
                    .buttonStyle(.interactiveCard)
                }
            }
        }
    }

    private var albumLoading: HorizontalPageLoading {
        albumPages.loading { limit, offset in
            let result = try await MusicLibrary.artistAlbums(id: artistID, limit: limit, offset: offset)
            return HorizontalRemotePage(items: result.hotAlbums,
                                        hasMore: result.more ?? (result.hotAlbums.count == limit))
        }
    }

    private var hotSongsShelf: some View {
        let albumYears = albumYearLookup(from: albumPages.items)
        // A paged horizontal shelf on every width, like the album shelves below.
        return MusicTrackPanel(tracks: hotSongs, scrollsHorizontally: true,
                               showsHorizontalPanel: false, source: .artist(artistID),
                               context: artist.map { .artist(id: artistID, name: $0.name) },
                               showsLikeButton: true,
                               customSubtitle: { track in
                                   artistSongSubtitle(for: track, yearByID: albumYears.byID, yearByName: albumYears.byName)
                               })
    }

    private var provider: MusicProvider { account.provider(for: artistID) }

    private func load(force: Bool = true) async {
        guard !isUpdatingFollow else { return }
        if force { refreshGate.invalidate() }
        let binding = MusicProviderContext.shared.authenticationKey
        if authentication != binding {
            authentication = binding; isFollowed = false; similar = []
            albumPages.replace([], hasMore: false)
        }
        let key = "\(artistID):\(binding ?? "guest"):\(account.libraryRevision)"
        guard let ticket = refreshGate.begin(key: key, lifetime: 300, force: force) else { return }
        var success = false
        albumPages.invalidate()
        isLoading = artist == nil
        isLoadingFollow = true
        isLoadingAlbums = albumPages.items.isEmpty
        defer {
            if refreshGate.isCurrent(ticket) {
                isLoading = false
                isLoadingFollow = false
                isLoadingAlbums = false
            }
            refreshGate.finish(ticket, success: success)
        }
        errorMessage = nil
        do {
            let response = try await MusicLibrary.artist(id: artistID)
            guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
            artist = response.artist
            hotSongs = response.hotSongs
            isFollowed = response.artist.followed || account.likedArtists.contains { $0.id == artistID }
            isLoading = false

            if let following = provider.platform as? any PlatformArtistFollowState, account.isLoggedIn(on: provider) {
                let followed = try? await MusicProviderContext.scope(provider) { try await following.isArtistFollowed(id: artistID) }
                guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
                if let followed { isFollowed = followed }
            } else if provider == account.provider, account.isLoggedIn {
                await account.refreshSublists(force: force)
                guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
                isFollowed = account.likedArtists.contains {
                    $0.id == artistID || (provider.descriptor.followsArtistsByName && $0.name == response.artist.name)
                } || response.artist.followed
            }
            PlatformPages.shared.setArtistFollowed(isFollowed, provider: provider, artistID: artistID)
            isLoadingFollow = false

            do {
                let result = try await MusicLibrary.artistAlbums(id: artistID, limit: 60)
                guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
                albumPages.replace(result.hotAlbums, hasMore: result.more ?? (result.hotAlbums.count == 60))
                isLoadingAlbums = false
            }
            catch {
                isLoadingAlbums = false
                errorMessage = error.localizedDescription
            }
            if account.isLoggedIn(on: provider) && provider.supports(.similarArtists) {
                if let result = try? await MusicLibrary.similarArtists(id: artistID) {
                    guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
                    similar = result
                }
            } else { similar = [] }
            success = errorMessage == nil && refreshGate.accepts(ticket) && binding == MusicProviderContext.shared.authenticationKey
        } catch {
            guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
            isLoading = false
            errorMessage = error.localizedDescription
        }
    }

    @ViewBuilder
    private func profileHeader(_ artist: ArtistSummary) -> some View {
        detailHeader(artist)
    }

    private func detailHeader(_ artist: ArtistSummary) -> some View {
        PlaylistDetailHero(
            artworkURL: artist.picUrl,
            title: artist.name,
            subtitle: String(localized: "歌手"),
            avatarURL: nil,
            metadataText: catalogText(artist),
            circularArtwork: true, showsAvatar: false, fullBleedArtwork: usesFullBleedHero,
            motionCoverURL: {
                #if os(iOS)
                return motionCoverEnabled ? motionCoverURL : nil
                #else
                return nil
                #endif
            }(),
            titleLogoURL: {
                #if os(iOS)
                return usesFullBleedHero ? artistLogoURL : nil
                #else
                return nil
                #endif
            }(),
            titleFont: {
                #if os(iOS)
                return usesFullBleedHero ? .system(size: 34, weight: .bold) : Theme.Typography.detailTitle
                #else
                return Theme.Typography.detailTitle
                #endif
            }(),
            showsSubtitle: false,
            showsMetadata: {
                #if os(iOS)
                return !usesFullBleedHero
                #else
                return true
                #endif
            }(),
            scrollBlurStyle: .artist
        ) {
            #if os(iOS)
            if usesFullBleedHero {
                artistPhoneActions(artist)
            } else {
                detailActions(artist)
            }
            #else
            detailActions(artist)
            #endif
        }
    }

    #if os(iOS)
    private func artistMoreMenu(artist: ArtistSummary, artistPage: PlatformPage, compact: Bool) -> some View {
        Menu {
            DownloadCollectionButton(tracks: hotSongs, owner: "artist:\(artistID)",
                                     name: "\(artist.name) · 热门单曲", menuPresentation: true)
        } label: {
            if compact {
                Image(systemName: "ellipsis")
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            } else {
                Image(systemName: "ellipsis")
            }
        }
        .tint(.primary)
        .preparesPlatforms(of: artistPage)
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier("artistMoreActions")
    }

    private func artistPhoneActions(_ artist: ArtistSummary) -> some View {
        let canShowBio = ArtistBioLoader.supportsRemoteLookup(for: provider)
            || ArtistBioLoader.hasLocalSeed(artist: artist, fallbackSongCount: hotSongs.count)
        return ArtistPhoneActions(
            isFollowed: isFollowed,
            canSave: provider.supports(.collectionArtists) && account.isLoggedIn(on: provider) && !isLoadingFollow,
            canPlay: !hotSongs.isEmpty,
            canShowBio: canShowBio,
            onShowBio: {
                bioPresentation.present(
                    artistID: artistID,
                    artist: artist,
                    provider: provider,
                    fallbackSongCount: hotSongs.count
                )
            },
            onPlayAll: {
                player.play(tracks: hotSongs, source: .artist(artistID),
                            context: .artist(id: artistID, name: artist.name))
            },
            onToggleFollow: toggleFollow
        )
    }
    #endif

    /// The artist's whole catalog where the platform counts it, else the songs shown here.
    private func catalogText(_ artist: ArtistSummary) -> String {
        if artist.musicSize > 0, artist.albumSize > 0 {
            return String(localized: "\(artist.musicSize) 首歌曲 · \(artist.albumSize) 张专辑")
        }
        if artist.musicSize > 0 { return String(localized: "\(artist.musicSize) 首歌曲") }
        return String(localized: "\(hotSongs.count) 首热门歌曲")
    }

    private func page(_ artist: ArtistSummary) -> PlatformPage {
        .artist(artist, id: artistID, provider: provider)
    }

    private func detailActions(_ artist: ArtistSummary, horizontalPadding: CGFloat? = nil) -> some View {
        PlaylistPrimaryActions(
            isSaved: isFollowed,
            canSave: provider.supports(.collectionArtists) && account.isLoggedIn(on: provider) && !isLoadingFollow,
            canPlay: !hotSongs.isEmpty,
            isSaving: isUpdatingFollow,
            onToggleSaved: toggleFollow,
            onPlayAll: {
                player.play(tracks: hotSongs, source: .artist(artistID),
                            context: .artist(id: artistID, name: artist.name))
            },
            onShufflePlay: {
                player.playShuffled(tracks: hotSongs, source: .artist(artistID),
                                    context: .artist(id: artistID, name: artist.name))
            },
            showsSaveInTrailingSlot: true,
            saveAccessibilityLabel: isFollowed ? String(localized: "取消关注歌手") : String(localized: "关注歌手"),
            saveAccessibilityIdentifier: "artistFollow",
            horizontalPadding: horizontalPadding
        ) {
            Menu {
                #if os(iOS)
                Button {
                    bioPresentation.present(
                        artistID: artistID,
                        artist: artist,
                        provider: provider,
                        fallbackSongCount: hotSongs.count
                    )
                } label: {
                    Label("歌手简介", systemImage: "info.circle")
                }
                #endif
                PlatformPageMenu(page: page(artist), replace: replaceDestination)
                DownloadCollectionButton(tracks: hotSongs, owner: "artist:\(artistID)",
                                         name: "\(artist.name) · 热门单曲", menuPresentation: true)
            } label: { PlaylistMoreLabel() }
            .tint(.primary)
            .preparesPlatforms(of: page(artist))
            .accessibilityLabel("更多操作")
            .accessibilityIdentifier("artistMoreActions")
        }
    }
    private func albumCard(_ album: AlbumSummary) -> some View {
        NavigationLink(value: Destination.album(album.id)) {
            CoverCardBody(
                coverURL: album.picUrl?.resizedImageURL(384),
                title: album.name,
                subtitle: album.publishYear
            )
        }
        .buttonStyle(.interactiveCard)
    }

    private func toggleFollow() {
        guard !isUpdatingFollow, !isLoadingFollow, account.isLoggedIn(on: provider) else { return }
        refreshGate.invalidate()
        isUpdatingFollow = true
        let target = !isFollowed
        let binding = MusicProviderContext.shared.authenticationKey
        isFollowed = target
        PlatformPages.shared.setArtistFollowed(target, provider: provider, artistID: artistID)
        Task {
            defer { isUpdatingFollow = false }
            do {
                try await MusicLibrary.subscribeArtist(id: artistID, subscribe: target)
                guard binding == MusicProviderContext.shared.authenticationKey else { return }
                ToastCenter.shared.show(isFollowed ? String(localized: "已关注歌手") : String(localized: "已取消关注"))
                await account.refreshSublists()
            } catch {
                guard binding == MusicProviderContext.shared.authenticationKey else { return }
                isFollowed = !target
                PlatformPages.shared.setArtistFollowed(!target, provider: provider, artistID: artistID)
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private var loadingHeader: some View {
        MusicLibraryHeaderSkeleton(artistHero: true, fullBleedArtwork: usesFullBleedHero)
    }
}

#if os(iOS)
/// Centered three-circle action row for the iOS full-bleed artist hero:
/// [Artist Bio] [Large Play Circle] [Follow].
private struct ArtistPhoneActions: View {
    let isFollowed: Bool
    let canSave: Bool
    let canPlay: Bool
    let canShowBio: Bool
    let onShowBio: () -> Void
    let onPlayAll: () -> Void
    let onToggleFollow: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.detailPageTint) private var detailPageTint

    private static let sideSize: CGFloat = 48
    private static let playSize: CGFloat = 72

    var body: some View {
        HStack(alignment: .center, spacing: 24) {
            Button(action: onShowBio) {
                Image(systemName: "info")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: Self.sideSize, height: Self.sideSize)
                    .compatGlass(interactive: true, in: Circle())
                    .contentShape(Circle())
            }
            .disabled(!canShowBio)
            .opacity(canShowBio ? 1 : 0.45)
            .accessibilityLabel("歌手简介")
            .accessibilityIdentifier("artistBio")

            Button(action: onPlayAll) {
                Image(systemName: "play.fill")
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(detailPageTint ?? (colorScheme == .dark ? .black : .white))
                    .frame(width: Self.playSize, height: Self.playSize)
                    .background(colorScheme == .dark ? Color.white : Color.black, in: Circle())
                    .contentShape(Circle())
            }
            .disabled(!canPlay)
            .opacity(canPlay ? 1 : 0.45)
            .accessibilityLabel("播放")
            .accessibilityIdentifier("artistPlayAll")

            Button(action: onToggleFollow) {
                CollectionStarIcon(isSelected: isFollowed)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: Self.sideSize, height: Self.sideSize)
                    .compatGlass(interactive: true, in: Circle())
                    .contentShape(Circle())
            }
            .disabled(!canSave)
            .opacity(canSave ? 1 : 0.45)
            .accessibilityLabel(isFollowed ? String(localized: "取消关注歌手") : String(localized: "关注歌手"))
            .accessibilityIdentifier("artistFollow")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
    }
}

private enum ArtistLatestReleaseMetrics {
    static let cardPadding: CGFloat = 12
    static let artworkSize: CGFloat = 96
    static let artworkRadius: CGFloat = 12
    /// Exact concentric outer corner radius: inner radius + uniform card padding.
    static let cardRadius: CGFloat = artworkRadius + cardPadding
}

/// Latest album / EP / single card shown beneath the artist hero action row on iOS.
private struct ArtistLatestReleaseCard: View {
    let album: AlbumSummary

    @Environment(\.colorScheme) private var colorScheme
    @State private var resolvedTrackCount: Int?

    private var releaseDateText: String {
        Formatters.localizedReleaseDate(fromMS: album.publishTime)
    }

    private var displayedTrackCount: Int {
        album.size > 0 ? album.size : (resolvedTrackCount ?? 0)
    }

    private var cardSurface: Color {
        colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.05)
    }

    private var cardBorder: Color {
        Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.10)
    }

    var body: some View {
        NavigationLink(value: Destination.album(album.id)) {
            HStack(alignment: .center, spacing: 14) {
                CachedAsyncImage(url: album.picUrl?.resizedImageURL(384), animated: false)
                    .frame(width: ArtistLatestReleaseMetrics.artworkSize,
                           height: ArtistLatestReleaseMetrics.artworkSize)
                    .clipShape(RoundedRectangle(cornerRadius: ArtistLatestReleaseMetrics.artworkRadius,
                                                style: .continuous))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    if !releaseDateText.isEmpty {
                        Text(releaseDateText)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .detailVibrantSecondary()
                            .lineLimit(1)
                    }

                    Text(album.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    if displayedTrackCount > 0 {
                        Text(String(localized: "\(displayedTrackCount) 首歌曲"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .detailVibrantSecondary()
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(ArtistLatestReleaseMetrics.cardPadding)
            .background(
                cardSurface,
                in: RoundedRectangle(cornerRadius: ArtistLatestReleaseMetrics.cardRadius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: ArtistLatestReleaseMetrics.cardRadius, style: .continuous)
                    .strokeBorder(cardBorder, lineWidth: 0.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: ArtistLatestReleaseMetrics.cardRadius, style: .continuous))
        }
        .buttonStyle(.interactiveCard)
        .aboveHorizontalScroller()
        .accessibilityIdentifier("artistLatestReleaseCard")
        .task(id: "\(album.id):\(album.size)") {
            guard album.size <= 0 else {
                resolvedTrackCount = nil
                return
            }
            resolvedTrackCount = nil
            guard let detail = try? await MusicLibrary.album(id: album.id) else { return }
            guard !Task.isCancelled else { return }
            let count = max(detail.album.size, detail.songs.count)
            if count > 0 {
                resolvedTrackCount = count
            }
        }
    }
}

/// Loading placeholder matching `ArtistLatestReleaseCard`'s concentric card geometry.
private struct ArtistLatestReleaseCardSkeleton: View {
    @Environment(\.colorScheme) private var colorScheme

    private var cardSurface: Color {
        colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.04)
    }

    private var cardBorder: Color {
        Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08)
    }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            SkeletonView(cornerRadius: ArtistLatestReleaseMetrics.artworkRadius)
                .frame(width: ArtistLatestReleaseMetrics.artworkSize,
                       height: ArtistLatestReleaseMetrics.artworkSize)

            VStack(alignment: .leading, spacing: 6) {
                SkeletonView(cornerRadius: 4)
                    .frame(width: 96, height: 12)
                SkeletonView(cornerRadius: 4)
                    .frame(maxWidth: 168)
                    .frame(height: 16)
                SkeletonView(cornerRadius: 4)
                    .frame(width: 72, height: 12)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(ArtistLatestReleaseMetrics.cardPadding)
        .background(
            cardSurface,
            in: RoundedRectangle(cornerRadius: ArtistLatestReleaseMetrics.cardRadius, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: ArtistLatestReleaseMetrics.cardRadius, style: .continuous)
                .strokeBorder(cardBorder, lineWidth: 0.5)
        )
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
#endif


enum ArtistSection: String, Hashable {
    case songs, albums, singles, similar

    var title: String {
        switch self {
        case .songs: return String(localized: "热门单曲")
        case .albums: return String(localized: "专辑")
        case .singles: return String(localized: "EP 与单曲")
        case .similar: return String(localized: "相似歌手")
        }
    }
}

struct ArtistSectionView: View {
    let artistID: Int
    let section: ArtistSection
    @State private var artistName: String?
    @State private var songs: [Track] = []
    @State private var albums: [AlbumSummary] = []
    @State private var albumYearByID: [Int: String] = [:]
    @State private var albumYearByName: [String: String] = [:]
    @State private var artists: [ArtistSummary] = []
    @State private var offset = 0
    @State private var hasMore = true
    @State private var isLoading = false
    @State private var didLoad = false
    @State private var error: String?

    var body: some View {
        ScenePreservingScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                if section == .songs {
                    MusicTrackPanel(tracks: songs, source: .artist(artistID),
                                    context: artistName.map { .artist(id: artistID, name: $0) },
                                    showsLikeButton: true,
                                    customSubtitle: { track in
                                        artistSongSubtitle(for: track, yearByID: albumYearByID, yearByName: albumYearByName)
                                    })
                } else {
                    CardGrid(compactColumns: section == .similar ? 3 : 2) {
                        if section == .similar {
                            ForEach(artists) { artist in
                                NavigationLink(value: Destination.artist(artist.id)) {
                                    ProfileDetailArtistCardBody(artist: artist, titleFont: .footnote.weight(.medium))
                                }.buttonStyle(.interactiveCard)
                            }
                        } else {
                            ForEach(albums) { album in
                                NavigationLink(value: Destination.album(album.id)) {
                                    CoverCardBody(coverURL: album.picUrl?.resizedImageURL(384),
                                                  title: album.name, subtitle: album.publishYear)
                                }.buttonStyle(.interactiveCard)
                            }
                        }
                    }.padding(.horizontal, Theme.Layout.contentInset)
                }
                if isLoading {
                    if section == .songs {
                        MusicLibraryLoadingView(rowsPerColumn: songs.isEmpty ? 6 : 2)
                    } else {
                        MusicLibraryCardLoadingView()
                    }
                } else if let error {
                    ErrorStateView(message: error) { Task { await loadMore() } }
                } else if hasMore {
                    Button("加载更多") { Task { await loadMore() } }
                        .frame(maxWidth: .infinity, minHeight: 44)
                } else if songs.isEmpty && albums.isEmpty && artists.isEmpty {
                    Text("暂无内容").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }
                PlayerClearanceSpacer()
            }.padding(.top, Theme.Spacing.component)
        }
        .navigationTitle(section.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task { if !didLoad { await loadMore() } }
    }

    @MainActor
    private func loadMore() async {
        guard !isLoading else { return }
        isLoading = true
        error = nil
        defer { isLoading = false }
        do {
            switch section {
            case .songs:
                let shouldLoadAlbumYears = !didLoad && albumYearByID.isEmpty && albumYearByName.isEmpty
                async let albumPageTask: ArtistAlbumsPage? = shouldLoadAlbumYears
                    ? (try? await MusicLibrary.artistAlbums(id: artistID, limit: 60))
                    : nil
                let owner = AccountStore.shared.provider(for: artistID)
                if let catalog = owner.platform as? any PlatformArtistTracks {
                    let page = try await MusicProviderContext.scope(owner) {
                        try await catalog.artistTracks(id: artistID, limit: 50, offset: offset)
                    }
                    try Task.checkCancellation()
                    artistName = page.name
                    songs += page.tracks
                    offset += page.tracks.count
                    hasMore = page.hasMore && !page.tracks.isEmpty
                } else {
                    let result = try await MusicLibrary.artist(id: artistID)
                    try Task.checkCancellation()
                    artistName = result.artist.name
                    songs = result.hotSongs
                    hasMore = false
                }
                if let albumPage = await albumPageTask, !Task.isCancelled {
                    let lookup = albumYearLookup(from: albumPage.hotAlbums)
                    albumYearByID = lookup.byID
                    albumYearByName = lookup.byName
                }
            case .similar:
                let result = try await MusicLibrary.similarArtists(id: artistID)
                try Task.checkCancellation()
                artists = result
                hasMore = false
            case .albums, .singles:
                let result = try await MusicLibrary.artistAlbums(id: artistID, limit: 60, offset: offset)
                try Task.checkCancellation()
                let existing = Set(albums.map(\.id))
                albums += result.hotAlbums.filter {
                    !existing.contains($0.id) && (section == .albums ? !$0.isEPOrSingle : $0.isEPOrSingle)
                }
                albums.sort { $0.publishTime > $1.publishTime }
                offset += result.hotAlbums.count
                hasMore = !result.hotAlbums.isEmpty && (result.more ?? (result.hotAlbums.count == 60))
            }
            didLoad = true
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

private func albumYearLookup(from albums: [AlbumSummary]) -> (byID: [Int: String], byName: [String: String]) {
    var byID: [Int: String] = [:]
    var byName: [String: String] = [:]
    for album in albums {
        let year = album.publishYear
        guard !year.isEmpty else { continue }
        if album.id != 0, byID[album.id] == nil {
            byID[album.id] = year
        }
        let normalized = album.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !normalized.isEmpty, byName[normalized] == nil {
            byName[normalized] = year
        }
    }
    return (byID, byName)
}

private func artistSongSubtitle(for track: Track, yearByID: [Int: String], yearByName: [String: String]) -> String? {
    let albumName = track.album.name.trimmingCharacters(in: .whitespacesAndNewlines)
    let year: String? = {
        if let year = track.publishYear, !year.isEmpty { return year }
        if track.album.id != 0, let year = yearByID[track.album.id], !year.isEmpty { return year }
        let normalized = albumName.lowercased()
        if !normalized.isEmpty, let year = yearByName[normalized], !year.isEmpty { return year }
        return nil
    }()
    if !albumName.isEmpty, let year {
        return "\(albumName) · \(year)"
    }
    if !albumName.isEmpty {
        return albumName
    }
    return year
}

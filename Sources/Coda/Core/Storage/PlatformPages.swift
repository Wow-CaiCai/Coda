import Combine
import Foundation

/// An album or artist page, and what identifies it on another platform.
struct PlatformPage {
    enum Kind { case album, artist }

    let kind: Kind
    let id: Int
    let provider: MusicProvider
    let identity: SearchIdentity?
    /// Tried in order until one finds the page.
    let keywords: [String]

    var type: SearchKind { kind == .album ? .albums : .artists }

    static func album(_ album: AlbumDetail, id: Int, tracks: [Track], provider: MusicProvider) -> PlatformPage {
        // Some platforms leave the artist out of the album's own details.
        let artist = album.artist.map(\.name).flatMap { $0.isEmpty ? nil : $0 } ?? mainArtist(of: tracks)
        return PlatformPage(kind: .album, id: id, provider: provider,
                            identity: .album(named: album.name, artist: artist, trackCount: max(album.size, tracks.count)),
                            keywords: ["\(album.name) \(artist)", album.name])
    }

    static func artist(_ artist: ArtistSummary, id: Int, provider: MusicProvider) -> PlatformPage {
        let plain = artist.name.replacingOccurrences(of: #"\s*[(（\[【].*$"#, with: "", options: .regularExpression)
        return PlatformPage(kind: .artist, id: id, provider: provider, identity: .artist(artist),
                            keywords: plain.isEmpty || plain == artist.name ? [artist.name] : [artist.name, plain])
    }

    private static func mainArtist(of tracks: [Track]) -> String {
        let names = tracks.compactMap(\.artists.first?.name)
        let counts = Dictionary(names.map { ($0, 1) }, uniquingKeysWith: +)
        let most = counts.values.max()
        return names.first { counts[$0] == most } ?? ""
    }
}

/// The same album or artist on every aggregated platform, so its page can move between them.
@MainActor
final class PlatformPages: ObservableObject {
    static let shared = PlatformPages()

    enum Failure: Error { case notFound }
    private struct Key: Hashable { let provider: MusicProvider, kind: PlatformPage.Kind, id: Int }
    private struct FollowKey: Hashable { let provider: MusicProvider, artistID: Int, userID: String }

    /// Pages known not to exist on a platform.
    @Published private var missing: Set<Key> = []
    @Published private var followedArtists: [FollowKey: Bool] = [:]
    @Published private(set) var switchingTo: MusicProvider?
    private var matches: [Key: Int] = [:]
    private var lookups: [Key: Task<Int, Error>] = [:]
    private var followChecks: [FollowKey: Task<Bool?, Never>] = [:]
    private let fetch: AggregateSearch.Fetch

    init(fetch: @escaping AggregateSearch.Fetch = AggregateSearch.request) {
        self.fetch = fetch
    }

    /// Platforms the page may be opened on, its own included. Finding the page
    /// is a search, which needs no account, so these are the search platforms.
    func providers(for page: PlatformPage) -> [MusicProvider] {
        let features: [MusicServiceFeature] = page.kind == .album ? [.searchAlbums, .albumDetail] : [.searchArtists, .artistDetail]
        return AggregateMode.shared.searchProviders.filter { provider in
            provider == page.provider || features.allSatisfy(provider.supports)
        }
    }

    func isMissing(_ page: PlatformPage, on provider: MusicProvider) -> Bool {
        missing.contains(Key(provider: provider, kind: page.kind, id: page.id))
    }

    /// Whether the artist page is followed on `provider`, based on cached/fetched state.
    func isArtistFollowed(_ page: PlatformPage, on provider: MusicProvider) -> Bool {
        guard page.kind == .artist,
              provider.supports(.collectionArtists),
              let userID = AggregateMode.shared.userID(of: provider),
              let artistID = knownArtistID(for: page, on: provider) else {
            return false
        }
        let key = FollowKey(provider: provider, artistID: artistID, userID: userID)
        if let cached = followedArtists[key] {
            return cached
        }
        return cachedLibraryFollowState(artistID: artistID, on: provider, userID: userID, artistName: page.keywords.first) ?? false
    }

    /// Keeps the cached follow state in sync when the artist page loads or toggles follow.
    func setArtistFollowed(_ followed: Bool, provider: MusicProvider, artistID: Int) {
        guard let userID = AggregateMode.shared.userID(of: provider) else { return }
        let key = FollowKey(provider: provider, artistID: artistID, userID: userID)
        followedArtists[key] = followed
    }

    /// Looks the page up ahead of time, so the menu can tell which platforms have it.
    func prepare(_ page: PlatformPage) async {
        await withTaskGroup(of: Void.self) { group in
            for provider in providers(for: page) {
                group.addTask { _ = try? await self.version(of: page, on: provider) }
            }
        }
    }

    /// Resolves the artist across all platforms and fetches each logged-in platform's follow status in parallel.
    func refreshArtistFollowStates(for page: PlatformPage, force: Bool = false) async {
        guard page.kind == .artist else { return }
        MusicAccountManager.shared.restoreInactiveSessions()
        await withTaskGroup(of: Void.self) { group in
            for provider in providers(for: page) {
                group.addTask {
                    guard let artistID = try? await self.version(of: page, on: provider) else { return }
                    await self.checkArtistFollow(artistID: artistID, on: provider, artistName: page.keywords.first, force: force)
                }
            }
        }
    }

    private func knownArtistID(for page: PlatformPage, on provider: MusicProvider) -> Int? {
        guard page.kind == .artist else { return nil }
        if provider == page.provider { return page.id }
        return matches[Key(provider: provider, kind: .artist, id: page.id)]
    }

    private func cachedLibraryFollowState(artistID: Int, on provider: MusicProvider, userID: String, artistName: String?) -> Bool? {
        let matchesArtist: (ArtistSummary) -> Bool = { artist in
            artist.id == artistID || (provider.descriptor.followsArtistsByName && artistName != nil && artist.name == artistName)
        }
        if provider == AccountStore.shared.provider, AccountStore.shared.isLoggedIn {
            let artists = AccountStore.shared.likedArtists
            if artists.contains(where: matchesArtist) { return true }
            return nil
        }
        if let library = AggregateCollections.shared.libraries[provider],
           library.userID == userID, library.error == nil,
           library.artists.contains(where: matchesArtist) {
            return true
        }
        return nil
    }

    private func checkArtistFollow(artistID: Int, on provider: MusicProvider, artistName: String?, force: Bool) async {
        guard provider.supports(.collectionArtists),
              let userID = AggregateMode.shared.userID(of: provider) else { return }
        let key = FollowKey(provider: provider, artistID: artistID, userID: userID)
        if !force, followedArtists[key] != nil { return }
        if followedArtists[key] == nil,
           let cached = cachedLibraryFollowState(artistID: artistID, on: provider, userID: userID, artistName: artistName) {
            followedArtists[key] = cached
        }
        if let existing = followChecks[key] {
            _ = await existing.value
            return
        }
        let task = Task<Bool?, Never> {
            await MusicProviderContext.scope(provider) {
                if provider != AccountStore.shared.provider {
                    let before = provider.platform.sessionCredentials
                    await provider.platform.prepareSession()
                    if provider.platform.sessionCredentials != before {
                        MusicAccountManager.shared.syncLiveSession(of: provider)
                    }
                }
                if let following = provider.platform as? any PlatformArtistFollowState {
                    return try? await following.isArtistFollowed(id: artistID)
                }
                guard let artists = try? await MusicLibrary.likedArtists() else { return nil }
                return artists.contains {
                    $0.id == artistID || (provider.descriptor.followsArtistsByName && artistName != nil && $0.name == artistName)
                }
            }
        }
        followChecks[key] = task
        defer { followChecks[key] = nil }
        guard let result = await task.value,
              AggregateMode.shared.userID(of: provider) == userID else { return }
        followedArtists[key] = result
    }

    /// Throws `notFound` when the platform answered without this page.
    func version(of page: PlatformPage, on provider: MusicProvider) async throws -> Int {
        if provider == page.provider { return page.id }
        let key = Key(provider: provider, kind: page.kind, id: page.id)
        if let match = matches[key] { return match }
        if missing.contains(key) { throw Failure.notFound }
        if let lookup = lookups[key] { return try await lookup.value }
        let lookup = Task { try await search(page, on: provider) }
        lookups[key] = lookup
        defer { lookups[key] = nil }
        do {
            let match = try await lookup.value
            matches[key] = match
            // Coming back returns to the very page that was left.
            let back = Key(provider: page.provider, kind: page.kind, id: match)
            matches[back] = page.id
            missing.remove(back)
            return match
        } catch Failure.notFound {
            missing.insert(key)
            throw Failure.notFound
        }
    }

    /// Matched exactly as search results are merged: another album or a namesake is worse than none.
    private func search(_ page: PlatformPage, on provider: MusicProvider) async throws -> Int {
        guard let identity = page.identity else { throw Failure.notFound }
        for keyword in page.keywords {
            let found = try await fetch(provider, keyword, page.type, 20, 0)
            let candidates: [(id: Int, identity: SearchIdentity?, hasCover: Bool)] = page.kind == .album
                ? (found.albums ?? []).map { ($0.id, .album($0), $0.picUrl?.isEmpty == false) }
                : (found.artists ?? []).map { ($0.id, .artist($0), $0.picUrl?.isEmpty == false) }
            let same = candidates.filter { $0.identity.map(identity.matches) == true }
            if let match = same.first(where: \.hasCover) ?? same.first { return match.id }
        }
        throw Failure.notFound
    }

    /// The page's ID on another platform, or nil after telling why there is none.
    func switchPage(_ page: PlatformPage, to provider: MusicProvider) async -> Int? {
        guard provider != page.provider, switchingTo == nil else { return nil }
        switchingTo = provider
        defer { switchingTo = nil }
        do {
            return try await version(of: page, on: provider)
        } catch is CancellationError {
        } catch Failure.notFound {
            ToastCenter.shared.show(page.kind == .album
                ? String(localized: "\(provider.name)没有找到这张专辑")
                : String(localized: "\(provider.name)没有找到这位歌手"))
        } catch {
            ToastCenter.shared.show(error.localizedDescription)
        }
        return nil
    }
}

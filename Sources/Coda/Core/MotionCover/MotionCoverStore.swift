import Foundation
import os

/// Motion covers on disk, and what is known about the albums that have none.
/// Lookups run in the background; until one succeeds the still cover shows.
@MainActor
final class MotionCoverStore {
    static let shared = MotionCoverStore()

    struct Entry: Codable, Equatable {
        /// File name of the video; nil when the album has no motion artwork
        /// or was not found (`matched`).
        var file: String?
        var matched: Bool
        var checkedAt: Date
    }

    enum Failure: Error { case badResponse, unusablePlaylist, tooLarge }

    nonisolated static let maximumBytes: Int64 = 300 * 1024 * 1024
    nonisolated static let maximumFileBytes: Int64 = 30 * 1024 * 1024
    private static let noVideoLifetime: TimeInterval = 7 * 86_400
    private static let unmatchedLifetime: TimeInterval = 86_400
    private static let failureLifetime: TimeInterval = 5 * 60

    private let directory: URL
    private let fetcher: MotionCoverFetcher
    private let now: () -> Date
    private let allowsCellularDownloads: @MainActor () -> Bool
    private let isOnCellularNetwork: @MainActor () -> Bool
    private var entries: [String: Entry]
    /// Network failures are only held for a while, and never saved.
    private var failures: [String: Date] = [:]
    private var inflight: [String: Task<URL?, Error>] = [:]
    private var artistLogos: [String: URL?] = [:]
    private var inflightArtistLogos: [String: Task<URL?, Never>] = [:]
    private var generation = 0
    private let ioGeneration = OSAllocatedUnfairLock(initialState: 0)
    private let ioQueue = DispatchQueue(label: "wow.caicai.coda.motion-cover-io", qos: .utility)

    init(
        directory: URL = CodaPaths.motionCovers,
        fetcher: MotionCoverFetcher = .init(),
        now: @escaping () -> Date = Date.init,
        allowsCellularDownloads: @escaping @MainActor () -> Bool = MotionCoverStore.defaultAllowsCellularDownloads,
        isOnCellularNetwork: @escaping @MainActor () -> Bool = MotionCoverStore.defaultIsOnCellularNetwork
    ) {
        self.directory = directory
        self.fetcher = fetcher
        self.now = now
        self.allowsCellularDownloads = allowsCellularDownloads
        self.isOnCellularNetwork = isOnCellularNetwork
        entries = (try? JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: Self.index(in: directory)))) ?? [:]
    }

    private static func defaultAllowsCellularDownloads() -> Bool {
        #if os(iOS)
        return !SettingsManager.shared.motionCoverDataSaverEnabled
        #else
        return true
        #endif
    }

    private static func defaultIsOnCellularNetwork() -> Bool {
        #if os(iOS)
        return DownloadManager.shared.network.expensive
        #else
        return false
        #endif
    }

    private static func index(in directory: URL) -> URL { directory.appendingPathComponent("index.json") }

    /// One key for every song of an album; nil when the album is unknown.
    static func albumKey(_ track: Track) -> String? {
        albumKey(name: track.album.name, artist: track.artists.first?.name ?? "")
    }

    static func albumKey(name: String, artist: String) -> String? {
        let album = RecordingMatcher.normalized(name)
        let artistKey = RecordingArtistName.key(artist)
        guard !album.isEmpty, !artistKey.isEmpty else { return nil }
        return "\(artistKey)|\(album)"
    }

    static func artistKey(name: String) -> String? {
        let key = RecordingArtistName.key(name)
        return key.isEmpty ? nil : "artist|\(key)"
    }

    /// A song that was not found says nothing about the rest of its album.
    private static func songKey(_ track: Track, album: String) -> String {
        "\(album)|\(RecordingMatcher.normalized(track.name))"
    }

    /// The saved video, without waiting.
    func cached(for track: Track) -> URL? {
        guard let key = Self.albumKey(track) else { return nil }
        return cachedFile(forKey: key)
    }

    func cached(forAlbumName name: String, artist: String, tracks: [Track]) -> URL? {
        if let first = tracks.first, let url = cached(for: first) { return url }
        guard let key = Self.albumKey(name: name, artist: artist) else { return nil }
        return cachedFile(forKey: key)
    }

    func cached(forArtist name: String) -> URL? {
        guard let key = Self.artistKey(name: name) else { return nil }
        return cachedFile(forKey: key)
    }

    func cachedLogo(forArtist name: String) -> URL? {
        guard let key = Self.artistKey(name: name), let stored = artistLogos[key] else { return nil }
        return stored
    }

    /// Official Apple Music artist wordmark logo URL, cached in memory for the session.
    func logo(forArtist name: String, aliases: [String] = []) async -> URL? {
        guard let key = Self.artistKey(name: name) else { return nil }
        if let stored = artistLogos[key] { return stored }
        let allowsCellular = allowsCellularDownloads()
        if !allowsCellular && isOnCellularNetwork() { return nil }
        let task = inflightArtistLogos[key] ?? Task { [fetcher] in
            try? await fetcher.findArtistLogo(name: name, aliases: aliases, allowsCellular: allowsCellular)
        }
        inflightArtistLogos[key] = task
        defer { if inflightArtistLogos[key] == task { inflightArtistLogos[key] = nil } }
        let result = await task.value
        if artistLogos.count >= 500 { artistLogos.removeAll(keepingCapacity: true) }
        artistLogos[key] = result
        return result
    }

    private func cachedFile(forKey key: String) -> URL? {
        guard let file = entries[key]?.file else { return nil }
        let url = directory.appendingPathComponent(file)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// The video for the song's album, matched and downloaded when needed.
    func video(for track: Track) async -> URL? {
        guard let album = Self.albumKey(track) else { return nil }
        let song = Self.songKey(track, album: album)
        let allowsCellular = allowsCellularDownloads()
        return await resolve(cacheKey: album, unmatchedKey: song, logLabel: "Apple Music 专辑", allowsCellular: allowsCellular) {
            try await self.fetcher.find(track, allowsCellular: allowsCellular)
        }
    }

    /// The video for an album detail page, sharing cache keys with track playback.
    func video(forAlbumName name: String, artist: String, tracks: [Track]) async -> URL? {
        if let first = tracks.first, Self.albumKey(first) != nil {
            return await video(for: first)
        }
        guard let key = Self.albumKey(name: name, artist: artist) else { return nil }
        let allowsCellular = allowsCellularDownloads()
        return await resolve(cacheKey: key, unmatchedKey: key, logLabel: "Apple Music 专辑", allowsCellular: allowsCellular) {
            try await self.fetcher.findAlbum(name: name, artist: artist, tracks: tracks, allowsCellular: allowsCellular)
        }
    }

    /// The hero motion video for an artist detail page.
    func video(forArtist name: String, aliases: [String] = []) async -> URL? {
        guard let key = Self.artistKey(name: name) else { return nil }
        let allowsCellular = allowsCellularDownloads()
        return await resolve(cacheKey: key, unmatchedKey: key, logLabel: "Apple Music 歌手", allowsCellular: allowsCellular) {
            try await self.fetcher.findArtist(name: name, aliases: aliases, allowsCellular: allowsCellular)
        }
    }

    private func resolve(cacheKey: String,
                         unmatchedKey: String,
                         logLabel: String,
                         allowsCellular: Bool,
                         lookup: @escaping @Sendable () async throws -> MotionCoverMatcher.Outcome) async -> URL? {
        if let url = cachedFile(forKey: cacheKey) {
            let timestamp = now()
            ioQueue.async {
                try? FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: url.path)
            }
            return url
        }
        // Data Saver skips new network lookups/downloads on cellular (including VPN over cellular)
        // without marking the album as failed, so returning to Wi-Fi fetches it immediately.
        if !allowsCellular && isOnCellularNetwork() {
            return nil
        }
        if isCurrent(entries[cacheKey]) || isCurrent(entries[unmatchedKey]) { return nil }
        if let failed = failures[unmatchedKey], now().timeIntervalSince(failed) < Self.failureLifetime { return nil }

        // Not tied to the caller: navigating away quickly must not throw away a
        // lookup that the next view for the same album/artist would start again.
        let task = inflight[unmatchedKey] ?? Task {
            try await self.load(
                cacheKey: cacheKey,
                unmatchedKey: unmatchedKey,
                logLabel: logLabel,
                allowsCellular: allowsCellular,
                lookup: lookup
            )
        }
        inflight[unmatchedKey] = task
        defer { if inflight[unmatchedKey] == task { inflight[unmatchedKey] = nil } }
        do {
            return try await task.value
        } catch {
            if Self.isBlockedByDataSaver(error) || (!allowsCellularDownloads() && isOnCellularNetwork()) {
                return nil
            }
            failures[unmatchedKey] = now()
            RunLog.warning(.playback, "动态封面查找失败：\(RunLog.describe(error))")
            return nil
        }
    }

    private static func isBlockedByDataSaver(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        return urlError.networkUnavailableReason == .expensive
            || urlError.networkUnavailableReason == .constrained
            || urlError.networkUnavailableReason == .cellular
    }

    private func load(cacheKey: String,
                      unmatchedKey: String,
                      logLabel: String,
                      allowsCellular: Bool,
                      lookup: @Sendable () async throws -> MotionCoverMatcher.Outcome) async throws -> URL? {
        let started = generation
        switch try await lookup() {
        case .video(let mediaID, let playlist):
            let name = "\(mediaID).mp4"
            let url = directory.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: url.path) {
                let permitCellular = allowsCellular && allowsCellularDownloads()
                if !permitCellular && isOnCellularNetwork() {
                    return nil
                }
                try await fetcher.download(playlist, to: url, allowsCellular: permitCellular)
            }
            // Cleared meanwhile: leave nothing behind.
            guard generation == started else {
                ioQueue.async { try? FileManager.default.removeItem(at: url) }
                return nil
            }
            entries[cacheKey] = Entry(file: name, matched: true, checkedAt: now())
            await trim(keeping: name, expectedGeneration: started)
            guard generation == started else { return nil }
            await save(expectedGeneration: started)
            guard generation == started else { return nil }
            RunLog.info(.playback, "已匹配动态封面（\(logLabel) \(mediaID)）")
            return url
        case .noVideo:
            guard generation == started else { return nil }
            entries[cacheKey] = Entry(file: nil, matched: true, checkedAt: now())
        case .unmatched:
            guard generation == started else { return nil }
            entries[unmatchedKey] = Entry(file: nil, matched: false, checkedAt: now())
        }
        await save(expectedGeneration: started)
        return nil
    }

    private func isCurrent(_ entry: Entry?) -> Bool {
        guard let entry, entry.file == nil else { return false }
        return now().timeIntervalSince(entry.checkedAt) < (entry.matched ? Self.noVideoLifetime : Self.unmatchedLifetime)
    }

    func clear() {
        generation += 1
        let nextGeneration = generation
        ioGeneration.withLock { $0 = nextGeneration }
        entries = [:]
        failures = [:]
        artistLogos = [:]
        inflightArtistLogos.values.forEach { $0.cancel() }
        inflightArtistLogos = [:]
        // Atomically rename the directory out of the way in O(1) so immediate
        // follow-up downloads cannot race with background deletion.
        let trash = directory.deletingLastPathComponent()
            .appendingPathComponent(".\(directory.lastPathComponent)-trash-\(UUID().uuidString)", isDirectory: true)
        if FileManager.default.fileExists(atPath: directory.path) {
            do {
                try FileManager.default.moveItem(at: directory, to: trash)
                ioQueue.async { try? FileManager.default.removeItem(at: trash) }
            } catch {
                // Fall back to synchronous removal so a subsequent download cannot race
                // with a deferred directory deletion on `ioQueue`.
                try? FileManager.default.removeItem(at: directory)
            }
        }
    }

    private func save(expectedGeneration: Int) async {
        guard generation == expectedGeneration else { return }
        entries = entries.filter { $0.value.file != nil || isCurrent($0.value) }
        let snapshot = entries
        let dir = directory
        let indexURL = Self.index(in: dir)
        let ioGen = ioGeneration
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            ioQueue.async {
                guard ioGen.withLock({ $0 == expectedGeneration }) else {
                    continuation.resume()
                    return
                }
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try? JSONEncoder().encode(snapshot).write(to: indexURL, options: .atomic)
                continuation.resume()
            }
        }
    }

    /// Drops the videos unused for longest once the folder outgrows its limit.
    private func trim(keeping current: String, expectedGeneration: Int) async {
        guard generation == expectedGeneration else { return }
        let dir = directory
        let ioGen = ioGeneration
        let removedNames: Set<String> = await withCheckedContinuation { continuation in
            ioQueue.async {
                guard ioGen.withLock({ $0 == expectedGeneration }) else {
                    continuation.resume(returning: [])
                    return
                }
                let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
                let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys))) ?? [])
                    .filter { $0.pathExtension == "mp4" }
                    .compactMap { url in (try? url.resourceValues(forKeys: keys)).map {
                        (url: url, size: Int64($0.fileSize ?? 0), used: $0.contentModificationDate ?? .distantPast)
                    } }
                var total = files.reduce(0) { $0 + $1.size }
                var removed: Set<String> = []
                for file in files.sorted(by: { $0.used < $1.used }) where total > Self.maximumBytes && file.url.lastPathComponent != current {
                    guard ioGen.withLock({ $0 == expectedGeneration }) else { break }
                    try? FileManager.default.removeItem(at: file.url)
                    removed.insert(file.url.lastPathComponent)
                    total -= file.size
                }
                continuation.resume(returning: removed)
            }
        }
        guard generation == expectedGeneration else { return }
        if !removedNames.isEmpty {
            entries = entries.filter { entry in
                guard let file = entry.value.file else { return true }
                return !removedNames.contains(file)
            }
        }
    }
}

/// The network side of motion covers.
struct MotionCoverFetcher: Sendable {
    /// Apple answers a desktop browser with the full page.
    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    private static let storefront = Storefront()

    /// Apple redirects other regions' pages to the visitor's own storefront,
    /// dropping the search; the redirect tells which one to ask instead.
    actor Storefront {
        private(set) var code = "cn"
        func learn(_ code: String) { self.code = code }
    }

    let session: URLSession

    init(session: URLSession = MotionCoverFetcher.defaultSession) { self.session = session }

    static let defaultSession: URLSession = {
        // Pages are parsed once and the result is kept, so nothing is cached
        // here; no cookies either, the pages are public.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 120
        configuration.allowsConstrainedNetworkAccess = false
        configuration.httpAdditionalHeaders = ["User-Agent": userAgent]
        return URLSession(configuration: configuration)
    }()

    func find(_ track: Track, allowsCellular: Bool = true) async throws -> MotionCoverMatcher.Outcome {
        try await matcher(allowsCellular: allowsCellular).find(track)
    }

    func findAlbum(name: String, artist: String, tracks: [Track], allowsCellular: Bool = true) async throws -> MotionCoverMatcher.Outcome {
        try await matcher(allowsCellular: allowsCellular).findAlbum(name: name, artist: artist, tracks: tracks)
    }

    func findArtist(name: String, aliases: [String], allowsCellular: Bool = true) async throws -> MotionCoverMatcher.Outcome {
        try await matcher(allowsCellular: allowsCellular).findArtist(name: name, aliases: aliases)
    }

    func findArtistLogo(name: String, aliases: [String], allowsCellular: Bool = true) async throws -> URL? {
        try await matcher(allowsCellular: allowsCellular).findArtistLogo(name: name, aliases: aliases)
    }

    private func matcher(allowsCellular: Bool) -> MotionCoverMatcher {
        MotionCoverMatcher(
            searchPage: { term in
                try await page("search", query: [URLQueryItem(name: "term", value: term)], allowsCellular: allowsCellular)
            },
            albumPage: { id in try await page("album/\(id)", allowsCellular: allowsCellular) },
            artistPage: { id in try await page("artist/\(id)", allowsCellular: allowsCellular) }
        )
    }

    private func makeRequest(for url: URL, allowsCellular: Bool) -> URLRequest {
        var request = URLRequest(url: url)
        request.allowsCellularAccess = allowsCellular
        request.allowsExpensiveNetworkAccess = allowsCellular
        request.allowsConstrainedNetworkAccess = false
        return request
    }

    private func page(_ path: String, query: [URLQueryItem] = [], allowsCellular: Bool) async throws -> String {
        for _ in 0..<2 {
            let code = await Self.storefront.code
            var address = URLComponents(string: "https://music.apple.com/\(code)/\(path)")!
            if !query.isEmpty { address.queryItems = query }
            let request = makeRequest(for: address.url!, allowsCellular: allowsCellular)
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw MotionCoverStore.Failure.badResponse }
            if http.statusCode == 404 { return "" }
            guard (200..<300).contains(http.statusCode) else { throw MotionCoverStore.Failure.badResponse }
            if let landed = Self.storefrontCode(in: http.url), landed != code {
                await Self.storefront.learn(landed)
                continue
            }
            return String(decoding: data, as: UTF8.self)
        }
        throw MotionCoverStore.Failure.badResponse
    }

    static func storefrontCode(in url: URL?) -> String? {
        guard let code = url?.pathComponents.dropFirst().first, code.count == 2,
              code.allSatisfy({ $0.isASCII && $0.isLowercase }) else { return nil }
        return code
    }

    func download(_ master: URL, to destination: URL, allowsCellular: Bool = true) async throws {
        guard let variant = MotionCoverPlaylist.variant(in: try await text(master, allowsCellular: allowsCellular), at: master),
              let media = MotionCoverPlaylist.mediaFile(in: try await text(variant, allowsCellular: allowsCellular), at: variant) else {
            throw MotionCoverStore.Failure.unusablePlaylist
        }
        guard media.length <= MotionCoverStore.maximumFileBytes else { throw MotionCoverStore.Failure.tooLarge }
        let request = makeRequest(for: media.url, allowsCellular: allowsCellular)
        let (file, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: file) }
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value
        guard (response as? HTTPURLResponse)?.statusCode == 200, size == media.length else { throw MotionCoverStore.Failure.badResponse }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: file, to: destination)
    }

    private func text(_ url: URL, allowsCellular: Bool) async throws -> String {
        let request = makeRequest(for: url, allowsCellular: allowsCellular)
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw MotionCoverStore.Failure.badResponse }
        return String(decoding: data, as: UTF8.self)
    }
}

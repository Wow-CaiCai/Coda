import Foundation

private func candidates(_ songs: [ProviderSong]) -> [AudioSourceCandidate<ProviderSong>] {
    songs.map {
        AudioSourceCandidate(title: $0.name, artist: $0.artists, album: $0.album,
                         durationMS: Int($0.duration * 1000), payload: $0)
    }
}

/// The matched song per source, so playback, tier switches and the quality
/// menu search each platform once.
actor AudioSourceMatchCache {
    static let shared = AudioSourceMatchCache()
    private static let lifetime: TimeInterval = 10 * 60

    private struct Key: Hashable {
        let source: AudioSourceID
        let query: AudioSourceQuery
    }

    private var entries: [Key: (expiry: Date, song: ProviderSong?)] = [:]

    func song(_ source: AudioSourceID, _ query: AudioSourceQuery,
              search: @Sendable () async throws -> [ProviderSong]) async throws -> ProviderSong? {
        let key = Key(source: source, query: query)
        let now = Date()
        if let entry = entries[key], entry.expiry > now { return entry.song }
        let song = AudioSourceTrackMatcher.best(query, in: candidates(try await search()))
        if entries.count > 300 { entries = entries.filter { $0.value.expiry > now } }
        entries[key] = (now.addingTimeInterval(Self.lifetime), song)
        return song
    }
}

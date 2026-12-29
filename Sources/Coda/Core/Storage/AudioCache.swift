import Foundation

enum AudioCacheSource: Codable, Equatable, Sendable {
    /// The track's own platform, whichever it is (the name predates the others).
    case netease
    /// Served by another platform or a custom source, named for display.
    case external(String)

    private enum CodingKeys: String, CodingKey {
        case netease, external
        /// The key builds before 0.1.6 beta3 wrote for `external`.
        case legacyExternal = "unblock"
    }

    private enum NameKeys: String, CodingKey { case name = "_0" }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        for key in [CodingKeys.external, .legacyExternal] where container.contains(key) {
            let nested = try container.nestedContainer(keyedBy: NameKeys.self, forKey: key)
            self = .external(try nested.decode(String.self, forKey: .name))
            return
        }
        guard container.contains(.netease) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown audio cache source"))
        }
        self = .netease
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .netease:
            _ = container.nestedContainer(keyedBy: NameKeys.self, forKey: .netease)
        case .external(let name):
            var nested = container.nestedContainer(keyedBy: NameKeys.self, forKey: .external)
            try nested.encode(name, forKey: .name)
        }
    }
}

/// Track metadata stored alongside a cached audio file so another platform's
/// entry for the same recording (same song, artist, album, version, and
/// duration) can reuse the file without re-downloading it.
struct AudioCacheRecording: Codable, Hashable, Sendable {
    let title: String
    let artists: [String]
    let album: String
    let duration: TimeInterval
    var aliases: [String] = []
    /// Raw value of `MusicProvider` that originally owned this cached entry.
    var provider: String? = nil

    init(title: String, artists: [String], album: String, duration: TimeInterval,
         aliases: [String] = [], provider: String? = nil) {
        self.title = title
        self.artists = artists
        self.album = album
        self.duration = duration
        self.aliases = aliases
        self.provider = provider
    }

    init(track: Track) {
        self.init(
            title: track.name,
            artists: track.artists.map(\.name),
            album: track.album.name,
            duration: track.duration,
            aliases: track.alias + track.transNames,
            provider: track.provider.rawValue
        )
    }

    /// Index keys under which this recording can be found quickly.
    var lookupKeys: Set<String> {
        RecordingTitle(title).names(aliases: aliases)
    }

    /// Whether a candidate recording matches `target` strictly enough to reuse
    /// its audio file across platforms: same title and version tags, main
    /// artist credited, duration within playback bounds, and same album when
    /// both sides specify one.
    static func matches(
        title: String,
        artists: [String],
        album: String,
        duration: TimeInterval,
        aliases: [String] = [],
        target: RecordingTarget
    ) -> Double? {
        let candidateAlbum = RecordingTitle(album).base
        if !candidateAlbum.isEmpty, !target.album.isEmpty, candidateAlbum != target.album {
            return nil
        }
        if let score = RecordingMatcher.score(
            title: title,
            artists: artists,
            album: album,
            duration: duration,
            target: target,
            policy: .playback
        ) {
            return score
        }
        // Symmetric alias check when the cached entry's alias matches the target's title.
        // Require the primary title's version tags (e.g. Live / Instrumental / Remix) to match
        // so an untagged translated alias never bypasses version filtering.
        let candidateVersions = RecordingTitle(title).versions
        guard candidateVersions == target.title.versions else {
            return nil
        }
        for alias in aliases where !alias.isEmpty {
            if let score = RecordingMatcher.score(
                title: alias,
                artists: artists,
                album: album,
                duration: duration,
                target: target,
                policy: .playback
            ) {
                return score - 2
            }
        }
        return nil
    }

    func matchScore(for target: RecordingTarget) -> Double? {
        Self.matches(
            title: title,
            artists: artists,
            album: album,
            duration: duration,
            aliases: aliases,
            target: target
        )
    }
}

struct AudioCacheMetadata: Codable, Equatable, Sendable {
    let trackID: Int
    let requestedQuality: String
    let servedQuality: String?
    let source: AudioCacheSource
    let contentType: String?
    let fileName: String
    let byteCount: Int64
    let completedAt: Date
    /// Bits per second the source reported for this stream; absent in older
    /// entries and when the source reported none.
    var servedBitrate: Int? = nil
    /// The source that served the file and, for a custom source, the script,
    /// platform and tier; absent in older entries and for the track's own platform.
    var sourceID: String? = nil
    var pin: CustomSourcePin? = nil
    /// The goal the file was the best answer for, when every source was asked
    /// for it (`bestCheckedAt` says when): until that goes stale, playback
    /// takes this copy for the same goal without asking again.
    var bestFor: QualityRace.Goal? = nil
    var bestCheckedAt: Date? = nil
    /// Recording identity for cross-platform cache reuse; absent in older entries.
    var recording: AudioCacheRecording? = nil
}

/// Where a cached file came from, and whether it was the best on offer.
struct AudioCacheOrigin: Sendable, Equatable {
    var sourceID: AudioSourceID? = nil
    var pin: CustomSourcePin? = nil
    /// The goal of a full resolution that chose this stream; nil when the
    /// user picked it, or after a better source failed.
    var bestFor: QualityRace.Goal? = nil
}

struct AudioCacheEntry: Sendable {
    let fileURL: URL
    let metadata: AudioCacheMetadata
}

struct AudioCacheWriteSession: Sendable {
    let id: UUID
    let partialFileURL: URL
    let finalFileURL: URL
    let trackID: Int
    let requestedQuality: String
    let servedQuality: String?
    let source: AudioCacheSource
    var servedBitrate: Int? = nil
    var origin = AudioCacheOrigin()
    var recording: AudioCacheRecording? = nil
}

enum AudioCacheCommitResult: Sendable {
    case retained(entry: AudioCacheEntry, leaseID: UUID)
    /// The cache must not retain this entry, but its partial file remains
    /// available until the resource loader switches to direct streaming.
    case deferredDiscard
    /// The latest cache limit rejects this entry, but its partial file remains
    /// available until the resource loader switches to direct streaming.
    case rejectedForCurrentLimit
}

enum AudioCacheError: LocalizedError {
    case emptyFile
    case invalidFileName
    case missingWriteSession
    case writeFileCreationFailed(URL)
    /// The song's cached copy is better than this stream: it is kept.
    case keepsBetterCopy

    var errorDescription: String? {
        switch self {
        case .emptyFile:
            return "Audio cache rejected an empty response."
        case .invalidFileName:
            return "Audio cache metadata contains an invalid file name."
        case .missingWriteSession:
            return "Audio cache write session is no longer active."
        case .writeFileCreationFailed(let url):
            return "Audio cache could not create \(url.lastPathComponent)."
        case .keepsBetterCopy:
            return "Audio cache already holds a better copy of this track."
        }
    }
}

/// Disk-backed, size-bounded audio cache. Completed entries are keyed by track
/// id, while their metadata preserves the requested quality and the source
/// the file came from.
actor AudioCache {
    static let shared = AudioCache()
    static let defaultMaximumSizeMB = 500

    private let fileManager: FileManager
    private let cacheDirectory: URL
    private let partialDirectory: URL
    private var activeWrites: [UUID: AudioCacheWriteSession] = [:]
    private var clearAfterWrite: Set<UUID> = []
    private struct IndexedEntry {
        var entry: AudioCacheEntry
        var metadataURL: URL
        var allocatedBytes: Int64
        var modifiedAt: Date
    }

    private var leases: [UUID: URL] = [:]
    private var clearAfterRelease: Set<URL> = []
    private var maximumSizeMB = AudioCache.defaultMaximumSizeMB
    private var index: [String: IndexedEntry]?
    private var recordingIndex: [String: Set<String>] = [:]
    private var totalIndexedBytes: Int64 = 0

    /// Where the cache lives, for storage accounting.
    nonisolated var directory: URL { cacheDirectory }

    init(cacheDirectory: URL? = nil, fileManager: FileManager = .default) {
        self.fileManager = fileManager
        self.cacheDirectory = cacheDirectory ?? fileManager.urls(
            for: .cachesDirectory, in: .userDomainMask
        )[0].appendingPathComponent(CodaIdentity.namespace + "/audio", isDirectory: true)
        partialDirectory = self.cacheDirectory.appendingPathComponent("partial", isDirectory: true)
    }

    func entry(
        for trackID: Int,
        requestedQuality: String,
        requiresServedQuality: Bool = false
    ) throws -> AudioCacheEntry? {
        let all = try entries(for: trackID)
        let match: AudioCacheEntry?
        if requiresServedQuality {
            match = all.first { $0.metadata.servedQuality == requestedQuality }
        } else {
            match = all.first { $0.metadata.servedQuality == requestedQuality }
                ?? all.first {
                    ($0.metadata.servedQuality ?? "").isEmpty
                        && $0.metadata.requestedQuality == requestedQuality
                }
        }
        guard let match else { return nil }
        try touch(match.fileURL)
        return match
    }

    func entry(for trackID: Int, quality: AudioQuality) throws -> AudioCacheEntry? {
        let all = try entries(for: trackID)
        let match = all.first { $0.metadata.servedQuality == quality.rawValue }
            ?? all.first {
                ($0.metadata.servedQuality ?? "").isEmpty
                    && $0.metadata.requestedQuality == quality.rawValue
            }
        guard let match else { return nil }
        try touch(match.fileURL)
        return match
    }

    func cachedQualities(for trackID: Int) throws -> Set<AudioQuality> {
        Set(try entries(for: trackID).compactMap { entry in
            AudioQuality(rawValue: entry.metadata.servedQuality ?? entry.metadata.requestedQuality)
        })
    }

    func cachedEntries(for trackID: Int) throws -> [AudioCacheEntry] {
        try entries(for: trackID)
    }

    func bestEntry(for trackID: Int, minimumQuality: AudioQuality? = nil) throws -> AudioCacheEntry? {
        let all = try entries(for: trackID)
        guard !all.isEmpty else { return nil }

        let match: AudioCacheEntry?
        if let minimumQuality {
            let minRank = AudioQuality.allCases.firstIndex(of: minimumQuality) ?? 0
            if let exact = all.first(where: { $0.metadata.servedQuality == minimumQuality.rawValue })
                ?? all.first(where: {
                    ($0.metadata.servedQuality ?? "").isEmpty
                        && $0.metadata.requestedQuality == minimumQuality.rawValue
                }) {
                match = exact
            } else {
                match = all
                    .filter { Self.qualityRank($0.metadata.servedQuality ?? $0.metadata.requestedQuality) >= minRank }
                    .max { lhs, rhs in
                        let lRank = Self.qualityRank(lhs.metadata.servedQuality ?? lhs.metadata.requestedQuality)
                        let rRank = Self.qualityRank(rhs.metadata.servedQuality ?? rhs.metadata.requestedQuality)
                        if lRank != rRank { return lRank < rRank }
                        return lhs.metadata.completedAt < rhs.metadata.completedAt
                    }
            }
        } else {
            match = all.max { lhs, rhs in
                let lRank = Self.qualityRank(lhs.metadata.servedQuality ?? lhs.metadata.requestedQuality)
                let rRank = Self.qualityRank(rhs.metadata.servedQuality ?? rhs.metadata.requestedQuality)
                if lRank != rRank { return lRank < rRank }
                return lhs.metadata.completedAt < rhs.metadata.completedAt
            }
        }

        guard let match else { return nil }
        try touch(match.fileURL)
        return match
    }

    /// How long "the best on offer" is believed before the sources are asked again.
    static let bestLifetime: TimeInterval = 3 * 24 * 3600

    private static let bestOffersInvalidatedAtKey = "audioCache.bestOffersInvalidatedAt"
    private static let bestOffersInvalidationLock = NSLock()
    private nonisolated(unsafe) static var bestOffersInvalidatedAtCache: TimeInterval?

    /// Marks every cached `bestFor` stamp recorded before now as stale so
    /// changing audio source mode, platform toggles, or custom sources
    /// immediately re-queries sources instead of reusing old lower-tier ceilings.
    nonisolated static func invalidateBestOffers(at now: Date = Date()) {
        let timestamp = now.timeIntervalSince1970
        bestOffersInvalidationLock.lock()
        bestOffersInvalidatedAtCache = timestamp
        bestOffersInvalidationLock.unlock()
        UserDefaults.standard.set(timestamp, forKey: bestOffersInvalidatedAtKey)
    }

    private nonisolated static func bestOffersInvalidatedAt() -> TimeInterval {
        bestOffersInvalidationLock.lock()
        defer { bestOffersInvalidationLock.unlock() }
        if let cached = bestOffersInvalidatedAtCache { return cached }
        let stored = UserDefaults.standard.double(forKey: bestOffersInvalidatedAtKey)
        bestOffersInvalidatedAtCache = stored
        return stored
    }

    /// The song's cached copy when it is good enough for `goal`, judged by the
    /// tier it actually serves rather than the tier it was asked for: one that
    /// meets the goal's tier, or one that was the best every source had for
    /// the same goal or a higher one, within `bestLifetime`.
    func entry(for trackID: Int, goal: QualityRace.Goal, now: Date = Date()) throws -> AudioCacheEntry? {
        let matching = try entries(for: trackID)
            .filter { Self.satisfies($0.metadata, goal: goal, now: now) }
        let match: AudioCacheEntry?
        if goal.strict, !goal.spatial,
           let exact = matching.first(where: { $0.metadata.servedQuality == goal.wanted.rawValue }) {
            match = exact
        } else {
            match = matching.max { lhs, rhs in
                let lRank = Self.qualityRank(lhs.metadata.servedQuality ?? lhs.metadata.requestedQuality)
                let rRank = Self.qualityRank(rhs.metadata.servedQuality ?? rhs.metadata.requestedQuality)
                if lRank != rRank { return lRank < rRank }
                return lhs.metadata.completedAt < rhs.metadata.completedAt
            }
        }
        guard let match else { return nil }
        try touch(match.fileURL)
        return match
    }

    nonisolated static func satisfies(_ metadata: AudioCacheMetadata, goal: QualityRace.Goal,
                                      now: Date = Date()) -> Bool {
        let served = metadata.servedQuality.flatMap(AudioQuality.init(rawValue:))
        if goal.meets(served) { return true }
        guard served != nil else { return false }
        let invalidatedAt = bestOffersInvalidatedAt()
        if let best = metadata.bestFor, let checked = metadata.bestCheckedAt,
           checked.timeIntervalSince1970 >= invalidatedAt,
           now.timeIntervalSince(checked) < bestLifetime, best.covers(goal) { return true }
        return false
    }

    /// Whether a stream served at `served` would replace the song's cached
    /// copy: never with a worse one. A stream of unknown tier ranks lowest.
    func keeps(trackID: Int, served: String?) throws -> Bool {
        guard let previous = try bestEntry(for: trackID) else { return true }
        return Self.rank(served) >= Self.rank(previous.metadata.servedQuality)
    }

    nonisolated static func rank(_ quality: String?) -> Int {
        quality.flatMap(AudioQuality.init(rawValue:)).map(DownloadSourceSearch.rank) ?? -1
    }

    /// Whether a copy served at `served` meets the tier asked for: that tier
    /// or a better one. A copy whose tier is unknown does not.
    nonisolated static func serves(_ served: String?, _ requested: String) -> Bool {
        guard let served = served.flatMap(AudioQuality.init(rawValue:)) else { return false }
        guard let requested = AudioQuality(rawValue: requested) else { return served.rawValue == requested }
        return DownloadSourceSearch.rank(served) >= DownloadSourceSearch.rank(requested)
    }

    func fallbackEntry(for trackID: Int) throws -> AudioCacheEntry? {
        try bestEntry(for: trackID, minimumQuality: nil)
    }

    // MARK: - Track-Aware Cross-Platform Lookup

    func entry(for track: Track, goal: QualityRace.Goal, now: Date = Date()) throws -> AudioCacheEntry? {
        let candidates = try matchingEntries(for: track)
            .filter { Self.satisfies($0.entry.metadata, goal: goal, now: now) }
        guard !candidates.isEmpty else { return nil }
        let match: AudioCacheEntry?
        if goal.strict, !goal.spatial {
            match = candidates
                .filter { $0.entry.metadata.servedQuality == goal.wanted.rawValue }
                .max(by: Self.isLessPreferredCandidate)?.entry
                ?? candidates.max(by: Self.isLessPreferredCandidate)?.entry
        } else {
            match = candidates.max(by: Self.isLessPreferredCandidate)?.entry
        }
        guard let match else { return nil }
        try touch(match.fileURL)
        return match
    }

    func entry(for track: Track, quality: AudioQuality) throws -> AudioCacheEntry? {
        let candidates = try matchingEntries(for: track)
        let exactServed = candidates
            .filter { $0.entry.metadata.servedQuality == quality.rawValue }
            .max(by: Self.isLessPreferredCandidate)?.entry
        let match = exactServed ?? candidates
            .filter {
                ($0.entry.metadata.servedQuality ?? "").isEmpty
                    && $0.entry.metadata.requestedQuality == quality.rawValue
            }
            .max(by: Self.isLessPreferredCandidate)?.entry
        guard let match else { return nil }
        try touch(match.fileURL)
        return match
    }

    func cachedEntries(for track: Track) throws -> [AudioCacheEntry] {
        try matchingEntries(for: track).map(\.entry)
    }

    func cachedQualities(for track: Track) throws -> Set<AudioQuality> {
        Set(try matchingEntries(for: track).compactMap { candidate in
            AudioQuality(rawValue: candidate.entry.metadata.servedQuality ?? candidate.entry.metadata.requestedQuality)
        })
    }

    func bestEntry(for track: Track, minimumQuality: AudioQuality? = nil) throws -> AudioCacheEntry? {
        let candidates = try matchingEntries(for: track)
        guard !candidates.isEmpty else { return nil }

        let match: AudioCacheEntry?
        if let minimumQuality {
            let minRank = AudioQuality.allCases.firstIndex(of: minimumQuality) ?? 0
            let exact = candidates
                .filter { $0.entry.metadata.servedQuality == minimumQuality.rawValue }
                .max(by: Self.isLessPreferredCandidate)?.entry
                ?? candidates
                .filter {
                    ($0.entry.metadata.servedQuality ?? "").isEmpty
                        && $0.entry.metadata.requestedQuality == minimumQuality.rawValue
                }
                .max(by: Self.isLessPreferredCandidate)?.entry
            if let exact {
                match = exact
            } else {
                match = candidates
                    .filter { Self.qualityRank($0.entry.metadata.servedQuality ?? $0.entry.metadata.requestedQuality) >= minRank }
                    .max(by: Self.isLessPreferredCandidate)?.entry
            }
        } else {
            match = candidates.max(by: Self.isLessPreferredCandidate)?.entry
        }

        guard let match else { return nil }
        try touch(match.fileURL)
        return match
    }

    func fallbackEntry(for track: Track) throws -> AudioCacheEntry? {
        try bestEntry(for: track, minimumQuality: nil)
    }

    func storedEntry(for track: Track) throws -> AudioCacheEntry? {
        try bestEntry(for: track)
    }

    /// Whether a stream served at `served` is at least as good as any cached
    /// copy of `track` (including a matching recording cached on another platform).
    func keeps(track: Track, served: String?) throws -> Bool {
        guard let previous = try bestEntry(for: track) else { return true }
        return Self.rank(served) >= Self.rank(previous.metadata.servedQuality)
    }

    private struct MatchedCandidate {
        let entry: AudioCacheEntry
        let exactTrack: Bool
        let matchScore: Double
    }

    private static func isLessPreferredCandidate(_ lhs: MatchedCandidate, _ rhs: MatchedCandidate) -> Bool {
        let lRank = qualityRank(lhs.entry.metadata.servedQuality ?? lhs.entry.metadata.requestedQuality)
        let rRank = qualityRank(rhs.entry.metadata.servedQuality ?? rhs.entry.metadata.requestedQuality)
        if lRank != rRank { return lRank < rRank }
        if lhs.exactTrack != rhs.exactTrack { return !lhs.exactTrack && rhs.exactTrack }
        if lhs.matchScore != rhs.matchScore { return lhs.matchScore < rhs.matchScore }
        return lhs.entry.metadata.completedAt < rhs.entry.metadata.completedAt
    }

    private func matchingEntries(for track: Track) throws -> [MatchedCandidate] {
        var results = try entries(for: track.id).map {
            MatchedCandidate(entry: $0, exactTrack: true, matchScore: .greatestFiniteMagnitude)
        }
        let map = try ensureIndex()
        let target = RecordingTarget(track: track)
        guard !target.names.isEmpty, !target.artists.isEmpty else { return results }
        var candidateKeys: Set<String> = []
        for name in target.names {
            if let keys = recordingIndex[name] {
                candidateKeys.formUnion(keys)
            }
        }
        guard !candidateKeys.isEmpty else { return results }
        for key in candidateKeys {
            guard let item = map[key], item.entry.metadata.trackID != track.id else { continue }
            guard let recording = item.entry.metadata.recording else { continue }
            guard let score = recording.matchScore(for: target) else { continue }
            if fileManager.fileExists(atPath: item.entry.fileURL.path) {
                results.append(MatchedCandidate(entry: item.entry, exactTrack: false, matchScore: score))
            } else {
                removeIndexKey(key)
                try? removeFileIfPresent(at: item.metadataURL)
            }
        }
        return results
    }

    private func indexRecording(_ recording: AudioCacheRecording?, forKey key: String) {
        guard let recording else { return }
        for name in recording.lookupKeys where !name.isEmpty {
            recordingIndex[name, default: []].insert(key)
        }
    }

    private func removeIndexKey(_ key: String) {
        guard let removed = index?.removeValue(forKey: key) else { return }
        totalIndexedBytes = max(0, totalIndexedBytes - removed.allocatedBytes)
        if let recording = removed.entry.metadata.recording {
            for name in recording.lookupKeys {
                recordingIndex[name]?.remove(key)
                if recordingIndex[name]?.isEmpty == true {
                    recordingIndex.removeValue(forKey: name)
                }
            }
        }
    }

    private func entries(for trackID: Int) throws -> [AudioCacheEntry] {
        let map = try ensureIndex()
        var existing: [AudioCacheEntry] = []
        for (key, item) in map where item.entry.metadata.trackID == trackID {
            if fileManager.fileExists(atPath: item.entry.fileURL.path) {
                existing.append(item.entry)
            } else {
                removeIndexKey(key)
                try? removeFileIfPresent(at: item.metadataURL)
            }
        }
        return existing.sorted { $0.metadata.completedAt > $1.metadata.completedAt }
    }

    /// The song's cached copy, for 音源优选 to show; unlike `fallbackEntry`
    /// it does not count as a use.
    func storedEntry(for trackID: Int) throws -> AudioCacheEntry? {
        try bestEntry(for: trackID)
    }

    /// Tracks with a complete cached copy this player may use, for offline
    /// availability; the same rule as `fallbackEntry`.
    func cachedTrackIDs() throws -> Set<Int> {
        let map = try ensureIndex()
        return Set(map.values.map { $0.entry.metadata.trackID })
    }

    /// Recording identities of all completed cached entries, for cross-platform
    /// cached-icon and offline-availability matching.
    func cachedRecordings() throws -> Set<AudioCacheRecording> {
        let map = try ensureIndex()
        var recordings: Set<AudioCacheRecording> = []
        for item in map.values {
            if let recording = item.entry.metadata.recording {
                recordings.insert(recording)
            }
        }
        return recordings
    }

    func retain(_ entry: AudioCacheEntry) -> UUID {
        let leaseID = UUID()
        leases[leaseID] = entry.fileURL
        return leaseID
    }

    func release(_ leaseID: UUID) throws {
        guard let fileURL = leases.removeValue(forKey: leaseID) else { return }
        if !leases.values.contains(fileURL), clearAfterRelease.remove(fileURL) != nil {
            try removeCompletedFile(at: fileURL)
        }
        try enforce(maximumBytes: Int64(maximumSizeMB) * 1_000_000)
    }

    /// Removes a cached entry immediately if unleased, or marks it for automatic
    /// removal as soon as all active playback/import leases on its file are released.
    func remove(_ entry: AudioCacheEntry) throws {
        if leases.values.contains(entry.fileURL) {
            clearAfterRelease.insert(entry.fileURL)
        } else {
            try removeCompletedFile(at: entry.fileURL)
        }
    }

    func beginWrite(
        trackID: Int,
        requestedQuality: String,
        servedQuality: String?,
        source: AudioCacheSource,
        servedBitrate: Int? = nil,
        origin: AudioCacheOrigin = AudioCacheOrigin(),
        recording: AudioCacheRecording? = nil,
        fileExtension: String,
        maximumSizeMB: Int,
        allowLowerQuality: Bool = false
    ) throws -> AudioCacheWriteSession {
        self.maximumSizeMB = max(maximumSizeMB, 0)
        try ensureDirectories()
        if !allowLowerQuality,
           let previous = try bestEntry(for: trackID),
           Self.rank(servedQuality) < Self.rank(previous.metadata.servedQuality) {
            // Every source was asked and the best is below the cached copy:
            // the cached copy is still the best there is for that goal.
            if let goal = origin.bestFor { try confirmBest(previous, for: goal) }
            throw AudioCacheError.keepsBetterCopy
        }
        try removeInactivePartialFiles()
        let id = UUID()
        let normalizedFileExtension = try sanitizedFileExtension(fileExtension)
        let partialFileURL = partialDirectory.appendingPathComponent("\(id.uuidString).part")
        guard fileManager.createFile(atPath: partialFileURL.path, contents: nil) else {
            throw AudioCacheError.writeFileCreationFailed(partialFileURL)
        }
        let session = AudioCacheWriteSession(
            id: id,
            partialFileURL: partialFileURL,
            finalFileURL: cacheDirectory.appendingPathComponent(
                "\(trackID)-\(id.uuidString).\(normalizedFileExtension)"
            ),
            trackID: trackID,
            requestedQuality: requestedQuality,
            servedQuality: servedQuality,
            source: source,
            servedBitrate: servedBitrate,
            origin: origin,
            recording: recording
        )
        activeWrites[id] = session
        return session
    }

    func commitAndRetain(
        _ session: AudioCacheWriteSession,
        byteCount: Int64,
        contentType: String?,
        fileExtension: String? = nil
    ) throws -> AudioCacheCommitResult {
        guard activeWrites[session.id] != nil else {
            throw AudioCacheError.missingWriteSession
        }
        guard byteCount > 0 else {
            activeWrites.removeValue(forKey: session.id)
            clearAfterWrite.remove(session.id)
            try removePartialFile(at: session.partialFileURL)
            throw AudioCacheError.emptyFile
        }
        guard !clearAfterWrite.contains(session.id) else {
            return .deferredDiscard
        }
        guard byteCount <= Int64(maximumSizeMB) * 1_000_000 else {
            return .rejectedForCurrentLimit
        }
        activeWrites.removeValue(forKey: session.id)
        clearAfterWrite.remove(session.id)

        try ensureDirectories()
        let finalFileURL: URL
        if let fileExtension {
            finalFileURL = session.finalFileURL.deletingPathExtension()
                .appendingPathExtension(try sanitizedFileExtension(fileExtension))
        } else {
            finalFileURL = session.finalFileURL
        }
        let fileName = finalFileURL.lastPathComponent
        let qualityKey = Self.qualityKey(served: session.servedQuality, requested: session.requestedQuality)
        let targetMetadataURL = metadataURL(for: session.trackID, qualityKey: qualityKey)
        let existingEntries = try entries(for: session.trackID)
        let matchingPrevious = existingEntries.filter { entry in
            Self.qualityKey(served: entry.metadata.servedQuality, requested: entry.metadata.requestedQuality) == qualityKey
        }

        try fileManager.moveItem(at: session.partialFileURL, to: finalFileURL)
        let metadata = AudioCacheMetadata(
            trackID: session.trackID,
            requestedQuality: session.requestedQuality,
            servedQuality: session.servedQuality,
            source: session.source,
            contentType: contentType,
            fileName: fileName,
            byteCount: byteCount,
            completedAt: .now,
            servedBitrate: session.servedBitrate,
            sourceID: session.origin.sourceID?.rawValue,
            pin: session.origin.pin,
            bestFor: session.origin.bestFor,
            bestCheckedAt: session.origin.bestFor == nil ? nil : .now,
            recording: session.recording
        )
        do {
            try JSONEncoder().encode(metadata).write(
                to: targetMetadataURL, options: .atomic
            )
        } catch {
            do {
                try fileManager.removeItem(at: finalFileURL)
            } catch {
                #if DEBUG
                print("Audio cache could not remove incomplete entry: \(error)")
                #endif
            }
            throw error
        }

        // Remove superseded legacy metadata files pointing at replaced copies for this track & quality.
        let legacyURL = metadataURL(for: session.trackID)
        if legacyURL != targetMetadataURL,
           matchingPrevious.contains(where: { _ in fileManager.fileExists(atPath: legacyURL.path) }),
           let legacyEntry = try loadEntry(at: legacyURL, trackID: session.trackID),
           Self.qualityKey(served: legacyEntry.metadata.servedQuality, requested: legacyEntry.metadata.requestedQuality) == qualityKey {
            try removeFileIfPresent(at: legacyURL)
            removeIndexKey(legacyURL.lastPathComponent)
        }

        for previousEntry in matchingPrevious where previousEntry.fileURL != finalFileURL {
            if leases.values.contains(previousEntry.fileURL) {
                clearAfterRelease.insert(previousEntry.fileURL)
            } else {
                try removeFileIfPresent(at: previousEntry.fileURL)
            }
        }
        let entry = AudioCacheEntry(fileURL: finalFileURL, metadata: metadata)
        if index != nil {
            let bytes = (try? allocatedSize(of: finalFileURL)) ?? byteCount
            let modDate = (try? modificationDate(of: finalFileURL)) ?? Date()
            let key = targetMetadataURL.lastPathComponent
            removeIndexKey(key)
            index?[key] = IndexedEntry(
                entry: entry,
                metadataURL: targetMetadataURL,
                allocatedBytes: bytes,
                modifiedAt: modDate
            )
            indexRecording(metadata.recording, forKey: key)
            totalIndexedBytes = max(0, totalIndexedBytes + bytes)
        }
        let leaseID = retain(entry)
        do {
            try enforce(maximumBytes: Int64(maximumSizeMB) * 1_000_000)
        } catch {
            #if DEBUG
            print("Audio cache committed a track but could not enforce its size limit: \(error)")
            #endif
        }
        return .retained(entry: entry, leaseID: leaseID)
    }

    func discard(_ session: AudioCacheWriteSession) throws {
        activeWrites.removeValue(forKey: session.id)
        clearAfterWrite.remove(session.id)
        try removePartialFile(at: session.partialFileURL)
    }

    func enforce(maximumSizeMB: Int) throws {
        self.maximumSizeMB = max(maximumSizeMB, 0)
        try enforce(maximumBytes: Int64(self.maximumSizeMB) * 1_000_000)
    }

    func usage() throws -> CacheUsage {
        try removeInactivePartialFiles()
        _ = try ensureIndex()
        return CacheUsage(bytes: max(0, totalIndexedBytes))
    }

    func clear() throws {
        let map = try ensureIndex()
        for item in map.values {
            if leases.values.contains(item.entry.fileURL) {
                clearAfterRelease.insert(item.entry.fileURL)
            } else {
                try removeEntry(item.entry)
            }
        }

        clearAfterWrite.formUnion(activeWrites.keys)
        let partialFiles = try fileManager.contentsOfDirectory(
            at: partialDirectory,
            includingPropertiesForKeys: nil
        )
        let activePartialFilePaths = activePartialFilePaths()
        for partialFile in partialFiles
        where !activePartialFilePaths.contains(partialFile.resolvingSymlinksInPath().path) {
            try fileManager.removeItem(at: partialFile)
        }
    }

    private func enforce(maximumBytes: Int64) throws {
        let map = try ensureIndex()
        guard totalIndexedBytes > maximumBytes else { return }
        var bytes = totalIndexedBytes
        for item in map.values.sorted(by: { $0.modifiedAt < $1.modifiedAt }) where bytes > maximumBytes {
            guard !leases.values.contains(item.entry.fileURL) else { continue }
            try removeEntry(item.entry)
            bytes -= item.allocatedBytes
        }
    }

    private func ensureIndex() throws -> [String: IndexedEntry] {
        if let existing = index { return existing }
        let items = try completedEntries()
        var built: [String: IndexedEntry] = [:]
        built.reserveCapacity(items.count)
        var builtRecordingIndex: [String: Set<String>] = [:]
        var total: Int64 = 0
        for (entry, metadataURL) in items {
            let bytes = (try? allocatedSize(of: entry.fileURL)) ?? entry.metadata.byteCount
            let modDate = (try? modificationDate(of: entry.fileURL)) ?? entry.metadata.completedAt
            let key = metadataURL.lastPathComponent
            built[key] = IndexedEntry(
                entry: entry,
                metadataURL: metadataURL,
                allocatedBytes: bytes,
                modifiedAt: modDate
            )
            if let recording = entry.metadata.recording {
                for name in recording.lookupKeys where !name.isEmpty {
                    builtRecordingIndex[name, default: []].insert(key)
                }
            }
            total += bytes
        }
        index = built
        recordingIndex = builtRecordingIndex
        totalIndexedBytes = total
        return built
    }

    /// The resolution for `goal` found nothing better than the song's copy.
    func confirmBest(trackID: Int, for goal: QualityRace.Goal) throws {
        guard let entry = try bestEntry(for: trackID) else { return }
        try confirmBest(entry, for: goal)
    }

    func confirmBest(_ entry: AudioCacheEntry, for goal: QualityRace.Goal) throws {
        var metadata = entry.metadata
        metadata.bestFor = goal
        metadata.bestCheckedAt = .now
        let qualityKey = Self.qualityKey(served: metadata.servedQuality, requested: metadata.requestedQuality)
        let targetURL = index?.first(where: { $0.value.entry.fileURL == entry.fileURL })?.value.metadataURL
            ?? metadataURL(for: metadata.trackID, qualityKey: qualityKey)
        try JSONEncoder().encode(metadata).write(to: targetURL, options: .atomic)
        let key = targetURL.lastPathComponent
        if var existing = index?[key] {
            existing.entry = AudioCacheEntry(fileURL: entry.fileURL, metadata: metadata)
            index?[key] = existing
        }
    }

    private func ensureDirectories() throws {
        try fileManager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: partialDirectory, withIntermediateDirectories: true)
    }

    private func loadEntry(at metadataURL: URL, trackID: Int) throws -> AudioCacheEntry? {
        try ensureDirectories()
        guard fileManager.fileExists(atPath: metadataURL.path) else { return nil }
        let metadata: AudioCacheMetadata
        do {
            metadata = try JSONDecoder().decode(
                AudioCacheMetadata.self,
                from: Data(contentsOf: metadataURL)
            )
        } catch {
            try fileManager.removeItem(at: metadataURL)
            #if DEBUG
            print("Audio cache removed invalid metadata for track \(trackID): \(error)")
            #endif
            return nil
        }
        guard metadata.trackID == trackID else {
            try fileManager.removeItem(at: metadataURL)
            #if DEBUG
            print("Audio cache removed metadata stored under the wrong track id: \(trackID)")
            #endif
            return nil
        }
        let fileURL: URL
        do {
            fileURL = try completedFileURL(for: metadata)
        } catch {
            try fileManager.removeItem(at: metadataURL)
            #if DEBUG
            print("Audio cache removed invalid metadata for track \(trackID): \(error)")
            #endif
            return nil
        }
        guard fileManager.fileExists(atPath: fileURL.path) else {
            try fileManager.removeItem(at: metadataURL)
            return nil
        }
        let entry = AudioCacheEntry(fileURL: fileURL, metadata: metadata)
        guard try fileSize(of: fileURL) == metadata.byteCount else {
            try removeFileIfPresent(at: fileURL)
            try removeFileIfPresent(at: metadataURL)
            #if DEBUG
            print("Audio cache removed an incomplete file for track \(trackID).")
            #endif
            return nil
        }
        return entry
    }

    private func completedEntries() throws -> [(entry: AudioCacheEntry, metadataURL: URL)] {
        try ensureDirectories()
        let cacheContents = try fileManager.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: [.isDirectoryKey]
        )
        let metadataFiles = cacheContents.filter { $0.pathExtension == "json" }
        var entriesByPath: [String: (entry: AudioCacheEntry, metadataURL: URL)] = [:]

        func isCanonicalMetadata(_ item: (entry: AudioCacheEntry, metadataURL: URL)) -> Bool {
            let qualityKey = Self.qualityKey(
                served: item.entry.metadata.servedQuality,
                requested: item.entry.metadata.requestedQuality
            )
            return item.metadataURL.lastPathComponent == "\(item.entry.metadata.trackID)-\(qualityKey).json"
        }

        func isLegacyMetadata(_ item: (entry: AudioCacheEntry, metadataURL: URL)) -> Bool {
            item.metadataURL.lastPathComponent == "\(item.entry.metadata.trackID).json"
        }

        func prefers(_ candidate: (entry: AudioCacheEntry, metadataURL: URL),
                     over existing: (entry: AudioCacheEntry, metadataURL: URL)) -> Bool {
            let candidateCanonical = isCanonicalMetadata(candidate)
            let existingCanonical = isCanonicalMetadata(existing)
            if candidateCanonical != existingCanonical {
                return candidateCanonical
            }
            let candidateLegacy = isLegacyMetadata(candidate)
            let existingLegacy = isLegacyMetadata(existing)
            if candidateLegacy != existingLegacy {
                return !candidateLegacy
            }
            return candidate.entry.metadata.completedAt > existing.entry.metadata.completedAt
        }

        for metadataFile in metadataFiles {
            do {
                let metadata = try JSONDecoder().decode(
                    AudioCacheMetadata.self,
                    from: Data(contentsOf: metadataFile)
                )
                let name = metadataFile.lastPathComponent
                guard name == "\(metadata.trackID).json" || name.hasPrefix("\(metadata.trackID)-") else {
                    throw AudioCacheError.invalidFileName
                }
                let fileURL = try completedFileURL(for: metadata)
                guard fileManager.fileExists(atPath: fileURL.path) else {
                    try fileManager.removeItem(at: metadataFile)
                    continue
                }
                let entry = AudioCacheEntry(fileURL: fileURL, metadata: metadata)
                let hasExpectedSize = leases.values.contains(fileURL)
                    ? true
                    : try fileSize(of: fileURL) == metadata.byteCount
                guard hasExpectedSize else {
                    try removeFileIfPresent(at: fileURL)
                    try removeFileIfPresent(at: metadataFile)
                    #if DEBUG
                    print("Audio cache removed an incomplete file for track \(metadata.trackID).")
                    #endif
                    continue
                }
                let item = (entry: entry, metadataURL: metadataFile)
                let pathKey = fileURL.standardizedFileURL.path
                if let existing = entriesByPath[pathKey] {
                    if prefers(item, over: existing) {
                        try? removeFileIfPresent(at: existing.metadataURL)
                        entriesByPath[pathKey] = item
                    } else {
                        try? removeFileIfPresent(at: metadataFile)
                    }
                } else {
                    entriesByPath[pathKey] = item
                }
            } catch {
                try removeFileIfPresent(at: metadataFile)
                #if DEBUG
                print("Audio cache removed invalid metadata \(metadataFile.lastPathComponent): \(error)")
                #endif
            }
        }

        let entries = Array(entriesByPath.values)

        let protectedFilePaths = Set(
            entries.map { $0.entry.fileURL.resolvingSymlinksInPath().path }
                + leases.values.map { $0.resolvingSymlinksInPath().path }
        )
        for fileURL in cacheContents where fileURL.pathExtension != "json" {
            let values = try fileURL.resourceValues(forKeys: [.isDirectoryKey])
            guard values.isDirectory != true,
                  !protectedFilePaths.contains(fileURL.resolvingSymlinksInPath().path) else { continue }
            try fileManager.removeItem(at: fileURL)
            #if DEBUG
            print("Audio cache removed orphaned file \(fileURL.lastPathComponent).")
            #endif
        }
        return entries
    }

    private func metadataURL(for trackID: Int) -> URL {
        cacheDirectory.appendingPathComponent("\(trackID).json")
    }

    private func metadataURL(for trackID: Int, qualityKey: String) -> URL {
        cacheDirectory.appendingPathComponent("\(trackID)-\(qualityKey).json")
    }

    private static func qualityRank(_ raw: String?) -> Int {
        guard let raw, let quality = AudioQuality(rawValue: raw) else { return -1 }
        return AudioQuality.allCases.firstIndex(of: quality) ?? -1
    }

    private static func qualityKey(served: String?, requested: String) -> String {
        let raw = (served?.isEmpty == false ? served! : requested).lowercased()
        let filtered = String(raw.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
        return filtered.isEmpty ? "default" : filtered
    }

    private func completedFileURL(for metadata: AudioCacheMetadata) throws -> URL {
        guard metadata.fileName == URL(fileURLWithPath: metadata.fileName).lastPathComponent,
              !metadata.fileName.isEmpty else {
            throw AudioCacheError.invalidFileName
        }
        return cacheDirectory.appendingPathComponent(metadata.fileName)
    }

    private func sanitizedFileExtension(_ value: String) throws -> String {
        let allowed = CharacterSet.alphanumerics
        guard !value.isEmpty,
              value.count <= 10,
              value.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw AudioCacheError.invalidFileName
        }
        return value.lowercased()
    }

    private func touch(_ fileURL: URL) throws {
        let now = Date()
        try fileManager.setAttributes([.modificationDate: now], ofItemAtPath: fileURL.path)
        if let existing = index?.first(where: { $0.value.entry.fileURL == fileURL }) {
            index?[existing.key]?.modifiedAt = now
        }
    }

    private func modificationDate(of fileURL: URL) throws -> Date {
        let values = try fileURL.resourceValues(forKeys: [.contentModificationDateKey])
        return values.contentModificationDate ?? .distantPast
    }

    private func allocatedSize(of fileURL: URL) throws -> Int64 {
        let values = try fileURL.resourceValues(forKeys: [.fileAllocatedSizeKey, .fileSizeKey])
        return Int64(values.fileAllocatedSize ?? values.fileSize ?? 0)
    }

    private func fileSize(of fileURL: URL) throws -> Int64 {
        let values = try fileURL.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values.fileSize ?? 0)
    }

    private func removeEntry(_ entry: AudioCacheEntry) throws {
        try removeCompletedFile(at: entry.fileURL)
    }

    private func removeCompletedFile(at fileURL: URL) throws {
        try removeFileIfPresent(at: fileURL)
        let targetPath = fileURL.standardizedFileURL.path
        if let currentIndex = index {
            let matches = currentIndex.filter { $0.value.entry.fileURL.standardizedFileURL.path == targetPath }
            for (key, item) in matches {
                try removeFileIfPresent(at: item.metadataURL)
                removeIndexKey(key)
            }
            return
        }
        guard fileManager.fileExists(atPath: cacheDirectory.path) else { return }
        let metadataFiles = try fileManager.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "json" }
        for metadataFile in metadataFiles {
            guard let data = try? Data(contentsOf: metadataFile),
                  let metadata = try? JSONDecoder().decode(AudioCacheMetadata.self, from: data),
                  let completedURL = try? completedFileURL(for: metadata),
                  completedURL.standardizedFileURL.path == targetPath else {
                continue
            }
            try removeFileIfPresent(at: metadataFile)
        }
    }

    private func removePartialFile(at fileURL: URL) throws {
        guard fileManager.fileExists(atPath: fileURL.path) else { return }
        try fileManager.removeItem(at: fileURL)
    }

    private func removeInactivePartialFiles() throws {
        try ensureDirectories()
        let activePartialFilePaths = activePartialFilePaths()
        let partialFiles = try fileManager.contentsOfDirectory(
            at: partialDirectory,
            includingPropertiesForKeys: nil
        )
        for partialFile in partialFiles
        where !activePartialFilePaths.contains(partialFile.resolvingSymlinksInPath().path) {
            try fileManager.removeItem(at: partialFile)
        }
    }

    private func activePartialFilePaths() -> Set<String> {
        Set(activeWrites.values.map { $0.partialFileURL.resolvingSymlinksInPath().path })
    }

    private func removeFileIfPresent(at fileURL: URL) throws {
        guard fileManager.fileExists(atPath: fileURL.path) else { return }
        try fileManager.removeItem(at: fileURL)
    }
}

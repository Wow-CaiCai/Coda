import Foundation

/// Shared row identity for `TrackListView` and flat-grid A–Z index scrolling.
struct TrackListRowID: Hashable {
    let custom: String?
    let trackID: Int
}

/// Scroll anchor used by single-column A–Z section headers.
enum AlphabetScrollAnchor: Hashable {
    case section(String)
}

/// One contiguous letter bucket inside an already-sorted `[Track]` array.
struct AlphabetSection: Identifiable, Equatable {
    let letter: String
    let range: Range<Int>

    var id: String { letter }
}

/// Precomputed A–Z section metadata shared by `SongCollectionSplitPage` and `MusicTrackPanel`.
struct AlphabetIndexData: Equatable {
    static let minimumTrackCount = 12

    let sections: [AlphabetSection]
    let totalCount: Int
    let usesSectionHeaders: Bool
    let firstRowTargets: [String: TrackListRowID]

    var isEnabled: Bool {
        sections.count >= 2 && totalCount >= Self.minimumTrackCount
    }

    var letters: [String] {
        sections.map(\.letter)
    }
}

/// Fast, cached Pinyin/Latin A–Z initial extraction for song list grouping.
enum AlphabetIndex {
    private static let lock = NSLock()
    private static var cjkCache: [Character: String] = [:]

    static func initial(for raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "#" }

        // Fast path: plain ASCII letters.
        if let ascii = first.asciiValue {
            if ascii >= 65 && ascii <= 90 { return String(first) }
            if ascii >= 97 && ascii <= 122 { return String(Character(UnicodeScalar(ascii - 32))) }
            return "#"
        }

        // Latin letters with diacritics (e.g., É, Ö, Ü).
        let folded = String(first).folding(options: .diacriticInsensitive, locale: .current)
        if let foldedFirst = folded.first, let ascii = foldedFirst.asciiValue {
            if ascii >= 65 && ascii <= 90 { return String(foldedFirst) }
            if ascii >= 97 && ascii <= 122 { return String(Character(UnicodeScalar(ascii - 32))) }
        }

        // CJK Unified Ideographs -> Mandarin Pinyin initial (cached per character).
        if isCJK(first) {
            lock.lock()
            if let cached = cjkCache[first] {
                lock.unlock()
                return cached
            }
            lock.unlock()

            let resolved = pinyinInitial(for: first)
            lock.lock()
            cjkCache[first] = resolved
            lock.unlock()
            return resolved
        }

        return "#"
    }

    static func rank(of letter: String) -> Int {
        guard letter.count == 1, let scalar = letter.unicodeScalars.first,
              scalar.value >= 65 && scalar.value <= 90 else {
            return 26
        }
        return Int(scalar.value - 65)
    }

    private static func isCJK(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first?.value else { return false }
        return (0x4E00...0x9FFF).contains(scalar)
            || (0x3400...0x4DBF).contains(scalar)
            || (0xF900...0xFAFF).contains(scalar)
            || (0x20000...0x2A6DF).contains(scalar)
    }

    private static func pinyinInitial(for character: Character) -> String {
        let mutable = NSMutableString(string: String(character)) as CFMutableString
        CFStringTransform(mutable, nil, kCFStringTransformMandarinLatin, false)
        CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
        let latin = (mutable as String).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = latin.first, let ascii = first.asciiValue else { return "#" }
        if ascii >= 65 && ascii <= 90 { return String(first) }
        if ascii >= 97 && ascii <= 122 { return String(Character(UnicodeScalar(ascii - 32))) }
        return "#"
    }
}

enum PlaylistTrackSort: String, CaseIterable {
    case addedNewestFirst = "添加时间（由新到旧）"
    case addedOldestFirst = "添加时间（由旧到新）"
    case songName = "歌曲名"
    case albumName = "专辑名"
    case artistName = "歌手名"

    var supportsAlphabetIndex: Bool {
        switch self {
        case .songName, .albumName, .artistName: return true
        case .addedNewestFirst, .addedOldestFirst: return false
        }
    }

    func alphabetKey(for track: Track) -> String {
        switch self {
        case .songName: return track.name
        case .albumName: return track.album.name
        case .artistName: return track.artistNames
        case .addedNewestFirst, .addedOldestFirst: return ""
        }
    }

    func sorted(_ tracks: [Track]) -> [Track] {
        // The liked playlist is supplied in newest-addition order. Preserve
        // that order or reverse it; song IDs are unrelated to addition time.
        switch self {
        case .addedNewestFirst: return tracks
        case .addedOldestFirst: return Array(tracks.reversed())
        case .songName, .albumName, .artistName: break
        }
        let entries = tracks.enumerated().map { offset, track -> (index: Int, rank: Int, name: String, track: Track) in
            let name = alphabetKey(for: track)
            let initial = AlphabetIndex.initial(for: name)
            return (index: offset, rank: AlphabetIndex.rank(of: initial), name: name, track: track)
        }
        return entries.sorted {
            if $0.rank != $1.rank { return $0.rank < $1.rank }
            let comparison = $0.name.localizedStandardCompare($1.name)
            return comparison == .orderedSame ? $0.index < $1.index : comparison == .orderedAscending
        }.map(\.track)
    }

    func alphabetSections(for sortedTracks: [Track]) -> [AlphabetSection] {
        guard supportsAlphabetIndex, !sortedTracks.isEmpty else { return [] }
        var sections: [AlphabetSection] = []
        var currentLetter = AlphabetIndex.initial(for: alphabetKey(for: sortedTracks[0]))
        var startIndex = 0
        for index in 1..<sortedTracks.count {
            let letter = AlphabetIndex.initial(for: alphabetKey(for: sortedTracks[index]))
            if letter != currentLetter {
                sections.append(AlphabetSection(letter: currentLetter, range: startIndex..<index))
                currentLetter = letter
                startIndex = index
            }
        }
        sections.append(AlphabetSection(letter: currentLetter, range: startIndex..<sortedTracks.count))
        return sections
    }

    func alphabetIndexData(
        for sortedTracks: [Track],
        filter: String,
        rowIDs: [String]? = nil,
        usesSectionHeaders: Bool
    ) -> AlphabetIndexData? {
        guard supportsAlphabetIndex,
              filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let sections = alphabetSections(for: sortedTracks)
        guard sections.count >= 2, sortedTracks.count >= AlphabetIndexData.minimumTrackCount else {
            return nil
        }
        var firstTargets: [String: TrackListRowID] = [:]
        firstTargets.reserveCapacity(sections.count)
        for section in sections {
            let idx = section.range.lowerBound
            let rowID: TrackListRowID
            if let custom = rowIDs?[idx] {
                rowID = TrackListRowID(custom: custom, trackID: 0)
            } else {
                rowID = TrackListRowID(custom: nil, trackID: sortedTracks[idx].id)
            }
            firstTargets[section.letter] = rowID
        }
        return AlphabetIndexData(
            sections: sections,
            totalCount: sortedTracks.count,
            usesSectionHeaders: usesSectionHeaders,
            firstRowTargets: firstTargets
        )
    }
}

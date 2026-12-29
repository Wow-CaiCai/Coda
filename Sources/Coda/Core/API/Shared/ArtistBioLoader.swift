import Foundation
import os

/// Builds and enriches structured artist biography data across platforms.
/// Combines immediate `ArtistSummary` fields (including optional plugin metadata)
/// with on-demand platform endpoints when the user opens the artist bio sheet.
@MainActor
final class ArtistBioLoader {
    static let shared = ArtistBioLoader()

    private struct CacheKey: Hashable {
        let provider: MusicProvider
        let artistID: Int
    }

    private enum RemoteOutcome: Sendable {
        case fetched(ArtistBio, cacheable: Bool)
        case empty
        case failed
    }

    private var cache: [CacheKey: ArtistBio] = [:]
    private var cacheOrder: [CacheKey] = []
    private var inflight: [CacheKey: Task<ArtistBio, Never>] = [:]
    private static let cacheLimit = 60

    func cached(artistID: Int, provider: MusicProvider) -> ArtistBio? {
        cache[CacheKey(provider: provider, artistID: artistID)]
    }

    static func supportsRemoteLookup(for provider: MusicProvider) -> Bool {
        if let script = provider.platform as? ScriptPlatform,
           script.has("catalog@1", "getArtistBio") {
            return true
        }
        return provider == .netease || provider == .qq || provider == .kugou
    }

    /// Cheap O(1) check used in SwiftUI view bodies to avoid parsing `briefDesc` on every render.
    nonisolated static func hasLocalSeed(artist: ArtistSummary, fallbackSongCount: Int = 0) -> Bool {
        if !artist.bioFacts.isEmpty || !artist.bioSections.isEmpty { return true }
        if artist.musicSize > 0 || artist.albumSize > 0 || fallbackSongCount > 0 { return true }
        if artist.alias.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) { return true }
        if let desc = artist.briefDesc, !desc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        return false
    }

    /// Immediate bio derived from already-loaded `ArtistSummary` fields.
    nonisolated static func seed(from artist: ArtistSummary, fallbackSongCount: Int = 0) -> ArtistBio {
        var facts = artist.bioFacts
        if !artist.alias.isEmpty {
            let joined = artist.alias
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " / ")
            if !joined.isEmpty {
                facts.append(ArtistBioFact(label: String(localized: "别名"), value: joined))
            }
        }
        if let catalog = catalogFact(for: artist, fallbackSongCount: fallbackSongCount) {
            facts.append(catalog)
        }

        var sections: [ArtistBioSection] = []
        if let rawDesc = artist.briefDesc {
            let parsed = extractFactsAndBody(from: rawDesc)
            facts.insert(contentsOf: parsed.facts, at: 0)
            if !parsed.body.isEmpty {
                sections.append(ArtistBioSection(title: String(localized: "简介"), body: parsed.body))
            }
        }
        sections.append(contentsOf: artist.bioSections)
        return normalize(ArtistBio(facts: facts, sections: sections))
    }

    /// Loads full platform-specific bio on demand, merging with `artist` fields.
    /// Transient network failures are not cached so retrying works once connectivity returns.
    func load(artistID: Int, artist: ArtistSummary, provider: MusicProvider, fallbackSongCount: Int = 0) async -> ArtistBio {
        let key = CacheKey(provider: provider, artistID: artistID)
        if let existing = cache[key] { return existing }
        if let running = inflight[key] { return await running.value }

        let base = Self.seed(from: artist, fallbackSongCount: fallbackSongCount)
        let catalogHandle = (try? PlatformCatalogStore.shared.catalogArtist(artistID, on: provider))
        let scriptPlatform = provider.platform as? ScriptPlatform
        let hasPluginBio = scriptPlatform?.has("catalog@1", "getArtistBio") == true

        let task = Task<ArtistBio, Never> {
            var attemptedRemote = false
            var remoteSucceeded = false
            var remoteBio: ArtistBio?

            if let script = scriptPlatform, let item = catalogHandle, hasPluginBio {
                attemptedRemote = true
                if let value = try? await script.call("catalog@1", "getArtistBio", PluginModels.json(item)),
                   !Task.isCancelled {
                    let parsed = Self.parsePluginBio(value)
                    remoteSucceeded = true
                    if !parsed.isEmpty { remoteBio = parsed }
                }
            }

            if remoteBio == nil, !Task.isCancelled {
                let rawID = catalogHandle?.id ?? (provider == .netease && artistID > 0 ? String(artistID) : "")
                if !rawID.isEmpty {
                    let outcome: RemoteOutcome?
                    switch provider {
                    case .netease:
                        attemptedRemote = true
                        outcome = await Self.fetchNeteaseBio(artistID: rawID)
                    case .qq:
                        if !rawID.hasPrefix("qq-") {
                            attemptedRemote = true
                            outcome = await Self.fetchQQBio(singerMid: rawID)
                        } else {
                            outcome = nil
                        }
                    case .kugou:
                        if rawID.allSatisfy(\.isNumber) {
                            attemptedRemote = true
                            outcome = await Self.fetchKugouBio(singerID: rawID)
                        } else {
                            outcome = nil
                        }
                    default:
                        outcome = nil
                    }
                    if let outcome {
                        switch outcome {
                        case .fetched(let bio, let cacheable):
                            remoteSucceeded = cacheable
                            remoteBio = bio
                        case .empty:
                            remoteSucceeded = true
                        case .failed:
                            break
                        }
                    }
                }
            }

            let merged: ArtistBio
            if let remoteBio, !remoteBio.isEmpty {
                merged = Self.merge(primary: remoteBio, fallback: base)
            } else {
                merged = base
            }

            if !Task.isCancelled && (!attemptedRemote || remoteSucceeded) {
                self.store(merged, for: key)
            }
            return merged
        }

        inflight[key] = task
        let result = await task.value
        if inflight[key] == task {
            inflight[key] = nil
        }
        return result
    }

    private func store(_ bio: ArtistBio, for key: CacheKey) {
        if cache[key] == nil {
            cacheOrder.append(key)
        }
        cache[key] = bio
        while cacheOrder.count > Self.cacheLimit {
            let oldest = cacheOrder.removeFirst()
            cache.removeValue(forKey: oldest)
        }
    }

    private nonisolated static func catalogFact(for artist: ArtistSummary, fallbackSongCount: Int) -> ArtistBioFact? {
        if artist.musicSize > 0, artist.albumSize > 0 {
            return ArtistBioFact(
                label: String(localized: "作品"),
                value: String(localized: "\(artist.musicSize) 首歌曲 · \(artist.albumSize) 张专辑")
            )
        }
        if artist.musicSize > 0 {
            return ArtistBioFact(
                label: String(localized: "作品"),
                value: String(localized: "\(artist.musicSize) 首歌曲")
            )
        }
        if artist.albumSize > 0 {
            return ArtistBioFact(
                label: String(localized: "作品"),
                value: String(localized: "\(artist.albumSize) 张专辑")
            )
        }
        if fallbackSongCount > 0 {
            return ArtistBioFact(
                label: String(localized: "热门歌曲"),
                value: String(localized: "\(fallbackSongCount) 首")
            )
        }
        return nil
    }

    // MARK: - Plugin JSON Parsing

    nonisolated static func parsePluginArtistBioFields(from info: JSONValue) -> (facts: [ArtistBioFact], sections: [ArtistBioSection]) {
        var facts: [ArtistBioFact] = []
        if let birthday = cleanedValue(info["birthday"]?.string) {
            facts.append(ArtistBioFact(label: String(localized: "出生日期"), value: formatBirthday(birthday)))
        }
        if let genre = cleanedValue(info["genre"]?.string) {
            facts.append(ArtistBioFact(label: String(localized: "类型"), value: genre))
        }
        if let genres = info["genres"]?.array?.compactMap(\.string).map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }).filter({ !$0.isEmpty }),
           !genres.isEmpty {
            facts.append(ArtistBioFact(label: String(localized: "类型"), value: genres.joined(separator: " / ")))
        }
        if let origin = cleanedValue(info["origin"]?.string ?? info["region"]?.string) {
            facts.append(ArtistBioFact(label: String(localized: "地区"), value: origin))
        }
        for item in PluginModels.items(info["metadata"] ?? info["facts"]) {
            if let label = cleanedValue(item["label"]?.string ?? item["key"]?.string ?? item["title"]?.string),
               let value = cleanedValue(item["value"]?.string) {
                facts.append(ArtistBioFact(label: label, value: value))
            }
        }

        var sections: [ArtistBioSection] = []
        for item in PluginModels.items(info["sections"] ?? info["introduction"]) {
            if let title = cleanedValue(item["title"]?.string ?? item["ti"]?.string),
               let body = cleanedParagraphs(item["body"]?.string ?? item["txt"]?.string ?? item["content"]?.string) {
                sections.append(ArtistBioSection(title: title, body: body))
            }
        }
        return (facts, sections)
    }

    private nonisolated static func parsePluginBio(_ value: JSONValue) -> ArtistBio {
        let parsed = parsePluginArtistBioFields(from: value)
        var sections = parsed.sections
        if let desc = cleanedParagraphs(value["description"]?.string ?? value["briefDesc"]?.string) {
            sections.insert(ArtistBioSection(title: String(localized: "简介"), body: desc), at: 0)
        }
        return normalize(ArtistBio(facts: parsed.facts, sections: sections))
    }

    // MARK: - NetEase Direct Bio

    private nonisolated static func fetchNeteaseBio(artistID: String) async -> RemoteOutcome {
        async let descResult = fetchNeteaseDesc(artistID: artistID)
        async let headResult = fetchNeteaseHeadInfo(artistID: artistID)
        let (desc, head) = await (descResult, headResult)
        guard !Task.isCancelled else { return .failed }
        guard desc != nil || head != nil else { return .failed }

        var facts: [ArtistBioFact] = []
        var sections: [ArtistBioSection] = []

        if let head {
            facts.append(contentsOf: head.facts)
        }
        if let desc {
            let parsedBrief = extractFactsAndBody(from: desc.briefDesc)
            facts.append(contentsOf: parsedBrief.facts)
            if !parsedBrief.body.isEmpty {
                sections.append(ArtistBioSection(title: String(localized: "简介"), body: parsedBrief.body))
            }
            sections.append(contentsOf: desc.sections)
        } else if let head, let brief = head.briefDesc {
            let parsedBrief = extractFactsAndBody(from: brief)
            facts.append(contentsOf: parsedBrief.facts)
            if !parsedBrief.body.isEmpty {
                sections.append(ArtistBioSection(title: String(localized: "简介"), body: parsedBrief.body))
            }
        }

        let bio = normalize(ArtistBio(facts: facts, sections: sections))
        if bio.isEmpty {
            return desc != nil ? .empty : .failed
        }
        return .fetched(bio, cacheable: desc != nil)
    }

    private nonisolated static func fetchNeteaseDesc(artistID: String) async -> (briefDesc: String, sections: [ArtistBioSection])? {
        guard let encoded = artistID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://music.163.com/api/artist/desc?id=\(encoded)") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148", forHTTPHeaderField: "User-Agent")

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              !Task.isCancelled,
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (root["code"] as? NSNumber)?.intValue == 200 else {
            return nil
        }

        let brief = cleanedParagraphs(root["briefDesc"] as? String) ?? ""
        var sections: [ArtistBioSection] = []
        if let intros = root["introduction"] as? [[String: Any]] {
            for item in intros {
                guard let title = cleanedValue(item["ti"] as? String),
                      let body = cleanedParagraphs(item["txt"] as? String) else { continue }
                sections.append(ArtistBioSection(title: title, body: body))
            }
        }
        return (brief, sections)
    }

    private nonisolated static func fetchNeteaseHeadInfo(artistID: String) async -> (facts: [ArtistBioFact], briefDesc: String?)? {
        guard let encoded = artistID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://music.163.com/api/artist/head/info/get?id=\(encoded)") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148", forHTTPHeaderField: "User-Agent")

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              !Task.isCancelled,
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (root["code"] as? NSNumber)?.intValue == 200,
              let body = root["data"] as? [String: Any] else {
            return nil
        }

        var facts: [ArtistBioFact] = []
        if let identify = body["identify"] as? [String: Any],
           let desc = cleanedValue(identify["imageDesc"] as? String) {
            facts.append(ArtistBioFact(label: String(localized: "身份"), value: desc))
        }
        let artistDict = body["artist"] as? [String: Any]
        if let identities = artistDict?["identities"] as? [String] {
            let clean = identities.compactMap(cleanedValue)
            if !clean.isEmpty {
                facts.append(ArtistBioFact(label: String(localized: "类型"), value: clean.joined(separator: " / ")))
            }
        }
        var aliases: [String] = []
        if let list = artistDict?["alias"] as? [String] { aliases.append(contentsOf: list) }
        if let list = artistDict?["transNames"] as? [String] { aliases.append(contentsOf: list) }
        let uniqueAliases = orderedUnique(aliases.compactMap(cleanedValue))
        if !uniqueAliases.isEmpty {
            facts.append(ArtistBioFact(label: String(localized: "别名"), value: uniqueAliases.joined(separator: " / ")))
        }
        let brief = cleanedParagraphs(artistDict?["briefDesc"] as? String)
        return (facts, brief)
    }

    // MARK: - QQ Music Direct Bio

    private nonisolated static func fetchQQBio(singerMid: String) async -> RemoteOutcome {
        let primary = await fetchQQMusicuDetail(singerMid: singerMid)
        if case .fetched = primary { return primary }
        guard !Task.isCancelled else { return .failed }
        let legacy = await fetchQQLegacyDescXML(singerMid: singerMid)
        if case .fetched = legacy { return legacy }
        if case .empty = primary { return .empty }
        return legacy
    }

    private nonisolated static func fetchQQMusicuDetail(singerMid: String) async -> RemoteOutcome {
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg") else { return .failed }
        let payload: [String: Any] = [
            "comm": ["ct": 24, "cv": 0],
            "req": [
                "module": "music.musichallSinger.SingerInfoInter",
                "method": "GetSingerDetail",
                "param": [
                    "singer_mids": [singerMid],
                    "ex_singer": 1,
                    "wiki_singer": 1,
                    "group_singer": 1,
                    "pic": 1,
                ],
            ],
        ]
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        guard let bodyData = try? JSONSerialization.data(withJSONObject: payload) else { return .failed }
        request.httpBody = bodyData

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              !Task.isCancelled,
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let req = root["req"] as? [String: Any],
              (req["code"] as? NSNumber)?.intValue == 0,
              let reqData = req["data"] as? [String: Any],
              let list = reqData["singer_list"] as? [[String: Any]],
              let singer = list.first else {
            return .failed
        }

        var facts: [ArtistBioFact] = []
        var sections: [ArtistBioSection] = []

        if let exInfo = singer["ex_info"] as? [String: Any] {
            if let birthday = cleanedValue(exInfo["birthday"] as? String) {
                facts.append(ArtistBioFact(label: String(localized: "出生日期"), value: formatBirthday(birthday)))
            }
            if let genre = cleanedValue(exInfo["genre"] as? String) {
                facts.append(ArtistBioFact(label: String(localized: "类型"), value: genre))
            }
            if let foreign = cleanedValue(exInfo["foreign_name"] as? String) {
                facts.append(ArtistBioFact(label: String(localized: "外文名"), value: foreign))
            }
            if let desc = cleanedParagraphs(exInfo["desc"] as? String) {
                sections.append(ArtistBioSection(title: String(localized: "简介"), body: desc))
            }
        }

        if let wikiXML = singer["wiki"] as? String, !wikiXML.isEmpty {
            let parsed = parseQQWikiXML(wikiXML)
            facts.append(contentsOf: parsed.facts)
            if !parsed.sections.isEmpty {
                // Prefer the richer wiki description & chapters over short ex_info desc.
                sections = parsed.sections + sections
            }
        }

        let bio = normalize(ArtistBio(facts: facts, sections: sections))
        return bio.isEmpty ? .empty : .fetched(bio, cacheable: true)
    }

    private nonisolated static func fetchQQLegacyDescXML(singerMid: String) async -> RemoteOutcome {
        guard let encoded = singerMid.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://c.y.qq.com/splcloud/fcgi-bin/fcg_get_singer_desc.fcg?singermid=\(encoded)&utf8=1&outCharset=utf-8&format=xml") else {
            return .failed
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              !Task.isCancelled,
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let xml = String(data: data, encoding: .utf8), !xml.isEmpty else {
            return .failed
        }
        let bio = normalize(parseQQWikiXML(xml))
        return bio.isEmpty ? .empty : .fetched(bio, cacheable: true)
    }

    private nonisolated static func parseQQWikiXML(_ xml: String) -> ArtistBio {
        let parserDelegate = QQSingerWikiXMLParser()
        guard let data = xml.data(using: .utf8) else {
            return ArtistBio(facts: [], sections: [])
        }
        let parser = XMLParser(data: data)
        parser.delegate = parserDelegate
        parser.parse()
        return ArtistBio(facts: parserDelegate.facts, sections: parserDelegate.sections)
    }

    // MARK: - Kugou Direct Bio

    private nonisolated static func fetchKugouBio(singerID: String) async -> RemoteOutcome {
        guard let url = URL(string: "https://mobilecdnbj.kugou.com/api/v3/singer/info?singerid=\(singerID)") else {
            return .failed
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              !Task.isCancelled,
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let info = root["data"] as? [String: Any] else {
            return .failed
        }

        var facts: [ArtistBioFact] = []
        if let birthday = cleanedValue(info["birthday"] as? String) {
            facts.append(ArtistBioFact(label: String(localized: "出生日期"), value: formatBirthday(birthday)))
        }
        if let country = cleanedValue(info["country"] as? String) {
            facts.append(ArtistBioFact(label: String(localized: "地区"), value: country))
        }
        var sections: [ArtistBioSection] = []
        if let intro = info["intro"] as? String {
            let parsed = extractFactsAndBody(from: intro)
            facts.append(contentsOf: parsed.facts)
            if !parsed.body.isEmpty {
                sections.append(ArtistBioSection(title: String(localized: "简介"), body: parsed.body))
            }
        }
        let bio = normalize(ArtistBio(facts: facts, sections: sections))
        return bio.isEmpty ? .empty : .fetched(bio, cacheable: true)
    }

    // MARK: - Normalization & Merging

    private nonisolated static func merge(primary: ArtistBio, fallback: ArtistBio) -> ArtistBio {
        normalize(ArtistBio(
            facts: primary.facts + fallback.facts,
            sections: primary.sections + fallback.sections
        ))
    }

    private nonisolated static func normalize(_ bio: ArtistBio) -> ArtistBio {
        var factsByKey: [String: ArtistBioFact] = [:]
        var factOrder: [String] = []
        for raw in bio.facts {
            guard let label = canonicalFactLabel(raw.label),
                  let cleaned = cleanedValue(raw.value) else { continue }
            let value = label == "出生日期" ? formatBirthday(cleaned) : cleaned
            let key = label.lowercased()
            if factsByKey[key] == nil {
                factOrder.append(key)
                factsByKey[key] = ArtistBioFact(label: label, value: value)
            }
        }
        let sortedFacts = factOrder.enumerated()
            .compactMap { idx, key in factsByKey[key].map { (idx, $0) } }
            .sorted { lhs, rhs in
                let lRank = factPriority(lhs.1.label)
                let rRank = factPriority(rhs.1.label)
                if lRank != rRank { return lRank < rRank }
                return lhs.0 < rhs.0
            }
            .map(\.1)

        var sectionsByKey: [String: ArtistBioSection] = [:]
        var sectionOrder: [String] = []
        for raw in bio.sections {
            guard let title = cleanedValue(raw.title),
                  let body = cleanedParagraphs(raw.body) else { continue }
            let key = title.lowercased()
            if let existing = sectionsByKey[key] {
                if body.count > existing.body.count {
                    sectionsByKey[key] = ArtistBioSection(title: title, body: body)
                }
            } else {
                sectionOrder.append(key)
                sectionsByKey[key] = ArtistBioSection(title: title, body: body)
            }
        }
        let orderedSections = sectionOrder.enumerated()
            .compactMap { idx, key in sectionsByKey[key].map { (idx, $0) } }
            .sorted { lhs, rhs in
                let lIsIntro = lhs.1.title == "简介"
                let rIsIntro = rhs.1.title == "简介"
                if lIsIntro != rIsIntro { return lIsIntro }
                return lhs.0 < rhs.0
            }
            .map(\.1)

        return ArtistBio(facts: sortedFacts, sections: orderedSections)
    }

    private nonisolated static func canonicalFactLabel(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "：:"))
        guard !trimmed.isEmpty else { return nil }
        switch trimmed.lowercased() {
        case "生日", "出生日期", "出生年月", "birthday", "born":
            return String(localized: "出生日期")
        case "流派", "风格", "曲风", "音乐风格", "类型", "genre", "genres":
            return String(localized: "类型")
        case "国籍", "nationality":
            return String(localized: "国籍")
        case "出生地", "家乡", "hometown", "birthplace":
            return String(localized: "出生地")
        case "地区", "区域", "region", "origin":
            return String(localized: "地区")
        case "别名", "又名", "alias", "aliases":
            return String(localized: "别名")
        case "外文名", "英文名":
            return String(localized: "外文名")
        case "简介", "个人简介", "歌手简介":
            return nil
        default:
            return trimmed
        }
    }

    private nonisolated static func factPriority(_ label: String) -> Int {
        switch label {
        case "出生日期": return 0
        case "类型": return 1
        case "身份": return 2
        case "职业": return 3
        case "国籍": return 4
        case "出生地": return 5
        case "地区": return 6
        case "外文名": return 7
        case "别名": return 8
        case "代表作品": return 9
        case "作品", "热门歌曲": return 99
        default: return 50
        }
    }

    private nonisolated static func extractFactsAndBody(from raw: String) -> (facts: [ArtistBioFact], body: String) {
        let normalizedText = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalizedText.components(separatedBy: "\n")
        var facts: [ArtistBioFact] = []
        var bodyLines: [String] = []
        let recognizedPrefixes: Set<String> = [
            "出生日期", "生日", "出生年月", "类型", "风格", "流派", "曲风",
            "国籍", "出生地", "地区", "职业", "身份", "外文名", "英文名", "别名", "代表作品", "星座", "血型"
        ]
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                bodyLines.append("")
                continue
            }
            if let sep = trimmed.firstIndex(where: { $0 == "：" || $0 == ":" }) {
                let prefix = String(trimmed[..<sep]).trimmingCharacters(in: .whitespacesAndNewlines)
                let value = String(trimmed[trimmed.index(after: sep)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if recognizedPrefixes.contains(prefix), !value.isEmpty, value.count <= 80 {
                    facts.append(ArtistBioFact(label: prefix, value: value))
                    continue
                }
            }
            bodyLines.append(trimmed)
        }
        return (facts, cleanedParagraphs(bodyLines.joined(separator: "\n")) ?? "")
    }

    private nonisolated static let localizedBirthdayFormatter = OSAllocatedUnfairLock(initialState: {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }())

    private nonisolated static func formatBirthday(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(whereSeparator: { $0 == "-" || $0 == "/" || $0 == "." })
        guard parts.count == 3,
              parts[0].count == 4,
              let year = Int(parts[0]),
              let month = Int(parts[1]), (1...12).contains(month),
              let day = Int(parts[2].prefix(2)), (1...31).contains(day) else {
            return trimmed
        }
        if Locale.current.language.languageCode?.identifier == "zh" {
            return "\(year)年\(month)月\(day)日"
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600) ?? .gmt
        if let date = cal.date(from: DateComponents(year: year, month: month, day: day)) {
            return localizedBirthdayFormatter.withLock { formatter in
                formatter.locale = Locale.current
                return formatter.string(from: date)
            }
        }
        return trimmed
    }

    private nonisolated static func cleanedValue(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let collapsed = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty,
              collapsed != "-",
              collapsed != "--",
              collapsed != "无",
              collapsed != "暂无",
              collapsed != "未知",
              collapsed != "0000-00-00" else {
            return nil
        }
        return collapsed
    }

    private nonisolated static func cleanedParagraphs(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let paragraphs = normalized
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !paragraphs.isEmpty else { return nil }
        return paragraphs.joined(separator: "\n\n")
    }

    private nonisolated static func orderedUnique(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in items {
            let key = item.lowercased()
            if seen.insert(key).inserted {
                result.append(item)
            }
        }
        return result
    }
}

/// Parses QQ Music's singer wiki XML (`<info><desc/><basic><item><key/><value/></item></basic><other>...</other></info>`).
private final class QQSingerWikiXMLParser: NSObject, XMLParserDelegate {
    private enum Container { case none, basic, other }

    private var container: Container = .none
    private var inItem = false
    private var currentElement = ""
    private var buffer = ""
    private var currentKey = ""
    private var currentValue = ""

    var facts: [ArtistBioFact] = []
    var sections: [ArtistBioSection] = []

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        currentElement = elementName.lowercased()
        buffer = ""
        switch currentElement {
        case "basic": container = .basic
        case "other": container = .other
        case "item":
            inItem = true
            currentKey = ""
            currentValue = ""
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        buffer.append(string)
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let text = String(data: CDATABlock, encoding: .utf8) {
            buffer.append(text)
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = elementName.lowercased()
        let text = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "desc":
            if !text.isEmpty {
                sections.insert(ArtistBioSection(title: String(localized: "简介"), body: text), at: 0)
            }
        case "key":
            if inItem { currentKey = text }
        case "value":
            if inItem { currentValue = text }
        case "item":
            if inItem, !currentKey.isEmpty, !currentValue.isEmpty {
                switch container {
                case .basic:
                    facts.append(ArtistBioFact(label: currentKey, value: currentValue))
                case .other:
                    sections.append(ArtistBioSection(title: currentKey, body: currentValue))
                case .none:
                    break
                }
            }
            inItem = false
        case "basic", "other":
            container = .none
        default:
            break
        }
        buffer = ""
    }
}

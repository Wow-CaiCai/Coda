#if os(iOS)
import Foundation

/// Business-relative media routing identifiers for Control Center suggestions.
/// Contains zero bundle-ID hardcoding so a single universal IPA works under any
/// resigning identity.
enum MediaSuggestionRoute: Equatable, Hashable {
    static let scheme = "cc"

    case resumeLastSession
    case favorites
    case playlist(provider: MusicProvider?, id: Int)

    var identifier: String {
        switch self {
        case .resumeLastSession:
            return "\(Self.scheme)://resume/last_session"
        case .favorites:
            return "\(Self.scheme)://playlist/favorites"
        case .playlist(let provider, let id):
            if let provider {
                return "\(Self.scheme)://playlist/\(provider.rawValue)/\(id)"
            }
            return "\(Self.scheme)://playlist/\(id)"
        }
    }

    init?(identifier: String?) {
        guard let raw = identifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              let components = URLComponents(string: raw),
              components.scheme == Self.scheme,
              let host = components.host else {
            return nil
        }
        let parts = components.path
            .split(separator: "/")
            .map(String.init)
        switch host {
        case "resume":
            guard parts == ["last_session"] else { return nil }
            self = .resumeLastSession
        case "playlist":
            if parts == ["favorites"] {
                self = .favorites
            } else if parts.count == 2,
                      let provider = MusicProvider(rawValue: parts[0]),
                      let id = Int(parts[1]), id != 0 {
                self = .playlist(provider: provider, id: id)
            } else if parts.count == 1, let id = Int(parts[0]), id != 0 {
                self = .playlist(provider: nil, id: id)
            } else {
                return nil
            }
        default:
            return nil
        }
    }
}

/// Lightweight local index persisted in Application Support so a cold-started
/// background `INPlayMediaIntent` can resolve aggregated 「我喜欢」 snapshots
/// across every enabled platform without waiting for network refreshes.
struct MediaSuggestionFavoritesIndex: Codable, Equatable {
    struct Entry: Codable, Equatable {
        let providerRawValue: String
        let playlistID: Int
        let scope: String
        let coverURL: String?
        let trackCount: Int

        var provider: MusicProvider? { MusicProvider(rawValue: providerRawValue) }
    }

    let entries: [Entry]
    let updatedAt: Date

    private static var fileURL: URL {
        CodaPaths.applicationSupport.appendingPathComponent("control-center-favorites-index.json")
    }

    static func load() -> MediaSuggestionFavoritesIndex? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(MediaSuggestionFavoritesIndex.self, from: data)
    }

    static func save(_ entries: [Entry]) {
        let index = MediaSuggestionFavoritesIndex(entries: entries, updatedAt: .now)
        let url = fileURL
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(index)
            try data.write(to: url, options: .atomic)
        } catch {
            RunLog.warning(.playback, "保存控制中心喜欢索引失败：\(error.localizedDescription)")
        }
    }
}
#endif

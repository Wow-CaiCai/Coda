import Foundation

/// Looks up the latest GitHub release. iOS has no Sparkle, so Settings
/// offers a manual check that links to the release page for re-sideloading.
enum ReleaseChecker {
    enum UpdateError: LocalizedError {
        case noRelease
        case rateLimited
        case server(Int)
        var errorDescription: String? {
            switch self {
            case .noRelease: "Coda 暂无已发布版本，请稍后再检查更新。"
            case .rateLimited: "GitHub 访问过于频繁，请稍后再检查更新。"
            case .server(let code): "检查更新失败（GitHub 返回 \(code)），请稍后重试。"
            }
        }
    }

    struct Release {
        let version: String
        /// The release page (fallback download link).
        let url: URL
        /// Direct download URL of the iOS IPA asset, when present.
        let ipaURL: URL?
        /// Markdown release notes from GitHub's `body` field, when non-empty.
        let notes: String?

        init(version: String, url: URL, ipaURL: URL?, notes: String? = nil) {
            self.version = version
            self.url = url
            self.ipaURL = ipaURL
            self.notes = notes
        }
    }

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    static func latest() async throws -> Release {
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(CodaIdentity.releaseRepository)/releases/latest")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        return try parseLatest(data: data, response: response)
    }

    static func parseLatest(data: Data, response: URLResponse) throws -> Release {
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if http.statusCode == 404 { throw UpdateError.noRelease }
        if http.statusCode == 403 || http.statusCode == 429 { throw UpdateError.rateLimited }
        guard (200..<300).contains(http.statusCode) else { throw UpdateError.server(http.statusCode) }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = obj["tag_name"] as? String,
              let html = obj["html_url"] as? String, let url = URL(string: html)
        else { throw ProviderRequestError.decoding("release") }
        let assets = obj["assets"] as? [[String: Any]] ?? []
        let ipa = assets.first { ($0["name"] as? String)?.lowercased().hasSuffix(".ipa") == true }
        let ipaURL = (ipa?["browser_download_url"] as? String).flatMap(URL.init)
        let rawBody = (obj["body"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let notes = (rawBody?.isEmpty == false) ? rawBody : nil
        return Release(version: tag.hasPrefix("v") ? String(tag.dropFirst()) : tag,
                       url: url, ipaURL: ipaURL, notes: notes)
    }

    /// True when `remote` is newer than `local` (numeric dotted compare).
    static func isNewer(_ remote: String, than local: String) -> Bool {
        let a = remote.split(separator: ".").map { Int($0) ?? 0 }
        let b = local.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}

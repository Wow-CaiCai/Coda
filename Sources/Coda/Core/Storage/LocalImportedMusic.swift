import AVFoundation
import Foundation
import ImageIO
import os.log
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Scans the user-visible local music folder (`On My iPhone ▸ Coda` on iOS, or
/// the user-chosen custom download directory on macOS) for audio files placed
/// there directly by the user (excluding Coda's own managed downloads).
/// Reads local tags, embedded/sidecar artwork, and sidecar `.lrc` lyrics, and
/// supports on-demand/post-scan metadata matching, stripping, and file renaming.
@MainActor
final class LocalImportedMusic: ObservableObject {
    static let shared = LocalImportedMusic()

    struct Entry: Identifiable {
        let track: Track
        let fileURL: URL
        let relativePath: String
        let byteCount: Int64
        let modifiedAt: Date
        var id: Int { track.id }
    }

    private struct CachedIndexEntry: Codable, Sendable {
        let relativePath: String
        let byteCount: Int64
        let modifiedAt: TimeInterval
        let id: Int
        let title: String
        let artist: String
        let album: String
        let durationMS: Int
        let coverFileName: String?
    }

    private nonisolated static let log = Logger(subsystem: "wow.caicai.coda", category: "local-import")
    private nonisolated static let audioExtensions: Set<String> = [
        "mp3", "m4a", "flac", "wav", "aac", "aif", "aiff", "alac", "caf"
    ]
    private nonisolated static let imageExtensions: [String] = ["jpg", "jpeg", "png", "webp"]
    private nonisolated static let folderCoverNames: [String] = ["cover", "folder", "front", "album"]
    private nonisolated static let maxArtworkBytes = 12 * 1024 * 1024

    private(set) var entries: [Entry] = []
    @Published private(set) var busyTrackIDs: Set<Int> = []
    private var entriesByID: [Int: Entry] = [:]
    private var cacheByPath: [String: CachedIndexEntry] = [:]
    private var failedMatchTrackIDs: Set<Int> = []
    private var cacheLoaded = false
    private var scanToken = UUID()
    private var autoMatchTask: Task<Void, Never>?
    private var diskTask: Task<Void, Never>?

    private nonisolated static var indexFile: URL {
        CodaPaths.applicationSupport.appendingPathComponent("local-imported-index.json")
    }

    private nonisolated static var coversDirectory: URL {
        CodaPaths.applicationSupport.appendingPathComponent("local-import-covers", isDirectory: true)
    }

    /// Root folder scanned for user-placed local audio files.
    /// iOS scans the Files-exposed `Documents` folder; macOS scans the user-chosen
    /// custom download directory (`nil` when using the default private store).
    private nonisolated static var scanRootDirectory: URL? {
        #if os(iOS)
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        #else
        CodaPaths.publicDownloads
        #endif
    }

    var tracks: [Track] { entries.map(\.track) }
    var trackIDs: Set<Int> { Set(entriesByID.keys) }

    func isLocalImport(_ trackID: Int) -> Bool { entriesByID[trackID] != nil }
    func fileURL(for trackID: Int) -> URL? { entriesByID[trackID]?.fileURL }
    func track(for trackID: Int) -> Track? { entriesByID[trackID]?.track }

    /// Reads sidecar `.lrc` (same basename) if present.
    func localLyrics(for trackID: Int) async -> String? {
        guard let url = entriesByID[trackID]?.fileURL else { return nil }
        return await Task.detached(priority: .userInitiated) {
            Self.readLocalLyrics(for: url)
        }.value
    }

    /// Restores previously scanned entries from the local index file without
    /// touching or enumerating the scan root. Does nothing if the user has never scanned.
    func restoreCachedIfPresent() {
        guard !CodaPaths.isOfflineUITest, !cacheLoaded else { return }
        cacheLoaded = true
        guard let root = Self.scanRootDirectory else { return }
        let cached = Self.loadCache()
        guard !cached.isEmpty else { return }
        cacheByPath = cached
        var restored: [Entry] = []
        restored.reserveCapacity(cached.count)
        for item in cached.values {
            let fileURL = root.appendingPathComponent(item.relativePath)
            let modifiedAt = Date(timeIntervalSince1970: item.modifiedAt)
            restored.append(Self.makeEntry(from: item, fileURL: fileURL, modifiedAt: modifiedAt, probeSidecarCover: false))
        }
        Self.sortEntries(&restored)
        entries = restored
        entriesByID = Dictionary(restored.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    #if os(macOS)
    /// Clears cached local-import entries when the custom download directory changes
    /// so stale relative paths from the previous folder are never resolved against the new one.
    func resetForDirectoryChange() {
        scanToken = UUID()
        autoMatchTask?.cancel()
        autoMatchTask = nil
        failedMatchTrackIDs.removeAll()
        entries = []
        entriesByID = [:]
        cacheByPath = [:]
        cacheLoaded = true
        saveCacheAsync([:])
        DownloadManager.shared.notifyLocalImportedMusicChanged()
    }
    #endif

    struct ScanSummary: Sendable, Equatable {
        let added: Int
        let total: Int
    }

    /// Scans the local music root for user-imported audio files, skipping files managed by `OfflineStore`.
    @discardableResult
    func scan(excluding managedPaths: Set<String>) async -> ScanSummary {
        guard !CodaPaths.isOfflineUITest else { return ScanSummary(added: 0, total: 0) }
        guard let root = Self.scanRootDirectory else {
            if !entries.isEmpty || !cacheByPath.isEmpty {
                entries = []
                entriesByID = [:]
                cacheByPath = [:]
                saveCacheAsync([:])
            }
            return ScanSummary(added: 0, total: 0)
        }
        let token = UUID()
        scanToken = token
        await diskTask?.value
        guard scanToken == token, !Task.isCancelled else {
            return ScanSummary(added: 0, total: entries.count)
        }
        if !cacheLoaded {
            let loaded = await Task.detached(priority: .utility) {
                Self.loadCache()
            }.value
            guard scanToken == token, !Task.isCancelled else {
                return ScanSummary(added: 0, total: entries.count)
            }
            if !cacheLoaded {
                cacheByPath = loaded
                cacheLoaded = true
            }
        }
        let existingCache = cacheByPath
        let previousPaths = Set(existingCache.keys)

        let result = await Task.detached(priority: .utility) {
            await Self.performScan(documents: root, excluding: managedPaths, cache: existingCache)
        }.value

        guard scanToken == token, !Task.isCancelled else {
            return ScanSummary(added: 0, total: entries.count)
        }
        entries = result.entries
        entriesByID = Dictionary(result.entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if result.cacheChanged {
            cacheByPath = result.cache
            saveCacheAsync(result.cache)
        }
        let added = Set(result.entries.map(\.relativePath)).subtracting(previousPaths).count
        return ScanSummary(added: added, total: entries.count)
    }

    /// Deletes user-selected imported audio files from Documents and cleans cached covers.
    func remove(trackIDs: Set<Int>) {
        let targets = trackIDs.compactMap { entriesByID[$0] }
        guard !targets.isEmpty else { return }
        let fileURLsToDelete = targets.map(\.fileURL)
        let coverFilesToDelete = targets.compactMap { entry -> String? in
            cacheByPath[entry.relativePath]?.coverFileName
        }
        for entry in targets {
            cacheByPath.removeValue(forKey: entry.relativePath)
            entriesByID.removeValue(forKey: entry.id)
        }
        entries.removeAll { trackIDs.contains($0.id) }
        let cacheSnapshot = cacheByPath
        enqueueDiskWork {
            let fm = FileManager.default
            for url in fileURLsToDelete {
                try? fm.removeItem(at: url)
            }
            for coverName in coverFilesToDelete {
                try? fm.removeItem(at: Self.coversDirectory.appendingPathComponent(coverName))
            }
            Self.saveCache(cacheSnapshot)
        }
    }

    // MARK: - Metadata Match, Strip & Rename

    /// True when the local file is missing cover art, artist, or album metadata.
    private func needsMetadataMatch(_ entry: Entry) -> Bool {
        entry.track.album.picUrl == nil
            || entry.track.artistNames.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || entry.track.album.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Automatically matches metadata in the background for all imported tracks missing tags/covers.
    /// Triggered right after a manual local folder scan.
    func autoMatchMissingMetadata() {
        failedMatchTrackIDs.removeAll()
        let targets = entries.filter { needsMetadataMatch($0) }.map(\.id)
        guard !targets.isEmpty else { return }
        autoMatchTask?.cancel()
        autoMatchTask = Task {
            var matchedCount = 0
            for id in targets {
                guard !Task.isCancelled else { return }
                guard let current = entriesByID[id], needsMetadataMatch(current) else { continue }
                if await performMatchMetadata(for: id, notifySuccess: false, notifyFailure: false) {
                    matchedCount += 1
                }
            }
            if !Task.isCancelled, matchedCount > 0 {
                ToastCenter.shared.show(String(localized: "已自动匹配 \(matchedCount) 首本地歌曲信息"))
            }
        }
    }

    /// Retries metadata matching once when playing a local file that still lacks metadata.
    /// If matching fails, remembers the failure (until renamed or manually retried) and prompts the user.
    func matchMetadataOnPlayIfNeeded(for trackID: Int) {
        guard let entry = entriesByID[trackID],
              needsMetadataMatch(entry),
              !failedMatchTrackIDs.contains(trackID),
              !busyTrackIDs.contains(trackID) else { return }
        Task {
            let ok = await performMatchMetadata(for: trackID, notifySuccess: false, notifyFailure: true)
            if !ok { failedMatchTrackIDs.insert(trackID) }
        }
    }

    /// Automatically searches online metadata (title, artist, album, cover) and embeds it
    /// into the local audio file in the background without interactive prompts.
    func matchMetadata(for trackID: Int) {
        guard !busyTrackIDs.contains(trackID), entriesByID[trackID] != nil else { return }
        failedMatchTrackIDs.remove(trackID)
        ToastCenter.shared.show(String(localized: "正在后台匹配媒体信息…"))
        Task {
            _ = await performMatchMetadata(for: trackID, notifySuccess: true, notifyFailure: true, preferFilename: true)
        }
    }

    private func performMatchMetadata(
        for trackID: Int,
        notifySuccess: Bool,
        notifyFailure: Bool,
        preferFilename: Bool = false
    ) async -> Bool {
        guard !busyTrackIDs.contains(trackID), let entry = entriesByID[trackID] else { return false }
        busyTrackIDs.insert(trackID)
        defer { busyTrackIDs.remove(trackID) }

        let parsed = Self.parseFilename(entry.fileURL.deletingPathExtension().lastPathComponent)
        let tagAttempt = (title: entry.track.name.trimmingCharacters(in: .whitespacesAndNewlines),
                          artist: entry.track.artistNames.trimmingCharacters(in: .whitespacesAndNewlines))
        let fileAttempt = (title: parsed.title.trimmingCharacters(in: .whitespacesAndNewlines),
                           artist: parsed.artist.trimmingCharacters(in: .whitespacesAndNewlines))
        let swappedAttempt = (title: fileAttempt.artist, artist: fileAttempt.title)

        let orderedAttempts: [(title: String, artist: String)] = preferFilename
            ? [fileAttempt, swappedAttempt, tagAttempt]
            : [tagAttempt, fileAttempt, swappedAttempt]

        var attempts: [(title: String, artist: String)] = []
        var seen = Set<String>()
        for candidate in orderedAttempts where !candidate.title.isEmpty {
            let key = "\(candidate.title.lowercased())|\(candidate.artist.lowercased())"
            if seen.insert(key).inserted {
                attempts.append(candidate)
            }
        }

        let currentProvider = MusicProviderContext.shared.current
        let fallbackProviders = AggregateMode.shared.searchProviders.filter { $0 != currentProvider }

        var matched: Track?
        for attempt in attempts {
            guard !Task.isCancelled, entriesByID[trackID]?.fileURL == entry.fileURL else { return false }
            if let hit = await Self.searchBestMatch(
                title: attempt.title,
                artist: attempt.artist,
                durationMS: entry.track.durationMS,
                currentProvider: currentProvider,
                fallbackProviders: fallbackProviders
            ) {
                matched = hit
                break
            }
        }

        guard !Task.isCancelled, entriesByID[trackID]?.fileURL == entry.fileURL else { return false }

        guard let matched else {
            if notifyFailure {
                ToastCenter.shared.show(String(localized: "未匹配到歌曲信息，可重命名文件后重试匹配"))
            }
            return false
        }

        var artworkData: Data?
        if let coverURL = matched.album.picUrl?.resizedImageURL(800) {
            var request = URLRequest(url: coverURL)
            request.timeoutInterval = 10
            if let (data, response) = try? await URLSession.shared.data(for: request),
               let http = response as? HTTPURLResponse,
               (200..<300).contains(http.statusCode),
               response.expectedContentLength <= Int64(Self.maxArtworkBytes),
               !data.isEmpty,
               data.count <= Self.maxArtworkBytes,
               CGImageSourceCreateWithData(data as CFData, nil) != nil {
                artworkData = data
            }
        }

        guard !Task.isCancelled, entriesByID[trackID]?.fileURL == entry.fileURL else { return false }

        let tagMeta = AudioTagMetadata(track: matched, artworkData: artworkData)
        let supportsEmbed = AudioFileTagger.supportsEmbeddedMetadata(for: entry.fileURL)
        let taggedByteCount: Int64?
        if supportsEmbed {
            guard let rewrittenBytes = await AudioFileTagger.embedIfSupported(at: entry.fileURL, metadata: tagMeta) else {
                if notifyFailure {
                    ToastCenter.shared.show(String(localized: "写入歌曲信息失败"))
                }
                return false
            }
            taggedByteCount = rewrittenBytes
        } else {
            taggedByteCount = nil
        }

        guard !Task.isCancelled, entriesByID[trackID]?.fileURL == entry.fileURL else { return false }

        let oldCover = cacheByPath[entry.relativePath]?.coverFileName
        let fileURL = entry.fileURL
        let fallbackSize = taggedByteCount ?? entry.byteCount
        let fallbackDate = entry.modifiedAt
        let entryID = entry.id
        let (coverFileName, stats) = await Task.detached(priority: .utility) {
            let savedCover = Self.saveCover(artworkData, for: entryID, replacing: oldCover)
            let updatedStats = Self.fileStats(at: fileURL, fallbackSize: fallbackSize, fallbackDate: fallbackDate)
            return (savedCover, updatedStats)
        }.value
        guard !Task.isCancelled, entriesByID[trackID]?.fileURL == entry.fileURL else {
            if let coverFileName, coverFileName != oldCover {
                enqueueDiskWork {
                    try? FileManager.default.removeItem(at: Self.coversDirectory.appendingPathComponent(coverFileName))
                }
            }
            return false
        }
        let (newSize, newModDate) = stats
        let updatedCached = CachedIndexEntry(
            relativePath: entry.relativePath,
            byteCount: newSize,
            modifiedAt: floor(newModDate.timeIntervalSince1970),
            id: entry.id,
            title: matched.name,
            artist: matched.artistNames,
            album: matched.album.name,
            durationMS: entry.track.durationMS > 0 ? entry.track.durationMS : matched.durationMS,
            coverFileName: coverFileName ?? oldCover
        )
        let applied = await applyUpdatedEntry(
            updatedCached,
            fileURL: entry.fileURL,
            modifiedAt: newModDate,
            expectedTrackID: trackID,
            expectedFileURL: entry.fileURL
        )
        guard applied else {
            if let coverFileName, coverFileName != oldCover {
                enqueueDiskWork {
                    try? FileManager.default.removeItem(at: Self.coversDirectory.appendingPathComponent(coverFileName))
                }
            }
            return false
        }
        failedMatchTrackIDs.remove(trackID)
        if notifySuccess {
            let summary = matched.artistNames.isEmpty ? matched.name : "\(matched.name) - \(matched.artistNames)"
            ToastCenter.shared.show(String(localized: "已匹配：\(summary)"))
        }
        return true
    }

    /// Strips embedded tags and artwork from the local audio file and falls back to filename display.
    func stripMetadata(for trackID: Int) {
        guard !busyTrackIDs.contains(trackID), let entry = entriesByID[trackID] else { return }
        busyTrackIDs.insert(trackID)

        Task {
            defer { busyTrackIDs.remove(trackID) }
            let supportsEmbed = AudioFileTagger.supportsEmbeddedMetadata(for: entry.fileURL)
            let strippedByteCount: Int64?
            if supportsEmbed {
                guard let rewrittenBytes = await AudioFileTagger.stripMetadataIfSupported(at: entry.fileURL) else {
                    ToastCenter.shared.show(String(localized: "移除媒体信息失败"))
                    return
                }
                strippedByteCount = rewrittenBytes
            } else {
                strippedByteCount = nil
            }
            guard !Task.isCancelled, entriesByID[trackID]?.fileURL == entry.fileURL else { return }
            let oldCover = cacheByPath[entry.relativePath]?.coverFileName
            let fileURL = entry.fileURL
            let fallbackSize = strippedByteCount ?? entry.byteCount
            let fallbackDate = entry.modifiedAt
            let (newSize, newModDate) = await Task.detached(priority: .utility) {
                if let oldCover {
                    try? FileManager.default.removeItem(at: Self.coversDirectory.appendingPathComponent(oldCover))
                }
                return Self.fileStats(at: fileURL, fallbackSize: fallbackSize, fallbackDate: fallbackDate)
            }.value
            guard !Task.isCancelled, entriesByID[trackID]?.fileURL == entry.fileURL else { return }
            let parsed = Self.parseFilename(entry.fileURL.deletingPathExtension().lastPathComponent)
            let updatedCached = CachedIndexEntry(
                relativePath: entry.relativePath,
                byteCount: newSize,
                modifiedAt: floor(newModDate.timeIntervalSince1970),
                id: entry.id,
                title: parsed.title,
                artist: parsed.artist,
                album: "",
                durationMS: entry.track.durationMS,
                coverFileName: nil
            )
            let applied = await applyUpdatedEntry(
                updatedCached,
                fileURL: entry.fileURL,
                modifiedAt: newModDate,
                expectedTrackID: trackID,
                expectedFileURL: entry.fileURL
            )
            guard applied else { return }
            ToastCenter.shared.show(String(localized: "已移除媒体信息"))
        }
    }

    /// Renames the local audio file (and matching sidecar `.lrc` / cover if present).
    func rename(trackID: Int, to rawName: String) {
        guard !busyTrackIDs.contains(trackID), let entry = entriesByID[trackID] else { return }
        let ext = entry.fileURL.pathExtension
        var rawTrimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !ext.isEmpty, rawTrimmed.lowercased().hasSuffix(".\(ext.lowercased())") {
            rawTrimmed = String(rawTrimmed.dropLast(ext.count + 1)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let disallowedControls = CharacterSet.controlCharacters.union(.newlines)
        guard !rawTrimmed.isEmpty,
              rawTrimmed != ".",
              rawTrimmed != "..",
              !rawTrimmed.hasPrefix("."),
              rawTrimmed.unicodeScalars.allSatisfy({ !disallowedControls.contains($0) }) else {
            ToastCenter.shared.show(String(localized: "文件名无效"))
            return
        }
        let cleaned = Self.sanitizeRenameBase(rawTrimmed, fileExtension: ext)
        guard !cleaned.isEmpty, cleaned != ".", cleaned != "..", !cleaned.hasPrefix(".") else {
            ToastCenter.shared.show(String(localized: "文件名无效"))
            return
        }

        let directory = entry.fileURL.deletingLastPathComponent()
        let newURL = ext.isEmpty
            ? directory.appendingPathComponent(cleaned)
            : directory.appendingPathComponent(cleaned).appendingPathExtension(ext)
        if newURL.standardizedFileURL == entry.fileURL.standardizedFileURL { return }

        let oldCached = cacheByPath[entry.relativePath]
        let oldURL = entry.fileURL
        let oldRelativePath = entry.relativePath
        let oldID = entry.id
        let entryTitle = entry.track.name
        let entryArtist = entry.track.artistNames
        let entryAlbum = entry.track.album.name
        let entryByteCount = entry.byteCount
        let entryModifiedAt = entry.modifiedAt
        let entryDurationMS = entry.track.durationMS

        busyTrackIDs.insert(trackID)
        Task { @MainActor [weak self] in
            defer { self?.busyTrackIDs.remove(trackID) }

            enum RenameResult: Sendable {
                case alreadyExists
                case failed(String)
                case success(CachedIndexEntry, URL)
            }

            let result = await Task.detached(priority: .userInitiated) { () -> RenameResult in
                let fm = FileManager.default
                guard !fm.fileExists(atPath: newURL.path) else {
                    return .alreadyExists
                }
                do {
                    try fm.moveItem(at: oldURL, to: newURL)
                } catch {
                    return .failed(error.localizedDescription)
                }

                // Keep sidecar `.lrc` and same-basename cover images aligned with the renamed audio file.
                let oldBase = oldURL.deletingPathExtension()
                let newBase = newURL.deletingPathExtension()
                for sideExt in ["lrc"] + Self.imageExtensions {
                    let oldSide = oldBase.appendingPathExtension(sideExt)
                    let newSide = newBase.appendingPathExtension(sideExt)
                    if fm.fileExists(atPath: oldSide.path), !fm.fileExists(atPath: newSide.path) {
                        try? fm.moveItem(at: oldSide, to: newSide)
                    }
                }

                let root = Self.scanRootDirectory ?? newURL.deletingLastPathComponent()
                let newRelativePath = Self.relativePath(of: newURL, under: root.standardizedFileURL.path)
                let newID = Self.stableLocalID(for: newRelativePath)

                var newCoverFileName = oldCached?.coverFileName
                if let oldCover = oldCached?.coverFileName {
                    let targetCover = "local-\(abs(newID)).jpg"
                    let oldCoverURL = Self.coversDirectory.appendingPathComponent(oldCover)
                    let newCoverURL = Self.coversDirectory.appendingPathComponent(targetCover)
                    if oldCover != targetCover, fm.fileExists(atPath: oldCoverURL.path) {
                        try? fm.removeItem(at: newCoverURL)
                        if (try? fm.moveItem(at: oldCoverURL, to: newCoverURL)) != nil {
                            newCoverFileName = targetCover
                        }
                    }
                }

                let oldParsed = Self.parseFilename(oldBase.lastPathComponent)
                let newParsed = Self.parseFilename(cleaned)
                let usedFilenameAsTitle = (oldCached?.title ?? entryTitle) == oldParsed.title && (oldCached?.album ?? "").isEmpty
                let updatedTitle = usedFilenameAsTitle ? newParsed.title : (oldCached?.title ?? entryTitle)
                let updatedArtist = usedFilenameAsTitle && (oldCached?.artist ?? "").isEmpty ? newParsed.artist : (oldCached?.artist ?? entryArtist)

                let updatedCached = CachedIndexEntry(
                    relativePath: newRelativePath,
                    byteCount: entryByteCount,
                    modifiedAt: floor(entryModifiedAt.timeIntervalSince1970),
                    id: newID,
                    title: updatedTitle,
                    artist: updatedArtist,
                    album: oldCached?.album ?? entryAlbum,
                    durationMS: entryDurationMS,
                    coverFileName: newCoverFileName
                )
                return .success(updatedCached, newURL)
            }.value

            guard let self, !Task.isCancelled, self.entriesByID[oldID]?.fileURL == oldURL else { return }
            switch result {
            case .alreadyExists:
                ToastCenter.shared.show(String(localized: "同名文件已存在"))
            case .failed(let description):
                ToastCenter.shared.show(String(localized: "重命名失败：\(description)"))
            case .success(let updatedCached, let movedURL):
                let applied = await self.applyUpdatedEntry(
                    updatedCached,
                    fileURL: movedURL,
                    modifiedAt: entryModifiedAt,
                    previousID: oldID,
                    previousRelativePath: oldRelativePath,
                    expectedTrackID: oldID,
                    expectedFileURL: oldURL
                )
                guard applied else { return }
                ToastCenter.shared.show(String(localized: "已重命名文件"))
                let renamedID = updatedCached.id
                if let renamedEntry = self.entriesByID[renamedID], self.needsMetadataMatch(renamedEntry) {
                    self.failedMatchTrackIDs.remove(renamedID)
                    Task { @MainActor [weak self] in
                        _ = await self?.performMatchMetadata(
                            for: renamedID,
                            notifySuccess: true,
                            notifyFailure: false,
                            preferFilename: true
                        )
                    }
                }
            }
        }
    }

    private nonisolated static func sanitizeRenameBase(_ raw: String, fileExtension: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters).union(.newlines)
        var cleaned = String(String.UnicodeScalarView(raw.unicodeScalars.map { forbidden.contains($0) ? "_" : $0 }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        let extBytes = fileExtension.isEmpty ? 0 : fileExtension.utf8.count + 1
        let maxBaseBytes = max(1, 200 - extBytes)
        while cleaned.utf8.count > maxBaseBytes { cleaned.removeLast() }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Presents a native alert with a text field so renaming works reliably from any
    /// Menu, contextMenu, popover, or full-screen sheet without SwiftUI alert-host conflicts.
    func presentRenameAlert(for trackID: Int) {
        guard let currentName = entriesByID[trackID]?.fileURL.deletingPathExtension().lastPathComponent else { return }
        #if os(iOS)
        guard let presenter = Self.topViewController() else { return }

        let alert = UIAlertController(
            title: String(localized: "重命名本地文件"),
            message: nil,
            preferredStyle: .alert
        )
        alert.addTextField { field in
            field.text = currentName
            field.placeholder = String(localized: "输入文件名")
            field.clearButtonMode = .whileEditing
            field.returnKeyType = .done
        }
        alert.addAction(UIAlertAction(title: String(localized: "取消"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "保存"), style: .default) { [weak self] _ in
            guard let text = alert.textFields?.first?.text else { return }
            self?.rename(trackID: trackID, to: text)
        })
        presenter.present(alert, animated: true)
        #else
        let alert = NSAlert()
        alert.messageText = String(localized: "重命名本地文件")
        alert.addButton(withTitle: String(localized: "保存"))
        alert.addButton(withTitle: String(localized: "取消"))
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = currentName
        field.placeholderString = String(localized: "输入文件名")
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        if alert.runModal() == .alertFirstButtonReturn {
            rename(trackID: trackID, to: field.stringValue)
        }
        #endif
    }

    #if os(iOS)
    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        let keyWindow = activeScene?.windows.first(where: \.isKeyWindow) ?? activeScene?.windows.first
        var top = keyWindow?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
    #endif

    @discardableResult
    private func applyUpdatedEntry(
        _ cached: CachedIndexEntry,
        fileURL: URL,
        modifiedAt: Date,
        previousID: Int? = nil,
        previousRelativePath: String? = nil,
        expectedTrackID: Int,
        expectedFileURL: URL
    ) async -> Bool {
        let updated = await Task.detached(priority: .utility) {
            Self.makeEntry(from: cached, fileURL: fileURL, modifiedAt: modifiedAt)
        }.value
        guard !Task.isCancelled, entriesByID[expectedTrackID]?.fileURL == expectedFileURL else {
            return false
        }
        if let previousRelativePath, previousRelativePath != cached.relativePath {
            cacheByPath.removeValue(forKey: previousRelativePath)
        }
        if let previousID, previousID != updated.id {
            failedMatchTrackIDs.remove(previousID)
            entriesByID.removeValue(forKey: previousID)
            entries.removeAll { $0.id == previousID }
        }
        cacheByPath[cached.relativePath] = cached
        entriesByID[updated.id] = updated
        if let idx = entries.firstIndex(where: { $0.id == updated.id }) {
            entries[idx] = updated
        } else {
            entries.insert(updated, at: 0)
        }
        saveCacheAsync(cacheByPath)
        DownloadManager.shared.notifyLocalImportedMusicChanged()
        PlayerService.shared.refreshLocalImportedTrack(updated.track, previousID: previousID)
        return true
    }

    private nonisolated static func relativePath(of url: URL, under rootPath: String) -> String {
        let standardized = url.standardizedFileURL.path
        return standardized.hasPrefix(rootPath + "/")
            ? String(standardized.dropFirst(rootPath.count + 1))
            : url.lastPathComponent
    }

    private nonisolated static func sortEntries(_ entries: inout [Entry]) {
        entries.sort { lhs, rhs in
            if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt > rhs.modifiedAt }
            return lhs.track.name.localizedStandardCompare(rhs.track.name) == .orderedAscending
        }
    }

    private nonisolated static func fileStats(at url: URL, fallbackSize: Int64, fallbackDate: Date) -> (Int64, Date) {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = values?.fileSize.map(Int64.init) ?? fallbackSize
        let date = values?.contentModificationDate ?? fallbackDate
        return (size, date)
    }

    private nonisolated static func saveCover(_ artworkData: Data?, for id: Int, replacing oldFileName: String? = nil) -> String? {
        guard let artworkData, !artworkData.isEmpty else { return nil }
        let stamp = Int(Date().timeIntervalSince1970)
        let fileName = "local-\(abs(id))-\(stamp).jpg"
        let dest = coversDirectory.appendingPathComponent(fileName)
        do {
            try FileManager.default.createDirectory(at: coversDirectory, withIntermediateDirectories: true)
            try artworkData.write(to: dest, options: .atomic)
            if let oldFileName, oldFileName != fileName {
                try? FileManager.default.removeItem(at: coversDirectory.appendingPathComponent(oldFileName))
            }
            return fileName
        } catch {
            log.error("Failed to save matched local cover: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private static func searchBestMatch(
        title: String,
        artist: String,
        durationMS: Int,
        currentProvider: MusicProvider,
        fallbackProviders: [MusicProvider]
    ) async -> Track? {
        let primaryQuery = artist.isEmpty ? title : "\(title) \(artist)"
        var candidates: [Track] = (try? await MusicLibrary.search(primaryQuery, type: .songs, limit: 10).songs) ?? []
        if candidates.isEmpty, !artist.isEmpty {
            candidates = (try? await MusicLibrary.search(title, type: .songs, limit: 10).songs) ?? []
        }
        if let hit = bestMatch(title: title, artist: artist, durationMS: durationMS, candidates: candidates) {
            return hit
        }

        for provider in fallbackProviders.prefix(3) where provider != currentProvider {
            guard !Task.isCancelled else { return nil }
            guard let searcher = PlatformRegistry.platform(for: provider) as? any PlatformSearching else { continue }
            var providerCandidates = (try? await searcher.search(primaryQuery, kind: .songs, limit: 10, offset: 0).songs) ?? []
            if providerCandidates.isEmpty, !artist.isEmpty {
                providerCandidates = (try? await searcher.search(title, kind: .songs, limit: 10, offset: 0).songs) ?? []
            }
            if let hit = bestMatch(title: title, artist: artist, durationMS: durationMS, candidates: providerCandidates) {
                return hit
            }
        }
        return nil
    }

    private nonisolated static func bestMatch(
        title: String,
        artist: String,
        durationMS: Int,
        candidates: [Track]
    ) -> Track? {
        guard !candidates.isEmpty else { return nil }
        let normTitle = normalizeQuery(title)
        let normArtist = normalizeQuery(artist)
        var best: (track: Track, score: Int)?

        for candidate in candidates {
            var score = 0
            let cTitle = normalizeQuery(candidate.name)
            let cArtist = normalizeQuery(candidate.artistNames)

            if !normTitle.isEmpty {
                if cTitle == normTitle {
                    score += 60
                } else if cTitle.contains(normTitle) || normTitle.contains(cTitle) {
                    score += 35
                }
            }
            if !normArtist.isEmpty {
                if cArtist == normArtist || cArtist.contains(normArtist) || normArtist.contains(cArtist) {
                    score += 30
                } else {
                    score -= 10
                }
            }
            if durationMS > 0, candidate.durationMS > 0 {
                let diffMS = abs(durationMS - candidate.durationMS)
                if diffMS <= 3_000 {
                    score += 25
                } else if diffMS <= 8_000 {
                    score += 12
                } else if diffMS > 20_000 {
                    score -= 15
                }
            }
            if best == nil || score > best!.score {
                best = (candidate, score)
            }
        }

        guard let best, best.score >= 35 else { return nil }
        return best.track
    }

    private nonisolated static func normalizeQuery(_ raw: String) -> String {
        var text = raw.lowercased()
            .replacingOccurrences(of: #"[\(\（\[【].*?[\)\）\]】]"#, with: "", options: .regularExpression)
        text = text.components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
        return text
    }

    // MARK: - Background scanning

    private struct ScanResult: Sendable {
        let entries: [Entry]
        let cache: [String: CachedIndexEntry]
        let cacheChanged: Bool
    }

    private nonisolated static func performScan(
        documents: URL,
        excluding managedPaths: Set<String>,
        cache: [String: CachedIndexEntry]
    ) async -> ScanResult {
        let fm = FileManager.default
        let root = documents.standardizedFileURL
        let rootPath = root.path
        let keys: [URLResourceKey] = [.isRegularFileKey, .isHiddenKey, .fileSizeKey, .contentModificationDateKey]
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return ScanResult(entries: [], cache: cache, cacheChanged: false)
        }

        var discovered: [(url: URL, relativePath: String, size: Int64, modifiedAt: Date)] = []
        while let item = enumerator.nextObject() as? URL {
            let ext = item.pathExtension.lowercased()
            guard audioExtensions.contains(ext) else { continue }
            guard let values = try? item.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true,
                  values.isHidden != true else { continue }
            let standardized = item.standardizedFileURL.path
            guard !managedPaths.contains(standardized) else { continue }
            let rel = relativePath(of: item, under: rootPath)
            let size = Int64(values.fileSize ?? 0)
            let modifiedAt = values.contentModificationDate ?? .distantPast
            discovered.append((item, rel, size, modifiedAt))
        }

        var nextCache: [String: CachedIndexEntry] = [:]
        var cacheChanged = false
        var entries: [Entry] = []

        for file in discovered {
            let modStamp = floor(file.modifiedAt.timeIntervalSince1970)
            if let cached = cache[file.relativePath],
               cached.byteCount == file.size,
               cached.modifiedAt == modStamp {
                nextCache[file.relativePath] = cached
                entries.append(makeEntry(from: cached, fileURL: file.url, modifiedAt: file.modifiedAt))
                continue
            }

            let id = stableLocalID(for: file.relativePath)
            let meta = await readMetadata(for: file.url, id: id, replacingCover: cache[file.relativePath]?.coverFileName)
            let cached = CachedIndexEntry(
                relativePath: file.relativePath,
                byteCount: file.size,
                modifiedAt: modStamp,
                id: id,
                title: meta.title,
                artist: meta.artist,
                album: meta.album,
                durationMS: meta.durationMS,
                coverFileName: meta.coverFileName
            )
            nextCache[file.relativePath] = cached
            cacheChanged = true
            entries.append(makeEntry(from: cached, fileURL: file.url, modifiedAt: file.modifiedAt))
        }

        let activeCovers = Set(nextCache.values.compactMap(\.coverFileName))
        for (path, old) in cache where nextCache[path] == nil {
            cacheChanged = true
            if let cover = old.coverFileName, !activeCovers.contains(cover) {
                try? fm.removeItem(at: coversDirectory.appendingPathComponent(cover))
            }
        }

        sortEntries(&entries)
        return ScanResult(entries: entries, cache: nextCache, cacheChanged: cacheChanged)
    }

    private nonisolated static func makeEntry(
        from cached: CachedIndexEntry,
        fileURL: URL,
        modifiedAt: Date,
        probeSidecarCover: Bool = true
    ) -> Entry {
        let coverURL: String? = {
            if let coverFileName = cached.coverFileName {
                let url = coversDirectory.appendingPathComponent(coverFileName)
                if !probeSidecarCover || FileManager.default.fileExists(atPath: url.path) {
                    return url.absoluteString
                }
            }
            guard probeSidecarCover else { return nil }
            return sidecarCoverURL(for: fileURL)?.absoluteString
        }()
        let artists: [ArtistRef] = cached.artist.isEmpty
            ? []
            : [ArtistRef(id: 0, name: cached.artist)]
        let album = AlbumRef(id: 0, name: cached.album, picUrl: coverURL)
        let track = Track(
            localID: cached.id,
            name: cached.title,
            artists: artists,
            album: album,
            durationMS: cached.durationMS
        )
        return Entry(
            track: track,
            fileURL: fileURL,
            relativePath: cached.relativePath,
            byteCount: cached.byteCount,
            modifiedAt: modifiedAt
        )
    }

    // MARK: - Tag & sidecar readers

    private struct ExtractedMeta {
        let title: String
        let artist: String
        let album: String
        let durationMS: Int
        let coverFileName: String?
    }

    private nonisolated static func readMetadata(for url: URL, id: Int, replacingCover oldCover: String? = nil) async -> ExtractedMeta {
        let asset = AVURLAsset(url: url)
        var title = ""
        var artist = ""
        var album = ""
        var artworkData: Data?

        if let items = try? await asset.load(.commonMetadata) {
            for item in items {
                switch item.commonKey {
                case .commonKeyTitle:
                    if title.isEmpty, let v = try? await item.load(.stringValue) {
                        title = v.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                case .commonKeyArtist:
                    if artist.isEmpty, let v = try? await item.load(.stringValue) {
                        artist = v.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                case .commonKeyAlbumName:
                    if album.isEmpty, let v = try? await item.load(.stringValue) {
                        album = v.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                case .commonKeyArtwork:
                    if artworkData == nil {
                        artworkData = try? await item.load(.dataValue)
                    }
                default:
                    break
                }
            }
        }

        var durationSeconds: Double = 0
        if let cm = try? await asset.load(.duration) {
            let sec = CMTimeGetSeconds(cm)
            if sec.isFinite && sec > 0 {
                durationSeconds = sec
            }
        }

        // Fallback to clean filename parsing when embedded title tag is missing.
        if title.isEmpty {
            let parsed = parseFilename(url.deletingPathExtension().lastPathComponent)
            title = parsed.title
            if artist.isEmpty { artist = parsed.artist }
        }

        let coverFileName = saveCover(artworkData, for: id, replacing: oldCover)

        return ExtractedMeta(
            title: title,
            artist: artist,
            album: album,
            durationMS: Int(durationSeconds * 1000),
            coverFileName: coverFileName
        )
    }

    /// Parses common local naming conventions like `01. Artist - Title`, `Artist - Title`,
    /// `Artist-Title`, `Artist–Title`, `Artist—Title`, or `Artist_Title`.
    private nonisolated static func parseFilename(_ raw: String) -> (title: String, artist: String) {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip leading track numbers such as "01. ", "01 - ", "01_", "01 "
        if let range = cleaned.range(of: #"^\d{1,3}\s*[\.\-_]\s*"#, options: .regularExpression) {
            cleaned.removeSubrange(range)
        }
        // Prefer spaced dash separators first so hyphenated titles stay intact.
        for separator in [" - ", " – ", " — "] {
            let parts = cleaned.components(separatedBy: separator)
            if parts.count >= 2 {
                let lhs = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
                let rhs = parts.dropFirst().joined(separator: separator).trimmingCharacters(in: .whitespacesAndNewlines)
                if !lhs.isEmpty && !rhs.isEmpty {
                    return (title: rhs, artist: lhs)
                }
            }
        }
        // Fallback to unspaced separators (e.g. "周杰伦-晴天", "周杰伦_晴天").
        for separator in ["-", "–", "—", "_"] {
            let parts = cleaned.components(separatedBy: separator)
            if parts.count >= 2 {
                let lhs = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
                let rhs = parts.dropFirst().joined(separator: separator).trimmingCharacters(in: .whitespacesAndNewlines)
                if !lhs.isEmpty && !rhs.isEmpty {
                    return (title: rhs, artist: lhs)
                }
            }
        }
        return (title: cleaned.isEmpty ? raw : cleaned, artist: "")
    }

    private nonisolated static func sidecarCoverURL(for audioURL: URL) -> URL? {
        let fm = FileManager.default
        let base = audioURL.deletingPathExtension()
        for ext in imageExtensions {
            let candidate = base.appendingPathExtension(ext)
            if fm.fileExists(atPath: candidate.path) { return candidate }
        }
        let folder = audioURL.deletingLastPathComponent()
        for name in folderCoverNames {
            for ext in imageExtensions {
                let candidate = folder.appendingPathComponent("\(name).\(ext)")
                if fm.fileExists(atPath: candidate.path) { return candidate }
            }
        }
        return nil
    }

    private nonisolated static func readLocalLyrics(for audioURL: URL) -> String? {
        let lrcURL = audioURL.deletingPathExtension().appendingPathExtension("lrc")
        if let data = try? Data(contentsOf: lrcURL),
           let text = decodeLyricsText(data),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        return nil
    }

    private nonisolated static func decodeLyricsText(_ data: Data) -> String? {
        if let utf8 = String(data: data, encoding: .utf8) { return utf8 }
        if let utf16 = String(data: data, encoding: .utf16) { return utf16 }
        let gb18030 = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        return String(data: data, encoding: String.Encoding(rawValue: gb18030))
    }

    /// Deterministic negative Int ID (FNV-1a 64-bit) so imported tracks never collide with online IDs.
    private nonisolated static func stableLocalID(for relativePath: String) -> Int {
        var hash: UInt64 = 14695981039346656037
        for byte in relativePath.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        let positive = Int(hash & 0x3FFF_FFFF) + 100_000_000
        return -positive
    }

    // MARK: - Index persistence

    private nonisolated static func loadCache() -> [String: CachedIndexEntry] {
        guard let data = try? Data(contentsOf: indexFile),
              let list = try? JSONDecoder().decode([CachedIndexEntry].self, from: data) else {
            return [:]
        }
        return Dictionary(list.map { ($0.relativePath, $0) }, uniquingKeysWith: { first, _ in first })
    }

    @discardableResult
    private func enqueueDiskWork(
        priority: TaskPriority = .utility,
        _ operation: @escaping @Sendable () -> Void
    ) -> Task<Void, Never> {
        let previous = diskTask
        let task = Task.detached(priority: priority) {
            await previous?.value
            operation()
        }
        diskTask = task
        return task
    }

    private func saveCacheAsync(_ cache: [String: CachedIndexEntry]) {
        enqueueDiskWork {
            Self.saveCache(cache)
        }
    }

    private nonisolated static func saveCache(_ cache: [String: CachedIndexEntry]) {
        if cache.isEmpty {
            try? FileManager.default.removeItem(at: indexFile)
            return
        }
        do {
            try FileManager.default.createDirectory(at: CodaPaths.applicationSupport, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(Array(cache.values))
            try data.write(to: indexFile, options: .atomic)
        } catch {
            log.error("Failed to save local import index: \(error.localizedDescription, privacy: .public)")
        }
    }
}

/// Shared menu items for locally imported audio files in track rows and Now Playing.
struct LocalImportedTrackMenuItems: View {
    let track: Track
    @ObservedObject private var local = LocalImportedMusic.shared

    var body: some View {
        let isBusy = local.busyTrackIDs.contains(track.id)
        Button {
            local.matchMetadata(for: track.id)
        } label: {
            Label(isBusy ? String(localized: "正在处理…") : String(localized: "匹配媒体信息"),
                  systemImage: "wand.and.stars")
        }
        .disabled(isBusy)

        Button {
            local.stripMetadata(for: track.id)
        } label: {
            Label("移除媒体信息", systemImage: "tag.slash")
        }
        .disabled(isBusy)

        Button {
            local.presentRenameAlert(for: track.id)
        } label: {
            Label("重命名文件", systemImage: "pencil")
        }
        .disabled(isBusy)

        Button(role: .destructive) {
            Task {
                let removed = await DownloadManager.shared.deleteLocalAudio(trackIDs: [track.id])
                ToastCenter.shared.show(removed ? String(localized: "已移除本地文件") : String(localized: "移除文件失败"))
            }
        } label: {
            Label("移除文件", systemImage: "trash")
        }
        .disabled(isBusy)
    }
}

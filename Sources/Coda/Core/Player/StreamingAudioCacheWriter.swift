import Foundation

@MainActor
final class StreamingAudioCacheWriter {
    private final class WeakWriterBox: @unchecked Sendable {
        weak var writer: StreamingAudioCacheWriter?
    }

    private nonisolated let file: StreamingAudioCacheFile
    private let url: URL
    private let onFailed: (@MainActor @Sendable () -> Void)?
    private var retainedLeaseID: UUID?
    private var fillTask: Task<Void, Never>?
    private var fillRetryCount = 0
    private var rangeRequestsUnsupported = false
    private var cancelled = false
    /// Populated once the streaming cache finishes committing to its final local file URL.
    private(set) var completedFileURL: URL?

    private init(file: StreamingAudioCacheFile, url: URL, onFailed: (@MainActor @Sendable () -> Void)?) {
        self.file = file
        self.url = url
        self.onFailed = onFailed
    }

    static func make(url: URL, track: Track, requestedQuality: String, servedQuality: String?,
                     source: AudioCacheSource, servedBitrate: Int? = nil,
                     origin: AudioCacheOrigin = AudioCacheOrigin(),
                     onProgress: (@MainActor @Sendable (Double) -> Void)? = nil,
                     onCompleted: (@MainActor @Sendable () -> Void)? = nil,
                     onFailed: (@MainActor @Sendable () -> Void)? = nil) async -> StreamingAudioCacheWriter? {
        let cache = AudioCache.shared
        let limit = await SettingsManager.shared.effectiveAudioCacheSizeMB()
        guard SettingsManager.shared.enableAudioCache, limit > 0 else { return nil }
        do {
            // The response MIME type supplies an extension for opaque CDN URLs.
            let ext = CachingAudioResourceLoader.fileExtension(for: url, contentType: nil) ?? "audio"
            let session = try await cache.beginWrite(trackID: track.id, requestedQuality: requestedQuality,
                servedQuality: servedQuality, source: source, servedBitrate: servedBitrate,
                origin: origin, fileExtension: ext, maximumSizeMB: limit)
            let box = WeakWriterBox()
            do {
                let file = try StreamingAudioCacheFile(
                    fileURL: session.partialFileURL,
                    maximumBytes: Int64(limit) * 1_000_000,
                    onProgress: onProgress.map { callback in
                        { fraction in
                            Task { @MainActor in callback(fraction) }
                        }
                    },
                    inactivityTimeout: 6,
                    onStalled: {
                        Task { @MainActor in
                            box.writer?.fillMissingRangesIfNeeded()
                        }
                    }
                ) { result in
                    Task { @MainActor in
                        do {
                            let completed = try result.get()
                            guard SettingsManager.shared.enableAudioCache else {
                                try? await cache.discard(session)
                                return
                            }
                            let ext = fileExtension(url: url, contentType: completed.contentType,
                                                    partialFileURL: session.partialFileURL)
                            switch try await cache.commitAndRetain(session, byteCount: completed.byteCount,
                                contentType: completed.contentType, fileExtension: ext) {
                            case .retained(let entry, let lease):
                                if let writer = box.writer, !writer.cancelled {
                                    writer.fillTask?.cancel()
                                    writer.fillTask = nil
                                    writer.retainedLeaseID = lease
                                    writer.completedFileURL = entry.fileURL
                                    writer.file.attachCommittedFile(url: entry.fileURL, totalLength: completed.byteCount)
                                } else {
                                    try? await cache.release(lease)
                                }
                                await DownloadManager.shared.refreshCachedTracks()
                                onCompleted?()
                                await QueuePrefetcher.keepPlaybackData(track: track)
                            case .deferredDiscard, .rejectedForCurrentLimit:
                                try? await cache.discard(session)
                                if box.writer?.cancelled != true {
                                    onFailed?()
                                }
                            }
                        } catch {
                            try? await cache.discard(session)
                            if box.writer?.cancelled != true {
                                onFailed?()
                            }
                        }
                    }
                }
                let writer = StreamingAudioCacheWriter(file: file, url: url, onFailed: onFailed)
                box.writer = writer
                return writer
            } catch {
                try? await cache.discard(session)
                return nil
            }
        } catch {
            return nil
        }
    }

    private static func fileExtension(url: URL, contentType: String?, partialFileURL: URL) -> String {
        if CachingAudioResourceLoader.resourceContentType(for: url.pathExtension) != nil {
            return url.pathExtension.lowercased()
        }
        if let fromContentType = CachingAudioResourceLoader.fileExtension(
            for: URL(fileURLWithPath: "/audio"), contentType: contentType) {
            return fromContentType
        }
        if let header = try? WholeFileDownload.audioHeader(of: partialFileURL),
           let sniffed = WholeFileDownload.fileExtension(header: header) {
            return sniffed
        }
        return "audio"
    }

    nonisolated func receive(_ chunk: HTTPAudioDataChunk) { file.receive(chunk) }
    nonisolated func readCached(from offset: Int64, maxLength: Int) -> CachedAudioSlice? {
        file.readCached(from: offset, maxLength: maxLength)
    }

    /// Backfills any missing byte ranges (e.g. when a large lossless/master
    /// stream stalls near the end, retries into local cache playback, or has
    /// gaps from seeks / MP4 atom skips) so the cache finalizes cleanly.
    func fillMissingRangesIfNeeded() {
        guard !cancelled, completedFileURL == nil, fillTask == nil, !rangeRequestsUnsupported else { return }
        guard file.missingRangesSnapshot() != nil else { return }
        let targetURL = url
        let file = self.file
        fillTask = Task { [weak self] in
            var shouldRetry = false
            defer {
                if let self {
                    self.fillTask = nil
                    if shouldRetry, !self.cancelled, !self.rangeRequestsUnsupported,
                       self.completedFileURL == nil, self.fillRetryCount < 3 {
                        self.fillRetryCount += 1
                        let attempt = self.fillRetryCount
                        Task { @MainActor [weak self] in
                            try? await Task.sleep(nanoseconds: UInt64(attempt * 2) * 1_000_000_000)
                            self?.fillMissingRangesIfNeeded()
                        }
                    }
                }
            }
            let chunkSize: Int64 = 2 * 1024 * 1024
            do {
                while let snapshot = file.missingRangesSnapshot(), let missing = snapshot.ranges.first {
                    try Task.checkCancellation()
                    let cursor = missing.lowerBound
                    let end = min(cursor + chunkSize, missing.upperBound)
                    var request = URLRequest(url: targetURL, timeoutInterval: 30)
                    request.cachePolicy = .reloadIgnoringLocalCacheData
                    request.setValue("bytes=\(cursor)-\(end - 1)", forHTTPHeaderField: "Range")
                    request.setValue("*/*", forHTTPHeaderField: "Accept")
                    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                    let (data, response) = try await URLSession.shared.data(for: request)
                    try Task.checkCancellation()
                    guard let http = response as? HTTPURLResponse else {
                        throw URLError(.badServerResponse)
                    }
                    if [405, 416, 501].contains(http.statusCode) {
                        self?.rangeRequestsUnsupported = true
                        return
                    }
                    let validator = http.value(forHTTPHeaderField: "ETag")
                        ?? http.value(forHTTPHeaderField: "Last-Modified")
                        ?? snapshot.validator
                    if http.statusCode == 206 {
                        guard !data.isEmpty,
                              let range = Self.parseContentRange(http.value(forHTTPHeaderField: "Content-Range")),
                              range.total == snapshot.totalLength,
                              range.start == cursor,
                              range.last >= range.start,
                              range.last < snapshot.totalLength,
                              Int64(data.count) == range.last - range.start + 1 else {
                            throw URLError(.badServerResponse)
                        }
                        file.receive(HTTPAudioDataChunk(
                            data: data,
                            offset: cursor,
                            totalLength: snapshot.totalLength,
                            contentType: snapshot.contentType,
                            validator: validator
                        ))
                        self?.fillRetryCount = 0
                    } else if http.statusCode == 200, cursor == 0, Int64(data.count) == snapshot.totalLength {
                        file.receive(HTTPAudioDataChunk(
                            data: data,
                            offset: 0,
                            totalLength: snapshot.totalLength,
                            contentType: snapshot.contentType,
                            validator: validator
                        ))
                        self?.fillRetryCount = 0
                        return
                    } else if http.statusCode == 200 {
                        // Server ignored the Range header for a non-zero offset.
                        self?.rangeRequestsUnsupported = true
                        return
                    } else {
                        throw URLError(.badServerResponse)
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                PlaybackDiagnostics.note("cache fill failed \(error.localizedDescription)")
                shouldRetry = true
            }
        }
    }

    private static func parseContentRange(_ header: String?) -> (start: Int64, last: Int64, total: Int64)? {
        guard let header, header.lowercased().hasPrefix("bytes ") else { return nil }
        let parts = header.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let total = Int64(parts[1]), total > 0 else { return nil }
        let bounds = parts[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, let start = Int64(bounds[0]), let last = Int64(bounds[1]) else { return nil }
        return (start, last, total)
    }

    func cancel() {
        cancelled = true
        fillTask?.cancel()
        fillTask = nil
        file.cancel()
        if let lease = retainedLeaseID {
            retainedLeaseID = nil
            Task { try? await AudioCache.shared.release(lease) }
        }
    }
    deinit {
        fillTask?.cancel()
        file.cancel()
        if let lease = retainedLeaseID {
            Task { try? await AudioCache.shared.release(lease) }
        }
    }
}

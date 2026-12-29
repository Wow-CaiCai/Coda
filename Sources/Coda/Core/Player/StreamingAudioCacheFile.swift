import Foundation

public struct CachedAudioSlice: Sendable {
    public let data: Data
    public let totalLength: Int64
}

/// Receives only bytes already fetched for playback. Disk work stays off both
/// the decoder and the audio render thread. Offsets refer to the original file,
/// including the MP4 atoms before the streaming parser rearranges them.
final class StreamingAudioCacheFile: @unchecked Sendable {
    struct Completed: Sendable {
        let byteCount: Int64
        let contentType: String?
    }

    struct MissingRangesSnapshot: Sendable {
        let ranges: [Range<Int64>]
        let totalLength: Int64
        let contentType: String?
        let validator: String?
    }

    private let queue = DispatchQueue(label: "coda.streaming-cache.write", qos: .userInitiated)
    private var handle: FileHandle?
    private var currentWriteOffset: Int64 = -1
    private var committedReadHandle: FileHandle?
    private var committedTotalLength: Int64?
    private let maximumBytes: Int64
    private let onProgress: (@Sendable (Double) -> Void)?
    private let inactivityTimeout: TimeInterval
    private let onStalled: (@Sendable () -> Void)?
    private var stallTimer: DispatchSourceTimer?
    private var completion: (@Sendable (Result<Completed, Error>) -> Void)?
    private var ranges = ByteRangePlanner()
    private var totalLength: Int64?
    private var validator: String?
    private var contentType: String?
    private var lastReportedFraction: Double = -1
    private var finished = false
    private var closed = false

    init(fileURL: URL, maximumBytes: Int64,
         onProgress: (@Sendable (Double) -> Void)? = nil,
         inactivityTimeout: TimeInterval = 0,
         onStalled: (@Sendable () -> Void)? = nil,
         completion: @escaping @Sendable (Result<Completed, Error>) -> Void) throws {
        handle = try FileHandle(forUpdating: fileURL)
        self.maximumBytes = maximumBytes
        self.onProgress = onProgress
        self.inactivityTimeout = inactivityTimeout
        self.onStalled = onStalled
        self.completion = completion
    }

    deinit {
        stallTimer?.cancel()
    }

    func receive(_ chunk: HTTPAudioDataChunk) {
        queue.async { self.write(chunk) }
    }

    /// Reads already-cached bytes starting at `offset` without touching the network.
    func readCached(from offset: Int64, maxLength: Int) -> CachedAudioSlice? {
        guard offset >= 0, maxLength > 0 else { return nil }
        return queue.sync {
            guard !closed else { return nil }
            if let readHandle = committedReadHandle, let total = committedTotalLength {
                guard offset < total else { return nil }
                let count = Int(min(Int64(maxLength), total - offset))
                guard count > 0 else { return nil }
                do {
                    try readHandle.seek(toOffset: UInt64(offset))
                    guard let data = try readHandle.read(upToCount: count), !data.isEmpty else { return nil }
                    return CachedAudioSlice(data: data, totalLength: total)
                } catch {
                    return nil
                }
            }
            guard !finished, let handle, let totalLength,
                  let range = ranges.cachedRange(containing: offset),
                  offset < range.upperBound else { return nil }
            let count = Int(min(Int64(maxLength), range.upperBound - offset))
            guard count > 0 else { return nil }
            do {
                try handle.seek(toOffset: UInt64(offset))
                guard let data = try handle.read(upToCount: count), !data.isEmpty else {
                    currentWriteOffset = -1
                    return nil
                }
                currentWriteOffset = offset + Int64(data.count)
                return CachedAudioSlice(data: data, totalLength: totalLength)
            } catch {
                currentWriteOffset = -1
                return nil
            }
        }
    }

    /// Keeps serving local reads from the promoted cache file after streaming completes.
    func attachCommittedFile(url: URL, totalLength: Int64) {
        queue.async {
            guard !self.closed else { return }
            self.committedReadHandle = try? FileHandle(forReadingFrom: url)
            self.committedTotalLength = totalLength
        }
    }

    func missingRangesSnapshot() -> MissingRangesSnapshot? {
        queue.sync {
            guard !closed, !finished, let totalLength, totalLength > 0 else { return nil }
            let missing = ranges.missingRanges(in: 0..<totalLength)
            guard !missing.isEmpty else { return nil }
            return MissingRangesSnapshot(
                ranges: missing,
                totalLength: totalLength,
                contentType: contentType,
                validator: validator
            )
        }
    }

    /// Missing byte ranges strictly before the current active stream position
    /// (for example, the prefix skipped by an initial seek on a mid-song quality
    /// switch), so backfill can run immediately without duplicating the live tail.
    func leadingMissingRangesSnapshot() -> MissingRangesSnapshot? {
        queue.sync {
            guard !closed, !finished, let totalLength, totalLength > 0 else { return nil }
            let missing = ranges.leadingMissingRanges()
            guard !missing.isEmpty else { return nil }
            return MissingRangesSnapshot(
                ranges: missing,
                totalLength: totalLength,
                contentType: contentType,
                validator: validator
            )
        }
    }

    func missingRangesSnapshotAsync() async -> MissingRangesSnapshot? {
        await withCheckedContinuation { continuation in
            queue.async {
                guard !self.closed, !self.finished, let totalLength = self.totalLength, totalLength > 0 else {
                    continuation.resume(returning: nil)
                    return
                }
                let missing = self.ranges.missingRanges(in: 0..<totalLength)
                guard !missing.isEmpty else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: MissingRangesSnapshot(
                    ranges: missing,
                    totalLength: totalLength,
                    contentType: self.contentType,
                    validator: self.validator
                ))
            }
        }
    }

    func leadingMissingRangesSnapshotAsync() async -> MissingRangesSnapshot? {
        await withCheckedContinuation { continuation in
            queue.async {
                guard !self.closed, !self.finished, let totalLength = self.totalLength, totalLength > 0 else {
                    continuation.resume(returning: nil)
                    return
                }
                let missing = self.ranges.leadingMissingRanges()
                guard !missing.isEmpty else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: MissingRangesSnapshot(
                    ranges: missing,
                    totalLength: totalLength,
                    contentType: self.contentType,
                    validator: self.validator
                ))
            }
        }
    }

    func cancel() {
        queue.async {
            self.closed = true
            try? self.committedReadHandle?.close()
            self.committedReadHandle = nil
            self.finish(.failure(CancellationError()))
        }
    }

    private func write(_ chunk: HTTPAudioDataChunk) {
        guard !finished else { return }
        guard chunk.totalLength > 0, chunk.totalLength <= maximumBytes,
              chunk.offset >= 0, chunk.offset <= chunk.totalLength,
              !chunk.data.isEmpty, Int64(chunk.data.count) <= chunk.totalLength - chunk.offset,
              chunk.contentType?.hasPrefix("text/") != true,
              chunk.contentType != "application/json" else {
            finish(.failure(URLError(.cannotDecodeContentData)))
            return
        }
        if let totalLength {
            guard totalLength == chunk.totalLength else {
                finish(.failure(URLError(.resourceUnavailable)))
                return
            }
            if let existing = validator, let incoming = chunk.validator, existing != incoming {
                finish(.failure(URLError(.resourceUnavailable)))
                return
            }
            if validator == nil { validator = chunk.validator }
        } else {
            totalLength = chunk.totalLength
            validator = chunk.validator
            contentType = chunk.contentType
        }
        do {
            guard let handle else { return }
            if currentWriteOffset != chunk.offset {
                try handle.seek(toOffset: UInt64(chunk.offset))
            }
            try handle.write(contentsOf: chunk.data)
            currentWriteOffset = chunk.offset + Int64(chunk.data.count)
            ranges.recordCached(chunk.offset..<(chunk.offset + Int64(chunk.data.count)))
            if let onProgress, chunk.totalLength > 0 {
                let fraction = min(1.0, max(0.0, Double(ranges.cachedByteCount) / Double(chunk.totalLength)))
                if fraction - lastReportedFraction >= 0.01 || fraction >= 1.0 {
                    lastReportedFraction = fraction
                    onProgress(fraction)
                }
            }
            if ranges.isComplete(contentLength: chunk.totalLength) {
                try handle.synchronize()
                finish(.success(Completed(byteCount: chunk.totalLength, contentType: contentType)))
            } else {
                armStallTimerIfNeeded()
            }
        } catch {
            finish(.failure(error))
        }
    }

    private func armStallTimerIfNeeded() {
        guard inactivityTimeout > 0, onStalled != nil, !finished, !closed else { return }
        let timer: DispatchSourceTimer
        if let existing = stallTimer {
            timer = existing
        } else {
            timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in
                self?.handleStallTimerFired()
            }
            stallTimer = timer
            timer.resume()
        }
        timer.schedule(deadline: .now() + inactivityTimeout, repeating: .never, leeway: .milliseconds(500))
    }

    private func handleStallTimerFired() {
        guard !closed, !finished, let totalLength, totalLength > 0,
              !ranges.isComplete(contentLength: totalLength) else {
            cancelStallTimer()
            return
        }
        onStalled?()
    }

    private func cancelStallTimer() {
        stallTimer?.cancel()
        stallTimer = nil
    }

    private func finish(_ result: Result<Completed, Error>) {
        guard !finished else { return }
        finished = true
        cancelStallTimer()
        try? handle?.close()
        handle = nil
        let completion = self.completion
        self.completion = nil
        completion?(result)
    }
}

import Accelerate
import CryptoKit
import Foundation
import os

/// Stores precomputed stereo 16-bit PCM instrumental audio (`Inst`) for the active track
/// in a temporary cache file so the Neural Engine can sleep once the whole song is
/// separated, giving zero-latency Seek and zero-ANE replay on the same track.
///
/// Using 16-bit signed PCM halves disk usage & I/O (~42 MB vs ~84 MB for a 4-minute stereo
/// track) while preserving exact sample-accurate phase alignment (96 dB dynamic range) for
/// `Vocals = Original - Inst`.
final class VocalStemCache {
    static let maxCacheBytes: Int64 = 180 * 1024 * 1024 // ~180 MB cap (~4 full 44.1kHz stereo songs in Int16)
    private static let headerBytes = 64
    private static let magic: UInt64 = 0x434F_4441_5354_4533 // "CODASTE3" (Int16 stereo PCM)
    private static let pcmScale: Float = 32_767.0
    private static let pcmInvScale: Float = 1.0 / 32_767.0

    struct Header {
        var magic: UInt64
        var sampleRate: Double
        var totalFrames: Int64
        var writtenFrames: Int64
        var completed: UInt32
        var reserved: UInt32
    }

    let fileURL: URL
    let sampleRate: Double
    let totalFrames: Int64

    private struct StatusSnapshot {
        var writtenFrames: Int64 = 0
        var isCompleted: Bool = false
    }

    private let lock = NSLock()
    private let statusLock = OSAllocatedUnfairLock<StatusSnapshot>(initialState: StatusSnapshot())
    private var fileHandle: FileHandle?
    /// Merged non-overlapping `[start ..< end)` frame intervals known to be written in this session.
    private var writtenRanges: [Range<Int64>] = []

    var writtenFrames: Int64 {
        statusLock.withLock { $0.writtenFrames }
    }

    var isCompleted: Bool {
        statusLock.withLock { $0.isCompleted }
    }

    /// Deterministic cache key combining source file path, modification date, size, and model version.
    static func cacheKey(for sourceURL: URL, modelVersion: String, sampleRate: Double) -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: sourceURL.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let raw = "\(sourceURL.standardizedFileURL.path)|\(size)|\(Int64(mtime))|\(modelVersion)|\(Int(sampleRate))"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Fast header-only check for whether a completed stem cache already exists on disk,
    /// allowing `SingModeController` to skip loading the CoreML model entirely on cache hits.
    static func hasCompletedCache(
        for sourceURL: URL,
        modelVersion: String,
        sampleRate: Double,
        directory: URL = CodaPaths.vocalStemCache
    ) -> Bool {
        let key = cacheKey(for: sourceURL, modelVersion: modelVersion, sampleRate: sampleRate)
        let url = directory.appendingPathComponent("\(key).inst.i16")
        guard FileManager.default.fileExists(atPath: url.path),
              let handle = try? FileHandle(forReadingFrom: url) else {
            return false
        }
        defer { try? handle.close() }
        guard let hdr = readHeader(from: handle) else { return false }
        return hdr.magic == magic
            && abs(hdr.sampleRate - sampleRate) < 1.0
            && hdr.completed == 1
            && hdr.writtenFrames > 0
    }

    /// Removes orphaned/oversized stem files at launch or on track change.
    static func pruneCache(keeping activeURL: URL? = nil, directory: URL = CodaPaths.vocalStemCache) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        struct Entry {
            let url: URL
            let size: Int64
            let modified: Date
        }

        let activePath = activeURL?.standardizedFileURL.path
        var entries: [Entry] = []
        var totalSize: Int64 = 0

        for url in urls {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(values?.fileSize ?? 0)
            let mod = values?.contentModificationDate ?? .distantPast
            totalSize += size
            if url.standardizedFileURL.path != activePath {
                entries.append(Entry(url: url, size: size, modified: mod))
            }
        }

        // Remove legacy `.inst.f32` files first, then oldest non-active entries while exceeding cap
        entries.sort { a, b in
            let aLegacy = a.url.pathExtension == "f32"
            let bLegacy = b.url.pathExtension == "f32"
            if aLegacy != bLegacy { return aLegacy }
            return a.modified < b.modified
        }
        var remainingOthers = entries.count
        for entry in entries {
            let isLegacy = entry.url.pathExtension == "f32"
            if !isLegacy && totalSize <= maxCacheBytes && remainingOthers <= 1 { break }
            try? fm.removeItem(at: entry.url)
            totalSize -= entry.size
            remainingOthers -= 1
        }
    }

    /// Removes all cached instrumental stem files (e.g. when the user deletes the vocal model).
    static func clearAll(directory: URL = CodaPaths.vocalStemCache) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for url in urls {
            try? fm.removeItem(at: url)
        }
    }

    /// Opens an existing completed/partial cache file or creates a fresh one.
    init?(
        sourceURL: URL,
        modelVersion: String,
        sampleRate: Double,
        totalFrames: Int64,
        directory: URL = CodaPaths.vocalStemCache
    ) {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            var dirValues = URLResourceValues()
            dirValues.isExcludedFromBackup = true
            var mutableDir = directory
            try? mutableDir.setResourceValues(dirValues)
        } catch {
            return nil
        }

        let key = Self.cacheKey(for: sourceURL, modelVersion: modelVersion, sampleRate: sampleRate)
        let url = directory.appendingPathComponent("\(key).inst.i16")
        self.fileURL = url
        self.sampleRate = sampleRate
        self.totalFrames = totalFrames

        if fm.fileExists(atPath: url.path),
           let existing = try? FileHandle(forUpdating: url),
           let hdr = Self.readHeader(from: existing),
           hdr.magic == Self.magic,
           abs(hdr.sampleRate - sampleRate) < 1.0,
           hdr.totalFrames == totalFrames,
           hdr.completed == 1 {
            self.fileHandle = existing
            self.statusLock.withLock {
                $0.writtenFrames = hdr.writtenFrames
                $0.isCompleted = true
            }
            if hdr.writtenFrames > 0 {
                self.writtenRanges = [0..<hdr.writtenFrames]
            }
        } else {
            // Unlink any previous incomplete inode before creating a fresh file so an
            // outgoing pipeline finishing its last block cannot corrupt the new cache.
            try? fm.removeItem(at: url)
            fm.createFile(atPath: url.path, contents: nil)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutableURL = url
            try? mutableURL.setResourceValues(values)

            guard let handle = try? FileHandle(forUpdating: url) else { return nil }
            self.fileHandle = handle
            let initial = Header(
                magic: Self.magic,
                sampleRate: sampleRate,
                totalFrames: totalFrames,
                writtenFrames: 0,
                completed: 0,
                reserved: 0
            )
            Self.writeHeader(initial, to: handle)
        }

        Self.pruneCache(keeping: url, directory: directory)
    }

    deinit {
        close()
    }

    func close() {
        lock.lock()
        let handle = fileHandle
        fileHandle = nil
        lock.unlock()
        try? handle?.close()
    }

    /// Returns whether the half-open frame interval `[start ..< end)` is already cached on disk.
    func containsRange(_ start: Int64, count: Int) -> Bool {
        guard count > 0, start >= 0 else { return false }
        let end = start + Int64(count)
        let snapshot = statusLock.withLock { $0 }
        if snapshot.isCompleted {
            return start < snapshot.writtenFrames
        }
        lock.lock()
        defer { lock.unlock() }
        return writtenRanges.contains { $0.lowerBound <= start && $0.upperBound >= end }
    }

    /// Returns the first uncomputed gap `[start ..< end)` inside `[0 ..< limit]`, or `nil` if fully covered.
    func firstMissingRange(upTo limit: Int64) -> Range<Int64>? {
        guard limit > 0 else { return nil }
        if statusLock.withLock({ $0.isCompleted }) { return nil }
        lock.lock()
        defer { lock.unlock() }
        var cursor: Int64 = 0
        for r in writtenRanges {
            if r.lowerBound > cursor {
                return cursor..<min(r.lowerBound, limit)
            }
            if r.upperBound > cursor {
                cursor = r.upperBound
                if cursor >= limit { return nil }
            }
        }
        return cursor < limit ? (cursor..<limit) : nil
    }

    /// Writes stereo interleaved 16-bit PCM instrumental frames starting at `frameOffset`.
    /// Returns `true` if the frames were written and recorded in `writtenRanges`.
    @discardableResult
    func write(left: [Float], right: [Float], atFrame frameOffset: Int64) -> Bool {
        let count = min(left.count, right.count)
        guard count > 0, frameOffset >= 0 else { return false }

        // Vectorized interleave + clamp [-1, 1] + Float32 -> Int16 conversion
        var interleavedF32 = [Float](repeating: 0, count: count * 2)
        left.withUnsafeBufferPointer { lBuf in
            right.withUnsafeBufferPointer { rBuf in
                interleavedF32.withUnsafeMutableBytes { raw in
                    var split = DSPSplitComplex(
                        realp: UnsafeMutablePointer(mutating: lBuf.baseAddress!),
                        imagp: UnsafeMutablePointer(mutating: rBuf.baseAddress!)
                    )
                    let complexPtr = raw.bindMemory(to: DSPComplex.self).baseAddress!
                    vDSP_ztoc(&split, 1, complexPtr, 2, vDSP_Length(count))
                }
            }
        }
        var lo: Float = -1.0
        var hi: Float = 1.0
        var scale = Self.pcmScale
        let totalSamples = vDSP_Length(count * 2)
        interleavedF32.withUnsafeMutableBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            vDSP_vclip(ptr, 1, &lo, &hi, ptr, 1, totalSamples)
            vDSP_vsmul(ptr, 1, &scale, ptr, 1, totalSamples)
        }

        var interleavedI16 = [Int16](repeating: 0, count: count * 2)
        vDSP_vfix16(interleavedF32, 1, &interleavedI16, 1, totalSamples)

        lock.lock()
        defer { lock.unlock() }
        guard let handle = fileHandle else { return false }
        let byteOffset = UInt64(Self.headerBytes) + UInt64(frameOffset) * 2 * UInt64(MemoryLayout<Int16>.size)
        do {
            try handle.seek(toOffset: byteOffset)
            try interleavedI16.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                let noCopy = Data(bytesNoCopy: base, count: raw.count, deallocator: .none)
                try handle.write(contentsOf: noCopy)
            }
            let newEnd = frameOffset + Int64(count)
            let alreadyCompleted = statusLock.withLock { state -> Bool in
                if newEnd > state.writtenFrames {
                    state.writtenFrames = newEnd
                }
                return state.isCompleted
            }
            recordRangeLocked(frameOffset..<newEnd)
            // Auto-complete once the full track is covered contiguously from frame 0
            if !alreadyCompleted,
               totalFrames > 0,
               let first = writtenRanges.first,
               first.lowerBound == 0,
               first.upperBound >= totalFrames {
                markCompletedLocked(totalWrittenFrames: first.upperBound)
            }
            return true
        } catch {
            // Best-effort temporary cache; inference continues in RAM regardless.
            return false
        }
    }

    /// Marks the entire track instrumental file as complete so future seeks/replays
    /// skip CoreML completely and let the Neural Engine sleep.
    func markCompleted(totalWrittenFrames: Int64) {
        lock.lock()
        defer { lock.unlock() }
        markCompletedLocked(totalWrittenFrames: totalWrittenFrames)
    }

    /// Reads stereo instrumental frames `[frameOffset ..< frameOffset + frameCount]` if cached.
    func read(fromFrame frameOffset: Int64, frameCount: Int) -> (left: [Float], right: [Float])? {
        guard frameOffset >= 0, frameCount > 0 else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard let handle = fileHandle else { return nil }

        let snapshot = statusLock.withLock { $0 }
        let available: Int
        if snapshot.isCompleted {
            available = Int(min(Int64(frameCount), max(0, snapshot.writtenFrames - frameOffset)))
        } else if let covering = writtenRanges.first(where: { $0.lowerBound <= frameOffset && $0.upperBound > frameOffset }) {
            available = Int(min(Int64(frameCount), covering.upperBound - frameOffset))
        } else {
            return nil
        }
        guard available > 0 else { return nil }

        let byteOffset = UInt64(Self.headerBytes) + UInt64(frameOffset) * 2 * UInt64(MemoryLayout<Int16>.size)
        let byteCount = available * 2 * MemoryLayout<Int16>.size
        do {
            try handle.seek(toOffset: byteOffset)
            guard let data = try handle.read(upToCount: byteCount), data.count == byteCount else {
                return nil
            }
            let totalSamples = vDSP_Length(available * 2)
            var interleavedF32 = [Float](repeating: 0, count: available * 2)
            data.withUnsafeBytes { raw in
                let i16Ptr = raw.bindMemory(to: Int16.self).baseAddress!
                vDSP_vflt16(i16Ptr, 1, &interleavedF32, 1, totalSamples)
            }
            var invScale = Self.pcmInvScale
            interleavedF32.withUnsafeMutableBufferPointer { buf in
                guard let ptr = buf.baseAddress else { return }
                vDSP_vsmul(ptr, 1, &invScale, ptr, 1, totalSamples)
            }

            var left = [Float](repeating: 0, count: available)
            var right = [Float](repeating: 0, count: available)
            interleavedF32.withUnsafeBytes { raw in
                left.withUnsafeMutableBufferPointer { lBuf in
                    right.withUnsafeMutableBufferPointer { rBuf in
                        var split = DSPSplitComplex(realp: lBuf.baseAddress!, imagp: rBuf.baseAddress!)
                        let complexPtr = raw.bindMemory(to: DSPComplex.self).baseAddress!
                        vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(available))
                    }
                }
            }
            return (left, right)
        } catch {
            return nil
        }
    }

    private func recordRangeLocked(_ range: Range<Int64>) {
        guard !range.isEmpty else { return }
        writtenRanges.append(range)
        writtenRanges.sort { $0.lowerBound < $1.lowerBound }
        var merged: [Range<Int64>] = []
        merged.reserveCapacity(writtenRanges.count)
        for r in writtenRanges {
            if let last = merged.last, r.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
            } else {
                merged.append(r)
            }
        }
        writtenRanges = merged
    }

    private func markCompletedLocked(totalWrittenFrames: Int64) {
        guard let handle = fileHandle else { return }
        let currentWritten = statusLock.withLock { $0.writtenFrames }
        let finalWritten = max(currentWritten, totalWrittenFrames)
        if finalWritten > 0 {
            writtenRanges = [0..<finalWritten]
        }
        let hdr = Header(
            magic: Self.magic,
            sampleRate: sampleRate,
            totalFrames: totalFrames,
            writtenFrames: finalWritten,
            completed: 1,
            reserved: 0
        )
        Self.writeHeader(hdr, to: handle)
        statusLock.withLock { state in
            state.writtenFrames = max(state.writtenFrames, finalWritten)
            state.isCompleted = true
        }
    }

    private static func readHeader(from handle: FileHandle) -> Header? {
        do {
            try handle.seek(toOffset: 0)
            guard let data = try handle.read(upToCount: headerBytes), data.count >= MemoryLayout<Header>.size else {
                return nil
            }
            return data.withUnsafeBytes { $0.loadUnaligned(as: Header.self) }
        } catch {
            return nil
        }
    }

    private static func writeHeader(_ header: Header, to handle: FileHandle) {
        var copy = header
        var bytes = Data(count: headerBytes)
        withUnsafeBytes(of: &copy) { src in
            bytes.replaceSubrange(0..<src.count, with: src)
        }
        try? handle.seek(toOffset: 0)
        try? handle.write(contentsOf: bytes)
    }
}

import AppleArchive
import Compression
import CryptoKit
import Foundation
import System
import zlib

/// Extracts `.aar` (AppleArchive) and `.zip` (zlib streaming) model archives
/// without any third-party dependencies, enforcing path-traversal and size limits.
enum VocalModelArchiveExtractor {
    /// Maximum unpacked payload size (512 MB, ample for FP16 UVR-MDX-NET models).
    static let maxExtractedBytes: Int64 = 512 * 1024 * 1024
    /// Maximum ZIP central directory size (16 MB).
    private static let maxCentralDirectorySize = 16 * 1024 * 1024
    /// Maximum number of entries allowed in a ZIP archive.
    private static let maxZipEntryCount = 10_000

    enum ExtractionError: LocalizedError, Equatable {
        case unsupportedFormat(String)
        case corruptArchive(String)
        case unsafePath(String)
        case archiveTooLarge
        case encryptedNotSupported

        var errorDescription: String? {
            switch self {
            case .unsupportedFormat(let ext):
                return String(localized: "不支持的模型文件格式：.\(ext)")
            case .corruptArchive(let detail):
                return String(localized: "模型压缩包已损坏或格式异常：\(detail)")
            case .unsafePath(let path):
                return String(localized: "压缩包包含不安全的路径：\(path)")
            case .archiveTooLarge:
                return String(localized: "模型文件超过大小限制（512 MB）")
            case .encryptedNotSupported:
                return String(localized: "不支持加密的 ZIP 压缩包")
            }
        }
    }

    /// Streams SHA-256 of a file on disk without loading it wholly into memory.
    static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data? = try autoreleasepool {
                try handle.read(upToCount: 1024 * 1024)
            }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Extracts a `.aar` or `.zip` archive into `destinationDirectory`.
    static func extractArchive(at sourceURL: URL, to destinationDirectory: URL) throws {
        let ext = sourceURL.pathExtension.lowercased()
        let fm = FileManager.default
        let dirExisted = fm.fileExists(atPath: destinationDirectory.path)
        try fm.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        let preExistingPaths = Set(
            ((try? fm.contentsOfDirectory(at: destinationDirectory, includingPropertiesForKeys: nil)) ?? [])
                .map { $0.standardizedFileURL.path }
        )
        do {
            switch ext {
            case "aar":
                try extractAppleArchive(at: sourceURL, to: destinationDirectory)
            case "zip":
                try extractZipStreaming(at: sourceURL, to: destinationDirectory)
            default:
                // Sniff magic bytes if extension is missing/custom (e.g. URL download temp file)
                if isZipFile(at: sourceURL) {
                    try extractZipStreaming(at: sourceURL, to: destinationDirectory)
                } else if isAppleArchiveFile(at: sourceURL) {
                    try extractAppleArchive(at: sourceURL, to: destinationDirectory)
                } else {
                    throw ExtractionError.unsupportedFormat(ext.isEmpty ? "unknown" : ext)
                }
            }
        } catch {
            if !dirExisted {
                try? fm.removeItem(at: destinationDirectory)
            } else if let currentItems = try? fm.contentsOfDirectory(at: destinationDirectory, includingPropertiesForKeys: nil) {
                for item in currentItems where !preExistingPaths.contains(item.standardizedFileURL.path) {
                    try? fm.removeItem(at: item)
                }
            }
            throw error
        }
    }

    // MARK: - AppleArchive (.aar)

    private static func isAppleArchiveFile(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 4), header.count == 4 else { return false }
        // Raw AppleArchive starts with "AA01" / "YAA1"; LZFSE/LZMA/ZLIB compressed streams start with bvx/7z/etc.
        let magic = String(decoding: header, as: UTF8.self)
        return magic == "AA01" || magic == "YAA1" || header.starts(with: [0x62, 0x76, 0x78]) // bvx2/bvxn
    }

    private static func extractAppleArchive(at sourceURL: URL, to destinationDirectory: URL) throws {
        guard let readFileStream = ArchiveByteStream.fileStream(
            path: FilePath(sourceURL.path),
            mode: .readOnly,
            options: [],
            permissions: FilePermissions(rawValue: 0o644)
        ) else {
            throw ExtractionError.corruptArchive("无法打开 AppleArchive 文件")
        }
        defer { try? readFileStream.close() }

        // Support both compressed (.aar via Compression) and raw uncompressed AppleArchive streams.
        let decodeStream: ArchiveStream
        let decompressStream = ArchiveByteStream.decompressionStream(readingFrom: readFileStream)
        if let decompressStream,
           let stream = ArchiveStream.decodeStream(readingFrom: decompressStream) {
            defer {
                try? stream.close()
                try? decompressStream.close()
            }
            try extractDecodedAppleArchive(stream, to: destinationDirectory)
            return
        }

        // Fallback: uncompressed raw AppleArchive
        try? readFileStream.close()
        guard let rawReadStream = ArchiveByteStream.fileStream(
            path: FilePath(sourceURL.path),
            mode: .readOnly,
            options: [],
            permissions: FilePermissions(rawValue: 0o644)
        ) else {
            throw ExtractionError.corruptArchive("无法重开 AppleArchive 文件")
        }
        defer { try? rawReadStream.close() }

        guard let rawDecode = ArchiveStream.decodeStream(readingFrom: rawReadStream) else {
            throw ExtractionError.corruptArchive("无法解析 AppleArchive 流")
        }
        decodeStream = rawDecode
        defer { try? decodeStream.close() }
        try extractDecodedAppleArchive(decodeStream, to: destinationDirectory)
    }

    private static func extractDecodedAppleArchive(_ decodeStream: ArchiveStream, to destinationDirectory: URL) throws {
        var streamedBytes: Int64 = 0
        var cancelError: ExtractionError?
        // SDK `ArchiveStream.extractStream` supports `selectUsing:` (receiving `.extractBegin`
        // with `.header(header)` in archive order) and `threadCount: 1` (single-threaded callback
        // execution so `streamedBytes` / `cancelError` have no data races).
        guard let extractStream = ArchiveStream.extractStream(
            extractingTo: FilePath(destinationDirectory.path),
            selectUsing: { message, path, data in
                guard cancelError == nil else { return .cancel }
                guard message == .extractBegin else { return .ok }
                let raw = path.string
                if raw.hasPrefix("/") || raw.contains("\\") || raw.split(separator: "/").contains("..") {
                    cancelError = .unsafePath(raw)
                    return .cancel
                }
                if case .header(let header)? = data {
                    guard let entryType = header.entryType,
                          entryType == .regularFile || entryType == .directory || entryType == .metadata else {
                        cancelError = .unsafePath(raw)
                        return .cancel
                    }
                    if case .blob(_, let size, _)? = header.field(forKey: ArchiveHeader.FieldKey("DAT")) {
                        let entryBytes = Int64(clamping: size)
                        if entryBytes > maxExtractedBytes - streamedBytes {
                            cancelError = .archiveTooLarge
                            return .cancel
                        }
                        streamedBytes += entryBytes
                    }
                }
                return .ok
            },
            flags: [.ignoreOperationNotPermitted],
            threadCount: 1
        ) else {
            throw ExtractionError.corruptArchive("无法创建解压输出流")
        }
        var extractStreamClosed = false
        defer {
            if !extractStreamClosed {
                try? extractStream.close()
            }
        }

        do {
            _ = try ArchiveStream.process(
                readingFrom: decodeStream,
                writingTo: extractStream,
                threadCount: 1
            )
            // Flush delayed entry creations/attribute updates before post-extraction verification.
            extractStreamClosed = true
            try extractStream.close()
        } catch {
            if !extractStreamClosed {
                extractStreamClosed = true
                try? extractStream.close()
            }
            if let cancelError {
                throw cancelError
            }
            throw error
        }
        if let cancelError {
            throw cancelError
        }

        // Verify extracted size & path safety post-extraction.
        var totalBytes: Int64 = 0
        let base = destinationDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        if let enumerator = FileManager.default.enumerator(
            at: destinationDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .isSymbolicLinkKey]
        ) {
            for case let url as URL in enumerator {
                let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey])
                if values?.isSymbolicLink == true {
                    throw ExtractionError.unsafePath(url.lastPathComponent)
                }
                let resolvedPath = url.resolvingSymlinksInPath().standardizedFileURL.path
                if resolvedPath != base && !resolvedPath.hasPrefix(base + "/") {
                    throw ExtractionError.unsafePath(url.path)
                }
                let entrySize = Int64(values?.fileSize ?? 0)
                if entrySize > maxExtractedBytes - totalBytes {
                    throw ExtractionError.archiveTooLarge
                }
                totalBytes += entrySize
            }
        }
    }

    // MARK: - Streaming ZIP (zlib)

    private struct ZipEntry {
        let name: String
        let method: UInt16
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64
        let crc32: UInt32
    }

    private static func isZipFile(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 4), header.count == 4 else { return false }
        return header[0] == 0x50 && header[1] == 0x4B && header[2] == 0x03 && header[3] == 0x04
    }

    static func extractZipStreaming(at sourceURL: URL, to destinationDirectory: URL) throws {
        let handle = try FileHandle(forReadingFrom: sourceURL)
        defer { try? handle.close() }

        let fileSize = try handle.seekToEnd()
        guard fileSize >= 22 else { throw ExtractionError.corruptArchive("文件过小，不是有效 ZIP") }

        let entries = try parseCentralDirectory(handle: handle, fileSize: fileSize)
        var totalExtracted: Int64 = 0

        for entry in entries {
            let name = entry.name
            if name.isEmpty || name.hasSuffix("/") || name.hasPrefix("__MACOSX/") || name.contains("/._") || name.hasPrefix("._") {
                continue
            }
            let parts = name.split(separator: "/")
            guard !name.hasPrefix("/"), !name.contains("\\"), !parts.isEmpty,
                  !parts.contains(".."), parts.last != "." else {
                throw ExtractionError.unsafePath(name)
            }

            let declaredBytes = Int64(clamping: entry.uncompressedSize)
            let maxRemainingBytes = maxExtractedBytes - totalExtracted
            guard declaredBytes <= maxRemainingBytes else {
                throw ExtractionError.archiveTooLarge
            }

            let targetURL = destinationDirectory.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)

            let written = try extractZipEntry(
                entry,
                from: handle,
                fileSize: fileSize,
                to: targetURL,
                maxRemainingBytes: maxRemainingBytes
            )
            totalExtracted += written
            guard totalExtracted <= maxExtractedBytes else {
                try? FileManager.default.removeItem(at: targetURL)
                throw ExtractionError.archiveTooLarge
            }
        }
    }

    private static func parseCentralDirectory(handle: FileHandle, fileSize: UInt64) throws -> [ZipEntry] {
        let tailLen = Int(min(fileSize, UInt64(22 + 65_535)))
        let tailOffset = fileSize - UInt64(tailLen)
        try handle.seek(toOffset: tailOffset)
        guard let tailData = try handle.read(upToCount: tailLen), tailData.count == tailLen else {
            throw ExtractionError.corruptArchive("无法读取 ZIP 尾记录")
        }

        let bytes = [UInt8](tailData)
        var eocdIndex = -1
        var i = bytes.count - 22
        while i >= 0 {
            if bytes[i] == 0x50 && bytes[i + 1] == 0x4B && bytes[i + 2] == 0x05 && bytes[i + 3] == 0x06 {
                eocdIndex = i
                break
            }
            i -= 1
        }
        guard eocdIndex >= 0 else {
            throw ExtractionError.corruptArchive("未找到 ZIP EOCD 标记")
        }

        let entryCount = Int(readU16(bytes, eocdIndex + 10))
        let cdSize = Int(readU32(bytes, eocdIndex + 12))
        let cdOffset = UInt64(readU32(bytes, eocdIndex + 16))
        guard entryCount != 0xFFFF, entryCount <= maxZipEntryCount,
              cdSize >= 0, cdSize <= maxCentralDirectorySize,
              cdOffset != 0xFFFF_FFFF,
              cdOffset <= fileSize, UInt64(cdSize) <= fileSize - cdOffset else {
            throw ExtractionError.corruptArchive("ZIP 目录偏移或大小异常，或使用了 Zip64")
        }

        try handle.seek(toOffset: cdOffset)
        guard let cdData = try handle.read(upToCount: cdSize), cdData.count == cdSize else {
            throw ExtractionError.corruptArchive("无法读取 ZIP 中央目录")
        }

        let cd = [UInt8](cdData)
        var entries: [ZipEntry] = []
        entries.reserveCapacity(entryCount)
        var cursor = 0
        for _ in 0..<entryCount {
            guard cursor + 46 <= cd.count, readU32(cd, cursor) == 0x0201_4B50 else {
                throw ExtractionError.corruptArchive("中央目录记录损坏")
            }
            let flags = readU16(cd, cursor + 8)
            guard (flags & 0x1) == 0 else { throw ExtractionError.encryptedNotSupported }
            let method = readU16(cd, cursor + 10)
            let crc = readU32(cd, cursor + 16)
            let compressed = UInt64(readU32(cd, cursor + 20))
            let uncompressed = UInt64(readU32(cd, cursor + 24))
            let nameLen = Int(readU16(cd, cursor + 28))
            let extraLen = Int(readU16(cd, cursor + 30))
            let commentLen = Int(readU16(cd, cursor + 32))
            let localOffset = UInt64(readU32(cd, cursor + 42))
            guard cursor + 46 + nameLen + extraLen + commentLen <= cd.count else {
                throw ExtractionError.corruptArchive("中央目录条目越界")
            }
            let name = String(decoding: cd[(cursor + 46)..<(cursor + 46 + nameLen)], as: UTF8.self)
            entries.append(ZipEntry(
                name: name,
                method: method,
                compressedSize: compressed,
                uncompressedSize: uncompressed,
                localHeaderOffset: localOffset,
                crc32: crc
            ))
            cursor += 46 + nameLen + extraLen + commentLen
        }
        return entries
    }

    private static func extractZipEntry(
        _ entry: ZipEntry,
        from handle: FileHandle,
        fileSize: UInt64,
        to targetURL: URL,
        maxRemainingBytes: Int64
    ) throws -> Int64 {
        let (localHeaderEnd, ov0) = entry.localHeaderOffset.addingReportingOverflow(30)
        guard !ov0, localHeaderEnd <= fileSize else {
            throw ExtractionError.corruptArchive("本地文件头偏移越界: \(entry.name)")
        }
        try handle.seek(toOffset: entry.localHeaderOffset)
        guard let localHeader = try handle.read(upToCount: 30), localHeader.count == 30 else {
            throw ExtractionError.corruptArchive(entry.name)
        }
        let headerBytes = [UInt8](localHeader)
        guard readU32(headerBytes, 0) == 0x0403_4B50 else {
            throw ExtractionError.corruptArchive("本地文件头无效: \(entry.name)")
        }
        let nameLen = UInt64(readU16(headerBytes, 26))
        let extraLen = UInt64(readU16(headerBytes, 28))
        let (afterName, ov1) = localHeaderEnd.addingReportingOverflow(nameLen)
        let (dataOffset, ov2) = afterName.addingReportingOverflow(extraLen)
        let (dataEnd, ov3) = dataOffset.addingReportingOverflow(entry.compressedSize)
        guard !ov1, !ov2, !ov3, dataEnd <= fileSize else {
            throw ExtractionError.corruptArchive("ZIP 条目数据偏移越界: \(entry.name)")
        }
        try handle.seek(toOffset: dataOffset)

        FileManager.default.createFile(atPath: targetURL.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: targetURL)
        var succeeded = false
        defer {
            try? outHandle.close()
            if !succeeded {
                try? FileManager.default.removeItem(at: targetURL)
            }
        }

        var runningCRC: uLong = zlib.crc32(0, nil, 0)
        var totalWritten: Int64 = 0
        let chunkSize = 256 * 1024

        switch entry.method {
        case 0: // Stored
            var remaining = entry.compressedSize
            while remaining > 0 {
                let toRead = Int(min(remaining, UInt64(chunkSize)))
                guard let chunk = try handle.read(upToCount: toRead), !chunk.isEmpty else {
                    throw ExtractionError.corruptArchive("提前 EOF: \(entry.name)")
                }
                let chunkBytes = Int64(chunk.count)
                if chunkBytes > maxRemainingBytes - totalWritten {
                    throw ExtractionError.archiveTooLarge
                }
                chunk.withUnsafeBytes { raw in
                    if let base = raw.bindMemory(to: Bytef.self).baseAddress {
                        runningCRC = zlib.crc32(runningCRC, base, uInt(chunk.count))
                    }
                }
                try outHandle.write(contentsOf: chunk)
                remaining -= UInt64(chunk.count)
                totalWritten += chunkBytes
            }

        case 8: // Deflate (raw RFC 1951)
            var stream = z_stream()
            let initStatus = inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
            guard initStatus == Z_OK else {
                throw ExtractionError.corruptArchive("zlib 初始化失败")
            }
            defer { inflateEnd(&stream) }

            var outBuffer = [UInt8](repeating: 0, count: chunkSize)
            var remaining = entry.compressedSize
            var finished = false
            var flushed = false

            while !finished {
                let inData: Data
                if remaining > 0 {
                    let toRead = Int(min(remaining, UInt64(chunkSize)))
                    guard let chunk = try handle.read(upToCount: toRead), !chunk.isEmpty else {
                        throw ExtractionError.corruptArchive("Deflate 提前 EOF: \(entry.name)")
                    }
                    remaining -= UInt64(chunk.count)
                    inData = chunk
                } else {
                    if flushed { break }
                    flushed = true
                    inData = Data()
                }
                let flushMode: Int32 = remaining == 0 ? Z_FINISH : Z_NO_FLUSH

                try inData.withUnsafeBytes { inRaw in
                    stream.next_in = UnsafeMutablePointer(mutating: inRaw.bindMemory(to: Bytef.self).baseAddress)
                    stream.avail_in = uInt(inData.count)

                    repeat {
                        let status: Int32 = outBuffer.withUnsafeMutableBytes { outRaw in
                            stream.next_out = outRaw.bindMemory(to: Bytef.self).baseAddress
                            stream.avail_out = uInt(chunkSize)
                            return inflate(&stream, flushMode)
                        }
                        let produced = chunkSize - Int(stream.avail_out)
                        if produced > 0 {
                            let producedBytes = Int64(produced)
                            if producedBytes > maxRemainingBytes - totalWritten {
                                throw ExtractionError.archiveTooLarge
                            }
                            outBuffer.withUnsafeBytes { outRaw in
                                if let base = outRaw.bindMemory(to: Bytef.self).baseAddress {
                                    runningCRC = zlib.crc32(runningCRC, base, uInt(produced))
                                }
                            }
                            try outHandle.write(contentsOf: outBuffer[0..<produced])
                            totalWritten += producedBytes
                        }
                        if status == Z_STREAM_END {
                            finished = true
                            break
                        }
                        if status != Z_OK && status != Z_BUF_ERROR {
                            throw ExtractionError.corruptArchive("Deflate 解压失败(\(status)): \(entry.name)")
                        }
                    } while stream.avail_out == 0
                }
            }
            guard finished else {
                throw ExtractionError.corruptArchive("Deflate 流未正常结束: \(entry.name)")
            }

        default:
            throw ExtractionError.corruptArchive("不支持的 ZIP 压缩方式(\(entry.method)): \(entry.name)")
        }

        guard UInt64(totalWritten) == entry.uncompressedSize, UInt32(runningCRC & 0xFFFF_FFFF) == entry.crc32 else {
            throw ExtractionError.corruptArchive("CRC 校验失败: \(entry.name)")
        }

        succeeded = true
        return totalWritten
    }

    private static func readU16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func readU32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }
}

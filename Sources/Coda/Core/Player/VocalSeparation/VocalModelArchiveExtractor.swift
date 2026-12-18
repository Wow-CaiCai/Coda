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
        while autoreleasepool(invoking: {
            let chunk = try? handle.read(upToCount: 1024 * 1024)
            guard let chunk, !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Extracts a `.aar` or `.zip` archive into `destinationDirectory`.
    static func extractArchive(at sourceURL: URL, to destinationDirectory: URL) throws {
        let ext = sourceURL.pathExtension.lowercased()
        try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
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
        guard let extractStream = ArchiveStream.extractStream(
            extractingTo: FilePath(destinationDirectory.path),
            flags: [.ignoreOperationNotPermitted]
        ) else {
            throw ExtractionError.corruptArchive("无法创建解压输出流")
        }
        defer { try? extractStream.close() }

        var totalBytes: Int64 = 0
        _ = try ArchiveStream.process(readingFrom: decodeStream, writingTo: extractStream) { message, path, _ in
            if message == .extractBegin {
                let raw = path.string
                if raw.hasPrefix("/") || raw.contains("\\") || raw.split(separator: "/").contains("..") {
                    return .cancel
                }
            }
            return .ok
        }

        // Verify extracted size & path safety post-extraction.
        let base = destinationDirectory.standardizedFileURL.path
        if let enumerator = FileManager.default.enumerator(
            at: destinationDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .isSymbolicLinkKey]
        ) {
            for case let url as URL in enumerator {
                let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey])
                if values?.isSymbolicLink == true {
                    throw ExtractionError.unsafePath(url.lastPathComponent)
                }
                if !url.standardizedFileURL.path.hasPrefix(base) {
                    throw ExtractionError.unsafePath(url.path)
                }
                totalBytes += Int64(values?.fileSize ?? 0)
                if totalBytes > maxExtractedBytes {
                    throw ExtractionError.archiveTooLarge
                }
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
            guard !name.hasPrefix("/"), !name.contains("\\"), !parts.isEmpty, !parts.contains("..") else {
                throw ExtractionError.unsafePath(name)
            }

            let nextTotal = totalExtracted + Int64(min(entry.uncompressedSize, UInt64(Int64.max)))
            guard nextTotal <= maxExtractedBytes else {
                throw ExtractionError.archiveTooLarge
            }

            let targetURL = destinationDirectory.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)

            let written = try extractZipEntry(entry, from: handle, to: targetURL)
            totalExtracted += written
            guard totalExtracted <= maxExtractedBytes else {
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
        guard entryCount != 0xFFFF, cdOffset != 0xFFFF_FFFF, cdOffset + UInt64(cdSize) <= fileSize else {
            throw ExtractionError.corruptArchive("ZIP 目录偏移异常或使用了 Zip64")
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
            guard cursor + 46 + nameLen <= cd.count else {
                throw ExtractionError.corruptArchive("文件名越界")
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

    private static func extractZipEntry(_ entry: ZipEntry, from handle: FileHandle, to targetURL: URL) throws -> Int64 {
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
        let dataOffset = entry.localHeaderOffset + 30 + nameLen + extraLen
        try handle.seek(toOffset: dataOffset)

        FileManager.default.createFile(atPath: targetURL.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: targetURL)
        defer { try? outHandle.close() }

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
                chunk.withUnsafeBytes { raw in
                    if let base = raw.bindMemory(to: Bytef.self).baseAddress {
                        runningCRC = zlib.crc32(runningCRC, base, uInt(chunk.count))
                    }
                }
                try outHandle.write(contentsOf: chunk)
                remaining -= UInt64(chunk.count)
                totalWritten += Int64(chunk.count)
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

            while remaining > 0 || !finished {
                let inData: Data
                if remaining > 0 {
                    let toRead = Int(min(remaining, UInt64(chunkSize)))
                    guard let chunk = try handle.read(upToCount: toRead), !chunk.isEmpty else {
                        throw ExtractionError.corruptArchive("Deflate 提前 EOF: \(entry.name)")
                    }
                    remaining -= UInt64(chunk.count)
                    inData = chunk
                } else {
                    inData = Data()
                }

                try inData.withUnsafeBytes { inRaw in
                    stream.next_in = UnsafeMutablePointer(mutating: inRaw.bindMemory(to: Bytef.self).baseAddress)
                    stream.avail_in = uInt(inData.count)

                    repeat {
                        let status: Int32 = outBuffer.withUnsafeMutableBytes { outRaw in
                            stream.next_out = outRaw.bindMemory(to: Bytef.self).baseAddress
                            stream.avail_out = uInt(chunkSize)
                            return inflate(&stream, Z_NO_FLUSH)
                        }
                        let produced = chunkSize - Int(stream.avail_out)
                        if produced > 0 {
                            outBuffer.withUnsafeBytes { outRaw in
                                if let base = outRaw.bindMemory(to: Bytef.self).baseAddress {
                                    runningCRC = zlib.crc32(runningCRC, base, uInt(produced))
                                }
                            }
                            try outHandle.write(contentsOf: outBuffer[0..<produced])
                            totalWritten += Int64(produced)
                            if totalWritten > maxExtractedBytes {
                                throw ExtractionError.archiveTooLarge
                            }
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
                if remaining == 0 && !finished {
                    // One more flush pass if stream didn't report Z_STREAM_END yet
                    break
                }
            }

        default:
            throw ExtractionError.corruptArchive("不支持的 ZIP 压缩方式(\(entry.method)): \(entry.name)")
        }

        guard UInt64(totalWritten) == entry.uncompressedSize, UInt32(runningCRC & 0xFFFF_FFFF) == entry.crc32 else {
            throw ExtractionError.corruptArchive("CRC 校验失败: \(entry.name)")
        }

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

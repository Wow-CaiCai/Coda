import Foundation
import Testing
import zlib
@testable import CodaCore

@Suite struct VocalModelArchiveTests {
    @Test func manifestOverrideDecodesSnakeCaseJSON() throws {
        let json = """
        {
          "version": "v1.0.0",
          "display_name": "UVR-MDX-NET-Inst_HQ_5",
          "input_name": "input",
          "output_name": "output",
          "sample_rate": 44100,
          "n_fft": 6144,
          "hop_length": 1024,
          "dim_f": 3072,
          "dim_t": 256,
          "compensate": 1.035,
          "output_stem": "instrumental",
          "sha256": "deadbeef"
        }
        """
        let override = try JSONDecoder().decode(VocalModelSpec.ManifestOverride.self, from: Data(json.utf8))
        #expect(override.version == "v1.0.0")
        #expect(override.displayName == "UVR-MDX-NET-Inst_HQ_5")
        #expect(override.nFFT == 6144)
        #expect(override.hopLength == 1024)
        #expect(override.dimF == 3072)
        #expect(override.dimT == 256)
        #expect(override.compensate == 1.035)
        #expect(override.outputStem == .instrumental)
    }

    @Test func streamingZipExtractsValidEntriesAndRejectsPathTraversal() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("coda-vocal-zip-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // 1. Valid stored ZIP archive
        let validZip = tmpDir.appendingPathComponent("valid.zip")
        let payload = Data("{\"version\":\"v1\"}".utf8)
        try makeStoredZip(entries: [("manifest.json", payload)], at: validZip)

        let extractDir = tmpDir.appendingPathComponent("out", isDirectory: true)
        try VocalModelArchiveExtractor.extractZipStreaming(at: validZip, to: extractDir)
        let extracted = try Data(contentsOf: extractDir.appendingPathComponent("manifest.json"))
        #expect(extracted == payload)

        // 2. Malicious path-traversal ZIP must throw .unsafePath
        let evilZip = tmpDir.appendingPathComponent("evil.zip")
        try makeStoredZip(entries: [("../escape.txt", Data("bad".utf8))], at: evilZip)
        let evilDir = tmpDir.appendingPathComponent("evil-out", isDirectory: true)

        #expect(throws: VocalModelArchiveExtractor.ExtractionError.unsafePath("../escape.txt")) {
            try VocalModelArchiveExtractor.extractZipStreaming(at: evilZip, to: evilDir)
        }
    }

    // Minimal valid stored-mode ZIP writer for unit testing
    private func makeStoredZip(entries: [(name: String, data: Data)], at url: URL) throws {
        var archive = Data()
        var centralDir = Data()
        var offsets: [UInt32] = []

        func appendU16(_ v: UInt16, to d: inout Data) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }
        func appendU32(_ v: UInt32, to d: inout Data) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }
        func crc32Of(_ data: Data) -> UInt32 {
            data.withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: Bytef.self).baseAddress else { return 0 }
                return UInt32(zlib.crc32(0, base, uInt(data.count)))
            }
        }

        for (name, data) in entries {
            let nameBytes = Data(name.utf8)
            let crc = crc32Of(data)
            offsets.append(UInt32(archive.count))

            appendU32(0x0403_4B50, to: &archive)
            appendU16(20, to: &archive)
            appendU16(0, to: &archive)
            appendU16(0, to: &archive) // stored
            appendU16(0, to: &archive)
            appendU16(0, to: &archive)
            appendU32(crc, to: &archive)
            appendU32(UInt32(data.count), to: &archive)
            appendU32(UInt32(data.count), to: &archive)
            appendU16(UInt16(nameBytes.count), to: &archive)
            appendU16(0, to: &archive)
            archive.append(nameBytes)
            archive.append(data)
        }

        let cdOffset = UInt32(archive.count)
        for (idx, (name, data)) in entries.enumerated() {
            let nameBytes = Data(name.utf8)
            let crc = crc32Of(data)
            appendU32(0x0201_4B50, to: &centralDir)
            appendU16(20, to: &centralDir)
            appendU16(20, to: &centralDir)
            appendU16(0, to: &centralDir)
            appendU16(0, to: &centralDir)
            appendU16(0, to: &centralDir)
            appendU16(0, to: &centralDir)
            appendU32(crc, to: &centralDir)
            appendU32(UInt32(data.count), to: &centralDir)
            appendU32(UInt32(data.count), to: &centralDir)
            appendU16(UInt16(nameBytes.count), to: &centralDir)
            appendU16(0, to: &centralDir)
            appendU16(0, to: &centralDir)
            appendU16(0, to: &centralDir)
            appendU16(0, to: &centralDir)
            appendU32(0, to: &centralDir)
            appendU32(offsets[idx], to: &centralDir)
            centralDir.append(nameBytes)
        }

        archive.append(centralDir)
        appendU32(0x0605_4B50, to: &archive)
        appendU16(0, to: &archive)
        appendU16(0, to: &archive)
        appendU16(UInt16(entries.count), to: &archive)
        appendU16(UInt16(entries.count), to: &archive)
        appendU32(UInt32(centralDir.count), to: &archive)
        appendU32(cdOffset, to: &archive)
        appendU16(0, to: &archive)

        try archive.write(to: url)
    }
}

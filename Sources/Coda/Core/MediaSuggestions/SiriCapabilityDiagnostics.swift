#if os(iOS)
import Foundation
import MachO

/// Inspects the running app's code signature / provisioning profile to determine
/// whether `com.apple.developer.siri` is active, without calling any private APIs.
public final class SiriCapabilityDiagnostics: Sendable {
    public enum Status: Equatable, Sendable {
        case ready
        case entitlementMissing
    }

    public static let shared = SiriCapabilityDiagnostics()

    public let hasSiriEntitlement: Bool
    public let status: Status

    public var statusLabel: String {
        switch status {
        case .ready:
            return String(localized: "已就绪")
        case .entitlementMissing:
            return String(localized: "当前证书受限")
        }
    }

    public var detailMessage: String {
        switch status {
        case .ready:
            return String(localized: "当前签名已包含 Siri 权限。若控制中心未出现卡片，请确认「系统设置 → App → Coda → Siri → 从 App 学习」已开启。")
        case .entitlementMissing:
            return String(localized: "当前签名证书未开启 Siri 权限，控制中心歌单建议不可用（巨魔直装或使用带 Siri 权限的证书重签即可启用）。")
        }
    }

    private init() {
        let enabled = Self.detectSiriEntitlement()
        self.hasSiriEntitlement = enabled
        self.status = enabled ? .ready : .entitlementMissing
    }

    private static func detectSiriEntitlement() -> Bool {
        if let profileResult = checkEmbeddedMobileProvision() {
            return profileResult
        }
        if let machOResult = checkMainExecutableEntitlements() {
            return machOResult
        }
        return false
    }

    /// Parses `embedded.mobileprovision` (present on App Store, TestFlight,
    /// Enterprise, personal p12, and free Apple ID builds).
    private static func checkEmbeddedMobileProvision() -> Bool? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let startRange = data.range(of: Data("<plist".utf8)),
              let endRange = data.range(of: Data("</plist>".utf8), in: startRange.lowerBound..<data.endIndex) else {
            return nil
        }
        let plistData = data[startRange.lowerBound..<endRange.upperBound]
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any] else {
            return nil
        }
        return (entitlements["com.apple.developer.siri"] as? Bool) == true
    }

    /// Parses `CSMAGIC_EMBEDDED_ENTITLEMENTS` inside the main Mach-O binary's
    /// `LC_CODE_SIGNATURE` blob (used by TrollStore / ad-hoc builds without
    /// `embedded.mobileprovision`).
    private static func checkMainExecutableEntitlements() -> Bool? {
        guard let executableURL = Bundle.main.executableURL,
              let handle = try? FileHandle(forReadingFrom: executableURL) else {
            return nil
        }
        defer { try? handle.close() }

        guard let sliceOffset = findCurrentMachOSliceOffset(in: handle) else { return nil }
        guard let sigInfo = findCodeSignatureRange(in: handle, sliceOffset: sliceOffset) else { return nil }
        guard let entitlementsData = extractEntitlementsXML(in: handle, offset: sliceOffset + sigInfo.offset, size: sigInfo.size) else {
            return nil
        }
        guard let plist = try? PropertyListSerialization.propertyList(from: entitlementsData, format: nil) as? [String: Any] else {
            return nil
        }
        return (plist["com.apple.developer.siri"] as? Bool) == true
    }

    private static func readBytes(_ handle: FileHandle, at offset: UInt64, count: Int) -> Data? {
        do {
            try handle.seek(toOffset: offset)
            let data = try handle.read(upToCount: count)
            return data?.count == count ? data : nil
        } catch {
            return nil
        }
    }

    private static func findCurrentMachOSliceOffset(in handle: FileHandle) -> UInt64? {
        guard let magicData = readBytes(handle, at: 0, count: 4) else { return nil }
        let magic = magicData.withUnsafeBytes { $0.load(as: UInt32.self) }
        if magic == MH_MAGIC_64 || magic == MH_CIGAM_64 {
            return 0
        }
        if magic == FAT_MAGIC || magic == FAT_CIGAM {
            let needsSwap = (magic == FAT_CIGAM)
            guard let headerData = readBytes(handle, at: 0, count: MemoryLayout<fat_header>.size) else { return nil }
            let header = headerData.withUnsafeBytes { $0.load(as: fat_header.self) }
            let nfat = needsSwap ? header.nfat_arch.byteSwapped : header.nfat_arch
            let archSize = MemoryLayout<fat_arch>.size
            for idx in 0..<Int(nfat) {
                let archOffset = UInt64(MemoryLayout<fat_header>.size + idx * archSize)
                guard let archData = readBytes(handle, at: archOffset, count: archSize) else { continue }
                let arch = archData.withUnsafeBytes { $0.load(as: fat_arch.self) }
                let cpuType = needsSwap ? Int32(bitPattern: UInt32(bitPattern: arch.cputype).byteSwapped) : arch.cputype
                let sliceOffset = needsSwap ? arch.offset.byteSwapped : arch.offset
                #if arch(arm64)
                if cpuType == CPU_TYPE_ARM64 { return UInt64(sliceOffset) }
                #elseif arch(x86_64)
                if cpuType == CPU_TYPE_X86_64 { return UInt64(sliceOffset) }
                #endif
            }
        }
        return nil
    }

    private static func findCodeSignatureRange(in handle: FileHandle, sliceOffset: UInt64) -> (offset: UInt64, size: UInt64)? {
        guard let headerData = readBytes(handle, at: sliceOffset, count: MemoryLayout<mach_header_64>.size) else {
            return nil
        }
        let header = headerData.withUnsafeBytes { $0.load(as: mach_header_64.self) }
        guard header.magic == MH_MAGIC_64 else { return nil }

        var cursor = sliceOffset + UInt64(MemoryLayout<mach_header_64>.size)
        for _ in 0..<header.ncmds {
            guard let cmdData = readBytes(handle, at: cursor, count: MemoryLayout<load_command>.size) else { break }
            let cmd = cmdData.withUnsafeBytes { $0.load(as: load_command.self) }
            guard cmd.cmdsize >= UInt32(MemoryLayout<load_command>.size) else { break }
            if cmd.cmd == UInt32(LC_CODE_SIGNATURE),
               let linkData = readBytes(handle, at: cursor, count: MemoryLayout<linkedit_data_command>.size) {
                let link = linkData.withUnsafeBytes { $0.load(as: linkedit_data_command.self) }
                return (UInt64(link.dataoff), UInt64(link.datasize))
            }
            cursor += UInt64(cmd.cmdsize)
        }
        return nil
    }

    private static func extractEntitlementsXML(in handle: FileHandle, offset: UInt64, size: UInt64) -> Data? {
        // Code Signing SuperBlob header (big-endian): magic (4), length (4), count (4)
        let superBlobMagic: UInt32 = 0xfade0cc0
        let embeddedEntitlementsMagic: UInt32 = 0xfade7171
        guard size >= 12, let headerData = readBytes(handle, at: offset, count: 12) else { return nil }
        let magic = headerData.withUnsafeBytes { UInt32(bigEndian: $0.load(fromByteOffset: 0, as: UInt32.self)) }
        let count = headerData.withUnsafeBytes { UInt32(bigEndian: $0.load(fromByteOffset: 8, as: UInt32.self)) }
        guard magic == superBlobMagic, count <= 64 else { return nil }

        for idx in 0..<Int(count) {
            let entryPos = offset + 12 + UInt64(idx * 8)
            guard let entryData = readBytes(handle, at: entryPos, count: 8) else { continue }
            let blobOffset = entryData.withUnsafeBytes { UInt32(bigEndian: $0.load(fromByteOffset: 4, as: UInt32.self)) }
            let blobPos = offset + UInt64(blobOffset)
            guard let blobHeader = readBytes(handle, at: blobPos, count: 8) else { continue }
            let blobMagic = blobHeader.withUnsafeBytes { UInt32(bigEndian: $0.load(fromByteOffset: 0, as: UInt32.self)) }
            let blobLength = blobHeader.withUnsafeBytes { UInt32(bigEndian: $0.load(fromByteOffset: 4, as: UInt32.self)) }
            if blobMagic == embeddedEntitlementsMagic, blobLength > 8, blobLength <= 512 * 1024 {
                return readBytes(handle, at: blobPos + 8, count: Int(blobLength - 8))
            }
        }
        return nil
    }
}
#endif

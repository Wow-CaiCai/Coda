import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Loads and persists `point1.png` ... `point15.png` card templates.
/// Priority: user-captured templates inside the shared App Group container, then bundled `Templates/`.
public final class CardTemplateStore: @unchecked Sendable {
    public static let shared = CardTemplateStore()

    private let fileManager = FileManager.default
    private let sharedStore: SharedStore

    public init(sharedStore: SharedStore = .shared) {
        self.sharedStore = sharedStore
    }

    public var userTemplatesDirectory: URL {
        let base = sharedStore.sharedContainerURL
            ?? fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let dir = base.appendingPathComponent("CardTemplates", isDirectory: true)
        if !fileManager.fileExists(atPath: dir.path) {
            try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    public func userTemplateURL(for slot: CardTemplateSlot) -> URL {
        userTemplatesDirectory.appendingPathComponent(slot.fileName)
    }

    public func bundledTemplateURL(for slot: CardTemplateSlot) -> URL? {
        Bundle.main.url(forResource: "point\(slot.rawValue)", withExtension: "png", subdirectory: "Templates")
            ?? Bundle.main.url(forResource: "point\(slot.rawValue)", withExtension: "png")
    }

    public func loadTemplate(for slot: CardTemplateSlot) -> CGImage? {
        let userURL = userTemplateURL(for: slot)
        if fileManager.fileExists(atPath: userURL.path), let img = loadCGImage(at: userURL) {
            return img
        }
        if let bundleURL = bundledTemplateURL(for: slot), let img = loadCGImage(at: bundleURL) {
            return img
        }
        return nil
    }

    public func loadAllTemplates() -> [CardTemplateSlot: CGImage] {
        var result: [CardTemplateSlot: CGImage] = [:]
        for slot in CardTemplateSlot.allCases {
            if let img = loadTemplate(for: slot) {
                result[slot] = img
            }
        }
        return result
    }

    public func loadedCount() -> Int {
        loadAllTemplates().count
    }

    public func hasCustomTemplate(for slot: CardTemplateSlot) -> Bool {
        fileManager.fileExists(atPath: userTemplateURL(for: slot).path)
    }

    public func saveTemplate(_ image: CGImage, for slot: CardTemplateSlot) throws {
        let url = userTemplateURL(for: slot)
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw NSError(domain: "CardTemplateStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法创建 PNG 文件"])
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw NSError(domain: "CardTemplateStore", code: 2, userInfo: [NSLocalizedDescriptionKey: "保存模板图片失败"])
        }
    }

    public func deleteCustomTemplate(for slot: CardTemplateSlot) {
        let url = userTemplateURL(for: slot)
        try? fileManager.removeItem(at: url)
    }

    private func loadCGImage(at url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}

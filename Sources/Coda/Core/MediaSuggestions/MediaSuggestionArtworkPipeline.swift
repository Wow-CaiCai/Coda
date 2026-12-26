#if os(iOS)
import CryptoKit
import Foundation
import ImageIO
import Intents
import UIKit

/// Downsamples and persists Control Center suggestion covers to
/// `Application Support/Coda/ControlCenterArtwork/` (300×300 JPEG, ≤ 100 KB)
/// and always supplies an `INImage(imageData:)` with static fallbacks so
/// Control Center cards never render blank grey tiles.
actor MediaSuggestionArtworkPipeline {
    enum FallbackKind: String {
        case resume
        case favorites
        case playlist
    }

    static let shared = MediaSuggestionArtworkPipeline()

    private let directory: URL
    private let targetPixelSize: Int = 300
    private let maxBytes: Int = 100 * 1024

    init(directory: URL = CodaPaths.controlCenterArtwork) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Returns a ready-to-submit `INImage` and the persisted filename used
    /// (for fingerprint comparison and stale file pruning).
    func artwork(for urlString: String?, fallback: FallbackKind) async -> (image: INImage, key: String) {
        if let urlString, !urlString.isEmpty, let url = URL(string: urlString) {
            let fileName = Self.fileName(for: urlString)
            let fileURL = directory.appendingPathComponent(fileName)
            if let existing = try? Data(contentsOf: fileURL), !existing.isEmpty {
                return (INImage(imageData: existing), fileName)
            }
            if let jpeg = await fetchAndDownsample(url: url) {
                writeAtomically(jpeg, to: fileURL)
                return (INImage(imageData: jpeg), fileName)
            }
        }
        let fallbackName = "fallback-\(fallback.rawValue).jpg"
        let fallbackURL = directory.appendingPathComponent(fallbackName)
        if let existing = try? Data(contentsOf: fallbackURL), !existing.isEmpty {
            return (INImage(imageData: existing), fallbackName)
        }
        let rendered = renderFallbackJPEG(kind: fallback)
        writeAtomically(rendered, to: fallbackURL)
        return (INImage(imageData: rendered), fallbackName)
    }

    /// Removes old cover thumbnails that are no longer referenced by any active card.
    func pruneUnused(keeping activeFileNames: Set<String>) {
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in files where !name.hasPrefix("fallback-") && !activeFileNames.contains(name) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    private func fetchAndDownsample(url: URL) async -> Data? {
        if url.isFileURL, let raw = try? Data(contentsOf: url) {
            return downsampleToJPEG(data: raw)
        }
        // Prefer ImageCache (memory + disk + offline artwork) before hitting the network directly.
        if let cached = await ImageCache.shared.image(for: url) {
            return encodeUIImageToJPEG(cached)
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true else {
            return nil
        }
        return downsampleToJPEG(data: data)
    }

    private func downsampleToJPEG(data: Data) -> Data? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: targetPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            return nil
        }
        let uiImage = UIImage(cgImage: cgImage)
        return compressJPEG(uiImage)
    }

    private func encodeUIImageToJPEG(_ image: UIImage) -> Data? {
        let pixelSize = CGSize(width: targetPixelSize, height: targetPixelSize)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: pixelSize, format: format)
        let square = renderer.image { _ in
            let aspect = image.size.width / max(image.size.height, 1)
            let drawRect: CGRect
            if aspect > 1 {
                let width = pixelSize.height * aspect
                drawRect = CGRect(x: (pixelSize.width - width) / 2, y: 0, width: width, height: pixelSize.height)
            } else {
                let height = pixelSize.width / max(aspect, 0.01)
                drawRect = CGRect(x: 0, y: (pixelSize.height - height) / 2, width: pixelSize.width, height: height)
            }
            image.draw(in: drawRect)
        }
        return compressJPEG(square)
    }

    private func compressJPEG(_ image: UIImage) -> Data? {
        guard let high = image.jpegData(compressionQuality: 0.8) else { return nil }
        if high.count <= maxBytes { return high }
        return image.jpegData(compressionQuality: 0.65) ?? high
    }

    private func renderFallbackJPEG(kind: FallbackKind) -> Data {
        let size = CGSize(width: targetPixelSize, height: targetPixelSize)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let image = renderer.image { ctx in
            let colors: [CGColor]
            let symbolName: String
            switch kind {
            case .favorites:
                colors = [
                    UIColor(red: 0.96, green: 0.25, blue: 0.39, alpha: 1).cgColor,
                    UIColor(red: 0.72, green: 0.12, blue: 0.28, alpha: 1).cgColor
                ]
                symbolName = "heart.fill"
            case .resume:
                colors = [
                    UIColor(red: 0.18, green: 0.20, blue: 0.28, alpha: 1).cgColor,
                    UIColor(red: 0.10, green: 0.11, blue: 0.16, alpha: 1).cgColor
                ]
                symbolName = "play.fill"
            case .playlist:
                colors = [
                    UIColor(red: 0.20, green: 0.22, blue: 0.27, alpha: 1).cgColor,
                    UIColor(red: 0.11, green: 0.12, blue: 0.15, alpha: 1).cgColor
                ]
                symbolName = "music.note.list"
            }
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1]) {
                ctx.cgContext.drawLinearGradient(
                    gradient,
                    start: .zero,
                    end: CGPoint(x: size.width, y: size.height),
                    options: []
                )
            }
            let config = UIImage.SymbolConfiguration(pointSize: 108, weight: .semibold)
            if let symbol = UIImage(systemName: symbolName, withConfiguration: config)?
                .withTintColor(.white, renderingMode: .alwaysOriginal) {
                let origin = CGPoint(
                    x: (size.width - symbol.size.width) / 2,
                    y: (size.height - symbol.size.height) / 2
                )
                symbol.draw(at: origin)
            }
        }
        return image.jpegData(compressionQuality: 0.8) ?? Data()
    }

    private func writeAtomically(_ data: Data, to url: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private static func fileName(for urlString: String) -> String {
        let digest = SHA256.hash(data: Data(urlString.utf8))
        let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return "\(hex).jpg"
    }
}
#endif

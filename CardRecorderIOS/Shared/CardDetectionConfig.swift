import CoreGraphics
import Foundation

/// Normalized rectangle (0.0...1.0) relative to the landscape game frame.
/// Using normalized coordinates lets the same defaults adapt to any iPhone or iPad resolution.
public struct NormalizedRegion: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var clamped: NormalizedRegion {
        let clampedW = min(max(width, 0.02), 1.0)
        let clampedH = min(max(height, 0.02), 1.0)
        let clampedX = min(max(x, 0.0), 1.0 - clampedW)
        let clampedY = min(max(y, 0.0), 1.0 - clampedH)
        return NormalizedRegion(x: clampedX, y: clampedY, width: clampedW, height: clampedH)
    }

    /// Converts normalized coordinates into pixel space (top-left origin).
    public func pixelRect(inWidth imageWidth: Int, height imageHeight: Int) -> CGRect {
        let c = clamped
        let px = Int((c.x * Double(imageWidth)).rounded(.down))
        let py = Int((c.y * Double(imageHeight)).rounded(.down))
        let pw = max(1, min(imageWidth - px, Int((c.width * Double(imageWidth)).rounded())))
        let ph = max(1, min(imageHeight - py, Int((c.height * Double(imageHeight)).rounded())))
        return CGRect(x: px, y: py, width: pw, height: ph)
    }

    /// Builds a normalized region from reference pixel bounds `{left, top, right, bottom}`.
    public static func fromPixels(
        left: Double,
        top: Double,
        right: Double,
        bottom: Double,
        referenceWidth: Double,
        referenceHeight: Double
    ) -> NormalizedRegion {
        NormalizedRegion(
            x: left / referenceWidth,
            y: top / referenceHeight,
            width: (right - left) / referenceWidth,
            height: (bottom - top) / referenceHeight
        ).clamped
    }
}

public enum RecognitionMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Port of yangdayangda/cardRecorder: 2x downsampled normalized cross-correlation (TM_CCOEFF_NORMED).
    case templateMatching = "template"
    /// Built-in Apple Vision OCR fallback — works out of the box without capturing templates first.
    case visionOCR = "vision"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .templateMatching: return "模板匹配（NCC，原项目原理）"
        case .visionOCR: return "系统文字识别（Apple Vision，免模板）"
        }
    }

    public var shortTitle: String {
        switch self {
        case .templateMatching: return "模板匹配"
        case .visionOCR: return "Vision OCR"
        }
    }
}

public struct CardDetectionConfig: Codable, Equatable, Sendable {
    /// Reference landscape dimensions from `FloatingWindowService.java`.
    public static let referenceWidth: Double = 3200
    public static let referenceHeight: Double = 1440

    public var recognitionMode: RecognitionMode
    /// Polling interval in seconds (original project README recommends 1.5s; SharedPreferences default 2.0s).
    public var pollIntervalSeconds: Double
    /// NCC threshold (0.0...1.0). Higher = stricter matching. Original default: 0.85.
    public var matchThreshold: Double
    /// Base template width for own hand at 3200px reference width. Original: 80.
    public var handTemplateBaseWidth: Double
    /// Base template width for played cards at 3200px reference width. Original: 60.
    public var playedTemplateBaseWidth: Double

    /// Own hand area: `{245, 900, 2800, 1050}` on 3200x1440.
    public var handRegion: NormalizedRegion
    /// Right opponent played-cards area (`player1`): `{1890, 321, 2664, 554}` on 3200x1440.
    public var player1Region: NormalizedRegion
    /// Left opponent played-cards area (`player2`): `{460, 321, 1300, 554}` on 3200x1440.
    public var player2Region: NormalizedRegion

    public init(
        recognitionMode: RecognitionMode = .templateMatching,
        pollIntervalSeconds: Double = 1.5,
        matchThreshold: Double = 0.85,
        handTemplateBaseWidth: Double = 80,
        playedTemplateBaseWidth: Double = 60,
        handRegion: NormalizedRegion = .fromPixels(
            left: 245, top: 900, right: 2800, bottom: 1050,
            referenceWidth: referenceWidth, referenceHeight: referenceHeight
        ),
        player1Region: NormalizedRegion = .fromPixels(
            left: 1890, top: 321, right: 2664, bottom: 554,
            referenceWidth: referenceWidth, referenceHeight: referenceHeight
        ),
        player2Region: NormalizedRegion = .fromPixels(
            left: 460, top: 321, right: 1300, bottom: 554,
            referenceWidth: referenceWidth, referenceHeight: referenceHeight
        )
    ) {
        self.recognitionMode = recognitionMode
        self.pollIntervalSeconds = pollIntervalSeconds
        self.matchThreshold = matchThreshold
        self.handTemplateBaseWidth = handTemplateBaseWidth
        self.playedTemplateBaseWidth = playedTemplateBaseWidth
        self.handRegion = handRegion
        self.player1Region = player1Region
        self.player2Region = player2Region
    }

    public static let `default` = CardDetectionConfig()

    /// Scale ratio matching `FloatingWindowService.java`'s `ratio = mScreenHeight / 3200f` (long edge in landscape).
    public func scaleRatio(forFrameWidth width: Int, height: Int) -> Double {
        let longEdge = Double(max(width, height))
        return max(0.1, longEdge / Self.referenceWidth)
    }
}

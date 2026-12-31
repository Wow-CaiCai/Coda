import CoreGraphics
import Foundation

/// A single template match candidate in downsampled coordinate space.
public struct TemplateMatchRect: Equatable, Sendable {
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int
    public let score: Double

    public init(x: Int, y: Int, width: Int, height: Int, score: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.score = score
    }

    /// Axis-aligned rectangle overlap check matching `CardDetectionUtil.isRectOverlapping`.
    public func overlaps(_ other: TemplateMatchRect) -> Bool {
        x < other.x + other.width &&
        x + width > other.x &&
        y < other.y + other.height &&
        y + height > other.y
    }
}

/// Pure Swift port of `CardDetectionUtil.java` (zero OpenCV dependency).
///
/// Pipeline per region:
/// 1. Resize template to `scale * ratio` (`scale = 80` for hand cards, `60` for played cards).
/// 2. 2x downsample background and template (`pyrDown` equivalent).
/// 3. Normalized cross-correlation (`TM_CCOEFF_NORMED`) using integral images for O(1) window stats.
/// 4. Score-sorted non-overlapping rectangle suppression (NMS).
/// 5. Slot 15 (`jokerPlayed`) adds into rank index 14 (`王`).
public enum CardDetectionEngine {
    /// Counts how many non-overlapping occurrences of `template` appear in `background`.
    public static func matchCount(
        background: GrayscaleImage,
        template: GrayscaleImage,
        threshold: Double,
        downsample: Bool = true
    ) -> Int {
        matchRects(
            background: background,
            template: template,
            threshold: threshold,
            downsample: downsample
        ).count
    }

    public static func matchRects(
        background: GrayscaleImage,
        template: GrayscaleImage,
        threshold: Double,
        downsample: Bool = true
    ) -> [TemplateMatchRect] {
        let bg = downsample ? background.downsampledBy2() : background
        let tpl = downsample ? template.downsampledBy2() : template

        let bgW = bg.width
        let bgH = bg.height
        let tW = tpl.width
        let tH = tpl.height
        guard tW >= 2, tH >= 2, bgW >= tW, bgH >= tH else { return [] }

        let count = tW * tH
        let invCount = 1.0 / Double(count)

        // Template mean and centered L2 norm.
        var tSum = 0.0
        for p in tpl.pixels { tSum += Double(p) }
        let tMean = tSum * invCount

        var tCentered = [Float](repeating: 0, count: count)
        var tVarSum = 0.0
        for i in 0..<count {
            let d = Double(tpl.pixels[i]) - tMean
            tCentered[i] = Float(d)
            tVarSum += d * d
        }
        let tNorm = sqrt(tVarSum)
        guard tNorm > 1e-5 else { return [] }

        // Integral images (sum & sum of squares) for O(1) window mean/variance.
        let stride = bgW + 1
        var integral = [Double](repeating: 0, count: (bgH + 1) * stride)
        var integralSq = [Double](repeating: 0, count: (bgH + 1) * stride)
        for y in 0..<bgH {
            var rowSum = 0.0
            var rowSqSum = 0.0
            let srcRow = y * bgW
            let curRow = (y + 1) * stride
            let prevRow = y * stride
            for x in 0..<bgW {
                let v = Double(bg.pixels[srcRow + x])
                rowSum += v
                rowSqSum += v * v
                integral[curRow + x + 1] = integral[prevRow + x + 1] + rowSum
                integralSq[curRow + x + 1] = integralSq[prevRow + x + 1] + rowSqSum
            }
        }

        let maxX = bgW - tW
        let maxY = bgH - tH
        var candidates: [TemplateMatchRect] = []

        for y in 0...maxY {
            let y1 = y * stride
            let y2 = (y + tH) * stride
            for x in 0...maxX {
                let x1 = x
                let x2 = x + tW

                let sum = integral[y2 + x2] - integral[y1 + x2] - integral[y2 + x1] + integral[y1 + x1]
                let sumSq = integralSq[y2 + x2] - integralSq[y1 + x2] - integralSq[y2 + x1] + integralSq[y1 + x1]
                let variance = sumSq - (sum * sum) * invCount
                if variance <= 1e-7 { continue }

                var dot = 0.0
                for ty in 0..<tH {
                    let bgOffset = (y + ty) * bgW + x
                    let tOffset = ty * tW
                    var rowDot: Float = 0
                    for tx in 0..<tW {
                        rowDot += bg.pixels[bgOffset + tx] * tCentered[tOffset + tx]
                    }
                    dot += Double(rowDot)
                }

                // Since sum(tCentered) == 0, dot(bg, tCentered) == dot(bg - bgMean, t - tMean).
                let score = dot / (sqrt(variance) * tNorm)
                if score >= threshold {
                    candidates.append(TemplateMatchRect(x: x, y: y, width: tW, height: tH, score: score))
                }
            }
        }

        guard !candidates.isEmpty else { return [] }
        candidates.sort { $0.score > $1.score }

        var accepted: [TemplateMatchRect] = []
        for candidate in candidates {
            if !accepted.contains(where: { $0.overlaps(candidate) }) {
                accepted.append(candidate)
            }
        }
        return accepted
    }

    /// Scans a cropped region against slots 1...15 (`CardDetectionUtil.findMatches`).
    public static func findMatches(
        in regionImage: CGImage,
        templates: [CardTemplateSlot: CGImage],
        threshold: Double,
        isHandCard: Bool,
        scaleRatio: Double,
        config: CardDetectionConfig = .default
    ) -> [Int] {
        var result = CardRank.emptyCounts()
        guard let bgGray = GrayscaleImage.from(cgImage: regionImage) else { return result }

        let baseWidth = isHandCard ? config.handTemplateBaseWidth : config.playedTemplateBaseWidth
        let scaledTemplateWidth = max(4.0, baseWidth * scaleRatio)

        for slot in CardTemplateSlot.allCases {
            guard let rawTemplate = templates[slot],
                  let resized = GrayscaleImage.resize(rawTemplate, targetWidth: scaledTemplateWidth),
                  let tplGray = GrayscaleImage.from(cgImage: resized) else {
                continue
            }
            let count = matchCount(
                background: bgGray,
                template: tplGray,
                threshold: threshold,
                downsample: true
            )
            if slot == .jokerPlayed {
                result[CardRank.joker.rawValue] += count
            } else {
                result[slot.targetRankIndex] = count
            }
        }
        return result
    }
}

import CoreGraphics
import Foundation
import Vision

/// Optional out-of-the-box detector using Apple Vision OCR (`VNRecognizeTextRequest`).
/// Useful before the user captures custom `point1...point15` templates for their specific device resolution.
public enum VisionTextCardDetector {
    public static func findMatches(in regionImage: CGImage) -> [Int] {
        var counts = CardRank.emptyCounts()
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US"]
        request.customWords = ["A", "2", "3", "4", "5", "6", "7", "8", "9", "10", "J", "Q", "K", "JOKER"]

        let handler = VNImageRequestHandler(cgImage: regionImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return counts
        }

        guard let observations = request.results else { return counts }
        for observation in observations {
            guard let text = observation.topCandidates(1).first?.string else { continue }
            let tokens = tokenizeRanks(from: text)
            for rank in tokens {
                counts[rank.rawValue] += 1
            }
        }
        return counts
    }

    /// Parses recognized text tokens like `"10"`, `"J Q K"`, `"A2"`, `"JOKER"` into `CardRank` values.
    public static func tokenizeRanks(from rawText: String) -> [CardRank] {
        let upper = rawText.uppercased()
        var results: [CardRank] = []
        let chars = Array(upper)
        var i = 0

        while i < chars.count {
            let ch = chars[i]
            if ch.isWhitespace || ch == "," || ch == "." || ch == "|" || ch == "-" {
                i += 1
                continue
            }

            if i + 5 <= chars.count &&
                chars[i] == "J" && chars[i + 1] == "O" && chars[i + 2] == "K" &&
                chars[i + 3] == "E" && chars[i + 4] == "R" {
                results.append(.joker)
                i += 5
                continue
            }

            if ch == "1", i + 1 < chars.count, chars[i + 1] == "0" {
                results.append(.ten)
                i += 2
                continue
            }

            switch ch {
            case "A": results.append(.ace)
            case "2": results.append(.two)
            case "3": results.append(.three)
            case "4": results.append(.four)
            case "5": results.append(.five)
            case "6": results.append(.six)
            case "7": results.append(.seven)
            case "8": results.append(.eight)
            case "9": results.append(.nine)
            case "J": results.append(.jack)
            case "Q": results.append(.queen)
            case "K": results.append(.king)
            case "王", "鬼": results.append(.joker)
            default: break
            }
            i += 1
        }
        return results
    }
}

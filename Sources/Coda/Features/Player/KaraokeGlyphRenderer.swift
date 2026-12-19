import CoreText
import SwiftUI

/// Cached strips of the original Core Text layout preserve shaping, wrapping,
/// emoji and ruby. Only compositing changes at playback cadence; no retypesetting.
@MainActor
struct KaraokeGlyphRenderer {
    struct Tile {
        let image: CGImage
        let rect: CGRect
        let padLeft: CGFloat
        let padRight: CGFloat
        let timings: [LyricTimingTextAttribute]
        /// Outside this span the glyph is wholly unsung or wholly settled.
        let begin: TimeInterval
        let finish: TimeInterval
        /// Blurred silhouette, rendered once per tile. Applying `setShadow` per
        /// frame made Core Graphics run a CPU Gaussian blur on the main thread.
        let glow = GlowCache()

        init(image: CGImage, rect: CGRect, padLeft: CGFloat = 0, padRight: CGFloat = 0, timings: [LyricTimingTextAttribute]) {
            self.image = image
            self.rect = rect
            self.padLeft = padLeft
            self.padRight = padRight
            self.timings = timings
            begin = timings.map { min($0.startTime, $0.syllableStartTime, $0.wordStartTime) }.min() ?? 0
            finish = timings.map { timing in
                let span = max(timing.wordEndTime - timing.wordStartTime,
                               timing.syllableEndTime - timing.syllableStartTime, 0)
                return max(timing.endTime, timing.syllableEndTime, timing.wordEndTime) + span * 0.55 + 1.2
            }.max() ?? 0
        }

        func phase(at time: TimeInterval, reduced: Bool) -> KaraokeGlyphVisualState.State {
            if timings.isEmpty { return .init(reveal: 1, lift: 0, emphasis: 0, glow: 0) }
            if time < begin { return .init(reveal: 0, lift: 0, emphasis: 0, glow: 0) }
            if time > finish { return .init(reveal: 1, lift: reduced ? 0 : 1, emphasis: 0, glow: 0) }
            if timings.count == 1 {
                let single = KaraokeGlyphVisualState.state(timing: timings[0], at: time)
                return reduced ? .init(reveal: single.reveal, lift: 0, emphasis: 0, glow: 0) : single
            }
            var revealSum = 0.0
            var maxLift = 0.0
            var maxEmphasis = 0.0
            var maxGlow = 0.0
            for timing in timings {
                let s = KaraokeGlyphVisualState.state(timing: timing, at: time)
                revealSum += s.reveal
                if !reduced {
                    if s.lift > maxLift { maxLift = s.lift }
                    if s.emphasis > maxEmphasis { maxEmphasis = s.emphasis }
                    if s.glow > maxGlow { maxGlow = s.glow }
                }
            }
            return .init(
                reveal: revealSum / Double(timings.count),
                lift: maxLift,
                emphasis: maxEmphasis,
                glow: maxGlow
            )
        }
    }
    /// Lazily built, shared by reference so tiles stay immutable values.
    final class GlowCache {
        struct Glow { let image: CGImage; let rect: CGRect }
        private var built = false
        private var value: Glow?

        func glow(for tile: Tile, blur: CGFloat, scale: CGFloat) -> Glow? {
            if built { return value }
            built = true
            // Soft bloom doesn't benefit from 3x retina sampling; capping at 1.5x cuts
            // per-glyph CPU Gaussian blur cost and backing memory by ~4x on 3x phones.
            let glowScale = min(scale, 1.5)
            let pad = ceil(blur * 1.6 * glowScale)
            let width = Int(ceil(tile.rect.width * glowScale) + pad * 2)
            let height = Int(ceil(tile.rect.height * glowScale) + pad * 2)
            guard width > 0, height > 0, width < 8192, height < 8192,
                  let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            let drawRect = CGRect(x: pad, y: pad, width: tile.rect.width * glowScale,
                                  height: tile.rect.height * glowScale)
            // Two-pass pre-baked bloom (wide outer aura + tight luminous core)
            // rendered once per tile: zero extra per-frame CPU blur cost.
            bitmap.setShadow(offset: .zero, blur: blur * glowScale, color: CGColor(gray: 1, alpha: 0.85))
            bitmap.draw(tile.image, in: drawRect)
            bitmap.setShadow(offset: .zero, blur: blur * 0.42 * glowScale, color: CGColor(gray: 1, alpha: 0.90))
            bitmap.draw(tile.image, in: drawRect)
            guard let image = bitmap.makeImage() else { return nil }
            let inset = pad / glowScale
            value = Glow(image: image, rect: tile.rect.insetBy(dx: -inset, dy: -inset))
            return value
        }
    }

    private var lastPhases: [SIMD4<Int16>] = []
    private var cachedStates: [KaraokeGlyphVisualState.State] = []
    private var cachedStatesTime: TimeInterval = .nan
    private var cachedStatesReduced = false
    private var cachedScale: CGFloat = 0
    private var tiles: [Tile] = []
    private var cachedBounds: CGRect = .null
    private var attributed: NSAttributedString?
    private var timing: [LyricTimingTextAttribute] = []
    private var ranges: [NSRange] = []
    private var size: CGFloat = 0

    mutating func update(line: LyricLine, words: [LyricWord], segments: [RubySegment],
                         style: RubyAttributedString.Style) {
        attributed = RubyAttributedString.make(segments, style: style)
        size = style.size
        cachedBounds = .null
        cachedStatesTime = .nan
        cachedStates.removeAll(keepingCapacity: true)
        tiles = []
        let joined = words.map(\.text).joined()
        let source = TimedLyricTextBuilder.attributes(from: words.map {
            LyricSyllable(text: $0.text, startTime: $0.start, endTime: $0.end)
        })
        let leading = joined.count - joined.drop(while: \.isWhitespace).count
        if joined == line.text {
            timing = source
        } else if joined.trimmingCharacters(in: .whitespacesAndNewlines) == line.text {
            timing = Array(source.dropFirst(leading).prefix(line.text.count))
        } else {
            timing = [] // Unmatched source must never illuminate unrelated characters.
        }
        ranges = []
        var location = 0
        for segment in segments {
            // Keep a ruby annotation and its base together to avoid tearing readings.
            let pieces = segment.ruby == nil ? segment.text.map(String.init) : [segment.text]
            for piece in pieces {
                let length = (piece as NSString).length
                ranges.append(NSRange(location: location, length: length))
                location += length
            }
        }
    }

    private mutating func evaluateStates(at time: TimeInterval, reduced: Bool) {
        if cachedStatesTime == time, cachedStatesReduced == reduced, cachedStates.count == tiles.count {
            return
        }
        cachedStatesTime = time
        cachedStatesReduced = reduced
        if cachedStates.count != tiles.count {
            cachedStates = tiles.map { $0.phase(at: time, reduced: reduced) }
        } else {
            for i in tiles.indices {
                cachedStates[i] = tiles[i].phase(at: time, reduced: reduced)
            }
        }
    }

    /// Union of the glyphs whose visible state moved since the last call. Only
    /// these need repainting; nil when the frame would be identical.
    mutating func invalidatedRect(at time: TimeInterval) -> CGRect? {
        let reduced = Platform.isReduceMotionEnabled
        evaluateStates(at: time, reduced: reduced)
        guard lastPhases.count == tiles.count else {
            lastPhases = cachedStates.map { state in
                SIMD4<Int16>(
                    Int16((state.reveal * 128).rounded()),
                    Int16((state.lift * 128).rounded()),
                    Int16((state.emphasis * 128).rounded()),
                    Int16((state.glow * 128).rounded())
                )
            }
            return tiles.isEmpty ? nil : cachedBounds.insetBy(dx: -size, dy: -size)
        }
        var dirty = CGRect.null
        for index in tiles.indices {
            let state = cachedStates[index]
            let quantized = SIMD4<Int16>(
                Int16((state.reveal * 128).rounded()),
                Int16((state.lift * 128).rounded()),
                Int16((state.emphasis * 128).rounded()),
                Int16((state.glow * 128).rounded())
            )
            if quantized != lastPhases[index] {
                lastPhases[index] = quantized
                dirty = dirty.union(paintedRect(tiles[index]))
            }
        }
        return dirty.isNull ? nil : dirty.integral
    }

    /// Covers the glyph with its lift, swell and glow.
    private func paintedRect(_ tile: Tile) -> CGRect {
        tile.rect.insetBy(dx: -(size * 0.56 + tile.rect.width * 0.06 + 4),
                          dy: -(size * 0.56 + tile.rect.height * 0.06 + 4))
    }

    mutating func draw(in bounds: CGRect, context: CGContext, at time: TimeInterval, scale tileScale: CGFloat = 2) {
        guard let attributed, bounds.width > 0, bounds.height > 0 else { return }
        if cachedBounds != bounds || cachedScale != tileScale {
            cachedBounds = bounds
            cachedScale = tileScale
            lastPhases = []
            cachedStatesTime = .nan
            tiles = makeTiles(attributed, bounds: bounds, scale: tileScale)
        }
        guard !tiles.isEmpty else {
            RubyAttributedString.draw(attributed, in: bounds, context: context)
            return
        }
        let reduced = Platform.isReduceMotionEnabled
        evaluateStates(at: time, reduced: reduced)
        let clip = context.boundingBoxOfClipPath
        for index in tiles.indices where paintedRect(tiles[index]).intersects(clip) {
            let state = cachedStates[index]
            let tileRect = tiles[index].rect
            context.saveGState()
            let scale = 1 + CGFloat(state.emphasis) * 0.095 + CGFloat(state.glow) * 0.018
            context.translateBy(x: tileRect.midX, y: tileRect.midY + CGFloat(state.lift) * size * 0.12)
            context.scaleBy(x: scale, y: scale)
            let rect = CGRect(x: -tileRect.width / 2, y: -tileRect.height / 2,
                              width: tileRect.width, height: tileRect.height)
            context.setAlpha(0.28)
            context.draw(tiles[index].image, in: rect)
            if state.reveal > 0 {
                let tile = tiles[index]
                let glow = state.glow > 0.004
                    ? tile.glow.glow(for: tile, blur: size * 0.36, scale: tileScale) : nil
                // Glow rect in the same translated/scaled space as `rect`.
                let glowRect = glow.map {
                    CGRect(x: $0.rect.minX - tile.rect.midX, y: $0.rect.minY - tile.rect.midY,
                           width: $0.rect.width, height: $0.rect.height)
                }
                context.setAlpha(1)
                if state.reveal >= 1 {
                    if let glow, let glowRect {
                        context.setAlpha(min(1, CGFloat(state.glow * 0.92)))
                        context.draw(glow.image, in: glowRect)
                    }
                    context.setAlpha(1)
                    context.draw(tile.image, in: rect)
                } else {
                    // The layer is composited with the alpha current at begin:
                    // reset it from the 0.28 unsung ink first.
                    context.setAlpha(1)
                    // Bounded: an open-ended layer covers the whole line per glyph.
                    context.beginTransparencyLayer(in: glowRect ?? rect, auxiliaryInfo: nil)
                    if let glow, let glowRect {
                        context.setAlpha(min(1, CGFloat(state.glow * 0.92)))
                        context.draw(glow.image, in: glowRect)
                    }
                    context.setAlpha(1)
                    context.draw(tile.image, in: rect)
                    context.setBlendMode(.destinationIn)
                    let tile = tiles[index]
                    let wipeMinX = rect.minX + tile.padLeft
                    let wipeWidth = max(1, rect.width - tile.padLeft - tile.padRight)
                    let feather = min(wipeWidth * 0.55, size * 0.30)
                    let front = wipeMinX - feather + (wipeWidth + 2 * feather) * state.reveal
                    context.drawLinearGradient(Self.wipeGradient,
                        start: CGPoint(x: front - feather, y: 0), end: CGPoint(x: front + feather, y: 0),
                        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
                    context.endTransparencyLayer()
                }
            }
            context.restoreGState()
        }
    }

    private static let wipeGradient = CGGradient(
        colorsSpace: CGColorSpaceCreateDeviceGray(),
        colors: [CGColor(gray: 1, alpha: 1), CGColor(gray: 1, alpha: 0)] as CFArray,
        locations: [0, 1])!

    private func makeTiles(_ string: NSAttributedString, bounds: CGRect, scale: CGFloat) -> [Tile] {
        let fitted = RubyAttributedString.fittedSize(string, width: bounds.width)
        let height = max(bounds.height, ceil(fitted.height))
        let width = bounds.width
        guard width.isFinite, height.isFinite, width < 8192, height < 16384 else { return [] }
        let framesetter = CTFramesetterCreateWithAttributedString(string)
        let frame = CTFramesetterCreateFrame(framesetter, CFRangeMake(0, 0),
            CGPath(rect: CGRect(x: 0, y: 0, width: width, height: height), transform: nil), nil)
        let lines = CTFrameGetLines(frame) as! [CTLine]
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRangeMake(0, 0), &origins)
        var characterRanges: [NSRange] = []
        var offset = 0
        for character in string.string {
            let length = String(character).utf16.count
            characterRanges.append(NSRange(location: offset, length: length))
            offset += length
        }
        // Extra horizontal bleed per isolated glyph bitmap so overhanging strokes
        // (e.g. "AW", "WA", "AY", italic letters) are never clipped or sliced into neighbours.
        let glyphPad = ceil(size * 0.28)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var result: [Tile] = []
        var top = height
        for (index, line) in lines.enumerated() {
            let origin = origins[index]
            var descent: CGFloat = 0
            CTLineGetTypographicBounds(line, nil, &descent, nil)
            let bottom = index == lines.count - 1 ? 0 : max(0, origin.y - descent - 1)
            let tileHeight = top - bottom
            let lineRange = CTLineGetStringRange(line)
            let nsLine = NSRange(location: lineRange.location, length: lineRange.length)
            let runs = (CTLineGetGlyphRuns(line) as? [CTRun]) ?? []
            let runEntries: [(run: CFRange, ctRun: CTRun, indices: [CFIndex])] = runs.map { run in
                let count = CTRunGetGlyphCount(run)
                var glyphIndices = [CFIndex](repeating: 0, count: count)
                CTRunGetStringIndices(run, CFRangeMake(0, 0), &glyphIndices)
                return (CTRunGetStringRange(run), run, glyphIndices)
            }
            for range in ranges {
                let intersection = NSIntersectionRange(range, nsLine)
                guard intersection.length > 0,
                      !(string.string as NSString).substring(with: intersection).allSatisfy(\.isWhitespace) else { continue }
                let first = CTLineGetOffsetForStringIndex(line, intersection.location, nil) + origin.x
                let last = CTLineGetOffsetForStringIndex(line, NSMaxRange(intersection), nil) + origin.x
                let advanceMinX = min(first, last)
                let advanceMaxX = max(first, last)
                let tileMinX = floor((advanceMinX - glyphPad) * scale) / scale
                let tileMaxX = ceil((advanceMaxX + glyphPad) * scale) / scale
                let tileWidth = tileMaxX - tileMinX
                let pxW = Int(ceil(tileWidth * scale))
                let pxH = Int(ceil(tileHeight * scale))
                guard pxW > 0, pxH > 0, pxW < 8192, pxH < 8192,
                      let glyphCtx = CGContext(data: nil, width: pxW, height: pxH,
                                               bitsPerComponent: 8, bytesPerRow: 0,
                                               space: colorSpace,
                                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
                glyphCtx.scaleBy(x: scale, y: scale)
                glyphCtx.textMatrix = .identity
                glyphCtx.textPosition = CGPoint(x: origin.x - tileMinX, y: origin.y - bottom)
                let intStart = intersection.location
                let intEnd = NSMaxRange(intersection)
                var drewGlyph = false
                for entry in runEntries {
                    let runStart = entry.run.location
                    let runEnd = runStart + entry.run.length
                    if runEnd <= intStart || runStart >= intEnd { continue }
                    let indices = entry.indices
                    var idx = 0
                    while idx < indices.count {
                        let sIdx = indices[idx]
                        if sIdx >= intStart && sIdx < intEnd {
                            var runEndIdx = idx + 1
                            while runEndIdx < indices.count && indices[runEndIdx] >= intStart && indices[runEndIdx] < intEnd {
                                runEndIdx += 1
                            }
                            CTRunDraw(entry.ctRun, glyphCtx, CFRangeMake(idx, runEndIdx - idx))
                            drewGlyph = true
                            idx = runEndIdx
                        } else {
                            idx += 1
                        }
                    }
                }
                guard drewGlyph, let piece = glyphCtx.makeImage() else { continue }
                let indices = characterRanges.indices.filter {
                    NSIntersectionRange(characterRanges[$0], intersection).length > 0
                }
                let times = indices.compactMap { $0 < timing.count ? timing[$0] : nil }
                let padLeft = max(0, advanceMinX - tileMinX)
                let padRight = max(0, tileMaxX - advanceMaxX)
                let cropMinY = floor((height - top) * scale)
                let cropMaxY = cropMinY + CGFloat(pxH)
                result.append(Tile(image: piece,
                    rect: CGRect(x: bounds.minX + tileMinX,
                                 y: bounds.maxY - cropMaxY / scale,
                                 width: tileWidth,
                                 height: tileHeight),
                    padLeft: padLeft,
                    padRight: padRight,
                    timings: times))
            }
            top = bottom
        }
        return result
    }
}

/// Timing is absolute: pause and seek never leave an independent animation running.
enum KaraokeGlyphVisualState {
    struct State {
        let reveal: Double
        let lift: Double
        let emphasis: Double
        let glow: Double
    }

    static func state(timing: LyricTimingTextAttribute, at time: TimeInterval) -> State {
        guard !timing.isWhitespace else { return State(reveal: time >= timing.startTime ? 1 : 0, lift: 0, emphasis: 0, glow: 0) }
        let reveal = LyricHighlightRevealProgress.progress(playbackTime: time, timing: timing,
            detectionMode: .character, durationThreshold: 0.95)
        let emphasis = LyricLongToneEmphasis.state(playbackTime: time, timing: timing,
            detectionMode: .character, durationThreshold: 0.95)
        // Buoyant ease-out rise on entry + extra float on held long tones.
        let liftSpan = max(0.24, (timing.endTime - timing.startTime) + 0.28)
        let liftProgress = min(1, max(0, (time - timing.startTime) / liftSpan))
        let baseLift = 1 - pow(1 - liftProgress, 2.8)
        let lift = baseLift + emphasis.envelope * 0.35
        // Smooth luminous attack & lingering bloom tail (Apple Music style).
        let attackRaw = min(1, max(0, (time - timing.startTime) / 0.10))
        let attack = 1 - pow(1 - attackRaw, 2.2)
        let tailRaw = min(1, max(0, 1 - (time - timing.endTime) / 0.68))
        let tail = tailRaw * tailRaw * (3 - 2 * tailRaw)
        return State(reveal: reveal, lift: lift,
                     emphasis: emphasis.envelope * emphasis.expansionAmount,
                     glow: max(emphasis.envelope * emphasis.glowAmount, attack * tail * 0.78))
    }
}

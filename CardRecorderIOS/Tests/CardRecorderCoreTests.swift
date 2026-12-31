import CoreGraphics
import XCTest

final class CardRecorderCoreTests: XCTestCase {
    func testInitialDeckHas54Cards() {
        let state = CardRecorderState()
        XCTAssertEqual(state.totalRemaining, 54)
        XCTAssertEqual(state.remainingCounts[CardRank.ace.rawValue], 4)
        XCTAssertEqual(state.remainingCounts[CardRank.king.rawValue], 4)
        XCTAssertEqual(state.remainingCounts[CardRank.joker.rawValue], 2)
    }

    func testInitializeWithHandSubtractsCardsOnce() {
        var state = CardRecorderState()
        var hand = CardRank.emptyCounts()
        hand[CardRank.ace.rawValue] = 2
        hand[CardRank.two.rawValue] = 1
        hand[CardRank.joker.rawValue] = 1

        XCTAssertTrue(state.initializeWithHand(hand))
        XCTAssertTrue(state.handInitialized)
        XCTAssertEqual(state.remainingCounts[CardRank.ace.rawValue], 2)
        XCTAssertEqual(state.remainingCounts[CardRank.two.rawValue], 3)
        XCTAssertEqual(state.remainingCounts[CardRank.joker.rawValue], 1)
        XCTAssertEqual(state.totalRemaining, 50)
    }

    func testIsPlayChangedIgnoresEmptyAndRepeatedFrames() {
        var play = CardRank.emptyCounts()
        play[CardRank.three.rawValue] = 3

        XCTAssertTrue(CardRecorderState.isPlayChanged(last: CardRank.emptyCounts(), current: play))
        XCTAssertFalse(CardRecorderState.isPlayChanged(last: play, current: play))
        XCTAssertFalse(CardRecorderState.isPlayChanged(last: play, current: CardRank.emptyCounts()))
    }

    func testApplyPlayedFrameAndUndo() {
        var state = CardRecorderState()
        var p1 = CardRank.emptyCounts()
        p1[CardRank.king.rawValue] = 2

        XCTAssertTrue(state.applyPlayedFrame(player1: p1, player2: CardRank.emptyCounts()))
        XCTAssertEqual(state.remainingCounts[CardRank.king.rawValue], 2)

        // Same frame repeated should not subtract again.
        XCTAssertFalse(state.applyPlayedFrame(player1: p1, player2: CardRank.emptyCounts()))
        XCTAssertEqual(state.remainingCounts[CardRank.king.rawValue], 2)

        // Cleared table should not subtract.
        XCTAssertFalse(state.applyPlayedFrame(player1: CardRank.emptyCounts(), player2: CardRank.emptyCounts()))
        XCTAssertEqual(state.remainingCounts[CardRank.king.rawValue], 2)

        // Undo restores the K pair.
        XCTAssertTrue(state.undoLastAction())
        XCTAssertEqual(state.remainingCounts[CardRank.king.rawValue], 4)
    }

    func testNormalizedRegionMatchesReferencePixels() {
        let cfg = CardDetectionConfig.default
        let rect = cfg.handRegion.pixelRect(inWidth: 3200, height: 1440)
        XCTAssertEqual(Int(rect.minX), 245)
        XCTAssertEqual(Int(rect.minY), 900)
        XCTAssertEqual(Int(rect.maxX), 2800)
        XCTAssertEqual(Int(rect.maxY), 1050)
    }

    func testTemplateMatchingFindsTwoNonOverlappingPatterns() {
        let bgW = 64
        let bgH = 24
        var bg = [Float](repeating: 0.1, count: bgW * bgH)

        let tW = 8
        let tH = 8
        var tpl = [Float](repeating: 0.0, count: tW * tH)
        for y in 0..<tH {
            for x in 0..<tW {
                // High-contrast L/cross pattern so NCC norm is strong.
                let v: Float = (x < 2 || y < 2 || (x == y)) ? 0.95 : 0.1
                tpl[y * tW + x] = v
            }
        }

        // Stamp template twice at non-overlapping locations.
        for originX in [6, 40] {
            for y in 0..<tH {
                for x in 0..<tW {
                    bg[(8 + y) * bgW + (originX + x)] = tpl[y * tW + x]
                }
            }
        }

        let bgImg = GrayscaleImage(width: bgW, height: bgH, pixels: bg)
        let tplImg = GrayscaleImage(width: tW, height: tH, pixels: tpl)
        let count = CardDetectionEngine.matchCount(
            background: bgImg,
            template: tplImg,
            threshold: 0.90,
            downsample: false
        )
        XCTAssertEqual(count, 2)
    }

    func testTemplateOverlapSuppression() {
        let a = TemplateMatchRect(x: 10, y: 10, width: 8, height: 8, score: 0.95)
        let b = TemplateMatchRect(x: 14, y: 12, width: 8, height: 8, score: 0.90)
        let c = TemplateMatchRect(x: 20, y: 10, width: 8, height: 8, score: 0.92)
        XCTAssertTrue(a.overlaps(b))
        XCTAssertFalse(a.overlaps(c))
    }

    func testVisionTokenizerParsesRanksIncludingTenAndJoker() {
        let ranks = VisionTextCardDetector.tokenizeRanks(from: "A 2 10 J Q K JOKER")
        XCTAssertEqual(ranks, [.ace, .two, .ten, .jack, .queen, .king, .joker])
    }
}

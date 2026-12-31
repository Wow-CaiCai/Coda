import Foundation

public struct CardActionRecord: Codable, Equatable, Sendable {
    public enum Source: String, Codable, Sendable {
        case handInit = "手牌"
        case player1 = "下家"
        case player2 = "上家"
        case manual = "手动"
    }

    public var source: Source
    public var delta: [Int]
    public var timestamp: TimeInterval

    public init(source: Source, delta: [Int], timestamp: TimeInterval = Date().timeIntervalSince1970) {
        self.source = source
        self.delta = delta
        self.timestamp = timestamp
    }

    public var summary: String {
        "\(source.rawValue): \(CardRank.formatPlayed(delta))"
    }
}

/// Core card-counting state machine ported from `FloatingWindowService.java`.
///
/// Key improvements over the original Android implementation:
/// - Treats all-zero detections (cleared table) as a state reset without subtracting.
/// - Clamps remaining counts to `>= 0` and stores an undo stack for misreads.
/// - Tracks whether own hand has already been initialized for the current round.
public struct CardRecorderState: Codable, Equatable, Sendable {
    /// Remaining unplayed cards indexed by `CardRank.rawValue` (1...14).
    public var remainingCounts: [Int]
    /// Most recent played cards detected in player1 (right opponent) area.
    public var player1LastPlayed: [Int]
    /// Most recent played cards detected in player2 (left opponent) area.
    public var player2LastPlayed: [Int]
    /// Whether the round's initial hand scan has already occurred.
    public var handInitialized: Bool
    /// Whether broadcast sampling is actively recording (false = paused).
    public var isMonitoring: Bool
    /// Whether the ReplayKit broadcast extension is currently running.
    public var isBroadcastActive: Bool
    /// Last processed frame timestamp (seconds since epoch).
    public var lastScanTimestamp: TimeInterval
    /// Total frames analyzed in this round.
    public var scanCount: Int
    /// Recent subtraction actions for undo / debugging.
    public var history: [CardActionRecord]
    /// Short status note shown in the UI and PiP overlay.
    public var statusMessage: String

    public init(
        remainingCounts: [Int] = CardRank.fullDeckCounts(),
        player1LastPlayed: [Int] = CardRank.emptyCounts(),
        player2LastPlayed: [Int] = CardRank.emptyCounts(),
        handInitialized: Bool = false,
        isMonitoring: Bool = true,
        isBroadcastActive: Bool = false,
        lastScanTimestamp: TimeInterval = 0,
        scanCount: Int = 0,
        history: [CardActionRecord] = [],
        statusMessage: String = "等待开始"
    ) {
        self.remainingCounts = Self.normalized(remainingCounts)
        self.player1LastPlayed = Self.normalized(player1LastPlayed)
        self.player2LastPlayed = Self.normalized(player2LastPlayed)
        self.handInitialized = handInitialized
        self.isMonitoring = isMonitoring
        self.isBroadcastActive = isBroadcastActive
        self.lastScanTimestamp = lastScanTimestamp
        self.scanCount = scanCount
        self.history = history
        self.statusMessage = statusMessage
    }

    public var totalRemaining: Int {
        (1...14).reduce(0) { $0 + max(0, remainingCounts[$1]) }
    }

    /// Resets the deck back to 54 cards and clears opponent snapshots.
    public mutating func startNewRound(status: String = "新一局已重置，等待识别手牌") {
        remainingCounts = CardRank.fullDeckCounts()
        player1LastPlayed = CardRank.emptyCounts()
        player2LastPlayed = CardRank.emptyCounts()
        handInitialized = false
        scanCount = 0
        history = []
        statusMessage = status
    }

    /// Subtracts the player's own initial hand (equivalent to `initScreenShot()`).
    @discardableResult
    public mutating func initializeWithHand(_ detectedHand: [Int], timestamp: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        let normalizedHand = Self.normalized(detectedHand)
        remainingCounts = CardRank.fullDeckCounts()
        player1LastPlayed = CardRank.emptyCounts()
        player2LastPlayed = CardRank.emptyCounts()
        history = []
        scanCount = 1
        lastScanTimestamp = timestamp
        handInitialized = true

        guard Self.hasAnyCard(normalizedHand) else {
            statusMessage = "已重置，未在手牌区检测到牌"
            return false
        }

        subtract(normalizedHand)
        pushHistory(CardActionRecord(source: .handInit, delta: normalizedHand, timestamp: timestamp))
        statusMessage = "已识别手牌 \(Self.total(normalizedHand)) 张"
        return true
    }

    /// Port of `isChange(last, current)`: returns true when the newly observed play differs from the last one
    /// and contains at least one card.
    public static func isPlayChanged(last: [Int], current: [Int]) -> Bool {
        let lhs = normalized(last)
        let rhs = normalized(current)
        guard hasAnyCard(rhs) else { return false }
        return lhs != rhs
    }

    /// Updates both opponents' played areas and subtracts any newly detected play.
    /// Returns true if either player triggered a state change.
    @discardableResult
    public mutating func applyPlayedFrame(
        player1: [Int],
        player2: [Int],
        timestamp: TimeInterval = Date().timeIntervalSince1970
    ) -> Bool {
        let p1 = Self.normalized(player1)
        let p2 = Self.normalized(player2)
        var changed = false

        if Self.isPlayChanged(last: player1LastPlayed, current: p1) {
            subtract(p1)
            pushHistory(CardActionRecord(source: .player1, delta: p1, timestamp: timestamp))
            changed = true
        }
        if Self.isPlayChanged(last: player2LastPlayed, current: p2) {
            subtract(p2)
            pushHistory(CardActionRecord(source: .player2, delta: p2, timestamp: timestamp))
            changed = true
        }

        player1LastPlayed = p1
        player2LastPlayed = p2
        lastScanTimestamp = timestamp
        scanCount += 1

        if changed {
            statusMessage = "已更新出牌记录"
        }
        return changed
    }

    /// Adjusts a single rank manually (`delta = -1` when played, `+1` to restore).
    public mutating func adjust(rank: CardRank, delta: Int, timestamp: TimeInterval = Date().timeIntervalSince1970) {
        let idx = rank.rawValue
        let next = min(rank.initialCount, max(0, remainingCounts[idx] + delta))
        let actualDelta = remainingCounts[idx] - next
        guard actualDelta != 0 else { return }
        remainingCounts[idx] = next
        if actualDelta > 0 {
            var record = CardRank.emptyCounts()
            record[idx] = actualDelta
            pushHistory(CardActionRecord(source: .manual, delta: record, timestamp: timestamp))
        }
        statusMessage = "手动调整 \(rank.displayName) → \(next)"
    }

    /// Undoes the most recent subtraction action.
    @discardableResult
    public mutating func undoLastAction() -> Bool {
        guard let last = history.popLast() else { return false }
        for rank in CardRank.allCases {
            let idx = rank.rawValue
            remainingCounts[idx] = min(rank.initialCount, remainingCounts[idx] + last.delta[idx])
        }
        if last.source == .handInit {
            handInitialized = false
        }
        statusMessage = "已撤销：\(last.summary)"
        return true
    }

    private mutating func subtract(_ delta: [Int]) {
        for idx in 1...14 {
            remainingCounts[idx] = max(0, remainingCounts[idx] - max(0, delta[idx]))
        }
    }

    private mutating func pushHistory(_ record: CardActionRecord) {
        history.append(record)
        if history.count > 60 {
            history.removeFirst(history.count - 60)
        }
    }

    public static func hasAnyCard(_ counts: [Int]) -> Bool {
        (1...min(14, counts.count - 1)).contains { counts[$0] > 0 }
    }

    public static func total(_ counts: [Int]) -> Int {
        (1...min(14, counts.count - 1)).reduce(0) { $0 + max(0, counts[$1]) }
    }

    public static func normalized(_ counts: [Int]) -> [Int] {
        var result = CardRank.emptyCounts()
        for idx in 1...min(14, counts.count - 1) {
            result[idx] = max(0, counts[idx])
        }
        return result
    }
}

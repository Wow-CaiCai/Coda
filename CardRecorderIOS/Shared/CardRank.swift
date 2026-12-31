import Foundation

/// Card rank indices matching yangdayangda/cardRecorder:
/// index 1..13 = A, 2, 3, 4, 5, 6, 7, 8, 9, 10, J, Q, K; index 14 = 王 (both jokers combined).
/// Template index 15 is reserved for the joker glyph inside the played-card area.
public enum CardRank: Int, CaseIterable, Identifiable, Codable, Sendable {
    case ace = 1
    case two = 2
    case three = 3
    case four = 4
    case five = 5
    case six = 6
    case seven = 7
    case eight = 8
    case nine = 9
    case ten = 10
    case jack = 11
    case queen = 12
    case king = 13
    case joker = 14

    public var id: Int { rawValue }

    public var displayName: String {
        switch self {
        case .ace: return "A"
        case .two: return "2"
        case .three: return "3"
        case .four: return "4"
        case .five: return "5"
        case .six: return "6"
        case .seven: return "7"
        case .eight: return "8"
        case .nine: return "9"
        case .ten: return "10"
        case .jack: return "J"
        case .queen: return "Q"
        case .king: return "K"
        case .joker: return "王"
        }
    }

    public var initialCount: Int {
        self == .joker ? 2 : 4
    }

    /// Typical Dou Dizhu display order (big to small) for the overlay bar.
    public static let douDizhuOrder: [CardRank] = [
        .joker, .two, .ace, .king, .queen, .jack, .ten,
        .nine, .eight, .seven, .six, .five, .four, .three,
    ]

    /// Index 0 is unused so array indices align directly with `rawValue` (1...14).
    public static func emptyCounts() -> [Int] {
        Array(repeating: 0, count: 15)
    }

    public static func fullDeckCounts() -> [Int] {
        var counts = emptyCounts()
        for rank in CardRank.allCases {
            counts[rank.rawValue] = rank.initialCount
        }
        return counts
    }

    public static func formatPlayed(_ counts: [Int]) -> String {
        guard counts.count >= 15 else { return "空" }
        var output = ""
        for rank in CardRank.douDizhuOrder {
            let n = max(0, counts[rank.rawValue])
            if n > 0 {
                output += String(repeating: rank.displayName, count: n)
            }
        }
        return output.isEmpty ? "空" : output
    }
}

/// Template slot identifier (1...15).
/// 1...14 map directly to hand/played ranks; 15 is the alternate joker template for played cards.
public enum CardTemplateSlot: Int, CaseIterable, Identifiable, Codable, Sendable {
    case ace = 1
    case two = 2
    case three = 3
    case four = 4
    case five = 5
    case six = 6
    case seven = 7
    case eight = 8
    case nine = 9
    case ten = 10
    case jack = 11
    case queen = 12
    case king = 13
    case jokerHand = 14
    case jokerPlayed = 15

    public var id: Int { rawValue }

    public var fileName: String {
        "point\(rawValue).png"
    }

    public var displayName: String {
        switch self {
        case .jokerHand: return "王(手牌)"
        case .jokerPlayed: return "王(出牌)"
        default: return CardRank(rawValue: rawValue)?.displayName ?? "\(rawValue)"
        }
    }

    public var targetRankIndex: Int {
        self == .jokerPlayed ? CardRank.joker.rawValue : rawValue
    }
}

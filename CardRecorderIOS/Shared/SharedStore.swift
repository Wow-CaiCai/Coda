import Foundation

/// Commands sent from the main app to the ReplayKit Broadcast Upload Extension.
public enum RecorderCommand: String, Codable, Sendable {
    case initializeHand
    case resetRound
    case pause
    case resume
}

/// Shared App Group storage bridging the main app and the ReplayKit Broadcast Upload Extension.
/// Gracefully falls back to `UserDefaults.standard` when the App Group entitlement is stripped
/// (for example during certain free-account sideloading setups).
public final class SharedStore: @unchecked Sendable {
    public static let appGroupIdentifier = "group.com.tutubinary.cardrecorder"
    public static let shared = SharedStore()

    private enum Keys {
        static let state = "card_recorder.state.v1"
        static let config = "card_recorder.config.v1"
        static let command = "card_recorder.command.v1"
        static let commandTimestamp = "card_recorder.command_ts.v1"
    }

    private let defaults: UserDefaults
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    public let isUsingAppGroup: Bool

    public init(appGroupIdentifier: String = SharedStore.appGroupIdentifier) {
        if let groupDefaults = UserDefaults(suiteName: appGroupIdentifier) {
            self.defaults = groupDefaults
            self.isUsingAppGroup = true
        } else {
            self.defaults = .standard
            self.isUsingAppGroup = false
        }
    }

    public var sharedContainerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupIdentifier)
    }

    public func loadState() -> CardRecorderState {
        guard let data = defaults.data(forKey: Keys.state),
              let state = try? decoder.decode(CardRecorderState.self, from: data) else {
            return CardRecorderState()
        }
        return state
    }

    public func saveState(_ state: CardRecorderState) {
        if let data = try? encoder.encode(state) {
            defaults.set(data, forKey: Keys.state)
        }
    }

    public func loadConfig() -> CardDetectionConfig {
        guard let data = defaults.data(forKey: Keys.config),
              let config = try? decoder.decode(CardDetectionConfig.self, from: data) else {
            return .default
        }
        return config
    }

    public func saveConfig(_ config: CardDetectionConfig) {
        if let data = try? encoder.encode(config) {
            defaults.set(data, forKey: Keys.config)
        }
    }

    public func sendCommand(_ command: RecorderCommand) {
        defaults.set(command.rawValue, forKey: Keys.command)
        defaults.set(Date().timeIntervalSince1970, forKey: Keys.commandTimestamp)
    }

    /// Consumes the pending command (if newer than `lastHandledTimestamp`).
    public func consumeCommand(after lastHandledTimestamp: TimeInterval) -> (RecorderCommand, TimeInterval)? {
        let ts = defaults.double(forKey: Keys.commandTimestamp)
        guard ts > lastHandledTimestamp,
              let raw = defaults.string(forKey: Keys.command),
              let command = RecorderCommand(rawValue: raw) else {
            return nil
        }
        return (command, ts)
    }

    public func clearCommand() {
        defaults.removeObject(forKey: Keys.command)
        defaults.removeObject(forKey: Keys.commandTimestamp)
    }
}

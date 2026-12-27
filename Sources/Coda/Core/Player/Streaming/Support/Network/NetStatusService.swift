//
//  Created by Dimitrios Chatzieleftheriou on 18/09/2020.
//  Copyright © 2020 decimal. All rights reserved.
//

import Foundation
import Network

enum NetConnectionType: Equatable {
    case cellular(connected: Bool)
    case wifi(connected: Bool)
    case other(connected: Bool)
    case undetermined

    var isConnected: Bool {
        switch self {
        case let .cellular(connected),
             let .wifi(connected),
             let .other(connected):
            return connected
        default:
            return false
        }
    }
}

protocol NetStatusProvider {
    var isConnected: Bool { get }
    var connectionType: NetConnectionType { get }

    func start(connectionChange: @escaping (NetConnectionType) -> Void)
    func stop()
}

final class NetStatusService: NetStatusProvider {
    var isConnected: Bool {
        network.currentPath.status == .satisfied
    }

    var connectionType: NetConnectionType {
        network.currentPath.toNetConnectionType()
    }

    private let network: NWPathMonitor

    private let monitorQueue: DispatchQueue

    init(network: NWPathMonitor) {
        self.network = network
        monitorQueue = DispatchQueue(label: "net.path.queue", qos: .utility)
    }

    deinit {
        network.cancel()
    }

    /// Starts the monitoring of connection changes
    ///
    /// - parameter connectionChange: A callback block to listen to changes of the network type, this skips duplicates.
    /// - Note:  The callback will be executed on the main thread.
    func start(connectionChange: @escaping (NetConnectionType) -> Void) {
        network.pathUpdateHandler = { path in
            let connectionType = path.toNetConnectionType()
            connectionChange(connectionType)
        }
        startIfNeeded()
    }

    func stop() {
        network.cancel()
    }

    func startIfNeeded() {
        guard network.queue == nil else { return }
        network.start(queue: monitorQueue)
    }
}

/// Multiplexes a single `NWPathMonitor` and queue across all `RemoteAudioSource`
/// instances so each track stream does not spawn a new monitor + DispatchQueue.
final class SharedNetStatusMonitor {
    static let shared = SharedNetStatusMonitor()

    private let lock = UnfairLock()
    private let network = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "coda.streaming.net.path", qos: .utility)
    private var listeners: [UUID: (NetConnectionType) -> Void] = [:]
    private var started = false

    private init() {
        network.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let type = path.toNetConnectionType()
            let callbacks: [(NetConnectionType) -> Void] = self.lock.withLock {
                Array(self.listeners.values)
            }
            for callback in callbacks {
                callback(type)
            }
        }
    }

    var isConnected: Bool { network.currentPath.status == .satisfied }
    var connectionType: NetConnectionType { network.currentPath.toNetConnectionType() }

    func addListener(_ handler: @escaping (NetConnectionType) -> Void) -> UUID {
        let token = UUID()
        let shouldStart: Bool = lock.withLock {
            listeners[token] = handler
            if !started {
                started = true
                return true
            }
            return false
        }
        if shouldStart {
            network.start(queue: monitorQueue)
        }
        return token
    }

    func removeListener(_ token: UUID) {
        lock.withLock {
            _ = listeners.removeValue(forKey: token)
        }
    }
}

final class SharedNetStatusProvider: NetStatusProvider {
    private let monitor: SharedNetStatusMonitor
    private let lock = UnfairLock()
    private var token: UUID?

    init(monitor: SharedNetStatusMonitor = .shared) {
        self.monitor = monitor
    }

    deinit { stop() }

    var isConnected: Bool { monitor.isConnected }
    var connectionType: NetConnectionType { monitor.connectionType }

    func start(connectionChange: @escaping (NetConnectionType) -> Void) {
        // Hold `lock` across remove+add (fixed lock order: provider.lock -> monitor.lock)
        // so concurrent `stop()` cannot interleave and leave an orphaned listener behind.
        lock.withLock {
            if let previous = token {
                monitor.removeListener(previous)
            }
            token = monitor.addListener(connectionChange)
        }
    }

    func stop() {
        lock.withLock {
            if let existing = token {
                token = nil
                monitor.removeListener(existing)
            }
        }
    }
}

extension NWPath {
    func toNetConnectionType() -> NetConnectionType {
        let isCellular = usesInterfaceType(.cellular)
        let isWifi = usesInterfaceType(.wifi)
        let isOther = usesInterfaceType(.loopback)
            || usesInterfaceType(.other)
            || usesInterfaceType(.wiredEthernet)
        let isConnected = status == .satisfied

        if isCellular {
            return .cellular(connected: isConnected)
        } else if isWifi {
            return .wifi(connected: isConnected)
        } else if isOther {
            return .other(connected: isConnected)
        }

        return .undetermined
    }
}

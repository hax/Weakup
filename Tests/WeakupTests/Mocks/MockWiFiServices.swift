import Foundation
@testable import WeakupCore

/// Thread-safe fake scanner used by Wi-Fi manager tests.
final class MockWiFiScanner: WiFiScanning, @unchecked Sendable {
    private let lock = NSLock()
    private var _signals: [String: Int] = [:]
    private var _error: Error?
    private var _calls: [[String]] = []

    var signals: [String: Int] {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _signals
        }
        set {
            lock.lock()
            _signals = newValue
            lock.unlock()
        }
    }

    var error: Error? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _error
        }
        set {
            lock.lock()
            _error = newValue
            lock.unlock()
        }
    }

    var calls: [[String]] {
        lock.lock()
        defer { lock.unlock() }
        return _calls
    }

    func scanConfiguredNetworks(ssids: [String]) throws -> [String: Int] {
        lock.lock()
        _calls.append(ssids)
        let error = _error
        let signals = _signals
        lock.unlock()

        if let error { throw error }
        return signals.filter { ssids.contains($0.key) }
    }
}

/// Thread-safe fake connector used by Wi-Fi manager tests.
final class MockWiFiConnector: WiFiConnecting, @unchecked Sendable {
    private let lock = NSLock()
    private var _currentSSID: String?
    private var _currentSSIDHint: String?
    private var _connectCalls: [(ssid: String, password: String?)] = []
    private var _connectError: Error?
    private var _verifyConnection = true
    private var _associationOverride: WiFiAssociation?
    private var _postConnectAssociationOverride: WiFiAssociation?

    var associationOverride: WiFiAssociation? {
        get { lock.withLock { _associationOverride } }
        set { lock.withLock { _associationOverride = newValue } }
    }

    var postConnectAssociationOverride: WiFiAssociation? {
        get { lock.withLock { _postConnectAssociationOverride } }
        set { lock.withLock { _postConnectAssociationOverride = newValue } }
    }

    var currentSSIDValue: String? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _currentSSID
        }
        set {
            lock.lock()
            _currentSSID = newValue
            lock.unlock()
        }
    }

    var connectCalls: [(ssid: String, password: String?)] {
        lock.lock()
        defer { lock.unlock() }
        return _connectCalls
    }

    /// The unconfirmed hint returned when the authoritative SSID is nil.
    var currentSSIDHintValue: String? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _currentSSIDHint
        }
        set {
            lock.lock()
            _currentSSIDHint = newValue
            lock.unlock()
        }
    }

    var connectError: Error? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _connectError
        }
        set {
            lock.lock()
            _connectError = newValue
            lock.unlock()
        }
    }

    /// When `false`, `connect` succeeds but the current SSID never changes,
    /// which models a join that the system never completes.
    var verifyConnection: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _verifyConnection
        }
        set {
            lock.lock()
            _verifyConnection = newValue
            lock.unlock()
        }
    }

    func currentSSID() -> String? {
        currentAssociation().ssid
    }

    func currentAssociation() -> WiFiAssociation {
        lock.withLock {
            _associationOverride ?? _currentSSID.map(WiFiAssociation.identified) ?? .disconnected
        }
    }

    func currentSSIDHint() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return _currentSSIDHint ?? _currentSSID
    }

    func connect(ssid: String, password: String?) throws {
        lock.lock()
        _connectCalls.append((ssid: ssid, password: password))
        let error = _connectError
        let shouldVerify = _verifyConnection
        lock.unlock()

        if let error { throw error }
        lock.withLock {
            if shouldVerify { _currentSSID = ssid }
            if let _postConnectAssociationOverride {
                _associationOverride = _postConnectAssociationOverride
            }
        }
    }
}

/// Holds the first scan after recording its requested names.
final class GatedWiFiScanner: WiFiScanning, @unchecked Sendable {
    let scanner = MockWiFiScanner()
    private let condition = NSCondition()
    private var didStartFirstScan = false
    private var canFinish = false

    var hasStarted: Bool { condition.withLock { didStartFirstScan } }

    func release() {
        condition.withLock {
            canFinish = true
            condition.broadcast()
        }
    }

    func scanConfiguredNetworks(ssids: [String]) throws -> [String: Int] {
        let result = try scanner.scanConfiguredNetworks(ssids: ssids)
        condition.withLock {
            if !didStartFirstScan {
                didStartFirstScan = true
                while !canFinish { condition.wait() }
            }
        }
        return result
    }
}

/// Connector whose first `currentSSID()` call captures the value and blocks
/// until released. Tests use it to let a newer read complete while an older
/// read is still in flight.
final class GatedCurrentSSIDConnector: WiFiConnecting, @unchecked Sendable {
    private let condition = NSCondition()
    private var current: String?
    private var firstReadStarted = false
    private var firstReadReleased = false
    private var firstReadPending = true
    private var connectCallCount = 0

    init(current: String?) {
        self.current = current
    }

    var hasFirstReadStarted: Bool {
        condition.lock()
        defer { condition.unlock() }
        return firstReadStarted
    }

    var connectCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return connectCallCount
    }

    func setCurrentSSIDForTest(_ value: String?) {
        condition.lock()
        current = value
        condition.unlock()
    }

    func releaseFirstRead() {
        condition.lock()
        firstReadReleased = true
        condition.broadcast()
        condition.unlock()
    }

    func currentSSID() -> String? {
        condition.lock()
        let isFirstRead = firstReadPending
        if isFirstRead {
            firstReadPending = false
            firstReadStarted = true
            condition.broadcast()
            let captured = current
            while !firstReadReleased {
                condition.wait()
            }
            condition.unlock()
            return captured
        }
        let value = current
        condition.unlock()
        return value
    }

    func connect(ssid: String, password: String?) throws {
        condition.lock()
        connectCallCount += 1
        current = ssid
        condition.unlock()
    }
}

/// Connector with scripted values per read and gates on selected calls.
///
/// Tests use it to make a newer read stay pending while an older read returns,
/// so the manager's retry behavior can be observed deterministically.
final class ScriptedGatedCurrentSSIDConnector: WiFiConnecting, @unchecked Sendable {
    private let condition = NSCondition()
    private let values: [String?]
    private let blockedCalls: Set<Int>
    private var startedCalls: Set<Int> = []
    private var releasedCalls: Set<Int> = []
    private var callCount = 0

    init(values: [String?], blockedCalls: Set<Int>) {
        self.values = values
        self.blockedCalls = blockedCalls
    }

    func hasCallStarted(_ index: Int) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return startedCalls.contains(index)
    }

    func releaseCall(_ index: Int) {
        condition.lock()
        releasedCalls.insert(index)
        condition.broadcast()
        condition.unlock()
    }

    func releaseAllCalls() {
        condition.lock()
        releasedCalls.formUnion(blockedCalls)
        condition.broadcast()
        condition.unlock()
    }

    func currentSSID() -> String? {
        condition.lock()
        let index = callCount
        callCount += 1
        startedCalls.insert(index)
        condition.broadcast()
        let value: String? = index < values.count ? values[index] : values.last ?? nil
        while blockedCalls.contains(index), !releasedCalls.contains(index) {
            condition.wait()
        }
        condition.unlock()
        return value
    }

    func connect(ssid: String, password: String?) throws {
        // Not used by the gated-read tests.
    }
}

/// Records notifications without touching the real notification center.
@MainActor
final class MockWiFiNotifier: WiFiNotifying {
    var shouldSucceed = true
    private(set) var notifications: [(profile: WiFiProfile, signal: Int)] = []

    @discardableResult
    func notifyWiFiDetected(profile: WiFiProfile, signal: Int) async -> Bool {
        notifications.append((profile, signal))
        return shouldSucceed
    }
}

/// In-memory password store for tests.
final class MockWiFiPasswordStore: WiFiPasswordStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [UUID: String] = [:]

    func password(for profileID: UUID) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[profileID]
    }

    func setPassword(_ password: String, for profileID: UUID) throws {
        lock.lock()
        storage[profileID] = password
        lock.unlock()
    }

    func removePassword(for profileID: UUID) throws {
        lock.lock()
        storage.removeValue(forKey: profileID)
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage.count
    }
}

import Combine
import Foundation

// MARK: - Supporting Types

/// Tuning values for the Wi-Fi monitor. Tests use shorter values.
public struct WiFiAutoConnectConfiguration: Equatable, Sendable {
    /// How often the monitor scans while enabled.
    public var scanInterval: TimeInterval
    /// How long to wait for macOS to finish joining a network.
    public var connectionTimeout: TimeInterval
    /// How often to check whether the join finished.
    public var connectionPollInterval: TimeInterval
    /// How long to wait before retrying a failed automatic connection.
    public var retryCooldown: TimeInterval
    /// How long a network that was just switched away from must remain
    /// undetected before it may be joined again.
    public var suppressionDuration: TimeInterval

    public init(
        scanInterval: TimeInterval = 20,
        connectionTimeout: TimeInterval = 15,
        connectionPollInterval: TimeInterval = 0.5,
        retryCooldown: TimeInterval = 60,
        suppressionDuration: TimeInterval = 600
    ) {
        self.scanInterval = max(1, scanInterval)
        self.connectionTimeout = max(0.05, connectionTimeout)
        self.connectionPollInterval = max(0.01, connectionPollInterval)
        self.retryCooldown = max(0, retryCooldown)
        self.suppressionDuration = max(0, suppressionDuration)
    }
}

/// The latest state of the Wi-Fi monitor, suitable for display in settings.
public enum WiFiAutoConnectStatus: Equatable, Sendable {
    case disabled
    /// Auto-connect is enabled, but sleep prevention is off so scanning is paused.
    case waitingForSleepPrevention
    case idle
    case scanning
    case noCandidates
    /// The current association cannot be identified safely for automatic switching.
    case associationUnavailable
    case connecting(ssid: String)
    case connected(ssid: String)
    /// The join was requested, but macOS did not reveal the resulting association.
    case verificationUnavailable(ssid: String)
    case notified(ssid: String)
    case notificationsUnavailable(ssid: String)
    case failed(ssid: String?, message: String)
}

/// A candidate SSID shown in the "Add Current Wi-Fi" editor.
public struct WiFiCurrentSSIDCandidate: Equatable, Sendable {
    /// The network name to prefill.
    public let ssid: String
    /// Whether the name is an unconfirmed hint because macOS redacted the
    /// authoritative SSID. Such a value is never used for automatic decisions.
    public let isSuggestion: Bool

    public init(ssid: String, isSuggestion: Bool) {
        self.ssid = ssid
        self.isSuggestion = isSuggestion
    }
}

/// Presents the "network detected" prompt for notify-only profiles.
@MainActor
public protocol WiFiNotifying: AnyObject {
    /// Returns `true` when a notification was scheduled.
    @discardableResult
    func notifyWiFiDetected(profile: WiFiProfile, signal: Int) async -> Bool
}

// MARK: - Wi-Fi Auto-Connect Manager

/// Monitors the configured Wi-Fi networks and joins them or notifies the user.
///
/// The manager scans only for the SSIDs the user configured (directed CoreWLAN
/// scans), so it does not need Location access or collect nearby network names.
/// Scanning and joining happen off the main actor. The timer runs on the main
/// run loop in common modes so it also fires while a menu is open.
///
/// Profiles are persisted as JSON in UserDefaults; passwords are stored in the
/// macOS Keychain through `WiFiPasswordStoring`.
@MainActor
public final class WiFiAutoConnectManager: ObservableObject {
    /// The shared manager used by the app.
    public static let shared = WiFiAutoConnectManager()

    // MARK: Published State

    /// Whether auto-connect monitoring is enabled.
    @Published public private(set) var isEnabled: Bool
    /// The configured rules, in display order.
    @Published public private(set) var profiles: [WiFiProfile] = []
    /// Whether a scan is currently running.
    @Published public private(set) var isScanning = false
    /// The SSID the Mac is associated with, when it can be read.
    @Published public private(set) var currentSSID: String?
    /// An unconfirmed current-SSID suggestion when macOS redacts the
    /// authoritative name. Used only for display and the Add Current editor.
    @Published public private(set) var currentSSIDSuggestion: String?
    /// The latest monitor status.
    @Published public private(set) var lastStatus: WiFiAutoConnectStatus
    /// When the last completed scan happened.
    @Published public private(set) var lastScanDate: Date?

    // MARK: Private State

    private let configuration: WiFiAutoConnectConfiguration
    private let scanner: WiFiScanning
    private let connector: WiFiConnecting
    private let notifier: WiFiNotifying
    private let passwordStore: WiFiPasswordStoring
    private let defaults: UserDefaults

    private var timer: Timer?
    private var monitorStarted = false
    private var scanGeneration = 0
    private var scanRequested = false
    private var notifiedProfileIDs: Set<UUID> = []
    private var lastAttemptAt: [UUID: Date] = [:]
    private var isConnecting = false
    private var currentSSIDVersion = 0
    /// Whether sleep prevention is currently active. Auto-connect only scans
    /// while this is true.
    public private(set) var isSleepPreventionActive = false
    /// The current SSID observed by the previous scan or action. A change is a
    /// switch, whether it was initiated by the manager, by the user in System
    /// Settings, or by macOS.
    private var previousObservedSSID: String?
    /// The network that was just switched away from. It is not a target again
    /// until it has been continuously undetected for `suppressionDuration`.
    private var suppressedSSID: String?
    private var suppressedAbsentSince: Date?

    // MARK: Initialization

    /// Creates a manager.
    ///
    /// - Parameters:
    ///   - configuration: Scan, timeout, and cooldown tuning.
    ///   - scanner: Directed SSID scanner.
    ///   - connector: Current-network reader and joiner.
    ///   - notifier: Notification presenter for notify-only profiles. Defaults to `NotificationManager.shared`.
    ///   - passwordStore: Keychain-backed password storage.
    ///   - defaults: The defaults store for preference persistence.
    public init(
        configuration: WiFiAutoConnectConfiguration = WiFiAutoConnectConfiguration(),
        scanner: WiFiScanning = CoreWLANWiFiScanner(),
        connector: WiFiConnecting = NetworksetupWiFiConnector(),
        notifier: WiFiNotifying? = nil,
        passwordStore: WiFiPasswordStoring = KeychainWiFiPasswordStore(),
        defaults: UserDefaults? = nil
    ) {
        let resolvedDefaults = defaults ?? UserDefaultsStore.shared
        self.configuration = configuration
        self.scanner = scanner
        self.connector = connector
        self.notifier = notifier ?? NotificationManager.shared
        self.passwordStore = passwordStore
        self.defaults = resolvedDefaults
        let enabled = resolvedDefaults.bool(forKey: UserDefaultsKeys.wifiAutoConnectEnabled)
        self.isEnabled = enabled

        if let data = resolvedDefaults.data(forKey: UserDefaultsKeys.wifiProfiles),
           let decoded = try? JSONDecoder().decode([WiFiProfile].self, from: data) {
            let normalized = decoded.map { $0.normalized() }
            var seenSSIDs = Set<String>()
            let unique = normalized.filter { seenSSIDs.insert($0.ssid).inserted }
            self.profiles = unique
            if unique.count != decoded.count {
                Logger.warning(
                    "Collapsed \(decoded.count - unique.count) duplicate Wi-Fi profiles while loading",
                    category: .wifi
                )
                if let encoded = try? JSONEncoder().encode(unique) {
                    resolvedDefaults.set(encoded, forKey: UserDefaultsKeys.wifiProfiles)
                }
            }
        } else {
            self.profiles = []
        }
        self.lastStatus = enabled ? .waitingForSleepPrevention : .disabled
    }

    // MARK: Lifecycle

    /// Starts the monitor when auto-connect is enabled and sleep prevention is
    /// active.
    ///
    /// Called at app launch. It also performs an immediate scan.
    public func start() {
        guard isEnabled, isSleepPreventionActive, !monitorStarted else { return }
        monitorStarted = true

        let timer = Timer(timeInterval: configuration.scanInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.monitorStarted,
                      self.isEnabled,
                      self.isSleepPreventionActive
                else { return }
                await self.scanNow()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        kickScan()
    }

    /// Stops the timer and cancels in-flight work from older scans.
    public func stop() {
        monitorStarted = false
        timer?.invalidate()
        timer = nil
        scanGeneration &+= 1
        scanRequested = false
        notifiedProfileIDs.removeAll()
        lastAttemptAt.removeAll()
        previousObservedSSID = nil
        suppressedSSID = nil
        suppressedAbsentSince = nil
        if !isEnabled {
            lastStatus = .disabled
        }
    }

    /// Enables or disables monitoring, persisting the preference.
    public func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        defaults.set(enabled, forKey: UserDefaultsKeys.wifiAutoConnectEnabled)

        if enabled {
            if isSleepPreventionActive {
                lastStatus = .idle
                start()
            } else {
                lastStatus = .waitingForSleepPrevention
            }
        } else {
            stop()
            lastStatus = .disabled
        }
    }

    /// Tells the manager whether sleep prevention is currently active.
    ///
    /// Auto-connect scans only while sleep prevention is on. This is
    /// independent of the user's auto-connect preference: turning sleep
    /// prevention off pauses the monitor but leaves the preference enabled.
    public func setSleepPreventionActive(_ active: Bool) {
        guard active != isSleepPreventionActive else { return }
        isSleepPreventionActive = active
        if active {
            guard isEnabled else {
                lastStatus = .disabled
                return
            }
            lastStatus = .idle
            start()
        } else {
            stop()
            lastStatus = isEnabled ? .waitingForSleepPrevention : .disabled
        }
    }

    // MARK: Runtime Actions

    /// Performs one scan and reacts to the strongest qualifying candidate.
    ///
    /// The method is safe to call repeatedly: a call made while another scan is
    /// running returns immediately. Disabling the feature or stopping the
    /// monitor invalidates the result of an in-flight scan.
    public func scanNow() async {
        guard isEnabled, isSleepPreventionActive, !isScanning, !isConnecting else { return }
        let generation = scanGeneration
        let snapshot = profiles.filter { $0.isEnabled && $0.isValid }
        guard !snapshot.isEmpty else {
            lastStatus = .idle
            return
        }

        isScanning = true
        defer {
            isScanning = false
            if scanRequested { kickScan() }
        }
        lastStatus = .scanning

        // Read the current association first: it decides which class of
        // networks this scan should look for.
        let connector = self.connector
        let readVersion = beginCurrentSSIDRead()
        let association = await Task.detached(priority: .utility) {
            connector.currentAssociation()
        }.value
        guard !Task.isCancelled, generation == scanGeneration, isEnabled else { return }

        guard commitCurrentSSID(association.ssid, forReadVersion: readVersion).committed else {
            kickScan()
            return
        }
        let versionAfterConnectedRead = currentSSIDVersion
        switch association {
        case .unidentified, .unavailable:
            // Do not treat redaction as a disconnect or use the preferred-list
            // hint to infer the network's kind or alter switch suppression.
            // An unobserved interval does not count toward continuous absence.
            suppressedAbsentSince = nil
            lastStatus = .associationUnavailable
            return
        case .disconnected:
            currentSSIDSuggestion = nil
        case .identified:
            break
        }
        let effectiveConnected = association.ssid

        // A change of the current SSID is a switch, no matter who initiated it.
        observeCurrentSSID(effectiveConnected)

        // Connected: only the opposite class is a target. A connected network
        // with no profile (or an unknown kind) is treated as fixed. While
        // disconnected, both classes are scanned.
        let currentIsMobile = effectiveConnected.flatMap { ssid in
            profiles.first(where: { $0.ssid == ssid })?.isMobile
        } ?? false
        let scanProfiles: [WiFiProfile]
        if effectiveConnected == nil {
            scanProfiles = snapshot
        } else if currentIsMobile {
            scanProfiles = snapshot.filter { !$0.isMobile }
        } else {
            scanProfiles = snapshot.filter { $0.isMobile }
        }

        // The suppressed network is always scanned, even if its profile is
        // temporarily disabled or its kind was edited, so its continuous
        // absence can be observed.
        var ssids = Set(scanProfiles.map(\.ssid))
        if let suppressedSSID { ssids.insert(suppressedSSID) }

        let scanner = self.scanner
        let signals: [String: Int]
        do {
            signals = try await Task.detached(priority: .utility) {
                try scanner.scanConfiguredNetworks(ssids: ssids.sorted())
            }.value
        } catch {
            guard !Task.isCancelled, generation == scanGeneration, isEnabled else { return }
            suppressedAbsentSince = nil
            lastStatus = .failed(ssid: nil, message: error.localizedDescription)
            Logger.warning("Wi-Fi scan failed: \(error.localizedDescription)", category: .wifi)
            return
        }
        guard !Task.isCancelled, generation == scanGeneration, isEnabled else { return }
        guard versionAfterConnectedRead == currentSSIDVersion, !isConnecting else {
            if !isConnecting { kickScan() }
            return
        }

        if !signals.isEmpty {
            // macOS or the user can switch networks while CoreWLAN is scanning,
            // without going through a manager operation that updates the version.
            let latestAssociation = await Task.detached(priority: .utility) {
                connector.currentAssociation()
            }.value
            guard !Task.isCancelled, generation == scanGeneration, isEnabled else { return }
            guard versionAfterConnectedRead == currentSSIDVersion,
                  latestAssociation == association, !isConnecting
            else {
                kickScan()
                return
            }
        }
        lastScanDate = Date()

        updateSuppression(signals: signals)

        let candidates = WiFiRuleEvaluator.qualifyingCandidates(
            profiles: scanProfiles,
            signals: signals,
            currentSSID: effectiveConnected
        ).filter { $0.profile.ssid != suppressedSSID }
        // A profile that is no longer a candidate (out of range, below the
        // threshold, or now connected) should notify again next time.
        notifiedProfileIDs.formIntersection(Set(candidates.map(\.profile.id)))

        // Notify-only profiles report that their network is available. They
        // never cause a switch and never suppress an automatic connection.
        var notifiedSSID: String?
        var notificationsUnavailableFor: String?
        for candidate in candidates where candidate.profile.mode == .notifyOnly {
            guard !Task.isCancelled, generation == scanGeneration, isEnabled else { return }
            let profile = candidate.profile
            guard !notifiedProfileIDs.contains(profile.id) else { continue }
            let accepted = await notifier.notifyWiFiDetected(profile: profile, signal: candidate.rssi)
            guard !Task.isCancelled, generation == scanGeneration, isEnabled else { return }
            guard versionAfterConnectedRead == currentSSIDVersion, !isConnecting else {
                kickScan()
                return
            }
            if accepted {
                notifiedProfileIDs.insert(profile.id)
                notifiedSSID = profile.ssid
            } else {
                notificationsUnavailableFor = profile.ssid
            }
        }

        // Automatic targets are already ordered strongest first. The only
        // exclusions are the current network, the suppressed network, and
        // profiles still in their failed-join cooldown.
        let targets = candidates.filter { $0.profile.mode == .automatic }
        var attemptedJoin = false
        for target in targets {
            guard !Task.isCancelled, generation == scanGeneration, isEnabled else { return }
            guard versionAfterConnectedRead == currentSSIDVersion else {
                kickScan()
                return
            }
            let profile = target.profile
            if let last = lastAttemptAt[profile.id],
               Date().timeIntervalSince(last) < configuration.retryCooldown {
                continue
            }
            guard !isConnecting else { continue }

            lastAttemptAt[profile.id] = Date()
            let password = savedPassword(for: profile.id)
            let outcome = await connectAndVerify(
                ssid: profile.ssid,
                password: password,
                generation: generation
            )
            guard !Task.isCancelled, generation == scanGeneration, isEnabled else { return }
            attemptedJoin = true
            switch outcome {
            case .verified:
                recordSwitch(to: profile.ssid)
                setCurrentSSID(profile.ssid)
                lastStatus = .connected(ssid: profile.ssid)
                notifiedProfileIDs.remove(profile.id)
                return
            case .commandFailed:
                // Only a rejected command permits trying another target. An
                // accepted but unconfirmed request may already have switched.
                continue
            case .unverified, .cancelled:
                return
            }
        }

        if attemptedJoin {
            // connectAndVerify already recorded the failure.
            return
        }
        if let notificationsUnavailableFor {
            lastStatus = .notificationsUnavailable(ssid: notificationsUnavailableFor)
            return
        }
        let connectedProfile = effectiveConnected.flatMap { ssid in
            snapshot.first { $0.ssid == ssid }
        }
        if let effectiveConnected, connectedProfile != nil {
            lastStatus = .connected(ssid: effectiveConnected)
            return
        }
        if let notifiedSSID {
            lastStatus = .notified(ssid: notifiedSSID)
        } else if candidates.isEmpty {
            lastStatus = .noCandidates
        } else {
            lastStatus = .idle
        }
    }

    /// Joins a profile after the user clicks the notification's Connect action.
    public func connectToProfile(id: UUID, expectedSSID: String? = nil) async {
        let generation = scanGeneration
        guard isEnabled,
              isSleepPreventionActive,
              enabledProfile(id: id, expectedSSID: expectedSSID) != nil,
              !isConnecting
        else { return }

        // A notification can be tapped after the Mac already joined the
        // network. Check the association first so we never ask macOS to join
        // the current network again. An unavailable association is not proof
        // either way; an explicit Connect request may proceed despite it.
        let connector = self.connector
        let readVersion = beginCurrentSSIDRead()
        let association = await Task.detached(priority: .utility) {
            connector.currentAssociation()
        }.value
        guard !Task.isCancelled, isEnabled, generation == scanGeneration, !isConnecting,
              let target = enabledProfile(id: id, expectedSSID: expectedSSID)
        else { return }

        let currentRead = commitCurrentSSID(association.ssid, forReadVersion: readVersion)
        if currentRead.committed {
            switch association {
            case .identified: observeCurrentSSID(currentRead.value)
            case .disconnected:
                currentSSIDSuggestion = nil
                observeCurrentSSID(nil)
            case .unidentified, .unavailable: break
            }
        }
        if currentRead.value == target.ssid {
            lastStatus = .connected(ssid: target.ssid)
            notifiedProfileIDs.remove(id)
            return
        }
        lastAttemptAt[id] = Date()
        let password = savedPassword(for: id)
        let outcome = await connectAndVerify(
            ssid: target.ssid,
            password: password,
            generation: generation
        )
        guard !Task.isCancelled, generation == scanGeneration, isEnabled,
              enabledProfile(id: id, expectedSSID: expectedSSID) != nil
        else { return }
        if outcome == .verified {
            recordSwitch(to: target.ssid)
            setCurrentSSID(target.ssid)
            lastStatus = .connected(ssid: target.ssid)
            notifiedProfileIDs.remove(id)
        }
    }

    /// Performs a scan immediately, if the feature is enabled.
    ///
    /// This is exposed for the "Scan Now" button and for tests.
    public func scanNowIfEnabled() async {
        guard isEnabled else { return }
        await scanNow()
    }

    /// Reads the currently associated SSID on demand, even when auto-connect is off.
    ///
    /// The "Add Current Wi-Fi" action uses this so the user does not have to
    /// type the network name. Only the current association is read; no scan
    /// for nearby networks is performed. A result superseded by a newer read
    /// or by a successful join is discarded, then the read is retried so the
    /// caller never receives a stale cached value.
    ///
    /// - Returns: A freshly read SSID, or `nil` when it cannot be read or
    ///   committed after a few attempts.
    @discardableResult
    public func refreshCurrentSSID() async -> String? {
        let connector = self.connector
        for _ in 0..<3 {
            let readVersion = beginCurrentSSIDRead()
            let ssid = await Task.detached(priority: .utility) {
                connector.currentSSID()
            }.value
            guard !Task.isCancelled else { return nil }
            let commit = commitCurrentSSID(ssid, forReadVersion: readVersion)
            if commit.committed {
                return commit.value
            }
            // A newer read or a verified join superseded this result. Try
            // again instead of returning a possibly stale cached SSID.
        }
        return nil
    }

    /// Refreshes a display-only suggestion for the current SSID.
    ///
    /// Used only when the authoritative `currentSSID` is unavailable because
    /// macOS redacts it. The result is never used for automatic switching or
    /// join verification; the Add Current editor asks the user to confirm it.
    @discardableResult
    public func refreshCurrentSSIDSuggestion() async -> String? {
        guard currentSSID == nil else { return nil }
        let readVersion = currentSSIDVersion
        let connector = self.connector
        let hint = await Task.detached(priority: .utility) {
            connector.currentSSIDHint()
        }.value
        guard !Task.isCancelled, readVersion == currentSSIDVersion, currentSSID == nil else { return nil }
        let validHint = hint.flatMap { value -> String? in
            value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
        }
        currentSSIDSuggestion = validHint
        return validHint
    }

    /// Returns the candidate to prefill in the "Add Current Wi-Fi" editor.
    ///
    /// The authoritative `currentSSID` is preferred. If macOS redacts it, the
    /// connector's hint is returned with `isSuggestion == true`; the editor
    /// requires the user to confirm that name before a rule is saved.
    public func currentSSIDForAdding() async -> WiFiCurrentSSIDCandidate? {
        if let ssid = await refreshCurrentSSID() {
            currentSSIDSuggestion = nil
            return WiFiCurrentSSIDCandidate(ssid: ssid, isSuggestion: false)
        }
        guard let hint = await refreshCurrentSSIDSuggestion() else { return nil }
        return WiFiCurrentSSIDCandidate(ssid: hint, isSuggestion: true)
    }

    /// Reads the current signal strength for a specific SSID for the editor.
    ///
    /// This is a directed scan for the given SSID; it does not change monitor
    /// state, the current SSID, or the last status. Returns `nil` when the
    /// network is not in range or the scan fails.
    public func signalStrength(forSSID ssid: String) async -> Int? {
        guard !ssid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let scanner = self.scanner
        do {
            let signals = try await Task.detached(priority: .utility) {
                try scanner.scanConfiguredNetworks(ssids: [ssid])
            }.value
            return signals[ssid]
        } catch {
            Logger.warning("Could not read Wi-Fi signal strength: \(error.localizedDescription)", category: .wifi)
            return nil
        }
    }

    // MARK: Profile Editing

    /// Appends a profile, storing its password when one was supplied.
    ///
    /// There is exactly one rule per SSID (compared case-sensitively and with
    /// whitespace preserved). Adding a second rule for the same SSID throws
    /// `WiFiProfileError.duplicateSSID`.
    public func addProfile(_ profile: WiFiProfile, password: String?) throws {
        let normalized = profile.normalized()
        guard normalized.isValid else { throw WiFiProfileError.emptySSID }
        guard !profiles.contains(where: { $0.ssid == normalized.ssid }) else {
            throw WiFiProfileError.duplicateSSID
        }

        if let password, !password.isEmpty {
            try passwordStore.setPassword(password, for: normalized.id)
        }
        profiles.append(normalized)
        persistProfiles()
        profileDidChange(normalized.id)
    }

    /// Replaces an existing profile and applies the requested password change.
    public func updateProfile(_ profile: WiFiProfile, passwordUpdate: WiFiPasswordUpdate) throws {
        guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else {
            throw WiFiProfileError.profileNotFound
        }
        let normalized = profile.normalized()
        guard normalized.isValid else { throw WiFiProfileError.emptySSID }
        guard !profiles.contains(where: { $0.id != normalized.id && $0.ssid == normalized.ssid }) else {
            throw WiFiProfileError.duplicateSSID
        }

        switch passwordUpdate {
        case .keep:
            break
        case let .set(password):
            if password.isEmpty {
                try passwordStore.removePassword(for: normalized.id)
            } else {
                try passwordStore.setPassword(password, for: normalized.id)
            }
        case .remove:
            try passwordStore.removePassword(for: normalized.id)
        }

        profiles[index] = normalized
        persistProfiles()
        profileDidChange(normalized.id)
    }

    /// Removes a profile and its saved password.
    public func removeProfile(id: UUID) {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles.remove(at: index)
        persistProfiles()
        do {
            try passwordStore.removePassword(for: id)
        } catch {
            Logger.warning("Could not remove the saved Wi-Fi password: \(error.localizedDescription)", category: .wifi)
        }
        if profiles.isEmpty {
            lastStatus = !isEnabled ? .disabled : isSleepPreventionActive ? .idle : .waitingForSleepPrevention
        }
        profileDidChange(id)
    }

    /// Enables or disables one profile.
    public func setProfileEnabled(_ id: UUID, isEnabled: Bool) {
        guard let index = profiles.firstIndex(where: { $0.id == id }),
              profiles[index].isEnabled != isEnabled
        else { return }
        profiles[index].isEnabled = isEnabled
        persistProfiles()
        profileDidChange(id)
    }

    /// Whether a password is currently stored for the profile.
    public func hasSavedPassword(for id: UUID) -> Bool {
        savedPassword(for: id) != nil
    }

    // MARK: Private Helpers

    /// Reserves a read version. Only the latest-started read may commit.
    private func beginCurrentSSIDRead() -> Int {
        currentSSIDVersion &+= 1
        return currentSSIDVersion
    }

    /// Applies a read result only when no newer read or direct update happened.
    @discardableResult
    private func commitCurrentSSID(
        _ value: String?,
        forReadVersion version: Int
    ) -> (value: String?, committed: Bool) {
        guard version == currentSSIDVersion else { return (currentSSID, false) }
        currentSSIDVersion &+= 1
        if currentSSID != value { currentSSID = value }
        if value != nil { currentSSIDSuggestion = nil }
        return (value, true)
    }

    /// Records an authoritative current SSID (for example after a verified join).
    private func setCurrentSSID(_ value: String?) {
        currentSSIDVersion &+= 1
        if currentSSID != value { currentSSID = value }
        if value != nil { currentSSIDSuggestion = nil }
    }

    /// Records the currently observed SSID. A change between two connected
    /// networks is a switch, whether the manager, the user, or macOS made it.
    private func observeCurrentSSID(_ ssid: String?) {
        guard let ssid else {
            // Disconnected: suppression only applies while connected to
            // another network, and there is no previous network to protect.
            previousObservedSSID = nil
            suppressedSSID = nil
            suppressedAbsentSince = nil
            return
        }
        if let previous = previousObservedSSID, previous != ssid {
            suppress(previous)
        }
        previousObservedSSID = ssid
    }

    /// Records a verified switch to `ssid` and suppresses the network left.
    private func recordSwitch(to ssid: String) {
        if let previous = previousObservedSSID, previous != ssid {
            suppress(previous)
        }
        previousObservedSSID = ssid
    }

    /// Suppresses the network that was just switched away from. Its absence
    /// timer starts on the next scan that does not detect it.
    private func suppress(_ ssid: String) {
        suppressedSSID = ssid
        suppressedAbsentSince = nil
    }

    /// Advances the suppression timer. Only a scan that does not detect the
    /// network at all counts as absence; seeing it (even weakly) resets the
    /// continuous-absence timer.
    private func updateSuppression(signals: [String: Int]) {
        guard let ssid = suppressedSSID else { return }
        let now = Date()
        if signals[ssid] == nil {
            let absentSince = suppressedAbsentSince ?? now
            suppressedAbsentSince = absentSince
            if now.timeIntervalSince(absentSince) >= configuration.suppressionDuration {
                suppressedSSID = nil
                suppressedAbsentSince = nil
            }
        } else {
            suppressedAbsentSince = nil
        }
    }

    /// Returns the profile only if it still exists and is usable.
    private func enabledProfile(id: UUID, expectedSSID: String?) -> WiFiProfile? {
        guard let profile = profiles.first(where: { $0.id == id }),
              profile.isEnabled,
              profile.isValid,
              expectedSSID == nil || (profile.ssid == expectedSSID && profile.mode == .notifyOnly)
        else { return nil }
        return profile
    }

    private func savedPassword(for id: UUID) -> String? {
        do {
            return try passwordStore.password(for: id)
        } catch {
            Logger.warning("Could not read the saved Wi-Fi password: \(error.localizedDescription)", category: .wifi)
            return nil
        }
    }

    private func persistProfiles() {
        do {
            let data = try JSONEncoder().encode(profiles)
            defaults.set(data, forKey: UserDefaultsKeys.wifiProfiles)
        } catch {
            Logger.error("Could not encode Wi-Fi profiles", error: error, category: .wifi)
        }
    }

    private func profileDidChange(_ id: UUID) {
        scanGeneration &+= 1
        notifiedProfileIDs.remove(id)
        lastAttemptAt.removeValue(forKey: id)
        kickScan()
    }

    private func kickScan() {
        guard isEnabled, isSleepPreventionActive, monitorStarted else { return }
        scanRequested = true
        guard !isScanning, !isConnecting else { return }
        Task { @MainActor [weak self] in
            guard let self, self.scanRequested, self.monitorStarted,
                  !self.isScanning, !self.isConnecting
            else { return }
            self.scanRequested = false
            await self.scanNow()
        }
    }

    private enum ConnectionOutcome {
        case verified
        case commandFailed
        case unverified
        case cancelled
    }

    /// Joins the network and waits for an authoritative match.
    private func connectAndVerify(ssid: String, password: String?, generation: Int) async -> ConnectionOutcome {
        guard !Task.isCancelled, !isConnecting, isEnabled, isSleepPreventionActive else { return .cancelled }
        isConnecting = true
        lastStatus = .connecting(ssid: ssid)
        defer {
            isConnecting = false
            if scanRequested { kickScan() }
        }

        let connector = self.connector
        do {
            try await Task.detached(priority: .userInitiated) {
                try connector.connect(ssid: ssid, password: password)
            }.value
        } catch {
            guard !Task.isCancelled, generation == scanGeneration, isEnabled, isSleepPreventionActive else {
                return .cancelled
            }
            lastStatus = .failed(ssid: ssid, message: error.localizedDescription)
            Logger.warning("Could not join Wi-Fi \(ssid): \(error.localizedDescription)", category: .wifi)
            return .commandFailed
        }

        let deadline = Date().addingTimeInterval(configuration.connectionTimeout)
        let pollNanoseconds = UInt64(configuration.connectionPollInterval * 1_000_000_000)
        var lastAssociation = WiFiAssociation.unavailable
        while Date() < deadline {
            if Task.isCancelled || generation != scanGeneration || !isEnabled || !isSleepPreventionActive {
                return .cancelled
            }
            lastAssociation = await Task.detached(priority: .utility) {
                connector.currentAssociation()
            }.value
            guard !Task.isCancelled, generation == scanGeneration, isEnabled, isSleepPreventionActive else {
                return .cancelled
            }
            if lastAssociation == .identified(ssid) {
                return .verified
            }
            if pollNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: pollNanoseconds)
            }
        }

        guard !Task.isCancelled, generation == scanGeneration, isEnabled, isSleepPreventionActive else {
            return .cancelled
        }
        switch lastAssociation {
        case .unidentified, .unavailable:
            setCurrentSSID(nil)
            lastStatus = .verificationUnavailable(ssid: ssid)
            Logger.warning("Could not verify the current Wi-Fi association after requesting a join", category: .wifi)
        case .disconnected, .identified:
            lastStatus = .failed(ssid: ssid, message: L10n.shared.wifiConnectionTimeout)
            Logger.warning("Wi-Fi \(ssid) did not become the current network in time", category: .wifi)
        }
        return .unverified
    }
}

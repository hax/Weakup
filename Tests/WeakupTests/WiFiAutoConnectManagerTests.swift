import Foundation
import Testing
@testable import WeakupCore

@Suite("Wi-Fi Auto-Connect Manager Tests", .serialized)
@MainActor
struct WiFiAutoConnectManagerTests {

    // MARK: Fixtures

    private struct Fixture {
        let manager: WiFiAutoConnectManager
        let scanner: MockWiFiScanner
        let connector: MockWiFiConnector
        let notifier: MockWiFiNotifier
        let passwords: MockWiFiPasswordStore
        let defaults: UserDefaults
        let suiteName: String
        let configuration: WiFiAutoConnectConfiguration
    }

    private func makeFixture(
        enabled: Bool = true,
        profiles: [WiFiProfile] = [],
        retryCooldown: TimeInterval = 60,
        connectionTimeout: TimeInterval = 0.2,
        connectionPollInterval: TimeInterval = 0.02,
        suppressionDuration: TimeInterval = 600,
        sleepPreventionActive: Bool = true
    ) -> Fixture {
        let suiteName = "WeakupWiFiTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defaults.set(enabled, forKey: UserDefaultsKeys.wifiAutoConnectEnabled)
        if !profiles.isEmpty {
            defaults.set(try? JSONEncoder().encode(profiles), forKey: UserDefaultsKeys.wifiProfiles)
        }

        let scanner = MockWiFiScanner()
        let connector = MockWiFiConnector()
        let notifier = MockWiFiNotifier()
        let passwords = MockWiFiPasswordStore()
        let configuration = WiFiAutoConnectConfiguration(
            scanInterval: 3600,
            connectionTimeout: connectionTimeout,
            connectionPollInterval: connectionPollInterval,
            retryCooldown: retryCooldown,
            suppressionDuration: suppressionDuration
        )
        let manager = WiFiAutoConnectManager(
            configuration: configuration,
            scanner: scanner,
            connector: connector,
            notifier: notifier,
            passwordStore: passwords,
            defaults: defaults
        )
        manager.setSleepPreventionActive(sleepPreventionActive)
        if sleepPreventionActive {
            // Keep the monitor timer/immediate scan out of the way; tests call
            // scanNow() explicitly.
            manager.stop()
        }
        return Fixture(
            manager: manager,
            scanner: scanner,
            connector: connector,
            notifier: notifier,
            passwords: passwords,
            defaults: defaults,
            suiteName: suiteName,
            configuration: configuration
        )
    }

    private func clean(_ fixture: Fixture) {
        fixture.defaults.removePersistentDomain(forName: fixture.suiteName)
    }

    private func waitForStartedCall(
        _ index: Int,
        on connector: ScriptedGatedCurrentSSIDConnector,
        timeout: TimeInterval = 2
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if connector.hasCallStarted(index) { return true }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return connector.hasCallStarted(index)
    }

    private func homeProfile(
        label: String = "Home",
        ssid: String = "HomeNet",
        threshold: Int = -70,
        mode: WiFiConnectionMode = .automatic,
        isMobile: Bool = false,
        enabled: Bool = true
    ) -> WiFiProfile {
        WiFiProfile(
            label: label,
            ssid: ssid,
            minimumSignalStrength: threshold,
            mode: mode,
            isMobile: isMobile,
            isEnabled: enabled
        )
    }

    // MARK: Model and rules

    @Test("Profile normalization trims the label, clamps the signal, and round-trips")
    func profileNormalization() throws {
        let profile = WiFiProfile(
            label: "  Home  ",
            ssid: " HomeNet ",
            minimumSignalStrength: 5,
            mode: .notifyOnly,
            isEnabled: false
        )
        let normalized = profile.normalized()
        #expect(normalized.label == "Home")
        #expect(normalized.ssid == " HomeNet ", "SSID whitespace may be significant and must be preserved")
        #expect(normalized.minimumSignalStrength == -30)
        #expect(normalized.mode == .notifyOnly)
        #expect(!normalized.isEnabled)

        var weak = profile
        weak.minimumSignalStrength = -500
        #expect(weak.normalized().minimumSignalStrength == -90)

        let fallback = WiFiProfile(label: "   ", ssid: "HomeNet").normalized()
        #expect(fallback.label == "HomeNet")

        let data = try JSONEncoder().encode(normalized)
        let decoded = try JSONDecoder().decode(WiFiProfile.self, from: data)
        #expect(decoded == normalized)
        #expect(decoded.id == normalized.id)
    }

    @Test("Rule evaluation applies thresholds, ignores disabled profiles, and ranks by signal")
    func ruleEvaluation() {
        let home = homeProfile(label: "Home", ssid: "HomeNet", threshold: -70)
        let company = homeProfile(label: "Company", ssid: "CorpNet", threshold: -60, mode: .notifyOnly)
        let mobile = homeProfile(label: "Mobile", ssid: "PhoneNet", threshold: -80)
        let disabled = homeProfile(label: "Off", ssid: "OffNet", threshold: -90, enabled: false)
        let signals = ["HomeNet": -60, "CorpNet": -55, "PhoneNet": -85, "OffNet": -30]

        let candidates = WiFiRuleEvaluator.qualifyingCandidates(
            profiles: [home, mobile, company, disabled],
            signals: signals,
            currentSSID: nil
        )
        #expect(candidates.map(\.profile.ssid) == ["CorpNet", "HomeNet"])
        #expect(candidates.map(\.rssi) == [-55, -60])

        let withoutCurrent = WiFiRuleEvaluator.qualifyingCandidates(
            profiles: [home, company, disabled],
            signals: signals,
            currentSSID: "CorpNet"
        )
        #expect(withoutCurrent.map(\.profile.ssid) == ["HomeNet"])

        let belowThreshold = WiFiRuleEvaluator.qualifyingCandidates(
            profiles: [home],
            signals: ["HomeNet": -71],
            currentSSID: nil
        )
        #expect(belowThreshold.isEmpty)

        let exactlyAtThreshold = WiFiRuleEvaluator.qualifyingCandidates(
            profiles: [home],
            signals: ["HomeNet": -70],
            currentSSID: nil
        )
        #expect(exactlyAtThreshold.count == 1)

        // Ties keep the order in which the profiles are listed.
        let first = homeProfile(label: "First", ssid: "FirstNet", threshold: -70)
        let second = homeProfile(label: "Second", ssid: "SecondNet", threshold: -70)
        let tied = WiFiRuleEvaluator.qualifyingCandidates(
            profiles: [first, second],
            signals: ["FirstNet": -50, "SecondNet": -50],
            currentSSID: nil
        )
        #expect(tied.map(\.profile.ssid) == ["FirstNet", "SecondNet"])
    }

    // MARK: Automatic connection

    @Test("Automatic profile uses the saved password and connects when the threshold is met")
    func automaticConnectionUsesSavedPassword() async throws {
        let home = homeProfile()
        let fixture = makeFixture(profiles: [home])
        defer { clean(fixture) }
        try fixture.passwords.setPassword("secret", for: home.id)
        fixture.scanner.signals = ["HomeNet": -60]

        await fixture.manager.scanNow()

        let call = fixture.connector.connectCalls.first
        #expect(fixture.connector.connectCalls.count == 1)
        #expect(call?.ssid == "HomeNet")
        #expect(call?.password == "secret")
        #expect(fixture.manager.lastStatus == .connected(ssid: "HomeNet"))
        #expect(fixture.manager.currentSSID == "HomeNet")
        #expect(fixture.manager.lastScanDate != nil)
        #expect(fixture.notifier.notifications.isEmpty)
        #expect(fixture.scanner.calls == [["HomeNet"]])
    }

    @Test("Automatic connection without a saved password passes no password")
    func automaticConnectionWithoutPassword() async {
        let home = homeProfile()
        let fixture = makeFixture(profiles: [home])
        defer { clean(fixture) }
        fixture.scanner.signals = ["HomeNet": -50]

        await fixture.manager.scanNow()

        #expect(fixture.connector.connectCalls.count == 1)
        #expect(fixture.connector.connectCalls.first?.password == nil)
        #expect(fixture.manager.lastStatus == .connected(ssid: "HomeNet"))
    }

    @Test("A signal below the threshold does not trigger a connection")
    func belowThresholdDoesNotConnect() async {
        let home = homeProfile()
        let fixture = makeFixture(profiles: [home])
        defer { clean(fixture) }
        fixture.scanner.signals = ["HomeNet": -75]

        await fixture.manager.scanNow()

        #expect(fixture.connector.connectCalls.isEmpty)
        #expect(fixture.manager.lastStatus == .noCandidates)
        #expect(fixture.manager.currentSSID == nil)
        #expect(fixture.manager.lastScanDate != nil)
    }

    @Test("Already being connected to the configured network skips a join")
    func alreadyConnectedSkipsJoin() async {
        let home = homeProfile()
        let fixture = makeFixture(profiles: [home])
        defer { clean(fixture) }
        fixture.connector.currentSSIDValue = "HomeNet"
        fixture.scanner.signals = ["HomeNet": -50]

        await fixture.manager.scanNow()

        #expect(fixture.connector.connectCalls.isEmpty)
        #expect(fixture.manager.lastStatus == .connected(ssid: "HomeNet"))
    }

    // MARK: Mobile/fixed switching

    @Test("Connected to a fixed network scans only mobile profiles and switches to an active hotspot")
    func fixedCurrentScansOnlyMobile() async {
        let home = homeProfile(label: "Home", ssid: "HomeNet", threshold: -70)
        let office = homeProfile(label: "Office", ssid: "OfficeNet", threshold: -70)
        let mobile = homeProfile(
            label: "Mobile",
            ssid: "MobileNet",
            threshold: -80,
            isMobile: true
        )
        let fixture = makeFixture(profiles: [home, office, mobile])
        defer { clean(fixture) }
        fixture.connector.currentSSIDValue = "HomeNet"
        fixture.scanner.signals = ["HomeNet": -40, "OfficeNet": -35, "MobileNet": -75]

        await fixture.manager.scanNow()

        #expect(Set(fixture.scanner.calls.first ?? []) == ["MobileNet"])
        #expect(fixture.connector.connectCalls.map(\.ssid) == ["MobileNet"])
        #expect(fixture.manager.currentSSID == "MobileNet")
        #expect(fixture.manager.lastStatus == .connected(ssid: "MobileNet"))
    }

    @Test("Connected to a mobile hotspot scans only fixed profiles and switches to the strongest")
    func mobileCurrentScansOnlyFixed() async {
        let home = homeProfile(label: "Home", ssid: "HomeNet", threshold: -70)
        let office = homeProfile(label: "Office", ssid: "OfficeNet", threshold: -70)
        let mobile = homeProfile(
            label: "Mobile",
            ssid: "MobileNet",
            threshold: -80,
            isMobile: true
        )
        let otherMobile = homeProfile(
            label: "Other Mobile",
            ssid: "OtherMobileNet",
            threshold: -80,
            isMobile: true
        )
        let fixture = makeFixture(profiles: [home, office, mobile, otherMobile])
        defer { clean(fixture) }
        fixture.connector.currentSSIDValue = "MobileNet"
        fixture.scanner.signals = [
            "HomeNet": -50,
            "OfficeNet": -35,
            "MobileNet": -40,
            "OtherMobileNet": -30
        ]

        await fixture.manager.scanNow()

        #expect(Set(fixture.scanner.calls.first ?? []) == ["HomeNet", "OfficeNet"])
        #expect(fixture.connector.connectCalls.map(\.ssid) == ["OfficeNet"])
        #expect(fixture.manager.currentSSID == "OfficeNet")
    }

    @Test("A connected network without a profile is treated as fixed")
    func unknownCurrentTreatedAsFixed() async {
        let home = homeProfile(label: "Home", ssid: "HomeNet", threshold: -70)
        let mobile = homeProfile(
            label: "Mobile",
            ssid: "MobileNet",
            threshold: -80,
            isMobile: true
        )
        let fixture = makeFixture(profiles: [home, mobile])
        defer { clean(fixture) }
        fixture.connector.currentSSIDValue = "CafeNet"
        fixture.scanner.signals = ["HomeNet": -30, "MobileNet": -70]

        await fixture.manager.scanNow()

        #expect(Set(fixture.scanner.calls.first ?? []) == ["MobileNet"])
        #expect(fixture.connector.connectCalls.map(\.ssid) == ["MobileNet"])
    }

    @Test("Switching does not compare signal strength with the current network")
    func switchDoesNotRequireStrongerSignal() async {
        let home = homeProfile(label: "Home", ssid: "HomeNet", threshold: -70)
        let mobile = homeProfile(
            label: "Mobile",
            ssid: "MobileNet",
            threshold: -80,
            isMobile: true
        )
        let fixture = makeFixture(profiles: [home, mobile])
        defer { clean(fixture) }
        fixture.connector.currentSSIDValue = "MobileNet"
        // Home is much weaker than the current mobile, but it is active and is
        // the opposite kind, so it is a target.
        fixture.scanner.signals = ["MobileNet": -30, "HomeNet": -68]

        await fixture.manager.scanNow()

        #expect(fixture.connector.connectCalls.map(\.ssid) == ["HomeNet"])
    }

    @Test("The network just switched away from is suppressed until it stays undetected for the duration")
    func suppressionRequiresContinuousAbsence() async throws {
        let home = homeProfile(label: "Home", ssid: "HomeNet", threshold: -70)
        let mobile = homeProfile(
            label: "Mobile",
            ssid: "MobileNet",
            threshold: -80,
            isMobile: true
        )
        let fixture = makeFixture(profiles: [home, mobile], suppressionDuration: 1.0)
        defer { clean(fixture) }
        fixture.connector.currentSSIDValue = "MobileNet"
        fixture.scanner.signals = ["MobileNet": -40, "HomeNet": -60]

        await fixture.manager.scanNow()
        #expect(fixture.connector.connectCalls.map(\.ssid) == ["HomeNet"])

        // The mobile is still visible: it must not be joined even though it
        // is stronger than the current fixed network.
        await fixture.manager.scanNow()
        #expect(fixture.connector.connectCalls.map(\.ssid) == ["HomeNet"])

        // It disappears, but not for long enough yet.
        fixture.scanner.signals = ["HomeNet": -60]
        await fixture.manager.scanNow()
        try await Task.sleep(nanoseconds: 100_000_000)
        await fixture.manager.scanNow()
        fixture.scanner.signals = ["MobileNet": -40, "HomeNet": -60]
        await fixture.manager.scanNow()
        #expect(
            fixture.connector.connectCalls.map(\.ssid) == ["HomeNet"],
            "Seeing the mobile again resets the continuous-absence timer"
        )

        // Continuous absence for the whole duration clears the suppression.
        fixture.scanner.signals = ["HomeNet": -60]
        await fixture.manager.scanNow()
        try await Task.sleep(nanoseconds: 1_100_000_000)
        await fixture.manager.scanNow()
        fixture.scanner.signals = ["MobileNet": -40, "HomeNet": -60]
        await fixture.manager.scanNow()
        #expect(fixture.connector.connectCalls.map(\.ssid) == ["HomeNet", "MobileNet"])
        #expect(fixture.manager.currentSSID == "MobileNet")
    }

    @Test("A disconnected Mac ignores suppression and scans both kinds")
    func disconnectedScansBothKinds() async {
        let home = homeProfile(label: "Home", ssid: "HomeNet", threshold: -70)
        let mobile = homeProfile(
            label: "Mobile",
            ssid: "MobileNet",
            threshold: -80,
            isMobile: true
        )
        let fixture = makeFixture(profiles: [home, mobile])
        defer { clean(fixture) }
        fixture.connector.currentSSIDValue = "MobileNet"
        fixture.scanner.signals = ["MobileNet": -40, "HomeNet": -60]

        await fixture.manager.scanNow()
        #expect(fixture.connector.connectCalls.map(\.ssid) == ["HomeNet"])

        fixture.connector.currentSSIDValue = nil
        fixture.scanner.signals = ["MobileNet": -40, "HomeNet": -60]
        await fixture.manager.scanNow()

        #expect(Set(fixture.scanner.calls.last ?? []) == ["HomeNet", "MobileNet"])
        #expect(fixture.connector.connectCalls.map(\.ssid) == ["HomeNet", "MobileNet"])
    }

    @Test("A manual network change suppresses the network that was left")
    func manualSwitchSuppressesPreviousNetwork() async {
        let home = homeProfile(label: "Home", ssid: "HomeNet", threshold: -70)
        let mobile = homeProfile(
            label: "Mobile",
            ssid: "MobileNet",
            threshold: -80,
            isMobile: true
        )
        let fixture = makeFixture(profiles: [home, mobile])
        defer { clean(fixture) }
        fixture.connector.currentSSIDValue = "HomeNet"
        fixture.scanner.signals = ["HomeNet": -60]

        await fixture.manager.scanNow()
        #expect(fixture.connector.connectCalls.isEmpty)

        // The user joins the mobile in System Settings.
        fixture.connector.currentSSIDValue = "MobileNet"
        fixture.scanner.signals = ["HomeNet": -40, "MobileNet": -50]
        await fixture.manager.scanNow()

        #expect(fixture.connector.connectCalls.isEmpty)
        #expect(fixture.manager.currentSSID == "MobileNet")
        #expect(fixture.manager.lastStatus == .connected(ssid: "MobileNet"))
    }

    @Test("A notification Connect action also suppresses the network it left")
    func notificationConnectSuppressesPreviousNetwork() async {
        let home = homeProfile(label: "Home", ssid: "HomeNet", threshold: -70)
        let mobile = homeProfile(
            label: "Mobile",
            ssid: "MobileNet",
            threshold: -80,
            mode: .notifyOnly,
            isMobile: true
        )
        let fixture = makeFixture(profiles: [home, mobile])
        defer { clean(fixture) }
        fixture.connector.currentSSIDValue = "HomeNet"
        fixture.scanner.signals = ["HomeNet": -40, "MobileNet": -50]

        await fixture.manager.connectToProfile(id: mobile.id)
        #expect(fixture.connector.connectCalls.map(\.ssid) == ["MobileNet"])

        // Back on the mobile: the fixed network just left must not be joined
        // immediately even though it is active.
        await fixture.manager.scanNow()
        #expect(fixture.connector.connectCalls.map(\.ssid) == ["MobileNet"])
        #expect(fixture.manager.currentSSID == "MobileNet")
    }

    @Test("Notify-only profiles still notify while connected to another configured network")
    func notifyOnlyStillNotifiesWhileConnectedToConfiguredNetwork() async {
        let mobile = homeProfile(
            label: "Mobile",
            ssid: "MobileNet",
            threshold: -80,
            isMobile: true
        )
        let home = homeProfile(
            label: "Home",
            ssid: "HomeNet",
            threshold: -70,
            mode: .notifyOnly
        )
        let fixture = makeFixture(profiles: [mobile, home])
        defer { clean(fixture) }
        fixture.connector.currentSSIDValue = "MobileNet"
        fixture.scanner.signals = ["MobileNet": -60, "HomeNet": -45]

        await fixture.manager.scanNow()

        #expect(fixture.notifier.notifications.map(\.profile.ssid) == ["HomeNet"])
        #expect(fixture.connector.connectCalls.isEmpty)
        #expect(fixture.manager.lastStatus == .connected(ssid: "MobileNet"))
    }

    @Test("A notify-only profile does not block switching to a qualifying automatic profile")
    func notifyOnlyDoesNotBlockAutomaticSwitch() async {
        let mobile = homeProfile(
            label: "Mobile",
            ssid: "MobileNet",
            threshold: -80,
            isMobile: true
        )
        let home = homeProfile(
            label: "Home",
            ssid: "HomeNet",
            threshold: -70,
            mode: .notifyOnly
        )
        let office = homeProfile(label: "Office", ssid: "OfficeNet", threshold: -70)
        let fixture = makeFixture(profiles: [mobile, home, office])
        defer { clean(fixture) }
        fixture.connector.currentSSIDValue = "MobileNet"
        fixture.scanner.signals = ["MobileNet": -70, "HomeNet": -40, "OfficeNet": -55]

        await fixture.manager.scanNow()

        #expect(fixture.notifier.notifications.map(\.profile.ssid) == ["HomeNet"])
        #expect(fixture.connector.connectCalls.map(\.ssid) == ["OfficeNet"])
        #expect(fixture.manager.lastStatus == .connected(ssid: "OfficeNet"))
    }

    // MARK: Sleep prevention gating

    @Test("No scanning happens while sleep prevention is off, even if auto-connect is enabled")
    func scanningRequiresSleepPrevention() async {
        let home = homeProfile()
        let fixture = makeFixture(profiles: [home], sleepPreventionActive: false)
        defer { clean(fixture) }
        fixture.scanner.signals = ["HomeNet": -50]

        await fixture.manager.scanNow()

        #expect(fixture.scanner.calls.isEmpty)
        #expect(fixture.connector.connectCalls.isEmpty)
        #expect(fixture.manager.lastStatus == .waitingForSleepPrevention)

        fixture.manager.setSleepPreventionActive(true)
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline, fixture.manager.lastStatus != .connected(ssid: "HomeNet") {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        #expect(fixture.connector.connectCalls.count == 1)
        #expect(fixture.manager.lastStatus == .connected(ssid: "HomeNet"))
    }

    @Test("Turning sleep prevention off pauses auto-connect and turning it on resumes it")
    func sleepPreventionPauseAndResume() async {
        let home = homeProfile()
        let fixture = makeFixture(profiles: [home])
        defer { clean(fixture) }
        fixture.scanner.signals = ["HomeNet": -50]

        fixture.manager.setSleepPreventionActive(false)
        #expect(fixture.manager.lastStatus == .waitingForSleepPrevention)

        await fixture.manager.scanNow()
        #expect(fixture.scanner.calls.isEmpty)
        #expect(fixture.connector.connectCalls.isEmpty)

        fixture.manager.setSleepPreventionActive(true)
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline, fixture.connector.connectCalls.isEmpty {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        #expect(fixture.connector.connectCalls.count == 1)
    }

    @Test("isMobile round-trips and defaults to false for profiles saved by older builds")
    func mobileFlagCoding() throws {
        let mobile = homeProfile(
            label: "Mobile",
            ssid: "MobileNet",
            isMobile: true
        )
        let decoded = try JSONDecoder().decode(WiFiProfile.self, from: try JSONEncoder().encode(mobile))
        #expect(decoded == mobile)
        #expect(decoded.isMobile)

        let object = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(mobile))
        var legacyObject = try #require(object as? [String: Any])
        legacyObject.removeValue(forKey: "isMobile")
        let legacyData = try JSONSerialization.data(withJSONObject: legacyObject)
        let legacy = try JSONDecoder().decode(WiFiProfile.self, from: legacyData)
        #expect(!legacy.isMobile)
    }

    @Test("Disabled profiles are not scanned")
    func disabledProfilesAreNotScanned() async {
        let home = homeProfile(enabled: false)
        let fixture = makeFixture(profiles: [home])
        defer { clean(fixture) }

        await fixture.manager.scanNow()

        #expect(fixture.scanner.calls.isEmpty)
        #expect(fixture.connector.connectCalls.isEmpty)
        #expect(fixture.manager.lastStatus == .idle)
    }

    @Test("A failed join is retried only after the cooldown")
    func failedJoinRespectsCooldown() async {
        let home = homeProfile()
        let fixture = makeFixture(profiles: [home], retryCooldown: 0.05)
        defer { clean(fixture) }
        fixture.scanner.signals = ["HomeNet": -50]
        fixture.connector.connectError = WiFiConnectionError.commandFailed("nope")

        await fixture.manager.scanNow()
        if case let .failed(ssid, message) = fixture.manager.lastStatus {
            #expect(ssid == "HomeNet")
            #expect(message == "nope")
        } else {
            Issue.record("Expected failed status, got \(fixture.manager.lastStatus)")
        }
        #expect(fixture.connector.connectCalls.count == 1)

        await fixture.manager.scanNow()
        #expect(fixture.connector.connectCalls.count == 1, "Cooldown must suppress an immediate retry")
        #expect(fixture.scanner.calls.count == 2)

        try? await Task.sleep(nanoseconds: 80_000_000)
        fixture.connector.connectError = nil
        await fixture.manager.scanNow()

        #expect(fixture.connector.connectCalls.count == 2)
        #expect(fixture.manager.lastStatus == .connected(ssid: "HomeNet"))
    }

    @Test("A join that never becomes the current network is reported as a timeout")
    func joinTimeoutIsReported() async {
        let home = homeProfile()
        let fixture = makeFixture(
            profiles: [home],
            connectionTimeout: 0.05,
            connectionPollInterval: 0.01
        )
        defer { clean(fixture) }
        fixture.scanner.signals = ["HomeNet": -50]
        fixture.connector.connectError = nil
        fixture.connector.verifyConnection = false

        await fixture.manager.scanNow()

        if case let .failed(ssid, message) = fixture.manager.lastStatus {
            #expect(ssid == "HomeNet")
            #expect(!message.isEmpty)
        } else {
            Issue.record("Expected timeout failure, got \(fixture.manager.lastStatus)")
        }
        #expect(fixture.connector.connectCalls.count == 1)
        #expect(fixture.manager.currentSSID == nil)
    }

    @Test("An accepted join that cannot be verified never falls back to another candidate")
    func unverifiedJoinDoesNotFallBack() async {
        let first = homeProfile(ssid: "FirstNet")
        let second = homeProfile(ssid: "SecondNet")
        let fixture = makeFixture(profiles: [first, second], connectionTimeout: 0.05)
        defer { clean(fixture) }
        fixture.scanner.signals = ["FirstNet": -40, "SecondNet": -50]
        fixture.connector.postConnectAssociationOverride = .unidentified
        fixture.connector.currentSSIDHintValue = "FirstNet"

        await fixture.manager.scanNow()

        #expect(fixture.connector.connectCalls.map(\.ssid) == ["FirstNet"])
        #expect(fixture.manager.lastStatus == .verificationUnavailable(ssid: "FirstNet"))
        #expect(fixture.manager.currentSSID == nil)

        await fixture.manager.scanNow()
        #expect(fixture.connector.connectCalls.map(\.ssid) == ["FirstNet"])
        #expect(fixture.manager.lastStatus == .associationUnavailable)
    }

    @Test("Scan failures are surfaced as a failed status and the next scan can recover")
    func scanFailureIsReported() async {
        let home = homeProfile()
        let fixture = makeFixture(profiles: [home])
        defer { clean(fixture) }
        fixture.scanner.error = WiFiScanError.wifiUnavailable

        await fixture.manager.scanNow()

        if case let .failed(ssid, message) = fixture.manager.lastStatus {
            #expect(ssid == nil)
            #expect(message == WiFiScanError.wifiUnavailable.localizedDescription)
        } else {
            Issue.record("Expected scan failure, got \(fixture.manager.lastStatus)")
        }
        #expect(fixture.connector.connectCalls.isEmpty)

        fixture.scanner.error = nil
        fixture.scanner.signals = ["HomeNet": -50]
        await fixture.manager.scanNow()
        #expect(fixture.manager.lastStatus == .connected(ssid: "HomeNet"))
    }

    // MARK: Notify-only mode

    @Test("Notify-only profile notifies once and notifies again after the network disappears")
    func notifyOnlyDeduplicates() async {
        let home = homeProfile(mode: .notifyOnly)
        let fixture = makeFixture(profiles: [home])
        defer { clean(fixture) }
        fixture.scanner.signals = ["HomeNet": -60]

        await fixture.manager.scanNow()
        #expect(fixture.notifier.notifications.count == 1)
        #expect(fixture.notifier.notifications.first?.signal == -60)
        #expect(fixture.notifier.notifications.first?.profile.id == home.id)
        #expect(fixture.connector.connectCalls.isEmpty)
        #expect(fixture.manager.lastStatus == .notified(ssid: "HomeNet"))

        await fixture.manager.scanNow()
        #expect(fixture.notifier.notifications.count == 1, "The same in-range network must not notify twice")

        fixture.scanner.signals = [:]
        await fixture.manager.scanNow()
        #expect(fixture.manager.lastStatus == .noCandidates)

        fixture.scanner.signals = ["HomeNet": -60]
        await fixture.manager.scanNow()
        #expect(fixture.notifier.notifications.count == 2)
    }

    @Test("Unavailable notifications are retried and surfaced in the status")
    func notifyUnavailableIsReported() async {
        let home = homeProfile(mode: .notifyOnly)
        let hotspot = homeProfile(label: "Mobile", ssid: "MobileNet", isMobile: true)
        let fixture = makeFixture(profiles: [home, hotspot])
        defer { clean(fixture) }
        fixture.connector.currentSSIDValue = hotspot.ssid
        fixture.scanner.signals = ["HomeNet": -60]
        fixture.notifier.shouldSucceed = false

        await fixture.manager.scanNow()
        #expect(fixture.manager.lastStatus == .notificationsUnavailable(ssid: "HomeNet"))
        #expect(fixture.notifier.notifications.count == 1)

        await fixture.manager.scanNow()
        #expect(fixture.notifier.notifications.count == 2, "An unscheduled notification must be retried")
        #expect(fixture.connector.connectCalls.isEmpty)
    }

    @Test("A notification Connect action joins the profile")
    func connectActionJoinsProfile() async throws {
        let home = homeProfile(mode: .notifyOnly)
        let fixture = makeFixture(profiles: [home])
        defer { clean(fixture) }
        try fixture.passwords.setPassword("secret", for: home.id)

        await fixture.manager.connectToProfile(id: home.id)

        #expect(fixture.connector.connectCalls.count == 1)
        #expect(fixture.connector.connectCalls.first?.ssid == "HomeNet")
        #expect(fixture.connector.connectCalls.first?.password == "secret")
        #expect(fixture.manager.lastStatus == .connected(ssid: "HomeNet"))
        #expect(fixture.manager.currentSSID == "HomeNet")

        fixture.manager.setEnabled(false)
        await fixture.manager.connectToProfile(id: home.id)
        #expect(fixture.connector.connectCalls.count == 1, "A connect action is ignored while the feature is off")
    }

    @Test("A notification for the old SSID cannot join a renamed profile")
    func connectActionRejectsRenamedProfile() async throws {
        let home = homeProfile(mode: .notifyOnly)
        let fixture = makeFixture(profiles: [home])
        defer { clean(fixture) }
        var renamed = home
        renamed.ssid = "OtherNet"
        try fixture.manager.updateProfile(renamed, passwordUpdate: .keep)

        await fixture.manager.connectToProfile(id: home.id, expectedSSID: home.ssid)
        #expect(fixture.connector.connectCalls.isEmpty)
    }

    @Test("A notification cannot connect a profile switched out of notify-only mode")
    func connectActionRejectsChangedMode() async {
        let home = homeProfile(mode: .automatic)
        let fixture = makeFixture(profiles: [home])
        defer { clean(fixture) }

        await fixture.manager.connectToProfile(id: home.id, expectedSSID: home.ssid)
        #expect(fixture.connector.connectCalls.isEmpty)
    }

    @Test("A notification Connect action does not join an already connected network")
    func connectActionSkipsAlreadyConnectedNetwork() async {
        let home = homeProfile(mode: .notifyOnly)
        let fixture = makeFixture(enabled: true, profiles: [home])
        defer { clean(fixture) }
        fixture.connector.currentSSIDValue = "HomeNet"

        await fixture.manager.connectToProfile(id: home.id)

        #expect(fixture.connector.connectCalls.isEmpty)
        #expect(fixture.manager.lastStatus == .connected(ssid: "HomeNet"))
        #expect(fixture.manager.currentSSID == "HomeNet")
    }

    @Test("An explicit Connect action does not treat an SSID hint as a verified match")
    func connectActionIgnoresLikelyConnectedHint() async {
        let home = homeProfile(mode: .notifyOnly)
        let fixture = makeFixture(enabled: true, profiles: [home])
        defer { clean(fixture) }
        fixture.connector.associationOverride = .unidentified
        fixture.connector.currentSSIDHintValue = "HomeNet"
        fixture.connector.postConnectAssociationOverride = .identified("HomeNet")

        await fixture.manager.connectToProfile(id: home.id)

        #expect(fixture.connector.connectCalls.map(\.ssid) == ["HomeNet"])
        #expect(fixture.manager.lastStatus == .connected(ssid: "HomeNet"))
        #expect(fixture.manager.currentSSID == "HomeNet")
    }

    @Test("Disabling a profile during the pre-connect read prevents a notification join")
    func connectActionRevalidatesProfileAfterRead() async throws {
        let suiteName = "WeakupWiFiTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: UserDefaultsKeys.wifiAutoConnectEnabled)
        let home = homeProfile(ssid: "HomeNet")
        defaults.set(try JSONEncoder().encode([home]), forKey: UserDefaultsKeys.wifiProfiles)

        let connector = GatedCurrentSSIDConnector(current: nil)
        defer { connector.releaseFirstRead() }
        let manager = WiFiAutoConnectManager(
            configuration: WiFiAutoConnectConfiguration(
                scanInterval: 3600,
                connectionTimeout: 0.2,
                connectionPollInterval: 0.02,
                retryCooldown: 60
            ),
            scanner: MockWiFiScanner(),
            connector: connector,
            notifier: MockWiFiNotifier(),
            passwordStore: MockWiFiPasswordStore(),
            defaults: defaults
        )
        manager.setSleepPreventionActive(true)
        manager.stop()

        let action = Task { @MainActor in await manager.connectToProfile(id: home.id) }
        for _ in 0..<200 {
            if connector.hasFirstReadStarted { break }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        try #require(connector.hasFirstReadStarted, "The pre-connect read never started")

        manager.setProfileEnabled(home.id, isEnabled: false)
        connector.releaseFirstRead()
        await action.value

        #expect(connector.connectCount == 0)
        #expect(manager.profiles.first?.isEnabled == false)
    }

    @Test("A redacted read clears a stale cached SSID before showing the hint")
    func hintAfterRedactedReadClearsStaleCachedSSID() async {
        let home = homeProfile(ssid: "NewNet")
        let fixture = makeFixture(enabled: true, profiles: [home])
        defer { clean(fixture) }

        fixture.connector.currentSSIDValue = "OldNet"
        _ = await fixture.manager.refreshCurrentSSID()
        #expect(fixture.manager.currentSSID == "OldNet")

        fixture.connector.associationOverride = .unidentified
        fixture.connector.currentSSIDHintValue = "NewNet"
        let candidate = await fixture.manager.currentSSIDForAdding()

        #expect(fixture.connector.connectCalls.isEmpty)
        #expect(candidate == WiFiCurrentSSIDCandidate(ssid: "NewNet", isSuggestion: true))
        #expect(fixture.manager.currentSSID == nil)
        #expect(fixture.manager.currentSSIDSuggestion == "NewNet")
    }

    // MARK: Editing and persistence

    @Test("Profiles and enabled state persist across manager instances")
    func profilesAndEnabledStatePersist() async throws {
        let fixture = makeFixture(enabled: true)
        defer { clean(fixture) }

        try fixture.manager.addProfile(
            WiFiProfile(label: "  Home  ", ssid: "HomeNet", minimumSignalStrength: 123),
            password: "pw"
        )
        #expect(fixture.manager.profiles.count == 1)
        let saved = try #require(fixture.manager.profiles.first)
        #expect(saved.label == "Home")
        #expect(saved.minimumSignalStrength == -30)
        #expect(fixture.manager.hasSavedPassword(for: saved.id))

        let reloaded = WiFiAutoConnectManager(
            configuration: fixture.configuration,
            scanner: fixture.scanner,
            connector: fixture.connector,
            notifier: fixture.notifier,
            passwordStore: fixture.passwords,
            defaults: fixture.defaults
        )
        #expect(reloaded.profiles == fixture.manager.profiles)
        #expect(reloaded.isEnabled)

        let storedData = try #require(fixture.defaults.data(forKey: UserDefaultsKeys.wifiProfiles))
        let json = String(decoding: storedData, as: UTF8.self)
        #expect(!json.contains("pw"), "Passwords must never be stored in UserDefaults JSON")
    }

    @Test("Password updates keep, replace, and remove Keychain values")
    func passwordUpdateSemantics() async throws {
        let fixture = makeFixture()
        defer { clean(fixture) }

        try fixture.manager.addProfile(homeProfile(), password: "first")
        let id = try #require(fixture.manager.profiles.first?.id)
        #expect(try fixture.passwords.password(for: id) == "first")

        var updated = try #require(fixture.manager.profiles.first)
        updated.label = "Home 2"
        updated.minimumSignalStrength = -65

        try fixture.manager.updateProfile(updated, passwordUpdate: .keep)
        #expect(fixture.manager.profiles.first?.label == "Home 2")
        #expect(fixture.manager.profiles.first?.minimumSignalStrength == -65)
        #expect(try fixture.passwords.password(for: id) == "first")

        try fixture.manager.updateProfile(updated, passwordUpdate: .set("second"))
        #expect(try fixture.passwords.password(for: id) == "second")

        try fixture.manager.updateProfile(updated, passwordUpdate: .remove)
        #expect(try fixture.passwords.password(for: id) == nil)
        #expect(!fixture.manager.hasSavedPassword(for: id))

        try fixture.manager.updateProfile(updated, passwordUpdate: .set("third"))
        fixture.manager.removeProfile(id: id)
        #expect(fixture.manager.profiles.isEmpty)
        #expect(fixture.passwords.count == 0, "Removing a profile must remove its saved password")
        #expect(!fixture.manager.hasSavedPassword(for: id))
    }

    @Test("A profile cannot be added without a network name")
    func emptySSIDIsRejected() {
        let fixture = makeFixture()
        defer { clean(fixture) }

        do {
            try fixture.manager.addProfile(WiFiProfile(label: "Empty", ssid: "   "), password: nil)
            Issue.record("Expected emptySSID to be thrown")
        } catch let error as WiFiProfileError {
            #expect(error == .emptySSID)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(fixture.manager.profiles.isEmpty)
    }

    @Test("A second rule for the same SSID is rejected")
    func duplicateSSIDIsRejected() throws {
        let fixture = makeFixture()
        defer { clean(fixture) }

        try fixture.manager.addProfile(homeProfile(label: "Home", ssid: "HomeNet"), password: nil)
        do {
            try fixture.manager.addProfile(homeProfile(label: "Home again", ssid: "HomeNet"), password: nil)
            Issue.record("Expected duplicateSSID to be thrown")
        } catch let error as WiFiProfileError {
            #expect(error == .duplicateSSID)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(fixture.manager.profiles.count == 1)
        #expect(fixture.manager.profiles.first?.label == "Home")
    }

    @Test("Editing a rule to another rule's SSID is rejected")
    func updatingToDuplicateSSIDIsRejected() throws {
        let fixture = makeFixture()
        defer { clean(fixture) }
        try fixture.manager.addProfile(homeProfile(label: "Home", ssid: "HomeNet"), password: nil)
        try fixture.manager.addProfile(homeProfile(label: "Office", ssid: "OfficeNet"), password: nil)
        var second = try #require(fixture.manager.profiles.last)
        second.ssid = "HomeNet"

        do {
            try fixture.manager.updateProfile(second, passwordUpdate: .keep)
            Issue.record("Expected duplicateSSID to be thrown")
        } catch let error as WiFiProfileError {
            #expect(error == .duplicateSSID)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(fixture.manager.profiles.last?.ssid == "OfficeNet")
    }

    @Test("Duplicate detection compares SSIDs case-sensitively")
    func duplicateSSIDCheckIsCaseSensitive() throws {
        let fixture = makeFixture()
        defer { clean(fixture) }
        try fixture.manager.addProfile(homeProfile(label: "Home", ssid: "HomeNet"), password: nil)
        try fixture.manager.addProfile(homeProfile(label: "Other", ssid: "homenet"), password: nil)
        #expect(fixture.manager.profiles.count == 2)
    }

    @Test("Duplicate profiles saved by an older build collapse to the first rule on load")
    func duplicateProfilesCollapseOnLoad() throws {
        let first = homeProfile(label: "Home", ssid: "HomeNet")
        let duplicate = homeProfile(label: "Duplicate", ssid: "HomeNet", mode: .notifyOnly)
        let fixture = makeFixture(profiles: [first, duplicate])
        defer { clean(fixture) }

        #expect(fixture.manager.profiles.count == 1)
        #expect(fixture.manager.profiles.first?.label == "Home")

        let data = try #require(fixture.defaults.data(forKey: UserDefaultsKeys.wifiProfiles))
        let persisted = try JSONDecoder().decode([WiFiProfile].self, from: data)
        #expect(persisted.count == 1)
        #expect(persisted.first?.label == "Home")
    }

    @Test("The current SSID can be read on demand while auto-connect is off")
    func refreshCurrentSSIDWorksWhenDisabled() async {
        let fixture = makeFixture(enabled: false)
        defer { clean(fixture) }
        fixture.connector.currentSSIDValue = "Cafe Wi-Fi"

        let ssid = await fixture.manager.refreshCurrentSSID()

        #expect(!fixture.manager.isEnabled)
        #expect(ssid == "Cafe Wi-Fi")
        #expect(fixture.manager.currentSSID == "Cafe Wi-Fi")
        #expect(fixture.scanner.calls.isEmpty)
    }

    @Test("Add-current uses the authoritative SSID without marking it as a suggestion")
    func currentSSIDForAddingUsesAuthoritativeSSID() async {
        let fixture = makeFixture(enabled: false)
        defer { clean(fixture) }
        fixture.connector.currentSSIDValue = "OfficeNet"
        fixture.connector.currentSSIDHintValue = "WrongHint"

        let candidate = await fixture.manager.currentSSIDForAdding()

        #expect(candidate == WiFiCurrentSSIDCandidate(ssid: "OfficeNet", isSuggestion: false))
        #expect(fixture.manager.currentSSID == "OfficeNet")
        #expect(fixture.manager.currentSSIDSuggestion == nil)
    }

    @Test("A redacted current SSID yields a confirmation-required suggestion only")
    func currentSSIDForAddingReturnsSuggestionWhenRedacted() async {
        let fixture = makeFixture(enabled: false)
        defer { clean(fixture) }
        fixture.connector.currentSSIDValue = nil
        fixture.connector.currentSSIDHintValue = "HomeNet"

        let candidate = await fixture.manager.currentSSIDForAdding()

        #expect(candidate == WiFiCurrentSSIDCandidate(ssid: "HomeNet", isSuggestion: true))
        #expect(fixture.manager.currentSSID == nil)
        #expect(fixture.manager.currentSSIDSuggestion == "HomeNet")
        #expect(fixture.manager.lastScanDate == nil)
    }

    @Test("Signal strength can be read for a specific SSID for the editor")
    func signalStrengthForEditor() async {
        let fixture = makeFixture(enabled: false)
        defer { clean(fixture) }
        fixture.scanner.signals = ["HomeNet": -42]

        let rssi = await fixture.manager.signalStrength(forSSID: "HomeNet")

        #expect(rssi == -42)
        #expect(await fixture.manager.signalStrength(forSSID: "OtherNet") == nil)
        #expect(await fixture.manager.signalStrength(forSSID: "   ") == nil)
        #expect(fixture.scanner.calls == [["HomeNet"], ["OtherNet"]])
        #expect(fixture.manager.currentSSID == nil)
        #expect(fixture.manager.lastScanDate == nil)
    }

    @Test("A redacted association cannot trigger a background join")
    func redactedAssociationPausesAutomaticSwitching() async {
        let home = homeProfile(ssid: "HomeNet")
        let fixture = makeFixture(
            enabled: true,
            profiles: [home],
            connectionTimeout: 0.05,
            connectionPollInterval: 0.01
        )
        defer { clean(fixture) }
        fixture.scanner.signals = ["HomeNet": -50]
        fixture.connector.associationOverride = .unidentified
        fixture.connector.currentSSIDHintValue = "HomeNet"
        fixture.connector.verifyConnection = false

        await fixture.manager.scanNow()

        #expect(fixture.connector.connectCalls.isEmpty)
        #expect(fixture.manager.lastStatus == .associationUnavailable)
        #expect(fixture.manager.currentSSID == nil)
        #expect(fixture.manager.currentSSIDSuggestion == nil)
        #expect(fixture.scanner.calls.isEmpty)
    }

    @Test("A hint naming another network cannot select a different target")
    func hintForOtherSSIDDoesNotSelectTarget() async {
        let home = homeProfile(ssid: "HomeNet", isMobile: true)
        let fixture = makeFixture(enabled: true, profiles: [home])
        defer { clean(fixture) }
        fixture.scanner.signals = ["HomeNet": -50]
        fixture.connector.associationOverride = .unidentified
        fixture.connector.currentSSIDHintValue = "OtherNet"
        #expect(await fixture.manager.currentSSIDForAdding()?.ssid == "OtherNet")

        await fixture.manager.scanNow()

        #expect(fixture.connector.connectCalls.isEmpty)
        #expect(fixture.manager.currentSSID == nil)
        #expect(fixture.manager.lastStatus == .associationUnavailable)
    }

    @Test("A refresh superseded by a newer successful read returns the newer SSID")
    func staleReadReturnsNewerSSIDAfterNetworkSwitch() async throws {
        let suiteName = "WeakupWiFiTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let connector = GatedCurrentSSIDConnector(current: "HomeNet")
        defer { connector.releaseFirstRead() }
        let manager = WiFiAutoConnectManager(
            configuration: WiFiAutoConnectConfiguration(
                scanInterval: 3600,
                connectionTimeout: 0.2,
                connectionPollInterval: 0.02,
                retryCooldown: 60
            ),
            scanner: MockWiFiScanner(),
            connector: connector,
            notifier: MockWiFiNotifier(),
            passwordStore: MockWiFiPasswordStore(),
            defaults: defaults
        )

        // The first read captures "HomeNet" and blocks until released.
        let staleRead = Task { @MainActor in await manager.refreshCurrentSSID() }
        for _ in 0..<200 {
            if connector.hasFirstReadStarted { break }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        try #require(connector.hasFirstReadStarted, "The first read never started")

        // The network changes; a newer read observes and commits the new SSID.
        connector.setCurrentSSIDForTest("OfficeNet")
        let fresh = await manager.refreshCurrentSSID()
        #expect(fresh == "OfficeNet")
        #expect(manager.currentSSID == "OfficeNet")

        // The stale read finally returns "HomeNet", but it must not win.
        connector.releaseFirstRead()
        let staleResult = await staleRead.value
        #expect(staleResult == "OfficeNet")
        #expect(manager.currentSSID == "OfficeNet")
    }

    @Test("Add-current retries when a newer read is still pending")
    func refreshRetriesWhileNewerReadIsPending() async throws {
        let suiteName = "WeakupWiFiTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: UserDefaultsKeys.wifiAutoConnectEnabled)

        let connector = ScriptedGatedCurrentSSIDConnector(
            values: ["HomeNet", "OfficeNet", "OfficeNet"],
            blockedCalls: [0, 1]
        )
        defer { connector.releaseAllCalls() }
        let manager = WiFiAutoConnectManager(
            configuration: WiFiAutoConnectConfiguration(
                scanInterval: 3600,
                connectionTimeout: 0.2,
                connectionPollInterval: 0.02,
                retryCooldown: 60
            ),
            scanner: MockWiFiScanner(),
            connector: connector,
            notifier: MockWiFiNotifier(),
            passwordStore: MockWiFiPasswordStore(),
            defaults: defaults
        )
        manager.setSleepPreventionActive(true)
        manager.stop()
        try manager.addProfile(homeProfile(ssid: "HomeNet"), password: nil)

        // This read belongs to the Add Current Wi-Fi flow. It captures the old
        // SSID and stays pending until released.
        let addCurrentRead = Task { @MainActor in await manager.refreshCurrentSSID() }
        try #require(await waitForStartedCall(0, on: connector))

        // A scan starts a newer read, still pending when the first read returns.
        // The first read must not hand back its stale cached SSID.
        let scanTask = Task { @MainActor in await manager.scanNow() }
        try #require(await waitForStartedCall(1, on: connector))
        connector.releaseCall(0)

        let fresh = await addCurrentRead.value
        #expect(fresh == "OfficeNet")
        #expect(manager.currentSSID == "OfficeNet")

        // The still-pending scan read must not overwrite the fresh result.
        connector.releaseCall(1)
        await scanTask.value
        #expect(manager.currentSSID == "OfficeNet")
    }

    @Test("Refreshing the current SSID returns nil when Wi-Fi is not associated")
    func refreshCurrentSSIDReturnsNilWhenOffline() async {
        let fixture = makeFixture(enabled: false)
        defer { clean(fixture) }
        fixture.connector.currentSSIDValue = nil

        let ssid = await fixture.manager.refreshCurrentSSID()

        #expect(ssid == nil)
        #expect(fixture.manager.currentSSID == nil)
    }

    @Test("Enabling one profile toggles only that profile")
    func profileToggleIsPersisted() throws {
        let fixture = makeFixture()
        defer { clean(fixture) }
        try fixture.manager.addProfile(homeProfile(label: "Home", ssid: "HomeNet"), password: nil)
        try fixture.manager.addProfile(homeProfile(label: "Company", ssid: "CorpNet"), password: nil)
        let firstID = try #require(fixture.manager.profiles.first?.id)

        fixture.manager.setProfileEnabled(firstID, isEnabled: false)
        #expect(fixture.manager.profiles.first?.isEnabled == false)
        #expect(fixture.manager.profiles.last?.isEnabled == true)
    }

    @Test("Turning auto-connect off persists and stops scanning")
    func disablePersistsAndStopsScanning() async {
        let home = homeProfile()
        let fixture = makeFixture(enabled: true, profiles: [home])
        defer { clean(fixture) }
        fixture.scanner.signals = ["HomeNet": -50]

        fixture.manager.setEnabled(false)
        #expect(!fixture.manager.isEnabled)
        #expect(fixture.manager.lastStatus == .disabled)
        #expect(!fixture.defaults.bool(forKey: UserDefaultsKeys.wifiAutoConnectEnabled))

        await fixture.manager.scanNow()
        #expect(fixture.scanner.calls.isEmpty)
        #expect(fixture.connector.connectCalls.isEmpty)

        let reloaded = WiFiAutoConnectManager(
            configuration: fixture.configuration,
            scanner: fixture.scanner,
            connector: fixture.connector,
            notifier: fixture.notifier,
            passwordStore: fixture.passwords,
            defaults: fixture.defaults
        )
        #expect(!reloaded.isEnabled)
        #expect(reloaded.lastStatus == .disabled)
    }

    @Test("Scanning is a no-op while another scan is in progress")
    func concurrentScansAreSerialized() async {
        let home = homeProfile()
        let fixture = makeFixture(profiles: [home])
        defer { clean(fixture) }
        fixture.scanner.signals = ["HomeNet": -50]

        let manager = fixture.manager
        let first = Task { @MainActor in await manager.scanNow() }
        let second = Task { @MainActor in await manager.scanNow() }
        await first.value
        await second.value

        #expect(fixture.scanner.calls.count == 1)
        #expect(fixture.connector.connectCalls.count == 1)
    }

    @Test("Editing a rule mid-scan drops the old automatic action and queues a fresh scan")
    func profileEditInvalidatesInFlightScan() async throws {
        let suiteName = "WeakupWiFiTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: UserDefaultsKeys.wifiAutoConnectEnabled)
        let home = homeProfile(ssid: "HomeNet")
        defaults.set(try JSONEncoder().encode([home]), forKey: UserDefaultsKeys.wifiProfiles)

        let scanner = GatedWiFiScanner()
        scanner.scanner.signals = ["HomeNet": -50]
        let connector = MockWiFiConnector()
        let notifier = MockWiFiNotifier()
        let manager = WiFiAutoConnectManager(
            configuration: WiFiAutoConnectConfiguration(scanInterval: 3600),
            scanner: scanner,
            connector: connector,
            notifier: notifier,
            passwordStore: MockWiFiPasswordStore(),
            defaults: defaults
        )
        defer {
            scanner.release()
            manager.stop()
        }
        manager.setSleepPreventionActive(true)
        let scanDeadline = Date().addingTimeInterval(2)
        while Date() < scanDeadline, !scanner.hasStarted {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        try #require(scanner.hasStarted)

        var edited = home
        edited.mode = .notifyOnly
        try manager.updateProfile(edited, passwordUpdate: .keep)
        scanner.release()

        let notificationDeadline = Date().addingTimeInterval(2)
        while Date() < notificationDeadline, notifier.notifications.isEmpty {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        #expect(scanner.scanner.calls == [["HomeNet"], ["HomeNet"]])
        #expect(connector.connectCalls.isEmpty)
        #expect(notifier.notifications.map(\.profile) == [edited])
    }

    @Test("An external network change while scanning discards the old join decision")
    func externalSwitchInvalidatesInFlightScan() async throws {
        let suiteName = "WeakupWiFiTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: UserDefaultsKeys.wifiAutoConnectEnabled)
        // HomeNet is fixed, so it is eligible while disconnected, but not when
        // macOS has independently joined an unconfigured fixed network.
        defaults.set(try JSONEncoder().encode([homeProfile()]), forKey: UserDefaultsKeys.wifiProfiles)
        let scanner = GatedWiFiScanner()
        scanner.scanner.signals = ["HomeNet": -50]
        let connector = MockWiFiConnector()
        let manager = WiFiAutoConnectManager(
            configuration: WiFiAutoConnectConfiguration(scanInterval: 3600),
            scanner: scanner,
            connector: connector,
            notifier: MockWiFiNotifier(),
            passwordStore: MockWiFiPasswordStore(),
            defaults: defaults
        )
        defer {
            scanner.release()
            manager.stop()
        }
        manager.setSleepPreventionActive(true)
        let scanDeadline = Date().addingTimeInterval(2)
        while Date() < scanDeadline, !scanner.hasStarted {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        try #require(scanner.hasStarted)

        connector.currentSSIDValue = "AnotherFixedNetwork"
        scanner.release()
        let refreshDeadline = Date().addingTimeInterval(2)
        while Date() < refreshDeadline, manager.currentSSID != "AnotherFixedNetwork" || manager.isScanning {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        #expect(manager.currentSSID == "AnotherFixedNetwork")
        #expect(connector.connectCalls.isEmpty)
    }
}

@Suite("Wi-Fi Service Parsing Tests")
struct WiFiServiceParsingTests {

    @Test("Parses the current network from networksetup output")
    func parsesCurrentNetwork() {
        let output = "Current Wi-Fi Network: Office 5G\n"
        #expect(NetworksetupWiFiConnector.parseCurrentSSID(from: output) == "Office 5G")
    }

    @Test("Preserves leading and trailing spaces in an SSID")
    func preservesSSIDWhitespace() {
        // The single inserted space after the colon is output formatting; the
        // second leading space and the trailing space belong to the SSID.
        let output = "Current Wi-Fi Network:  HomeNet \n"
        #expect(NetworksetupWiFiConnector.parseCurrentSSID(from: output) == " HomeNet ")
    }

    @Test("Returns nil when the Mac is not associated with a network")
    func returnsNilWhenNotAssociated() {
        let output = "You are not associated with an AirPort network.\n"
        #expect(NetworksetupWiFiConnector.parseCurrentSSID(from: output) == nil)
    }

    @Test("Returns nil for a redacted or empty network name")
    func returnsNilForRedactedNetwork() {
        #expect(NetworksetupWiFiConnector.parseCurrentSSID(
            from: "Current Wi-Fi Network: <redacted>\n"
        ) == nil)
        #expect(NetworksetupWiFiConnector.parseCurrentSSID(
            from: "Current Wi-Fi Network: \n"
        ) == nil)
    }

    @Test("Recognizes networksetup failure output despite a zero exit status")
    func recognizesFailureOutput() {
        #expect(NetworksetupWiFiConnector.outputIndicatesFailure("Could not find network HomeNet"))
        #expect(NetworksetupWiFiConnector.outputIndicatesFailure("Error joining network"))
        #expect(NetworksetupWiFiConnector.outputIndicatesFailure("Unable to join network"))
        #expect(!NetworksetupWiFiConnector.outputIndicatesFailure(""))
        #expect(!NetworksetupWiFiConnector.outputIndicatesFailure("Current Wi-Fi Network: HomeNet"))
    }

    @Test("Parses preferred network names and keeps SSID whitespace")
    func parsesPreferredNetworks() {
        let output = "Preferred networks on en0:\n\tHomeNet\n\t Office 5G \n\tCafe\n"
        #expect(NetworksetupWiFiConnector.parsePreferredNetworks(from: output)
            == ["HomeNet", " Office 5G ", "Cafe"])
    }

    @Test("Redacted-SSID suggestion uses the first preferred network only with an active link")
    func suggestionUsesFirstPreferredNetwork() {
        let preferred = "Preferred networks on en0:\n\tHomeNet\n\tOffice\n"
        let active = "  LinkStatusActive : TRUE\n  SSID : <redacted>\n"
        let inactive = "  LinkStatusActive : FALSE\n"

        #expect(NetworksetupWiFiConnector.suggestedCurrentSSID(
            ipconfigSummaryOutput: active,
            preferredNetworksOutput: preferred
        ) == "HomeNet")
        #expect(NetworksetupWiFiConnector.suggestedCurrentSSID(
            ipconfigSummaryOutput: inactive,
            preferredNetworksOutput: preferred
        ) == nil)
        #expect(NetworksetupWiFiConnector.suggestedCurrentSSID(
            ipconfigSummaryOutput: active,
            preferredNetworksOutput: "Preferred networks on en0:\n"
        ) == nil)
        #expect(NetworksetupWiFiConnector.suggestedCurrentSSID(
            ipconfigSummaryOutput: "",
            preferredNetworksOutput: preferred
        ) == nil, "Empty ipconfig output is not evidence of an active link")
    }

    @Test("Active-link detection requires affirmative LinkStatusActive : TRUE evidence")
    func activeLinkDetection() {
        #expect(NetworksetupWiFiConnector.summaryIndicatesActiveLink("  LinkStatusActive : TRUE\n"))
        #expect(!NetworksetupWiFiConnector.summaryIndicatesActiveLink("  LinkStatusActive : FALSE\n"))
        #expect(!NetworksetupWiFiConnector.summaryIndicatesActiveLink("  Active : FALSE\n"))
        #expect(!NetworksetupWiFiConnector.summaryIndicatesActiveLink("  SSID : <redacted>\n"))
        #expect(!NetworksetupWiFiConnector.summaryIndicatesActiveLink(""))
        #expect(!NetworksetupWiFiConnector.summaryIndicatesActiveLink("unrecognized output"))
        #expect(NetworksetupWiFiConnector.activeLinkStatus(" LinkStatusActive : FALSE\n") == false)
        #expect(NetworksetupWiFiConnector.activeLinkStatus("SSID : LinkStatusActive : TRUE\n") == nil)
        #expect(NetworksetupWiFiConnector.activeLinkStatus(" LinkStatusActive : TRUE\n LinkStatusActive : FALSE") == nil)
    }

    @Test("ifconfig fallback distinguishes media status without an IP summary")
    func interfaceMediaStatusParsing() {
        #expect(NetworksetupWiFiConnector.interfaceMediaStatus("\tstatus: active\n") == true)
        #expect(NetworksetupWiFiConnector.interfaceMediaStatus("\tstatus: inactive\n") == false)
        #expect(NetworksetupWiFiConnector.interfaceMediaStatus("\tmedia: autoselect\n") == nil)
    }
}

import SwiftUI
import WeakupCore

/// Returns the localized description for a Wi-Fi monitor status.
@MainActor
func wifiStatusText(_ status: WiFiAutoConnectStatus, l10n: L10n) -> String {
    switch status {
    case .disabled:
        return l10n.wifiStatusDisabled
    case .waitingForSleepPrevention:
        return l10n.wifiStatusWaitingForSleepPrevention
    case .idle:
        return l10n.wifiStatusIdle
    case .scanning:
        return l10n.wifiStatusScanning
    case .noCandidates:
        return l10n.wifiStatusNoCandidates
    case let .connecting(ssid):
        return l10n.wifiStatusConnecting(ssid: ssid)
    case let .connected(ssid):
        return l10n.wifiStatusConnected(ssid: ssid)
    case .associationUnavailable:
        return l10n.wifiStatusAssociationUnavailable
    case let .verificationUnavailable(ssid):
        return l10n.wifiStatusVerificationUnavailable(ssid: ssid)
    case let .notified(ssid):
        return l10n.wifiStatusNotified(ssid: ssid)
    case let .notificationsUnavailable(ssid):
        return l10n.wifiStatusNotificationsUnavailable(ssid: ssid)
    case let .failed(ssid, message):
        if let ssid {
            return l10n.wifiStatusFailed(ssid: ssid, message: message)
        }
        return l10n.wifiStatusScanFailed(message: message)
    }
}

/// The sheet for adding, editing, and removing Wi-Fi auto-connect rules.
struct WiFiSettingsView: View {
    @ObservedObject var manager: WiFiAutoConnectManager
    @ObservedObject var notifications: NotificationManager
    @StateObject private var l10n = L10n.shared
    @StateObject private var themeManager = ThemeManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var editorState: WiFiProfileEditorState?
    @State private var profilePendingDeletion: WiFiProfile?
    @State private var currentNetworkNotice: String?
    @State private var isPreparingEditor = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection
            Divider()
            statusSection
            Divider()
            profilesSection
            Divider()
            footerSection
        }
        .padding(20)
        .frame(width: 520, height: 560)
        .preferredColorScheme(themeManager.effectiveColorScheme)
        .task {
            notifications.refreshAuthorizationStatus()
            await manager.refreshCurrentSSID()
            if manager.currentSSID == nil {
                await manager.refreshCurrentSSIDSuggestion()
            }
        }
        .sheet(item: $editorState) { state in
            WiFiProfileEditorView(state: state, manager: manager)
        }
        .alert(item: $profilePendingDeletion) { profile in
            Alert(
                title: Text(l10n.wifiProfileDeleteConfirmTitle),
                message: Text(l10n.wifiProfileDeleteConfirmMessage(label: profile.label)),
                primaryButton: .destructive(Text(l10n.wifiProfileDelete)) {
                    manager.removeProfile(id: profile.id)
                },
                secondaryButton: .cancel(Text(l10n.cancel))
            )
        }
    }

    // MARK: Sections

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(l10n.wifiManageTitle)
                    .font(.title3)
                    .fontWeight(.semibold)
                Spacer()
                Toggle(
                    l10n.wifiAutoConnect,
                    isOn: Binding(
                        get: { manager.isEnabled },
                        set: { manager.setEnabled($0) }
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
            }
            Text(l10n.wifiAutoConnectDescription)
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(l10n.wifiScanIntervalHint(seconds: 20))
                .font(.caption2)
                .foregroundColor(.secondary)
        }
    }

    private var statusSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "wifi")
                    .foregroundColor(.secondary)
                Text(currentNetworkText)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            HStack(spacing: 6) {
                if manager.isScanning {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(wifiStatusText(manager.lastStatus, l10n: l10n))
                    .font(.caption)
                    .foregroundColor(statusColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !notifications.notificationsEnabled || !notifications.isAuthorized {
                Text(l10n.wifiNotificationsOffHint)
                    .font(.caption2)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let currentNetworkNotice {
                Text(currentNetworkNotice)
                    .font(.caption2)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var profilesSection: some View {
        Group {
            if manager.profiles.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "wifi.slash")
                        .font(.title2)
                        .foregroundColor(.secondary)
                    Text(l10n.wifiProfilesEmpty)
                        .font(.callout)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                    Button(l10n.wifiAddCurrentNetwork) {
                        beginAdding(requireCurrentNetwork: true)
                    }
                    .buttonStyle(.bordered)
                    .disabled(isPreparingEditor)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(manager.profiles) { profile in
                            profileCard(profile)
                        }
                    }
                    .padding(.vertical, 1)
                }
                .frame(maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footerSection: some View {
        HStack(spacing: 8) {
            Menu {
                Button(l10n.wifiAddCurrentNetwork) {
                    beginAdding(requireCurrentNetwork: true)
                }
                Divider()
                Button(l10n.wifiAddCompany) {
                    beginAdding(templateLabel: l10n.wifiAddCompany)
                }
                Button(l10n.wifiAddHome) {
                    beginAdding(templateLabel: l10n.wifiAddHome)
                }
                Button(l10n.wifiAddMobile) {
                    beginAdding(templateLabel: l10n.wifiAddMobile)
                }
                Divider()
                Button(l10n.wifiAddCustom) {
                    beginAdding(templateLabel: nil)
                }
            } label: {
                Label(l10n.wifiAddNetwork, systemImage: "plus")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(isPreparingEditor)

            Button(l10n.wifiScanNow) {
                Task { await manager.scanNowIfEnabled() }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!manager.isEnabled || !manager.isSleepPreventionActive || manager.isScanning)

            Spacer()

            Button(l10n.wifiDone) {
                dismiss()
            }
            .keyboardShortcut(.defaultAction)
        }
    }

    // MARK: Cards

    private func profileCard(_ profile: WiFiProfile) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Toggle(
                    "",
                    isOn: Binding(
                        get: { profile.isEnabled },
                        set: { manager.setProfileEnabled(profile.id, isEnabled: $0) }
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)

                VStack(alignment: .leading, spacing: 1) {
                    Text(profile.label)
                        .font(.headline)
                        .lineLimit(1)
                    Text(profile.ssid)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                Button(l10n.wifiProfileEdit) {
                    editorState = WiFiProfileEditorState(
                        original: profile,
                        templateLabel: nil,
                        initialSSID: nil,
                        ssidIsSuggestion: false
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isPreparingEditor)

                Button(role: .destructive) {
                    profilePendingDeletion = profile
                } label: {
                    Text(l10n.wifiProfileDelete)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            HStack(spacing: 14) {
                Label(
                    l10n.wifiSignalValue(dbm: profile.minimumSignalStrength),
                    systemImage: "cellularbars"
                )
                Label(
                    profile.mode == .automatic ? l10n.wifiModeAutomatic : l10n.wifiModeNotify,
                    systemImage: profile.mode == .automatic ? "bolt.horizontal.circle" : "bell"
                )
                Label(
                    profile.isMobile ? l10n.wifiKindMobile : l10n.wifiKindFixed,
                    systemImage: profile.isMobile ? "iphone" : "house"
                )
                Spacer()
            }
            .font(.caption)
            .foregroundColor(.secondary)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.secondary.opacity(0.08))
        )
        .opacity(profile.isEnabled ? 1 : 0.65)
    }

    // MARK: Helpers

    private var currentNetworkText: String {
        if let ssid = manager.currentSSID {
            return l10n.wifiCurrentNetwork(ssid: ssid)
        }
        if let suggestion = manager.currentSSIDSuggestion {
            return l10n.wifiCurrentNetworkSuggested(ssid: suggestion)
        }
        return l10n.wifiCurrentNetworkUnknown
    }

    private var statusColor: Color {
        switch manager.lastStatus {
        case .failed:
            return .red
        case .connected:
            return .green
        case .associationUnavailable, .verificationUnavailable, .notificationsUnavailable:
            return .orange
        default:
            return .secondary
        }
    }

    private func beginAdding(templateLabel: String? = nil, requireCurrentNetwork: Bool = false) {
        guard !isPreparingEditor else { return }
        isPreparingEditor = true
        currentNetworkNotice = nil
        Task {
            defer { isPreparingEditor = false }
            let candidate = await manager.currentSSIDForAdding()
            if requireCurrentNetwork, candidate == nil {
                currentNetworkNotice = l10n.wifiCurrentNetworkUnavailable
                return
            }
            // Only a confirmed SSID can select an existing profile for editing.
            let existing = candidate.flatMap { current in
                current.isSuggestion ? nil : manager.profiles.first { $0.ssid == current.ssid }
            }
            editorState = WiFiProfileEditorState(
                original: existing,
                templateLabel: templateLabel,
                initialSSID: candidate?.ssid,
                ssidIsSuggestion: candidate?.isSuggestion ?? false
            )
        }
    }
}

/// Identifies one presentation of the add/edit sheet.
private struct WiFiProfileEditorState: Identifiable {
    let id = UUID()
    let original: WiFiProfile?
    let templateLabel: String?
    let initialSSID: String?
    let ssidIsSuggestion: Bool
}

/// The add/edit sheet for a single Wi-Fi profile.
private struct WiFiProfileEditorView: View {
    let state: WiFiProfileEditorState
    @ObservedObject var manager: WiFiAutoConnectManager
    @StateObject private var l10n = L10n.shared
    @StateObject private var themeManager = ThemeManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var label: String
    @State private var ssid: String
    @State private var minimumSignalStrength: Int
    @State private var mode: WiFiConnectionMode
    @State private var isMobile: Bool
    @State private var password = ""
    @State private var removeSavedPassword = false
    @State private var errorMessage: String?
    @State private var signalStrength: Int?
    @State private var isReadingSignal = false

    init(state: WiFiProfileEditorState, manager: WiFiAutoConnectManager) {
        self.state = state
        self.manager = manager
        _label = State(
            initialValue: state.original?.label ?? state.templateLabel ?? state.initialSSID ?? ""
        )
        _ssid = State(initialValue: state.original?.ssid ?? state.initialSSID ?? "")
        _minimumSignalStrength = State(
            initialValue: state.original?.minimumSignalStrength
                ?? WiFiProfile.defaultMinimumSignalStrength
        )
        _mode = State(initialValue: state.original?.mode ?? .automatic)
        // The "Mobile Wi-Fi" preset starts with the mobile switch on; every
        // other new profile starts as a fixed network.
        let presetIsMobile = state.templateLabel == L10n.shared.wifiAddMobile
        _isMobile = State(initialValue: state.original?.isMobile ?? presetIsMobile)
    }

    private var hasSavedPassword: Bool {
        guard let original = state.original else { return false }
        return manager.hasSavedPassword(for: original.id)
    }

    private var trimmedSSID: String {
        ssid.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var signalStatusText: String {
        guard !trimmedSSID.isEmpty else { return l10n.wifiProfileSignalNeedsSSID }
        if isReadingSignal { return l10n.wifiProfileSignalReading }
        if let signalStrength { return l10n.wifiProfileCurrentSignal(dbm: signalStrength) }
        return l10n.wifiProfileSignalUnavailable
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(state.original == nil ? l10n.wifiProfileAddTitle : l10n.wifiProfileEditTitle)
                .font(.headline)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(l10n.wifiProfileLabel)
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Menu(l10n.wifiLabelPresets) {
                        Button(l10n.wifiAddCompany) { label = l10n.wifiAddCompany }
                        Button(l10n.wifiAddHome) { label = l10n.wifiAddHome }
                        Button(l10n.wifiAddMobile) { label = l10n.wifiAddMobile }
                    }
                    .menuStyle(.borderlessButton)
                    .font(.caption2)
                    .fixedSize()
                }
                TextField(l10n.wifiProfileLabelPlaceholder, text: $label)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(l10n.wifiProfileSSID)
                    .font(.caption)
                    .foregroundColor(.secondary)
                TextField(l10n.wifiProfileSSIDPlaceholder, text: $ssid)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                if state.ssidIsSuggestion {
                    Text(l10n.wifiProfileSSIDSuggestionHint)
                        .font(.caption2)
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(l10n.wifiProfileSignal)
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Text(l10n.wifiSignalValue(dbm: minimumSignalStrength))
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                }
                HStack(spacing: 5) {
                    if isReadingSignal {
                        ProgressView()
                            .controlSize(.small)
                    } else if signalStrength != nil {
                        Image(systemName: "wifi")
                            .font(.caption2)
                            .foregroundColor(.green)
                    }
                    Text(signalStatusText)
                        .font(.caption2)
                        .foregroundColor(signalStrength != nil ? .green : .secondary)
                }
                Slider(
                    value: Binding(
                        get: { Double(minimumSignalStrength) },
                        set: { minimumSignalStrength = Int($0.rounded()) }
                    ),
                    in: Double(WiFiProfile.minimumSignalRange.lowerBound) ... Double(WiFiProfile.minimumSignalRange.upperBound),
                    step: 5
                )
                Text(l10n.wifiProfileSignalHint)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(l10n.wifiProfileAction)
                    .font(.caption)
                    .foregroundColor(.secondary)
                Picker("", selection: $mode) {
                    Text(l10n.wifiModeAutomatic).tag(WiFiConnectionMode.automatic)
                    Text(l10n.wifiModeNotify).tag(WiFiConnectionMode.notifyOnly)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }

            VStack(alignment: .leading, spacing: 4) {
                Toggle(l10n.wifiProfileIsMobile, isOn: $isMobile)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                Text(l10n.wifiProfileIsMobileHint)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(l10n.wifiProfilePassword)
                    .font(.caption)
                    .foregroundColor(.secondary)
                SecureField(l10n.wifiProfilePassword, text: $password)
                    .textFieldStyle(.roundedBorder)
                Text(l10n.wifiProfilePasswordHint)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if hasSavedPassword {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l10n.wifiProfilePasswordSaved)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        Toggle(l10n.wifiProfilePasswordRemove, isOn: $removeSavedPassword)
                            .toggleStyle(.checkbox)
                            .font(.caption2)
                    }
                }
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button(l10n.cancel) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button(l10n.wifiProfileSave) {
                    save()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 400)
        .preferredColorScheme(themeManager.effectiveColorScheme)
        .task(id: ssid) {
            await refreshSignalStrength()
        }
    }

    /// Reads the current signal for the typed/prefilled SSID. The 350 ms pause
    /// debounces typing; a changed SSID cancels the previous task.
    private func refreshSignalStrength() async {
        signalStrength = nil
        isReadingSignal = false
        guard !trimmedSSID.isEmpty else { return }

        isReadingSignal = true
        try? await Task.sleep(nanoseconds: 350_000_000)
        if Task.isCancelled { return }

        let rssi = await manager.signalStrength(forSSID: ssid)
        if Task.isCancelled { return }
        signalStrength = rssi
        isReadingSignal = false
    }

    private func save() {
        let existing = state.original
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = WiFiProfile(
            id: existing?.id ?? UUID(),
            label: trimmedLabel.isEmpty ? ssid : trimmedLabel,
            ssid: ssid,
            minimumSignalStrength: minimumSignalStrength,
            mode: mode,
            isMobile: isMobile,
            isEnabled: existing?.isEnabled ?? true
        )
        guard profile.isValid else {
            errorMessage = l10n.wifiProfileMissingSSID
            return
        }

        do {
            if let existing {
                let passwordUpdate: WiFiPasswordUpdate
                if !password.isEmpty {
                    passwordUpdate = .set(password)
                } else if removeSavedPassword {
                    passwordUpdate = .remove
                } else {
                    passwordUpdate = .keep
                }
                var updated = profile
                updated.isEnabled = existing.isEnabled
                try manager.updateProfile(updated, passwordUpdate: passwordUpdate)
            } else {
                try manager.addProfile(profile, password: password.isEmpty ? nil : password)
            }
            dismiss()
        } catch let error as WiFiProfileError {
            switch error {
            case .duplicateSSID:
                errorMessage = l10n.wifiProfileDuplicateSSID
            case .emptySSID:
                errorMessage = l10n.wifiProfileMissingSSID
            case .profileNotFound:
                errorMessage = error.localizedDescription
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

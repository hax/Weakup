import CoreWLAN
import Foundation

// MARK: - Errors

/// Errors raised while scanning for configured Wi-Fi networks.
public enum WiFiScanError: Error, Equatable, Sendable, LocalizedError {
    case wifiUnavailable
    case scanFailed(String)

    public var errorDescription: String? {
        switch self {
        case .wifiUnavailable:
            return "Wi-Fi is unavailable or powered off."
        case let .scanFailed(message):
            return message
        }
    }
}

/// Errors raised while joining a Wi-Fi network.
public enum WiFiConnectionError: Error, Equatable, Sendable, LocalizedError {
    case wifiUnavailable
    case commandFailed(String)
    case verificationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .wifiUnavailable:
            return "Wi-Fi is unavailable or powered off."
        case let .commandFailed(message):
            return message
        case let .verificationFailed(ssid):
            return "The Mac did not join \(ssid) before the timeout."
        }
    }
}

// MARK: - Protocols

/// Distinguishes a confirmed disconnect from a connection whose SSID macOS hides.
public enum WiFiAssociation: Equatable, Sendable {
    case disconnected
    case identified(String)
    case unidentified
    /// The interface or its link state could not be read.
    case unavailable

    var ssid: String? {
        if case let .identified(ssid) = self { return ssid }
        return nil
    }
}

/// Provides signal readings for the SSIDs the user configured.
public protocol WiFiScanning: Sendable {
    /// Returns the strongest RSSI (in dBm) found for each requested SSID.
    ///
    /// SSIDs that are not in range are absent from the returned dictionary.
    func scanConfiguredNetworks(ssids: [String]) throws -> [String: Int]
}

/// Reads and changes the current Wi-Fi association.
public protocol WiFiConnecting: Sendable {
    /// The SSID the Mac is currently associated with, or `nil`.
    ///
    /// This is the authoritative name used for automatic decisions such as
    /// skipping a join when already connected and verifying a join. It must
    /// not return an inferred name based on list ordering.
    func currentSSID() -> String?
    /// The current association, including a connected but redacted SSID.
    func currentAssociation() -> WiFiAssociation
    /// Asks the system to join the given network.
    func connect(ssid: String, password: String?) throws
    /// A best-effort name for display when `currentSSID()` is unavailable
    /// because macOS redacted it.
    ///
    /// This is only a suggestion for the user to confirm in the editor. It is
    /// never used for automatic switching or join verification.
    func currentSSIDHint() -> String?
}

public extension WiFiConnecting {
    func currentAssociation() -> WiFiAssociation {
        currentSSID().map(WiFiAssociation.identified) ?? .unavailable
    }

    func currentSSIDHint() -> String? {
        currentSSID()
    }
}

// MARK: - CoreWLAN Scanner

/// Scans directly for configured SSIDs with CoreWLAN.
///
/// macOS redacts SSIDs and BSSIDs from general scan results unless the app has
/// Location access. A directed scan, given the SSID the user already typed,
/// still returns the matching network and its RSSI without that permission. It
/// also avoids collecting a list of nearby network names, which is better for
/// privacy. That is why Weakup only performs directed scans.
public struct CoreWLANWiFiScanner: WiFiScanning {
    public init() {}

    public func scanConfiguredNetworks(ssids: [String]) throws -> [String: Int] {
        let uniqueSSIDs = Array(Set(ssids.filter { !$0.isEmpty }))
        guard !uniqueSSIDs.isEmpty else { return [:] }

        guard let interface = Self.activeInterface() else {
            throw WiFiScanError.wifiUnavailable
        }

        var result: [String: Int] = [:]
        for ssid in uniqueSSIDs {
            guard let ssidData = ssid.data(using: .utf8) else { continue }
            do {
                let networks = try interface.scanForNetworks(withSSID: ssidData, includeHidden: true)
                if let strongest = networks.map(\.rssiValue).max() {
                    result[ssid] = strongest
                }
            } catch {
                throw WiFiScanError.scanFailed(error.localizedDescription)
            }
        }
        return result
    }

    private static func activeInterface() -> CWInterface? {
        let client = CWWiFiClient.shared()
        if let interface = client.interface(), interface.powerOn() {
            return interface
        }
        return client.interfaces()?.first(where: { $0.powerOn() })
    }
}

// MARK: - networksetup Connector

/// Joins Wi-Fi networks with macOS's `networksetup` tool.
///
/// `networksetup -setairportnetwork` is the long-standing, supported way to ask
/// the system to associate. Weakup passes arguments directly (no shell) and
/// verifies the association by polling the current SSID afterwards.
///
/// A password, when provided, is passed as one argument to `networksetup` for
/// the lifetime of that short-lived process. Leave the password empty to let
/// macOS use credentials it already saved in the Keychain.
public struct NetworksetupWiFiConnector: WiFiConnecting {
    public init() {}

    public func currentSSID() -> String? {
        guard let interfaceName = Self.interfaceName() else { return nil }
        return Self.currentSSID(on: interfaceName)
    }

    public func currentAssociation() -> WiFiAssociation {
        guard let interfaceName = Self.interfaceName() else { return .unavailable }
        if let ssid = Self.currentSSID(on: interfaceName) { return .identified(ssid) }

        // networksetup reports "not associated" both on a real disconnect and
        // when macOS redacts the SSID. Only a separate link reading can tell.
        if let summary = try? Self.runIPConfig(arguments: ["getsummary", interfaceName]),
           summary.exitCode == 0,
           let active = Self.activeLinkStatus(summary.stdout) {
            return active ? .unidentified : .disconnected
        }

        // A disconnected interface may not have an IP configuration summary.
        // ifconfig's media status is available without an IP address or SSID.
        if let status = try? ProcessShellCommandExecutor().run(
            executablePath: "/sbin/ifconfig", arguments: [interfaceName]
        ), status.exitCode == 0, let active = Self.interfaceMediaStatus(status.stdout) {
            return active ? .unidentified : .disconnected
        }
        return .unavailable
    }

    private static func currentSSID(on interfaceName: String) -> String? {
        guard let result = try? Self.runNetworksetup(["-getairportnetwork", interfaceName]),
              result.exitCode == 0
        else { return nil }
        return Self.parseCurrentSSID(from: result.stdout)
    }

    public func currentSSIDHint() -> String? {
        guard let interfaceName = Self.interfaceName() else { return nil }
        if let ssid = Self.currentSSID(on: interfaceName) { return ssid }

        // macOS 15.6+ redacts the SSID; networksetup then reports "You are not
        // associated with an AirPort network." even while connected. The first
        // preferred network is only a suggestion. It is not authoritative and
        // must be confirmed by the user before it becomes a rule.
        guard let summary = try? Self.runIPConfig(arguments: ["getsummary", interfaceName]),
              summary.exitCode == 0,
              let preferred = try? Self.runNetworksetup(
                  ["-listpreferredwirelessnetworks", interfaceName]
              ),
              preferred.exitCode == 0
        else { return nil }

        return Self.suggestedCurrentSSID(
            ipconfigSummaryOutput: summary.stdout,
            preferredNetworksOutput: preferred.stdout
        )
    }

    /// Parses `networksetup -getairportnetwork` output.
    static func parseCurrentSSID(from output: String) -> String? {
        let prefix = "Current Wi-Fi Network: "
        for rawLine in output.split(whereSeparator: \.isNewline) {
            guard let range = rawLine.range(of: prefix) else { continue }
            // Do not trim the SSID: leading/trailing spaces can be part of a
            // real network name and must match the profile exactly.
            let ssid = String(rawLine[range.upperBound...])
            if ssid.isEmpty || ssid.lowercased() == "<redacted>" { return nil }
            return ssid
        }
        return nil
    }

    /// Suggests the current SSID when macOS redacts the authoritative name.
    ///
    /// The first preferred network is used only when the link is affirmatively
    /// active. This is an inference from system ordering, not a confirmed
    /// SSID; the Add Current Wi-Fi editor requires the user to confirm it.
    static func suggestedCurrentSSID(
        ipconfigSummaryOutput: String,
        preferredNetworksOutput: String
    ) -> String? {
        guard summaryIndicatesActiveLink(ipconfigSummaryOutput) else { return nil }
        return parsePreferredNetworks(from: preferredNetworksOutput).first
    }

    /// Whether `ipconfig getsummary` affirmatively reports an active link.
    static func summaryIndicatesActiveLink(_ output: String) -> Bool {
        activeLinkStatus(output) == true
    }

    /// `nil` means there is no recognized (and unambiguous) link status.
    static func activeLinkStatus(_ output: String) -> Bool? {
        parseLinkStatus(output, key: "LinkStatusActive", activeValue: "TRUE", inactiveValue: "FALSE")
    }

    static func interfaceMediaStatus(_ output: String) -> Bool? {
        parseLinkStatus(output, key: "status", activeValue: "active", inactiveValue: "inactive")
    }

    private static func parseLinkStatus(
        _ output: String, key: String, activeValue: String, inactiveValue: String
    ) -> Bool? {
        var result: Bool?
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: ":", maxSplits: 1)
            guard fields.count == 2,
                  fields[0].trimmingCharacters(in: .whitespaces) == key
            else { continue }
            let active: Bool
            switch fields[1].trimmingCharacters(in: .whitespaces) {
            case activeValue: active = true
            case inactiveValue: active = false
            default: return nil
            }
            if let result, result != active { return nil }
            result = active
        }
        return result
    }

    /// Parses `networksetup -listpreferredwirelessnetworks` output.
    ///
    /// Every network line begins with one tab inserted by networksetup. Remove
    /// only that tab: the rest is the exact SSID and may have spaces at either
    /// end, which must be preserved for matching.
    static func parsePreferredNetworks(from output: String) -> [String] {
        let lines = output.split(whereSeparator: \.isNewline)
        guard lines.count > 1 else { return [] }
        var names: [String] = []
        for line in lines.dropFirst() {
            guard line.first == "\t" else { continue }
            let name = String(line.dropFirst())
            if !name.isEmpty { names.append(name) }
        }
        return names
    }

    public func connect(ssid: String, password: String?) throws {
        guard let interfaceName = Self.interfaceName() else {
            throw WiFiConnectionError.wifiUnavailable
        }

        var arguments = ["-setairportnetwork", interfaceName, ssid]
        if let password, !password.isEmpty {
            arguments.append(password)
        }

        let result: ShellCommandResult
        let includesPassword = password?.isEmpty == false
        do {
            result = try Self.runNetworksetup(arguments)
        } catch {
            throw Self.safeCommandError(error.localizedDescription, includesPassword: includesPassword)
        }
        guard result.exitCode == 0 else {
            throw Self.safeCommandError(result.errorOrOutput, includesPassword: includesPassword)
        }

        if Self.outputIndicatesFailure(result.stdout + "\n" + result.stderr) {
            throw Self.safeCommandError(result.errorOrOutput, includesPassword: includesPassword)
        }
    }

    private static func safeCommandError(_ diagnostics: String, includesPassword: Bool) -> WiFiConnectionError {
        // Do not forward CLI diagnostics that might echo a credential argument.
        .commandFailed(includesPassword ? "macOS could not join the Wi-Fi network." : diagnostics)
    }

    /// networksetup sometimes exits 0 while printing a failure on stdout.
    static func outputIndicatesFailure(_ output: String) -> Bool {
        let lowercase = output.lowercased()
        return [
            "could not find network",
            "could not join",
            "failed to join",
            "error joining",
            "unable to join"
        ].contains(where: { lowercase.contains($0) })
    }

    private static func interfaceName() -> String? {
        let client = CWWiFiClient.shared()
        if let name = client.interface()?.interfaceName, !name.isEmpty {
            return name
        }
        return client.interfaces()?.first?.interfaceName
    }

    private static func runNetworksetup(_ arguments: [String]) throws -> ShellCommandResult {
        try ProcessShellCommandExecutor().run(
            executablePath: "/usr/sbin/networksetup",
            arguments: arguments
        )
    }

    private static func runIPConfig(arguments: [String]) throws -> ShellCommandResult {
        try ProcessShellCommandExecutor().run(
            executablePath: "/usr/sbin/ipconfig",
            arguments: arguments
        )
    }
}

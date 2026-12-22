import Foundation

/// How Weakup should react when a saved Wi-Fi network is detected.
public enum WiFiConnectionMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Join the network without asking.
    case automatic
    /// Show a notification with a Connect action.
    case notifyOnly = "notify"

    public var id: String { rawValue }
}

/// A saved Wi-Fi detection rule.
///
/// Passwords are intentionally not part of this model: they live in the macOS
/// Keychain, keyed by the profile's `id`, so they are never written to
/// UserDefaults or included in a profile export.
public struct WiFiProfile: Codable, Equatable, Hashable, Identifiable, Sendable {
    /// The supported range for the minimum signal threshold (in dBm).
    public static let minimumSignalRange = -90 ... (-30)
    /// The default minimum signal threshold (in dBm).
    public static let defaultMinimumSignalStrength = -70

    /// Stable identifier, also used as the Keychain account key.
    public var id: UUID
    /// A user-facing name such as "Home Wi-Fi" or "公司 Wi-Fi".
    public var label: String
    /// The exact network name (SSID).
    public var ssid: String
    /// The weakest acceptable signal, in dBm. Higher (less negative) is stronger.
    public var minimumSignalStrength: Int
    /// Whether to connect automatically or just notify.
    public var mode: WiFiConnectionMode
    /// Whether this network is a mobile hotspot rather than a fixed network.
    ///
    /// Switching only happens between a mobile hotspot and a fixed network.
    /// Everything that is not marked as mobile is treated as fixed, including
    /// a connected network that has no profile.
    public var isMobile: Bool
    /// Whether this rule is evaluated.
    public var isEnabled: Bool

    public init(
        id: UUID = UUID(),
        label: String,
        ssid: String,
        minimumSignalStrength: Int = WiFiProfile.defaultMinimumSignalStrength,
        mode: WiFiConnectionMode = .automatic,
        isMobile: Bool = false,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.label = label
        self.ssid = ssid
        self.minimumSignalStrength = minimumSignalStrength
        self.mode = mode
        self.isMobile = isMobile
        self.isEnabled = isEnabled
    }

    private enum CodingKeys: String, CodingKey {
        case id, label, ssid, minimumSignalStrength, mode, isMobile, isEnabled
    }

    /// Decodes a profile, defaulting `isMobile` to `false` for profiles saved
    /// before the mobile/fixed distinction existed.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        label = try container.decode(String.self, forKey: .label)
        ssid = try container.decode(String.self, forKey: .ssid)
        minimumSignalStrength = try container.decode(Int.self, forKey: .minimumSignalStrength)
        mode = try container.decode(WiFiConnectionMode.self, forKey: .mode)
        isMobile = try container.decodeIfPresent(Bool.self, forKey: .isMobile) ?? false
        isEnabled = try container.decode(Bool.self, forKey: .isEnabled)
    }

    /// Whether the profile names a network.
    public var isValid: Bool {
        !ssid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Returns a copy with a trimmed label and a clamped signal threshold.
    ///
    /// The SSID is deliberately not trimmed: a real SSID may contain leading or
    /// trailing spaces, and the user must be able to match it exactly.
    public func normalized() -> WiFiProfile {
        var copy = self
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.label = trimmedLabel.isEmpty ? ssid : trimmedLabel
        copy.minimumSignalStrength = min(
            max(copy.minimumSignalStrength, Self.minimumSignalRange.lowerBound),
            Self.minimumSignalRange.upperBound
        )
        return copy
    }
}

/// Errors raised while editing profiles.
public enum WiFiProfileError: Error, Equatable, Sendable, LocalizedError {
    case emptySSID
    case profileNotFound
    case duplicateSSID

    public var errorDescription: String? {
        switch self {
        case .emptySSID:
            return "Enter the Wi-Fi network name."
        case .profileNotFound:
            return "The Wi-Fi profile no longer exists."
        case .duplicateSSID:
            return "This Wi-Fi network is already configured. Edit its existing rule instead."
        }
    }
}

/// Describes what to do with a saved password when a profile is edited.
public enum WiFiPasswordUpdate: Equatable, Sendable {
    /// Keep the existing Keychain item (or add none for a new profile).
    case keep
    /// Store a new password. An empty string removes the saved password.
    case set(String)
    /// Delete any saved password.
    case remove
}

/// A network that satisfied a profile's signal threshold.
public struct WiFiRuleCandidate: Equatable, Sendable {
    public let profile: WiFiProfile
    public let rssi: Int

    public init(profile: WiFiProfile, rssi: Int) {
        self.profile = profile
        self.rssi = rssi
    }
}

/// Pure rule evaluation, kept separate from scanning and connecting for testing.
public enum WiFiRuleEvaluator {
    /// Returns every profile whose network is in range with enough signal.
    ///
    /// The currently connected network is excluded. Candidates are ordered by
    /// strongest signal first; ties keep the order in which the profiles are
    /// listed. Disabled profiles and profiles with an empty SSID are ignored.
    public static func qualifyingCandidates(
        profiles: [WiFiProfile],
        signals: [String: Int],
        currentSSID: String?
    ) -> [WiFiRuleCandidate] {
        let connected = currentSSID?.isEmpty == true ? nil : currentSSID
        return profiles.enumerated()
            .compactMap { index, profile -> (Int, WiFiRuleCandidate)? in
                guard profile.isEnabled,
                      profile.isValid,
                      profile.ssid != connected,
                      let rssi = signals[profile.ssid],
                      rssi >= profile.minimumSignalStrength
                else { return nil }
                return (index, WiFiRuleCandidate(profile: profile, rssi: rssi))
            }
            .sorted { lhs, rhs in
                if lhs.1.rssi != rhs.1.rssi {
                    return lhs.1.rssi > rhs.1.rssi
                }
                return lhs.0 < rhs.0
            }
            .map(\.1)
    }

}

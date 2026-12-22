import Foundation
import Security

/// Errors raised while accessing the Wi-Fi password Keychain items.
public enum WiFiPasswordStoreError: Error, Equatable, Sendable, LocalizedError {
    case keychain(status: Int32, message: String)
    case invalidData

    public var errorDescription: String? {
        switch self {
        case let .keychain(status, message):
            return message.isEmpty ? "Keychain error \(status)" : message
        case .invalidData:
            return "The saved Wi-Fi password could not be decoded."
        }
    }
}

/// Stores per-profile Wi-Fi passwords in the macOS Keychain.
public protocol WiFiPasswordStoring: Sendable {
    /// Returns the saved password, or `nil` when none exists.
    func password(for profileID: UUID) throws -> String?
    /// Adds or replaces the saved password.
    func setPassword(_ password: String, for profileID: UUID) throws
    /// Deletes any saved password. Deleting a missing item is not an error.
    func removePassword(for profileID: UUID) throws
}

/// A Keychain-backed password store using generic password items.
///
/// Items use the service `com.weakup.app.wifi` and an account name derived from
/// the profile's UUID. Passwords never enter UserDefaults or logs.
public struct KeychainWiFiPasswordStore: WiFiPasswordStoring {
    public static let defaultService = "com.weakup.app.wifi"

    private let service: String

    public init(service: String = KeychainWiFiPasswordStore.defaultService) {
        self.service = service
    }

    public func password(for profileID: UUID) throws -> String? {
        var query = baseQuery(for: profileID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw Self.error(from: status)
        }
        guard let data = item as? Data, let password = String(data: data, encoding: .utf8) else {
            throw WiFiPasswordStoreError.invalidData
        }
        return password
    }

    public func setPassword(_ password: String, for profileID: UUID) throws {
        let query = baseQuery(for: profileID)
        let data = Data(password.utf8)

        let updateStatus = SecItemUpdate(
            query as CFDictionary,
            [kSecValueData as String: data] as CFDictionary
        )
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else {
            throw Self.error(from: updateStatus)
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw Self.error(from: addStatus)
        }
    }

    public func removePassword(for profileID: UUID) throws {
        let status = SecItemDelete(baseQuery(for: profileID) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw Self.error(from: status)
        }
    }

    private func baseQuery(for profileID: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "profile.\(profileID.uuidString)"
        ]
    }

    private static func error(from status: OSStatus) -> WiFiPasswordStoreError {
        let message = SecCopyErrorMessageString(status, nil) as String? ?? ""
        return .keychain(status: status, message: message)
    }
}

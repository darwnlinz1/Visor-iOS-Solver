// OpenVision - SettingsSecrets.swift
// API keys and tokens from AppSettings, kept in the Keychain instead of settings.json.
//
// AppSettings still holds them in memory, so the views and services read and write them as before.
// Only persistence changes: SettingsManager writes them here and saves settings.json with those
// fields blank. A settings.json from an older build still has them in plain text; loading it
// moves them here and the next save blanks them in the file.

import Foundation
import Security

enum SettingsSecrets {

    /// Every secret field, by its Keychain account.
    /// (Accounts of removed backends are simply no longer read; their Keychain items are harmless.)
    static let fields: [(account: String, keyPath: WritableKeyPath<AppSettings, String>)] = [
        ("geminiAPIKey", \.geminiAPIKey),
    ]

    /// What the Keychain said about one account: a value, nothing stored, or no answer (it can't
    /// be read before the phone's first unlock).
    enum Stored: Equatable, Sendable {
        case value(String)
        case none
        case unreadable
    }

    /// The settings to use after loading: a value still in the file (an older build's) wins, since
    /// it's what the user last set; otherwise the Keychain's. Also returns the accounts that
    /// couldn't be read, which mustn't be overwritten or deleted until they can.
    static func merge(file: AppSettings, keychain: [String: Stored]) -> (settings: AppSettings, unreadable: Set<String>) {
        var settings = file
        var unreadable: Set<String> = []
        for (account, keyPath) in fields where file[keyPath: keyPath].isEmpty {
            switch keychain[account] ?? .none {
            case .value(let value): settings[keyPath: keyPath] = value
            case .none: break
            case .unreadable: unreadable.insert(account)
            }
        }
        return (settings, unreadable)
    }

    /// The settings as written to settings.json: secrets blank, except any whose Keychain write
    /// failed, which stay in the file rather than be lost.
    static func forFile(_ settings: AppSettings, keepInFile: Set<String>) -> AppSettings {
        var stripped = settings
        for (account, keyPath) in fields where !keepInFile.contains(account) {
            stripped[keyPath: keyPath] = ""
        }
        return stripped
    }

    // MARK: - Fallback File Protection

    /// Write options applied whenever settings or Keychain-fallback files are persisted to disk,
    /// matching the Keychain's `AfterFirstUnlock` protection class.
    static let fallbackFileWriteOptions: Data.WritingOptions = [
        .atomic,
        .completeFileProtectionUntilFirstUserAuthentication,
    ]

    /// Writes `data` atomically with `FileProtectionType.completeUntilFirstUserAuthentication`.
    static func writeProtectedFile(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: fallbackFileWriteOptions)
        applyFileProtection(to: url)
    }

    /// Explicitly enforces `FileProtectionType.completeUntilFirstUserAuthentication` on `url`.
    static func applyFileProtection(to url: URL) {
        do {
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: url.path
            )
        } catch {
            AppLog.warning(.settings, "Failed to apply file protection to \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    // MARK: - Keychain

    /// Constant Keychain service decoupled from `CFBundleIdentifier` so sideload re-signing with a
    /// different bundle ID does not orphan saved API keys.
    static let service = "com.openvision.secrets"

    /// Legacy Keychain service names checked as read-fallback when migrating from older OpenVision
    /// or Reybain builds.
    static let legacyServices: [String] = {
        var candidates: [String] = []
        func appendUnique(_ candidate: String) {
            if !candidate.isEmpty && candidate != service && !candidates.contains(candidate) {
                candidates.append(candidate)
            }
        }
        appendUnique("com.reybain.secrets")
        appendUnique((Bundle.main.bundleIdentifier ?? "openvision") + ".settings")
        for legacy in [
            "com.openvision.app.settings",
            "com.openvision.settings",
            "com.yourcompany.openvision.settings",
            "openvision.settings",
        ] {
            appendUnique(legacy)
        }
        return candidates
    }()

    private static func baseQuery(_ account: String, serviceName: String = service) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: serviceName,
         kSecAttrAccount as String: account]
    }

    private static func readFromService(_ account: String, serviceName: String) -> Stored {
        var query = baseQuery(account, serviceName: serviceName)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else { return .none }
            return value.isEmpty ? .none : .value(value)
        case errSecItemNotFound:
            return .none
        default:
            AppLog.warning(.settings, "Keychain read for \(account) failed (status: \(status))")
            return .unreadable
        }
    }

    static func read(_ account: String) -> Stored {
        let primary = readFromService(account, serviceName: service)
        if primary != .none {
            return primary
        }
        // Preserve `.unreadable` if any legacy service cannot be read (e.g. before first unlock)
        // so callers never mistake a locked legacy secret for an empty/missing key.
        var sawUnreadable = false
        for legacyService in legacyServices {
            switch readFromService(account, serviceName: legacyService) {
            case .value(let value):
                // Best-effort migrate into the constant primary service so future bundle-ID
                // changes never lose the key.
                _ = write(value, account: account)
                return .value(value)
            case .unreadable:
                sawUnreadable = true
            case .none:
                continue
            }
        }
        return sawUnreadable ? .unreadable : .none
    }

    /// Store `value`, or delete the item when it's empty. Returns whether the Keychain took it.
    @discardableResult
    static func write(_ value: String, account: String) -> Bool {
        if value.isEmpty {
            let status = SecItemDelete(baseQuery(account) as CFDictionary)
            var allCleared = (status == errSecSuccess || status == errSecItemNotFound)
            for legacyService in legacyServices {
                let legacyStatus = SecItemDelete(baseQuery(account, serviceName: legacyService) as CFDictionary)
                if legacyStatus != errSecSuccess && legacyStatus != errSecItemNotFound {
                    allCleared = false
                }
            }
            if !allCleared {
                AppLog.warning(.settings, "Keychain delete incomplete for \(account)")
            }
            return allCleared
        }
        // Accessible after first unlock, so replies still work in a pocket. Not "this device only"
        // (unlike the sign-in tokens): pasted API keys travel with an encrypted backup or Quick
        // Start to a new phone, as they did when they lived in settings.json.
        let attributes: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        var status = SecItemUpdate(baseQuery(account) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(baseQuery(account).merging(attributes) { $1 } as CFDictionary, nil)
        }
        if status != errSecSuccess {
            AppLog.error(.settings, "Keychain save failed for \(account) (status: \(status))")
        }
        return status == errSecSuccess
    }
}

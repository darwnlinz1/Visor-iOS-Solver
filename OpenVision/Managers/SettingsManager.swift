// OpenVision - SettingsManager.swift
// Singleton manager for settings persistence with debounced auto-save.
// API keys and tokens are saved to the Keychain (SettingsSecrets), not settings.json.

import Foundation
import Combine
import UIKit

@MainActor
final class SettingsManager: ObservableObject {
    // MARK: - Singleton

    static let shared = SettingsManager()

    // MARK: - Published Properties

    @Published var settings: AppSettings {
        didSet {
            if settings != oldValue {
                AppLog.setVerboseLogging(settings.verboseLogging)
                scheduleSave()
            }
        }
    }

    // MARK: - Private Properties

    private let settingsURL: URL
    private var saveTask: Task<Void, Never>?
    private let debounceInterval: TimeInterval = 0.5

    private var storedSecrets: [String: String] = [:]
    private var unreadableSecrets: Set<String> = []
    private var secretsKeptInFile: Set<String> = []
    private var secretsToClear: Set<String> = []
    private var pendingDeletions = Set(UserDefaults.standard.stringArray(forKey: SettingsManager.pendingDeletionsKey) ?? []) {
        didSet { UserDefaults.standard.set(Array(pendingDeletions), forKey: Self.pendingDeletionsKey) }
    }
    private static let pendingDeletionsKey = "SettingsSecrets.pendingDeletions"

    // MARK: - Callbacks

    var onSettingsChanged: ((AppSettings) -> Void)?

    // MARK: - Initialization

    private init() {
        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        settingsURL = documentsURL.appendingPathComponent("settings.json")

        let fileSettings = Self.loadSettings(from: settingsURL)
        for account in pendingDeletions where SettingsSecrets.write("", account: account) {
            pendingDeletions.remove(account)
        }
        var keychain: [String: SettingsSecrets.Stored] = [:]
        for (account, _) in SettingsSecrets.fields {
            keychain[account] = pendingDeletions.contains(account) ? .none : SettingsSecrets.read(account)
        }
        let merged = SettingsSecrets.merge(file: fileSettings, keychain: keychain)
        settings = merged.settings
        unreadableSecrets = merged.unreadable
        AppLog.setVerboseLogging(settings.verboseLogging)
        for (account, stored) in keychain { if case .value(let value) = stored { storedSecrets[account] = value } }

        AppLog.info(.settings, "Initialized settings from: \(settingsURL.lastPathComponent)")

        if SettingsSecrets.fields.contains(where: { !fileSettings[keyPath: $0.keyPath].isEmpty }) {
            AppLog.info(.settings, "Moving API keys from settings.json to the Keychain")
            saveNow()
        }

        let center = NotificationCenter.default
        for name in [UIApplication.protectedDataDidBecomeAvailableNotification, UIApplication.didBecomeActiveNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reloadUnreadableSecrets() }
            }
        }
    }

    func reloadUnreadableSecrets() {
        guard !unreadableSecrets.isEmpty else { return }
        var resetWhileLocked = false
        for (account, keyPath) in SettingsSecrets.fields where unreadableSecrets.contains(account) {
            switch SettingsSecrets.read(account) {
            case .unreadable:
                continue
            case .value(let stored):
                storedSecrets[account] = stored
                if secretsToClear.contains(account) {
                    resetWhileLocked = true
                } else if settings[keyPath: keyPath].isEmpty {
                    settings[keyPath: keyPath] = stored
                }
            case .none:
                break
            }
            unreadableSecrets.remove(account)
            secretsToClear.remove(account)
        }
        AppLog.info(.settings, "Reloaded Keychain secrets; \(unreadableSecrets.count) still unreadable")
        if resetWhileLocked { scheduleSave() }
    }

    // MARK: - Public Methods

    func saveNow() {
        let hadPending = saveTask != nil
        saveTask?.cancel()
        saveTask = nil
        performSave()
        if hadPending {
            onSettingsChanged?(settings)
        }
    }

    func resetToDefaults() {
        secretsToClear = unreadableSecrets
        let hadPendingBeforeReset = saveTask != nil
        settings = AppSettings()
        let hadPendingAfterReset = saveTask != nil
        saveNow()
        if !hadPendingBeforeReset && !hadPendingAfterReset {
            onSettingsChanged?(settings)
        }
    }

    // MARK: - Memory Management

    func setMemory(key: String, value: String) {
        settings.memories[key] = value
    }

    func deleteMemory(key: String) {
        settings.memories.removeValue(forKey: key)
    }

    func renameMemory(oldKey: String, newKey: String) {
        guard let value = settings.memories[oldKey] else { return }
        settings.memories.removeValue(forKey: oldKey)
        settings.memories[newKey] = value
    }

    // MARK: - Private Methods

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            let seconds = self?.debounceInterval ?? 0.5
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.performSave()
            self?.onSettingsChanged?(self?.settings ?? AppSettings())
        }
    }

    private func performSave() {
        saveSecrets()
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let pending = unreadableSecrets.filter { account in
                SettingsSecrets.fields.contains { $0.account == account && !settings[keyPath: $0.keyPath].isEmpty }
            }
            let keepInFile = secretsKeptInFile.union(pending)
            let data = try encoder.encode(SettingsSecrets.forFile(settings, keepInFile: keepInFile))
            try SettingsSecrets.writeProtectedFile(data, to: settingsURL)
            AppLog.debug(.settings, "Settings saved")
        } catch {
            AppLog.error(.settings, "Error saving settings: \(error.localizedDescription)")
        }
    }

    private func saveSecrets() {
        reloadUnreadableSecrets()
        for (account, keyPath) in SettingsSecrets.fields where !unreadableSecrets.contains(account) {
            let value = settings[keyPath: keyPath]
            let retryDelete = value.isEmpty && pendingDeletions.contains(account)
            guard storedSecrets[account, default: ""] != value || retryDelete else {
                secretsKeptInFile.remove(account)
                continue
            }
            if SettingsSecrets.write(value, account: account) {
                storedSecrets[account] = value
                secretsKeptInFile.remove(account)
                if pendingDeletions.contains(account) { pendingDeletions.remove(account) }
            } else if value.isEmpty {
                pendingDeletions.insert(account)
            } else {
                secretsKeptInFile.insert(account)
            }
        }
    }

    private static func loadSettings(from url: URL) -> AppSettings {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else {
            AppLog.info(.settings, "No settings file, using defaults")
            return createDefaultSettings()
        }

        if let settings = try? JSONDecoder().decode(AppSettings.self, from: data) {
            AppLog.info(.settings, "Loaded settings from file")
            return settings
        }

        let defaults = createDefaultSettings()
        if let defaultsData = try? JSONEncoder().encode(defaults),
           var merged = (try? JSONSerialization.jsonObject(with: defaultsData)) as? [String: Any],
           let onDisk = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            for (key, value) in onDisk { merged[key] = value }
            if let mergedData = try? JSONSerialization.data(withJSONObject: merged),
               let settings = try? JSONDecoder().decode(AppSettings.self, from: mergedData) {
                AppLog.info(.settings, "Loaded settings via lenient merge (older file, missing fields filled)")
                return settings
            }
        }

        let backupURL = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".bak")
        do {
            try SettingsSecrets.writeProtectedFile(data, to: backupURL)
            AppLog.warning(.settings, "Could not decode settings even leniently — backed up corrupt file to \(backupURL.lastPathComponent) and using defaults")
        } catch {
            AppLog.warning(.settings, "Could not decode settings even leniently (backup to \(backupURL.lastPathComponent) failed: \(error.localizedDescription)) — using defaults")
        }
        return defaults
    }

    private static func createDefaultSettings() -> AppSettings {
        var settings = AppSettings()
        if !Config.defaultGeminiAPIKey.isEmpty {
            settings.geminiAPIKey = Config.defaultGeminiAPIKey
        }
        return settings
    }
}

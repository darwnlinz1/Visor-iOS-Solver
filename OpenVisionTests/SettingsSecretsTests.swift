// OpenVision - SettingsSecretsTests.swift
// The Gemini API key lives in the Keychain, never in settings.json — and is not lost on the way.

import XCTest
@testable import OpenVision

final class SettingsSecretsTests: XCTestCase {

    func testTheGeminiKeyIsTheSecretField() {
        let accounts = SettingsSecrets.fields.map(\.account)
        XCTAssertEqual(Set(accounts).count, accounts.count, "one Keychain account per field")
        XCTAssertEqual(accounts, ["geminiAPIKey"])
    }

    func testFileIsWrittenWithoutTheKey() throws {
        var settings = AppSettings()
        settings.geminiAPIKey = "AQ.secret-key"
        settings.wakeWord = "Ok Vision test"
        let json = String(decoding: try JSONEncoder().encode(SettingsSecrets.forFile(settings, keepInFile: [])), as: UTF8.self)
        XCTAssertFalse(json.contains("AQ.secret-key"))
        XCTAssertTrue(json.contains("Ok Vision test"), "other settings stay in the file")
    }

    func testAFailedKeychainWriteKeepsTheKeyInTheFile() {
        var settings = AppSettings()
        settings.geminiAPIKey = "AQ.secret-key"
        let file = SettingsSecrets.forFile(settings, keepInFile: ["geminiAPIKey"])
        XCTAssertEqual(file.geminiAPIKey, "AQ.secret-key")
    }

    func testLoadingTakesTheKeyFromTheKeychain() {
        let merged = SettingsSecrets.merge(file: AppSettings(), keychain: ["geminiAPIKey": .value("from-keychain")])
        XCTAssertEqual(merged.settings.geminiAPIKey, "from-keychain")
        XCTAssertTrue(merged.unreadable.isEmpty)
    }

    func testAnOlderFilesKeyWinsSoItCanBeMoved() {
        var file = AppSettings()
        file.geminiAPIKey = "from-old-file"
        let merged = SettingsSecrets.merge(file: file, keychain: ["geminiAPIKey": .value("stale")])
        XCTAssertEqual(merged.settings.geminiAPIKey, "from-old-file")
    }

    func testAnUnreadableKeychainIsRememberedNotTreatedAsEmpty() {
        let merged = SettingsSecrets.merge(file: AppSettings(), keychain: ["geminiAPIKey": .unreadable])
        XCTAssertEqual(merged.settings.geminiAPIKey, "")
        XCTAssertEqual(merged.unreadable, ["geminiAPIKey"], "so a save can't delete the stored key")
    }

    /// A settings.json from before the clean-up (or with unknown future enum strings, N18) still loads safely.
    func testOlderSettingsFilesStillDecode() throws {
        let old = #"{"aiBackend":"local_gemma","ttsEngine":"kokoro","telemetryURL":"http://x","wakeWord":"Hey Vision","showTranscripts":false,"usageMode":"future_mode_v99","shortPressAction":"future_action_v99","statusCueMode":"unknown_mode","photoUploadProfile":"unknown_profile"}"#
        let defaults = try JSONSerialization.jsonObject(with: JSONEncoder().encode(AppSettings())) as? [String: Any] ?? [:]
        let onDisk = try JSONSerialization.jsonObject(with: Data(old.utf8)) as? [String: Any] ?? [:]
        let merged = defaults.merging(onDisk) { _, disk in disk }
        let settings = try JSONDecoder().decode(AppSettings.self, from: JSONSerialization.data(withJSONObject: merged))
        XCTAssertEqual(settings.wakeWord, "Hey Vision")
        XCTAssertFalse(settings.showTranscripts)
        XCTAssertEqual(settings.usageMode, .study, "unknown enum value falls back safely (N18)")
        XCTAssertEqual(settings.shortPressAction, .capture, "unknown button action falls back safely (N18)")
        XCTAssertEqual(settings.resolvedStatusCueMode, .full)
        XCTAssertEqual(settings.resolvedUploadProfile, .fastDocument)
        XCTAssertFalse(settings.fullResolutionPhotos, "v3 defaults to fast stream still")
        XCTAssertTrue(settings.buttonFirstA2DPMode)
        XCTAssertTrue(settings.glassesOnlyPlayback)
        XCTAssertTrue(settings.keepSessionAliveInBackground)
        XCTAssertTrue(settings.perPhotoCleanContext)
    }

    func testKeychainRoundTrip() {
        // A test-only account, so the app's real keys on the device are never touched.
        let account = "test-\(UUID().uuidString)"
        defer { SettingsSecrets.write("", account: account) }
        XCTAssertEqual(SettingsSecrets.read(account), .none)
        XCTAssertTrue(SettingsSecrets.write("first", account: account))
        XCTAssertEqual(SettingsSecrets.read(account), .value("first"))
        XCTAssertTrue(SettingsSecrets.write("second", account: account))
        XCTAssertEqual(SettingsSecrets.read(account), .value("second"))
        XCTAssertTrue(SettingsSecrets.write("", account: account), "clearing a key deletes it")
        XCTAssertEqual(SettingsSecrets.read(account), .none)
    }

    func testKeychainServiceIsConstantWithLegacyMigrationFallbacks() {
        XCTAssertEqual(SettingsSecrets.service, "com.openvision.secrets")
        XCTAssertTrue(SettingsSecrets.legacyServices.contains("com.reybain.secrets"))
        let bundleService = (Bundle.main.bundleIdentifier ?? "openvision") + ".settings"
        XCTAssertTrue(SettingsSecrets.legacyServices.contains(bundleService))
        XCTAssertFalse(SettingsSecrets.legacyServices.contains(SettingsSecrets.service))
        XCTAssertTrue(
            SettingsSecrets.fallbackFileWriteOptions.contains(.completeFileProtectionUntilFirstUserAuthentication)
        )
    }
}

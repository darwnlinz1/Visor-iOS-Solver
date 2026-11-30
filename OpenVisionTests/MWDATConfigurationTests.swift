// OpenVision - MWDATConfigurationTests.swift
// Verifies redacted MWDAT Info.plist configuration validation and callback URL routing.

import XCTest
@testable import OpenVision

final class MWDATConfigurationTests: XCTestCase {

    private func validDeveloperInfo() -> [String: Any] {
        [
            "CFBundleIdentifier": "com.example.openvision",
            "CFBundleURLTypes": [
                ["CFBundleURLName": "com.example.openvision", "CFBundleURLSchemes": ["openvision"]]
            ],
            "LSApplicationQueriesSchemes": ["fb-viewapp"],
            "UIBackgroundModes": ["audio", "bluetooth-central", "external-accessory"],
            "UISupportedExternalAccessoryProtocols": ["com.meta.ar.wearable"],
            "MWDAT": [
                "MetaAppID": "0",
                "ClientToken": "",
                "TeamID": "",
                "AppLinkURLScheme": "openvision://"
            ]
        ]
    }

    func testDeveloperModeConfigPassesWithZeroBlockingIssues() {
        let report = MWDATConfigurationValidator.inspect(infoDictionary: validDeveloperInfo())
        XCTAssertEqual(report.mode, .developer)
        XCTAssertFalse(report.hasBlockingIssues, "issues: \(report.issues)")
        XCTAssertTrue(report.hasBluetoothClassic)
        XCTAssertTrue(report.hasMetaAIQueryScheme)
    }

    func testPlaceholdersAreFlaggedAsBlockingIssues() {
        var info = validDeveloperInfo()
        info["MWDAT"] = [
            "MetaAppID": "YOUR_META_APP_ID",
            "ClientToken": "AR|YOUR_META_APP_ID|YOUR_CLIENT_TOKEN",
            "TeamID": "YOUR_TEAM_ID",
            "AppLinkURLScheme": "openvision://"
        ]
        let report = MWDATConfigurationValidator.inspect(infoDictionary: info)
        XCTAssertEqual(report.mode, .invalidPlaceholder)
        XCTAssertTrue(report.hasBlockingIssues)
        XCTAssertFalse(report.logSummary.contains("YOUR_CLIENT_TOKEN"))
    }

    func testProductionConfigValidatesFormatAndRedactsSecrets() {
        var info = validDeveloperInfo()
        info["MWDAT"] = [
            "MetaAppID": "1234567890",
            "ClientToken": "AR|1234567890|superSecretTokenValue",
            "TeamID": "ABCDE12345",
            "AppLinkURLScheme": "openvision://"
        ]
        let report = MWDATConfigurationValidator.inspect(infoDictionary: info)
        XCTAssertEqual(report.mode, .production)
        XCTAssertFalse(report.hasBlockingIssues, "issues: \(report.issues)")
        XCTAssertFalse(report.logSummary.contains("superSecretTokenValue"))
        XCTAssertFalse(report.logSummary.contains("ABCDE12345"))
    }

    func testCallbackURLForwardingAndRedactedSummary() throws {
        let callback = try XCTUnwrap(URL(string: "openvision://auth?metaWearablesAction=register&token=secret123"))
        XCTAssertTrue(MWDATConfigurationValidator.isMetaWearablesCallbackURL(callback))
        XCTAssertTrue(MWDATConfigurationValidator.shouldForwardToWearablesSDK(callback, registeredSchemes: ["openvision"]))

        let summary = MWDATConfigurationValidator.redactedURLSummary(callback)
        XCTAssertTrue(summary.contains("scheme=openvision"))
        XCTAssertTrue(summary.contains("hasMetaWearablesAction=true"))
        XCTAssertFalse(summary.contains("secret123"), "query values must never leak into logs")
    }
}

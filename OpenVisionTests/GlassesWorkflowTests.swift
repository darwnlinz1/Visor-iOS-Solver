// OpenVision - GlassesWorkflowTests.swift
// Unit tests for GlassesReconnectPolicy (including background-safe reconnect),
// GlassesDeviceHealth thermal/battery downgrade, button routing, deduplication, and AudioRouteClassifier.

import XCTest
import AVFoundation
@testable import OpenVision

final class GlassesWorkflowTests: XCTestCase {

    func testReconnectPolicySupportsBackgroundReconnectOnlyWhenKeepAliveAuthorized() {
        var policy = GlassesReconnectPolicy()
        XCTAssertFalse(policy.canAttemptReconnect(
            wantsLink: true, isSDKAvailable: true, isRegistered: true,
            hasConnectedDevice: true, permissionDenied: false,
            isAppInBackground: true, allowBackgroundReconnect: false
        ))
        XCTAssertTrue(policy.canAttemptReconnect(
            wantsLink: true, isSDKAvailable: true, isRegistered: true,
            hasConnectedDevice: true, permissionDenied: false,
            isAppInBackground: true, allowBackgroundReconnect: true
        ))
        XCTAssertEqual(policy.nextDelaySeconds(), 2)
        XCTAssertEqual(policy.nextDelaySeconds(), 4)
        XCTAssertEqual(policy.nextDelaySeconds(), 8)
        policy.reset()
        XCTAssertEqual(policy.nextDelaySeconds(), 2)
    }

    func testDeviceHealthTriggersFastCaptureWhenHotOrLowBattery() {
        var health = GlassesDeviceHealth(batteryPercent: 80, isCharging: false, thermal: .nominal)
        XCTAssertFalse(health.shouldPreferFastCapture)

        health.thermal = .severe
        XCTAssertTrue(health.shouldPreferFastCapture)

        health.thermal = .light
        health.batteryPercent = 12
        XCTAssertTrue(health.shouldPreferFastCapture)

        health.isCharging = true
        XCTAssertFalse(health.shouldPreferFastCapture)
    }

    func testInputDeduplicatorDropsSameTimestampOnly() {
        var dedup = GlassesInputDeduplicator()
        XCTAssertTrue(dedup.shouldAccept(channel: "capture-btn", timestampMs: 1000))
        XCTAssertFalse(dedup.shouldAccept(channel: "capture-btn", timestampMs: 1000))
        XCTAssertTrue(dedup.shouldAccept(channel: "capture-btn", timestampMs: 1001))
        XCTAssertTrue(dedup.shouldAccept(channel: "capture-btn", timestampMs: 0))
    }

    func testWorkflowPolicyFollowsStudyAndGeneralPresetsAndCustomOverride() {
        var settings = AppSettings()
        settings.usageMode = .study
        settings.useCustomButtonMapping = false
        XCTAssertEqual(GlassesWorkflowPolicy.action(for: .shortPress, settings: settings), .captureAndSolve)
        XCTAssertEqual(GlassesWorkflowPolicy.action(for: .doublePress, settings: settings), .repeatAnswer)

        settings.usageMode = .general
        XCTAssertEqual(GlassesWorkflowPolicy.action(for: .shortPress, settings: settings), .captureAndListen)

        settings.useCustomButtonMapping = true
        settings.shortPressAction = .capture
        XCTAssertEqual(GlassesWorkflowPolicy.action(for: .shortPress, settings: settings), .capture)
    }

    func testAudioRouteClassifierDistinguishesGlassesA2DPAndHFPFromPhoneSpeaker() {
        let a2dp = AudioRouteClassifier.classify(outputs: [
            .init(portName: "Ray-Ban Meta 01AB", portType: .bluetoothA2DP)
        ])
        XCTAssertEqual(a2dp, .glassesBluetooth(portName: "Ray-Ban Meta 01AB", isA2DP: true))
        XCTAssertTrue(a2dp.isGlasses)
        XCTAssertTrue(a2dp.isBluetooth)

        let hfp = AudioRouteClassifier.classify(outputs: [
            .init(portName: "RB Meta Gen 2", portType: .bluetoothHFP)
        ])
        XCTAssertEqual(hfp, .glassesBluetooth(portName: "RB Meta Gen 2", isA2DP: false))
        XCTAssertTrue(hfp.isGlasses)

        let phone = AudioRouteClassifier.classify(outputs: [
            .init(portName: "Speaker", portType: .builtInSpeaker)
        ])
        XCTAssertEqual(phone, .phoneSpeaker)
        XCTAssertFalse(phone.isBluetooth)

        let earpiece = AudioRouteClassifier.classify(outputs: [
            .init(portName: "Receiver", portType: .builtInReceiver)
        ])
        XCTAssertEqual(earpiece, .phoneEarpiece)
        XCTAssertFalse(earpiece.isBluetooth)
    }
}

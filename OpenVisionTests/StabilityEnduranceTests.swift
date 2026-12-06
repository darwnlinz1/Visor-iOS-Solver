// OpenVision - StabilityEnduranceTests.swift
// Verifies the core OpenVision v3.0 reliability guarantees that eliminate the 30-turn silence failure:
// 1. Self-healing TTSService rebuilds AVSpeechSynthesizer and RETRIES the stalled utterance on didStart timeout.
// 2. Low-priority status cues NEVER call stop() or preempt an active answer.
// 3. 60-turn ConversationManager stress test stores photos externally in HistoryPhotos/, keeps
//    conversations.json compact, keeps MainActor fast, and backs up corrupt JSON to .bak.

import XCTest
import AVFoundation
@testable import OpenVision

@MainActor
private final class MockSpeechDriver: SpeechBackendDriver {
    weak var delegate: AVSpeechSynthesizerDelegate?
    let driverIndex: Int
    let shouldStall: Bool
    private(set) var spokenTexts: [String] = []
    private(set) var stopCount: Int = 0
    private let syntheticSynthesizer = AVSpeechSynthesizer()

    init(index: Int, shouldStall: Bool) {
        self.driverIndex = index
        self.shouldStall = shouldStall
    }

    func speak(_ utterance: AVSpeechUtterance) {
        spokenTexts.append(utterance.speechString)
        guard !shouldStall else { return } // Simulates iOS AudioQueue -66680 hang: didStart NEVER fires!
        let del = delegate
        let synth = syntheticSynthesizer
        Task { @MainActor in
            del?.speechSynthesizer?(synth, didStart: utterance)
            try? await Task.sleep(nanoseconds: 20_000_000)
            del?.speechSynthesizer?(synth, didFinish: utterance)
        }
    }

    @discardableResult func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        stopCount += 1
        return true
    }

    @discardableResult func pauseSpeaking(at boundary: AVSpeechBoundary) -> Bool { true }
    @discardableResult func continueSpeaking() -> Bool { true }
}

@MainActor
final class StabilityEnduranceTests: XCTestCase {

    func testSelfHealingTTSRebuildsSynthesizerAndReplaysStalledUtterance() async throws {
        var createdDrivers: [MockSpeechDriver] = []
        let tts = TTSService(driverFactory: {
            let idx = createdDrivers.count
            // Driver 0 simulates a wedged AVSpeechSynthesizer (-66680); Driver 1 is healthy!
            let driver = MockSpeechDriver(index: idx, shouldStall: idx == 0)
            createdDrivers.append(driver)
            return driver
        }, observeSystemNotifications: false)
        tts.startWatchdogSeconds = 0.08
        tts.maxRecoveryRetries = 2

        var routeRecoveryCalls = 0
        tts.onNeedAudioRouteRecovery = {
            routeRecoveryCalls += 1
            return AudioRouteVerification(
                target: .glassesBluetooth(portName: "Ray-Ban Meta", isA2DP: true),
                isGlassesOrBluetoothOutput: true,
                activationErrorCode: nil,
                attemptsUsed: 1
            )
        }

        let finished = expectation(description: "stalled piece recovered and finished")
        tts.onUtteranceFinished = { finished.fulfill() }

        let piece = ScheduledUtterance(
            segmentID: 1, segmentIndex: 0, pieceIndex: 0,
            text: "Câu 31: Đáp án là B.",
            isMath: false, languageCode: "vi", rate: 0.5, preDelay: 0, postDelay: 0
        )
        tts.speakPiece(piece)

        await fulfillment(of: [finished], timeout: 3.0)

        XCTAssertEqual(createdDrivers.count, 2, "watchdog must rebuild a fresh AVSpeechSynthesizer driver")
        XCTAssertEqual(tts.synthesizerRebuildCount, 1)
        XCTAssertEqual(routeRecoveryCalls, 1, "watchdog must re-verify audio route before replay")
        XCTAssertEqual(createdDrivers[0].spokenTexts, ["Câu 31: Đáp án là B."])
        XCTAssertEqual(createdDrivers[1].spokenTexts, ["Câu 31: Đáp án là B."], "exact stalled utterance must be replayed on fresh driver")
        XCTAssertEqual(tts.lastDeliveryResult, .recoveredAfterRebuild(attempts: 1))
        XCTAssertFalse(tts.isSpeaking)
    }

    func testStatusCueNeverInterruptsOrPreemptsActiveAnswerLane() async throws {
        var driverRef: MockSpeechDriver?
        let tts = TTSService(driverFactory: {
            // Keep answer utterance in flight by stalling briefly (watchdog > test duration)
            let d = MockSpeechDriver(index: 0, shouldStall: true)
            driverRef = d
            return d
        }, observeSystemNotifications: false)
        tts.startWatchdogSeconds = 5.0

        let piece = ScheduledUtterance(
            segmentID: 0, segmentIndex: 0, pieceIndex: 0,
            text: "Câu 1: A.", isMath: false, languageCode: "vi", rate: 0.5, preDelay: 0, postDelay: 0
        )
        tts.speakPiece(piece)
        XCTAssertTrue(tts.isAnswerLaneActive)

        let cueAccepted = tts.speakStatusCue("Đã gửi ảnh xong, Agent đang phân tích.", replacePreviousCue: true)
        XCTAssertFalse(cueAccepted, "status cue must be rejected while answer lane is active")
        XCTAssertEqual(driverRef?.stopCount, 0, "status cue must NEVER call stopSpeaking on an active answer")
        XCTAssertEqual(driverRef?.spokenTexts, ["Câu 1: A."])
        tts.stop()
    }

    func testSixtyTurnConversationEnduranceKeepsJsonSmallAndPhotosExternal() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ov-endurance-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let manager = ConversationManager(storageDirectory: tempDir)
        let started = Date()

        for turn in 1...60 {
            // Distinct synthetic JPEG per turn (unique content bytes) so all 60 photos are saved externally.
            let base = try XCTUnwrap(BlueprintSolverTests.jpeg(width: 600 + turn * 2, height: 400 + turn))
            var unique = base
            unique.append(contentsOf: "TURN_\(turn)_UNIQUE".utf8)
            manager.addUserMessage("Câu \(turn): giải giúp mình", photoData: unique)
            let record = ReadingRecord(
                languageCode: "vi",
                answerType: .mcq,
                segments: [ReadingSegment(id: 0, kind: .mcq(turn), title: "Câu \(turn)", displayText: "Câu \(turn): A", speechText: "Câu \(turn): A.")]
            )
            manager.addAssistantMessage("Câu \(turn): A", reading: record)
        }

        let mainThreadElapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(mainThreadElapsed, 3.0, "60 turns must not freeze the MainActor")

        await manager.flushPendingSaves()

        let jsonURL = tempDir.appendingPathComponent(Constants.Storage.conversationsFileName)
        let jsonData = try Data(contentsOf: jsonURL)
        XCTAssertLessThan(jsonData.count, 300 * 1024, "conversations.json must stay compact (<300 KB) with external photo files, got \(jsonData.count) bytes")

        let externalPhotos = try FileManager.default.contentsOfDirectory(atPath: manager.photosDirectoryURL.path)
        XCTAssertEqual(externalPhotos.count, 60, "all 60 distinct photos must be stored in HistoryPhotos/")

        // Reload in a fresh manager instance and verify photos and reading records round-trip.
        let reloaded = ConversationManager(storageDirectory: tempDir)
        XCTAssertEqual(reloaded.totalMessageCount, 120)
        XCTAssertEqual(reloaded.totalPhotoCount, 60)
        let firstUser = try XCTUnwrap(reloaded.currentConversation?.messages.first)
        XCTAssertNotNil(firstUser.photoFilename)
        XCTAssertNil(firstUser.photoData, "photo bytes should not live inline in JSON")
        let loadedPhoto = await reloaded.loadPhotoData(for: firstUser)
        XCTAssertNotNil(loadedPhoto)
    }

    func testCorruptConversationsFileIsBackedUpToBakInsteadOfSilentlyWiped() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ov-bak-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent(Constants.Storage.conversationsFileName)
        try Data("{not valid json".utf8).write(to: fileURL)

        _ = ConversationManager(storageDirectory: tempDir)
        let bakURL = fileURL.appendingPathExtension("bak")
        XCTAssertTrue(FileManager.default.fileExists(atPath: bakURL.path), "corrupt file must be preserved as .bak (N11)")
    }
}

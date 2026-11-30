// OpenVision - PipelineStatusTests.swift
// Pure Foundation unit tests for real-time spoken & visual pipeline progress cues (PLAN.md §14.2 Pillar 3).

import XCTest
@testable import OpenVision

final class PipelineStatusTests: XCTestCase {

    func testAllPipelineStagesMapToOrderedPhasesAndVietnameseCues() {
        let capture = PipelineStatusPolicy.present(.capturingPhoto(highResolution: false), cueMode: .full, vietnamese: true)
        XCTAssertEqual(capture.phase, .capture)
        XCTAssertEqual(capture.spokenCue, "Đang chụp ảnh từ kính.")
        XCTAssertTrue(capture.isEssentialCue)

        let uploadStart = PipelineStatusPolicy.present(.uploadingPhoto(percent: 5, kilobytes: 280), cueMode: .full, vietnamese: true)
        XCTAssertEqual(uploadStart.phase, .upload)
        XCTAssertEqual(uploadStart.spokenCue, "Đã chụp xong, đang gửi ảnh lên AI.")
        XCTAssertTrue(uploadStart.isEssentialCue)

        let uploadHalf = PipelineStatusPolicy.present(.uploadingPhoto(percent: 55, kilobytes: 280), cueMode: .full, vietnamese: true)
        XCTAssertEqual(uploadHalf.phase, .upload)
        XCTAssertEqual(uploadHalf.spokenCue, "Đang gửi ảnh 50 phần trăm.")
        XCTAssertFalse(uploadHalf.isEssentialCue)

        let thinkingFirst = PipelineStatusPolicy.present(.agentThinking(model: "gemini-3.5-flash-lite", keyLabel: "key 1/3", hasPhoto: true, waitPulse: 0), cueMode: .full, vietnamese: true)
        XCTAssertEqual(thinkingFirst.phase, .thinking)
        XCTAssertEqual(thinkingFirst.spokenCue, "Đã gửi ảnh xong, Agent đang phân tích.")
        XCTAssertTrue(thinkingFirst.isEssentialCue)

        let thinkingHeartbeat = PipelineStatusPolicy.present(.agentThinking(model: "gemini-3.5-flash-lite", keyLabel: "key 1/3", hasPhoto: true, waitPulse: 1), cueMode: .full, vietnamese: true)
        XCTAssertEqual(thinkingHeartbeat.phase, .thinking)
        XCTAssertEqual(thinkingHeartbeat.spokenCue, "Agent vẫn đang giải, bạn đợi chút.")
        XCTAssertFalse(thinkingHeartbeat.isEssentialCue)

        let responding = PipelineStatusPolicy.present(.agentResponding(model: "gemini-3.5-flash-lite"), cueMode: .full, vietnamese: true)
        XCTAssertEqual(responding.phase, .responding)
        XCTAssertEqual(responding.spokenCue, "Agent đang phản hồi.")

        let speaking = PipelineStatusPolicy.present(.speakingAnswer(currentSegment: 2, totalSegments: 5, isRepeat: false), cueMode: .full, vietnamese: true)
        XCTAssertEqual(speaking.phase, .speaking)
        XCTAssertNil(speaking.spokenCue)
        XCTAssertEqual(speaking.progress ?? 0, 0.4, accuracy: 0.001)
    }

    func testCueModesFilterEssentialAndOffCleanly() {
        let heartbeatEssential = PipelineStatusPolicy.present(.agentThinking(model: "m", keyLabel: "k", hasPhoto: true, waitPulse: 1), cueMode: .essential, vietnamese: true)
        XCTAssertNil(heartbeatEssential.spokenCue, "essential mode suppresses non-essential periodic heartbeat")

        let retryEssential = PipelineStatusPolicy.present(.retrying(code: "429", screenReason: "Key 1 -> Key 2", spokenReason: "Đổi sang key 2."), cueMode: .essential, vietnamese: true)
        XCTAssertEqual(retryEssential.spokenCue, "Đổi sang key 2.", "essential mode keeps retry cues")

        let captureOff = PipelineStatusPolicy.present(.capturingPhoto(highResolution: false), cueMode: .off, vietnamese: true)
        XCTAssertNil(captureOff.spokenCue, "off mode never speaks status cues")
        XCTAssertFalse(captureOff.title.isEmpty, "off mode still updates visual card title")
    }

    func testShouldSpeakNeverInterruptsActiveAnswerAndDeduplicates() {
        XCTAssertFalse(
            PipelineStatusPolicy.shouldSpeak(
                cue: "Đã gửi ảnh xong.",
                isEssential: true,
                isAnswerActive: true,
                lastCueText: nil,
                secondsSinceLastCue: 10
            ),
            "status cues must NEVER speak while an answer is active"
        )

        XCTAssertFalse(
            PipelineStatusPolicy.shouldSpeak(
                cue: "Đang gửi ảnh 50 phần trăm.",
                isEssential: false,
                isAnswerActive: false,
                lastCueText: "Đang chụp ảnh từ kính.",
                secondsSinceLastCue: 0.5
            ),
            "non-essential cue respects minimum spacing throttle"
        )

        XCTAssertTrue(
            PipelineStatusPolicy.shouldSpeak(
                cue: "Key 1 bận, đổi sang key 2.",
                isEssential: true,
                isAnswerActive: false,
                lastCueText: "Đang chụp ảnh từ kính.",
                secondsSinceLastCue: 0.5
            ),
            "essential cue bypasses soft throttle when text differs"
        )

        XCTAssertFalse(
            PipelineStatusPolicy.shouldSpeak(
                cue: "Đang kết nối lại kính.",
                isEssential: true,
                isAnswerActive: false,
                lastCueText: "Đang kết nối lại kính.",
                secondsSinceLastCue: 2.0
            ),
            "duplicate cue is suppressed within duplicate window"
        )
    }

    func testEnglishPresentationsStayEnglish() {
        let stage = TurnStage.agentThinking(model: "gemini-3.5-flash-lite", keyLabel: "key 1", hasPhoto: true, waitPulse: 0)
        let pres = PipelineStatusPolicy.present(stage, cueMode: .full, vietnamese: false)
        XCTAssertEqual(pres.spokenCue, "Photo sent, agent is analyzing.")
    }
}

// OpenVision - PipelineStatusTests.swift
// Pure Foundation unit tests for real-time spoken & visual pipeline progress cues (PLAN.md §14.2, v4.0 §3E).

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

    func testV4ContinuousSpokenTelemetryStagesAndCoalesceKeys() {
        let received = PipelineStatusPolicy.present(.photoReceived(pageIndex: 1, totalPages: 1), cueMode: .full, vietnamese: true)
        XCTAssertEqual(received.spokenCue, "Đã nhận được ảnh.")
        XCTAssertEqual(received.coalesceKey, "capture")

        let page2 = PipelineStatusPolicy.present(.photoReceived(pageIndex: 2, totalPages: 2), cueMode: .full, vietnamese: true)
        XCTAssertEqual(page2.spokenCue, "Đã nhận trang 2.")

        let up25 = PipelineStatusPolicy.present(.uploadingProgress(percent: 25, kilobytes: 1200), cueMode: .full, vietnamese: true)
        let up50 = PipelineStatusPolicy.present(.uploadingProgress(percent: 50, kilobytes: 1200), cueMode: .full, vietnamese: true)
        let up75 = PipelineStatusPolicy.present(.uploadingProgress(percent: 75, kilobytes: 1200), cueMode: .full, vietnamese: true)
        let upDone = PipelineStatusPolicy.present(.uploadCompleted(kilobytes: 1200), cueMode: .full, vietnamese: true)
        XCTAssertEqual(up25.spokenCue, "Đã tải được 25 phần trăm.")
        XCTAssertEqual(up50.spokenCue, "Đã tải được 50 phần trăm.")
        XCTAssertEqual(up75.spokenCue, "Đã tải được 75 phần trăm.")
        XCTAssertEqual(upDone.spokenCue, "Đã tải ảnh xong, đang gửi cho AI.")
        XCTAssertEqual(up25.coalesceKey, "upload_progress")
        XCTAssertEqual(up50.coalesceKey, up75.coalesceKey)
        XCTAssertEqual(up75.coalesceKey, upDone.coalesceKey)

        let resume = PipelineStatusPolicy.present(.uploadInterruptedResuming(percent: 50), cueMode: .essential, vietnamese: true)
        XCTAssertEqual(resume.spokenCue, "Mạng yếu lúc tải lên, đã giữ 50 phần trăm, đang nối tiếp.")
        XCTAssertTrue(resume.isEssentialCue)

        let analyze = PipelineStatusPolicy.present(.analyzingProblem(model: "gemini-4-hydrogen", keyLabel: "key 1/2", hasPhoto: true), cueMode: .full, vietnamese: true)
        XCTAssertEqual(analyze.spokenCue, "AI đang phân tích bài toán.")
        let verify = PipelineStatusPolicy.present(.verifyingMath(model: "gemini-4-hydrogen"), cueMode: .full, vietnamese: true)
        XCTAssertEqual(verify.spokenCue, "AI đang kiểm chứng lại phép tính.")
        let pulse = PipelineStatusPolicy.present(.thinkingHeartbeat(model: "gemini-4-hydrogen", elapsedSeconds: 10), cueMode: .full, vietnamese: true)
        XCTAssertEqual(pulse.spokenCue, "AI vẫn đang giải, bạn chờ chút nhé.")

        let aiResp = PipelineStatusPolicy.present(.aiResponding(model: "gemini-4-hydrogen"), cueMode: .full, vietnamese: true)
        XCTAssertEqual(aiResp.spokenCue, "AI đang phản hồi.")
        let respStep = PipelineStatusPolicy.present(.responseProgress(percent: 50, stepLabel: "bước 1"), cueMode: .full, vietnamese: true)
        XCTAssertEqual(respStep.spokenCue, "Đã nhận xong bước 1, đang nhận tiếp.")
        let respPct = PipelineStatusPolicy.present(.responseProgress(percent: 50, stepLabel: nil), cueMode: .full, vietnamese: true)
        XCTAssertEqual(respPct.spokenCue, "Phản hồi được 50 phần trăm.")
        let respDone = PipelineStatusPolicy.present(.responseCompleted, cueMode: .full, vietnamese: true)
        XCTAssertEqual(respDone.spokenCue, "Đã nhận xong toàn bộ lời giải.")

        let handover = PipelineStatusPolicy.present(.networkHandover, cueMode: .essential, vietnamese: true)
        XCTAssertEqual(handover.spokenCue, "Mạng đang chuyển vùng, đang giữ kết nối.")
        let retry = PipelineStatusPolicy.present(.retryingAttempt(attempt: 2, reason: "503"), cueMode: .essential, vietnamese: true)
        XCTAssertEqual(retry.spokenCue, "AI đang bận, đang thử lại lần 2.")
        let keySwitch = PipelineStatusPolicy.present(.switchingKey(keyIndex: 2, totalKeys: 3), cueMode: .essential, vietnamese: true)
        XCTAssertEqual(keySwitch.spokenCue, "Đang chuyển sang khóa dự phòng.")
        let modelSwitch = PipelineStatusPolicy.present(.switchingModel(model: "gemini-3.8-flash"), cueMode: .essential, vietnamese: true)
        XCTAssertEqual(modelSwitch.spokenCue, "Đang chuyển sang model dự phòng.")
        let captive = PipelineStatusPolicy.present(.captivePortalBlocked, cueMode: .essential, vietnamese: true)
        XCTAssertEqual(captive.spokenCue, "Wi-Fi đang chặn mạng, bạn tắt Wi-Fi chuyển sang 4G.")
        let offline = PipelineStatusPolicy.present(.queuedOffline, cueMode: .essential, vietnamese: true)
        XCTAssertEqual(offline.spokenCue, "Mất kết nối mạng, bài đã được lưu và sẽ tự gửi khi có sóng.")
        let terminal = PipelineStatusPolicy.present(.terminalError(title: "Lỗi", detail: "Timeout", spoken: nil), cueMode: .essential, vietnamese: true)
        XCTAssertTrue(terminal.spokenCue?.contains("nhấn giữ nút kính để kiểm tra kết nối") ?? false)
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

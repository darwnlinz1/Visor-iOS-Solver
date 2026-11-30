// OpenVision - BlueprintSolverTests.swift
// Pure-logic layer of the Blueprint end-to-end suite (updated for OpenVision v2.1 / v3.0):
// VietMathSpeech + cleanSpokenAudio (N4), PromptV2 contract, AnswerFormat history round-trip,
// PhotoPayload fastDocument & ultraDetail profiles, SolverIntent, and wake-word stripping.

import XCTest
import UIKit
import AVFoundation
@testable import OpenVision

@MainActor
final class BlueprintSolverTests: XCTestCase {

    // MARK: - Lesson 5 / N4: VietMathSpeech runs BEFORE cleanSpokenAudio safety net

    func testCleanSpokenAudioSafetyNetRemovesMarkupWithoutDestroyingMathSemantics() {
        XCTAssertEqual(TTSService.cleanSpokenAudio("**2,5** và `code` ## Hết"), "2,5 và code Hết")
        XCTAssertEqual(TTSService.cleanSpokenAudio("-2x + 4 = 0"), "-2x + 4 = 0")
        XCTAssertEqual(TTSService.cleanSpokenAudio("2*3*4 = 24"), "2*3*4 = 24")
        XCTAssertEqual(TTSService.cleanSpokenAudio("   "), "")
        for sample in ["Tích phân $\\int_0^1 x\\,dx$ bằng một phần hai.", "Đáp án $\\boxed{B}$", "\\[ x = 2 \\]"] {
            let cleaned = TTSService.cleanSpokenAudio(sample)
            XCTAssertFalse(cleaned.contains("$") || cleaned.contains("\\") || cleaned.contains("{"), cleaned)
        }
    }

    func testSpokenPiecesFixesN4LaTeXAndMathRegressions() {
        let p1 = TTSService.spokenPieces(for: #"Ta có $\frac{1}{2}$ cộng $\sqrt{4}$ bằng **2,5**."#, vietnamese: true).map(\.text)
        XCTAssertTrue(p1.joined(separator: " ").contains("một phần hai"), "\(p1)")
        XCTAssertTrue(p1.joined(separator: " ").contains("căn 4"), "\(p1)")
        XCTAssertTrue(p1.joined(separator: " ").contains("2 phẩy 5"), "\(p1)")

        let sqrtX = TTSService.spokenPieces(for: #"$\sqrt{x}$"#, vietnamese: true).map(\.text).joined(separator: " ")
        XCTAssertEqual(sqrtX, "căn ích")

        let le = TTSService.spokenPieces(for: #"$x \le 2$"#, vietnamese: true).map(\.text).joined(separator: " ")
        XCTAssertEqual(le, "ích nhỏ hơn hoặc bằng 2")

        let leadingMinus = TTSService.spokenPieces(for: "-2x + 4 = 0", vietnamese: true).map(\.text).joined(separator: " ")
        XCTAssertEqual(leadingMinus, "âm 2 ích cộng 4 bằng 0")

        let mult = TTSService.spokenPieces(for: "2*3*4 = 24", vietnamese: true).map(\.text).joined(separator: " ")
        XCTAssertEqual(mult, "2 nhân 3 nhân 4 bằng 24")

        let boxed = TTSService.spokenPieces(for: #"Đáp án $\boxed{B}$"#, vietnamese: true).map(\.text).joined(separator: " ")
        XCTAssertEqual(boxed, "Đáp án bê")
    }

    // MARK: - Bilingual: the voice follows the answer's language

    func testLanguageDetection() {
        XCTAssertTrue(TTSService.containsVietnamese("Giải câu này"))
        XCTAssertTrue(TTSService.containsVietnamese("giai bai nay giup minh"))
        XCTAssertFalse(TTSService.containsVietnamese("solve this"))
        XCTAssertFalse(TTSService.containsVietnamese("That statement is true for every structure."))
        XCTAssertFalse(TTSService.containsVietnamese("Tap the congress button"))
    }

    func testVoiceFollowsAnswerLanguage() {
        let english = TTSService.voice(forText: "The answer is B because the derivative is positive.")
        XCTAssertTrue(english?.language.hasPrefix("en") ?? false, "English answer → English voice, got \(String(describing: english?.language))")
        if AVSpeechSynthesisVoice(language: "vi-VN") != nil {
            let vietnamese = TTSService.voice(forText: "Đáp án là B vì đạo hàm dương.")
            XCTAssertEqual(vietnamese?.language, "vi-VN")
            let chosenEnglish = AVSpeechSynthesisVoice(language: "en-GB")
            XCTAssertEqual(TTSService.voice(forText: "x bằng 2", english: chosenEnglish)?.language, "vi-VN",
                           "a Vietnamese answer is never read by an English voice")
        }
    }

    // MARK: - SSE & Model turns

    func testSSEParsingJoinsTextPartsAndSkipsThoughts() {
        let line = #"data: {"candidates":[{"content":{"parts":[{"text":"thinking...","thought":true},{"text":"TYPE: MCQ\n"},{"text":"Q1: B"}]},"finishReason":"STOP"}]}"#
        let chunk = GeminiLiveService.parseSSELine(line)
        XCTAssertEqual(chunk?.text, "TYPE: MCQ\nQ1: B")
        XCTAssertEqual(chunk?.finishReason, "STOP")
        XCTAssertNil(GeminiLiveService.parseSSELine(": keep-alive"))
        XCTAssertNil(GeminiLiveService.parseSSELine(""))
        let blocked = GeminiLiveService.parseSSELine(#"data: {"promptFeedback":{"blockReason":"SAFETY"}}"#)
        XCTAssertEqual(blocked?.blockReason, "SAFETY")
        let last = GeminiLiveService.parseSSELine(#"data: {"candidates":[{"content":{"parts":[{"text":"","thoughtSignature":"c2lnbmF0dXJl"}]},"finishReason":"MAX_TOKENS"}]}"#)
        XCTAssertEqual(last?.text, "")
        XCTAssertEqual(last?.finishReason, "MAX_TOKENS")
        XCTAssertEqual(last?.thoughtSignature, "c2lnbmF0dXJl")
    }

    func testModelTurnKeepsTheThoughtSignature() {
        let turn = GeminiLiveService.modelTurn(text: "TYPE: MCQ\nQ1: B", signature: "c2ln")
        let parts = turn["parts"] as? [[String: Any]]
        XCTAssertEqual(parts?.count, 2)
        XCTAssertEqual(parts?.last?["thoughtSignature"] as? String, "c2ln")
        XCTAssertEqual((GeminiLiveService.modelTurn(text: "ok", signature: nil)["parts"] as? [[String: Any]])?.count, 1)
    }

    // MARK: - Keys, protocol tokens, HTTP failure classification

    func testKeysAreParsedFromSettingsText() {
        XCTAssertEqual(GeminiLiveService.parseKeys(" AQ.aaa, AIzabbb\nAQ.ccc;AQ.aaa "), ["AQ.aaa", "AIzabbb", "AQ.ccc"])
        XCTAssertEqual(GeminiLiveService.parseKeys(""), [])
    }

    func testAgentCaptureToken() {
        XCTAssertTrue(GeminiLiveService.isCaptureRequest("[[CAPTURE]]"))
        XCTAssertTrue(GeminiLiveService.isCaptureRequest("  [[capture]]\n"))
        XCTAssertFalse(GeminiLiveService.isCaptureRequest("TYPE: MCQ\nQ1: A"))
    }

    func testHTTPFailuresAreClassifiedForTheRetryPolicy() {
        typealias G = GeminiLiveService
        XCTAssertEqual(G.classifyHTTPError(status: 429, body: "", retryAfter: "7"), .rateLimited(retryAfter: 7))
        XCTAssertEqual(G.classifyHTTPError(status: 429, body: "", retryAfter: nil), .rateLimited(retryAfter: nil))
        guard case .badKey = G.classifyHTTPError(status: 403, body: "PERMISSION_DENIED", retryAfter: nil) else {
            return XCTFail("a revoked key must rotate")
        }
        guard case .badKey = G.classifyHTTPError(status: 400, body: "API key not valid.", retryAfter: nil) else {
            return XCTFail("an invalid key must rotate")
        }
        XCTAssertEqual(G.classifyHTTPError(status: 400, body: "Unknown name \"mediaResolution\"", retryAfter: nil),
                       .unsupportedField(.mediaResolution, "HTTP 400: Unknown name \"mediaResolution\""))
        guard case .unsupportedField(.thinking, _) = G.classifyHTTPError(status: 400, body: "thinking_level not supported", retryAfter: nil) else {
            return XCTFail("unsupported thinking must downgrade")
        }
        guard case .staleSignature = G.classifyHTTPError(status: 400, body: "Thought signature is not valid", retryAfter: nil) else {
            return XCTFail("stale signature must reset history")
        }
        guard case .modelUnavailable = G.classifyHTTPError(status: 404, body: "models/x is not found", retryAfter: nil) else {
            return XCTFail("retired model must fall back")
        }
        guard case .serverError = G.classifyHTTPError(status: 503, body: "overloaded", retryAfter: nil) else {
            return XCTFail("5xx must trigger serverError")
        }
        guard case .fatal = G.classifyHTTPError(status: 400, body: "Request contains an invalid argument.", retryAfter: nil) else {
            return XCTFail("bad request must fail fast")
        }
        XCTAssertLessThanOrEqual(G.overallDeadline, 120)
        XCTAssertGreaterThanOrEqual(G.idleTimeout, 45)
    }

    // MARK: - PhotoPayload fastDocument (2048px) and ultraDetail (3072px)

    func testSmallUprightJPEGPassesThroughUntouched() throws {
        let original = try XCTUnwrap(Self.jpeg(width: PhotoPayload.uploadMaxDimension, height: 1536))
        XCTAssertEqual(PhotoPayload.uploadJPEG(from: original), original, "already upload-sized: no re-encode")
        XCTAssertEqual(PhotoPayload.mimeType(for: original), "image/jpeg")
    }

    func testTwelveMegapixelPhotoIsDownscaledForFastUploadAndUltraDetail() throws {
        let original = try XCTUnwrap(Self.jpeg(width: 4032, height: 3024))
        let fast = try XCTUnwrap(PhotoPayload.uploadJPEG(from: original))
        let fastInfo = try XCTUnwrap(PhotoPayload.imageInfo(fast))
        XCTAssertEqual(max(fastInfo.width, fastInfo.height), PhotoPayload.uploadMaxDimension)
        XCTAssertEqual(fastInfo.orientation, 1)
        XCTAssertLessThan(fast.count, original.count)

        let ultra = try XCTUnwrap(PhotoPayload.uploadJPEG(from: original, maxDimension: 3072, quality: 0.85))
        let ultraInfo = try XCTUnwrap(PhotoPayload.imageInfo(ultra))
        XCTAssertEqual(max(ultraInfo.width, ultraInfo.height), 3072)
    }

    func testNonJPEGIsReencodedAsJPEG() throws {
        let png = try XCTUnwrap(Self.image(width: 1800, height: 1200).pngData())
        XCTAssertEqual(PhotoPayload.mimeType(for: png), "image/png")
        let payload = try XCTUnwrap(PhotoPayload.uploadJPEG(from: png))
        XCTAssertEqual(PhotoPayload.mimeType(for: payload), "image/jpeg")
        XCTAssertEqual(PhotoPayload.imageInfo(payload)?.width, 1800)
    }

    func testHistoryCopyIsLighterButReadable() throws {
        let original = try XCTUnwrap(Self.jpeg(width: 2400, height: 1800))
        let copy = PhotoPayload.historyCopy(of: original)
        let info = try XCTUnwrap(PhotoPayload.imageInfo(copy))
        XCTAssertEqual(max(info.width, info.height), Int(PhotoPayload.historyMaxDimension))
        let small = try XCTUnwrap(Self.jpeg(width: 800, height: 600))
        XCTAssertEqual(PhotoPayload.historyCopy(of: small), small)
        XCTAssertNotEqual(PhotoPayload.fingerprint(original), PhotoPayload.fingerprint(small))
    }

    // MARK: - Voice / Intent / PromptV2 / History round-trip

    func testRecognizerLanguageSetting() {
        XCTAssertEqual(VoiceCommandService.recognitionLocaleIdentifier("vi-VN"), "vi-VN")
        XCTAssertEqual(VoiceCommandService.recognitionLocaleIdentifier("en-US"), "en-US")
        XCTAssertFalse(VoiceCommandService.recognitionLocaleIdentifier("auto").contains("_"))
    }

    func testPhotoContextLivesFor120SecondsAndFiveQuestions() {
        let shot = Date()
        var context = CapturedPhotoContext(data: Data([0xFF, 0xD8, 0xFF]), timestamp: shot)
        XCTAssertTrue(context.isFresh(at: shot.addingTimeInterval(119)))
        XCTAssertFalse(context.isFresh(at: shot.addingTimeInterval(120)))
        context.useCount = CapturedPhotoContext.maxUses
        XCTAssertFalse(context.isFresh(at: shot.addingTimeInterval(1)))
        XCTAssertEqual(SolverIntent.recentPhotoWindow, 120)
    }

    func testStopIsMatchedOnWordsInBothLanguages() {
        for stop in ["stop", "dừng lại", "thôi", "Okay stop", "be quiet", "ngừng đi"] {
            XCTAssertTrue(SolverIntent.isStopCommand(stop), stop)
        }
        for question in ["what's on the desktop", "giải câu này", "stop video", "Tại sao ra x bằng 2?"] {
            XCTAssertFalse(SolverIntent.isStopCommand(question), question)
        }
    }

    func testMessagesAreSpokenInTheWearersLanguage() {
        XCTAssertTrue(SolverIntent.missingPhotoMessage(for: "giải câu này").contains("Không tìm thấy ảnh"))
        XCTAssertTrue(SolverIntent.missingPhotoMessage(for: "solve this").contains("No photo found"))
        XCTAssertTrue(TTSService.containsVietnamese(SolverIntent.networkFailureMessage(for: "câu 2 thì sao")))
        XCTAssertTrue(SolverIntent.missingKeyMessage(for: "giải câu này").contains("API key"))
        XCTAssertFalse(TTSService.containsVietnamese(SolverIntent.networkFailureMessage(for: "and question two?")))
    }

    func testWakeWordIsStrippedInEitherLanguage() {
        XCTAssertEqual(VoiceCommandService.stripWakeWord(from: "ô kê vi dơn giải câu này", defaultWakeWord: "ok vision"), "giải câu này")
        XCTAssertEqual(VoiceCommandService.stripWakeWord(from: "Ok Vision what does this say", defaultWakeWord: "ok vision"), "what does this say")
        XCTAssertEqual(VoiceCommandService.stripWakeWord(from: "vi dơn câu 2 thì sao", defaultWakeWord: "ok vision"), "câu 2 thì sao")
        for variant in ["ô kê vi dơn", "ok vi dơn", "vi dơn", "vision"] {
            XCTAssertTrue(VoiceCommandService.wakeWordVariations.contains { $0.contains(variant) }, variant)
        }
    }

    func testSystemPromptUsesV21ContractAndForbidsPhoneScreen() {
        let prompt = GeminiLiveService.shared.buildSystemPrompt()
        XCTAssertTrue(prompt.contains("TYPE:"))
        XCTAssertTrue(prompt.contains("Q1:"))
        XCTAssertTrue(prompt.contains("L1:"))
        XCTAssertTrue(prompt.contains("FINAL:"))
        XCTAssertTrue(prompt.contains(PromptV2.noScreenRule))
        XCTAssertFalse(prompt.contains("DISPLAY:"))
        XCTAssertFalse(prompt.lowercased().contains("under 250 characters"))
        XCTAssertTrue(prompt.contains("ALWAYS answer in the language the user used"))
        XCTAssertTrue(prompt.contains(GeminiLiveService.captureToken))
        XCTAssertTrue(prompt.contains(GeminiLiveService.endToken))
    }

    func testMathOnlySentencesFollowTheRepliesLanguage() {
        XCTAssertTrue(TTSService.isLanguageNeutral("x = 2."))
        XCTAssertTrue(TTSService.isLanguageNeutral("B."))
        XCTAssertFalse(TTSService.isLanguageNeutral("The answer is B."))
        XCTAssertFalse(TTSService.isLanguageNeutral("Vậy x bằng 2."))
    }

    func testGoodbyeTokenEndsTheSessionAndIsNeverSpoken() {
        let reply = "TYPE: OTHER\nANSWER: Không có gì, chúc bạn học tốt!\n[[END]]"
        XCTAssertTrue(GeminiLiveService.endsConversation(reply))
        let parsed = AnswerFormat.parse(reply)
        XCTAssertTrue(parsed.endsConversation)
        XCTAssertFalse(parsed.sections.map(\.text).joined(separator: " ").contains("END"))
    }

    func testReadingRecordRoundTripsThroughAnswerFormatText() {
        let raw = "TYPE: MIXED\nQ1: B\nQ2: a Đ, b S\nP1: Bài 1\nL1: Ta có $2x = 4$.\nFINAL: Vậy $x = 2$."
        let parsed = AnswerFormat.parse(raw)
        let record = ReplyAssembler(languageCode: "vi").record(for: parsed)
        let rebuilt = AnswerFormat.text(for: record)
        let reparsed = AnswerFormat.parse(rebuilt)
        XCTAssertEqual(reparsed.type, .mixed)
        XCTAssertEqual(reparsed.sections.count, parsed.sections.count)
    }

    // MARK: - Helpers

    static func image(width: Int, height: Int) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let text = "2x + 3 = 7. Tìm x." as NSString
            text.draw(at: CGPoint(x: 40, y: 40), withAttributes: [.font: UIFont.systemFont(ofSize: CGFloat(height) / 12)])
        }
    }

    static func jpeg(width: Int, height: Int) -> Data? {
        image(width: width, height: height).jpegData(compressionQuality: 0.9)
    }
}

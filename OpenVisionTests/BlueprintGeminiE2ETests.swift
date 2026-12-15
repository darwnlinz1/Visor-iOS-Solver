// OpenVision - BlueprintGeminiE2ETests.swift
// End-to-end through the REAL GeminiLiveService (v2.1 streaming, Per-Photo Clean Context,
// activeTask cancel, key-first 429/503 rotation, NWPathMonitor offline fail-fast, MAX_TOKENS)
// and the REAL TTSService, with only the network replaced by a scripted URLProtocol.

import XCTest
@testable import OpenVision

@MainActor
final class BlueprintGeminiE2ETests: XCTestCase {

    private var service: GeminiLiveService { GeminiLiveService.shared }

    private var savedText: ((String) -> Void)?
    private var savedPartial: ((ParsedAnswer) -> Void)?
    private var savedComplete: ((String, String?) -> Void)?
    private var savedAgent: ((String) -> Void)?
    private var savedOutput: ((String) -> Void)?
    private var savedProcessing: ((Bool) -> Void)?
    private var savedCapture: ((String) async -> Data?)?
    private var savedStatus: ((GeminiLiveStatus) -> Void)?
    private var savedUseInteractionsAPI: Bool = true
    private var savedUseResumableFilesUpload: Bool = true

    private let answer = """
    TYPE: ESSAY
    L1: Chuyển $3$ sang vế phải, ta có $2x = 4$.
    L2: Chia hai vế cho $2$, suy ra $x = 2$.
    FINAL: Vậy nghiệm là $x = 2$.
    """

    override func setUp() async throws {
        savedText = service.onTextReceived
        savedPartial = service.onPartialAnswer
        savedComplete = service.onAnswerComplete
        savedAgent = service.agentMessageCallback
        savedOutput = service.onOutputTranscription
        savedProcessing = service.processingChangedCallback
        savedCapture = service.onCaptureRequested
        savedStatus = service.onStatusUpdate
        savedUseInteractionsAPI = service.useInteractionsAPI
        savedUseResumableFilesUpload = service.useResumableFilesUpload

        service.onCaptureRequested = nil
        service.onTextReceived = nil
        service.onPartialAnswer = nil
        service.onAnswerComplete = nil
        service.agentMessageCallback = nil
        service.onOutputTranscription = nil
        service.processingChangedCallback = nil
        service.onStatusUpdate = nil
        service.useInteractionsAPI = false
        service.useResumableFilesUpload = false
        service.apiKeysOverride = ["AQ.test-key-A", "AQ.test-key-B", "AQ.test-key-C"]
        service.perPhotoCleanContextOverride = true
        service.uploadProfileOverride = .fastDocument
        service.networkReachableOverride = true
        service.urlProtocolClasses = [GeminiStub.self]
        service.clearConversationHistory()
        await service.resetNetworkStateAsync()
        GeminiStub.reset()
    }

    override func tearDown() async throws {
        service.urlProtocolClasses = []
        service.apiKeysOverride = nil
        service.perPhotoCleanContextOverride = nil
        service.uploadProfileOverride = nil
        service.networkReachableOverride = nil
        service.useInteractionsAPI = savedUseInteractionsAPI
        service.useResumableFilesUpload = savedUseResumableFilesUpload
        service.onCaptureRequested = savedCapture
        service.onTextReceived = savedText
        service.onPartialAnswer = savedPartial
        service.onAnswerComplete = savedComplete
        service.agentMessageCallback = savedAgent
        service.onOutputTranscription = savedOutput
        service.processingChangedCallback = savedProcessing
        service.onStatusUpdate = savedStatus
        service.clearConversationHistory()
        await service.resetNetworkStateAsync()
        GeminiStub.reset()
    }

    func testShutterPhotoQuestionSendsOptimizedUprightPhotoAndStreamsV21Prefix() async throws {
        let photo = try XCTUnwrap(BlueprintSolverTests.jpeg(width: 4032, height: 3024))
        GeminiStub.enqueue(.stream(answer))

        var partials: [ParsedAnswer] = []
        var finalRaw: String?
        var finalReason: String?
        service.onPartialAnswer = { partials.append($0) }
        service.onAnswerComplete = { raw, reason in
            finalRaw = raw
            finalReason = reason
        }

        try await service.sendRESTMessage("giải câu này", imageData: photo)

        let request = try XCTUnwrap(GeminiStub.captured.first)
        XCTAssertEqual(GeminiStub.captured.count, 1)
        XCTAssertTrue(request.url.path.hasSuffix("/\(GeminiLiveService.modelChain[0]):streamGenerateContent"))
        XCTAssertEqual(request.query("alt"), "sse")
        XCTAssertNil(request.query("key"))
        XCTAssertEqual(request.apiKey, "AQ.test-key-A")

        let turn = try XCTUnwrap(request.contents.last)
        let sent = try XCTUnwrap(turn.imageData)
        let info = try XCTUnwrap(PhotoPayload.imageInfo(sent))
        XCTAssertEqual(max(info.width, info.height), 4032, "v4.0 Zero-Quality-Loss never downscales glasses photos")
        XCTAssertEqual(info.orientation, 1)
        XCTAssertEqual(turn.mediaResolution, "MEDIA_RESOLUTION_ULTRA_HIGH")
        XCTAssertEqual(turn.text, "giải câu này")
        XCTAssertTrue(request.systemPrompt.contains("TYPE:"))
        XCTAssertFalse(request.systemPrompt.contains("DISPLAY:"))

        let finalParsed = AnswerFormat.parse(try XCTUnwrap(finalRaw), finishReason: finalReason)
        XCTAssertEqual(finalParsed.type, .essay)
        XCTAssertFalse(partials.isEmpty)
        for partial in partials {
            XCTAssertTrue(finalParsed.sections.starts(with: partial.sections), "streamed sections must stay a prefix of final sections")
        }
    }

    func testFollowUpOnSamePhotoKeepsContextWithoutReuploading() async throws {
        let photo = try XCTUnwrap(BlueprintSolverTests.jpeg(width: 4032, height: 3024))
        GeminiStub.enqueue(.stream(answer, signature: "c2lnLTE="))
        GeminiStub.enqueue(.stream("TYPE: OTHER\nANSWER: Vì chuyển 3 sang vế phải rồi chia 2."))

        try await service.sendRESTMessage("giải câu này", imageData: photo)
        try await service.sendRESTMessage("Tại sao lại ra x bằng 2?", imageData: photo)

        let followUp = try XCTUnwrap(GeminiStub.captured.last)
        XCTAssertEqual(followUp.contents.count, 3)
        XCTAssertNil(followUp.contents[2].imageData, "same photo is not re-uploaded")
        XCTAssertNotNil(followUp.contents[0].imageData, "model still sees the photo from turn 1")
        XCTAssertEqual(followUp.contents[1].thoughtSignature, "c2lnLTE=")
    }

    /// v3.0 Per-Photo Clean Context: 4 consecutive distinct questions NEVER carry 4 images in one payload!
    func testPerPhotoCleanContextKeepsAtMostOneImagePerRequest() async throws {
        let dims = [(2400, 1800), (2200, 1600), (2000, 1500), (2100, 1400)]
        for (idx, (w, h)) in dims.enumerated() {
            let photo = try XCTUnwrap(BlueprintSolverTests.jpeg(width: w, height: h))
            GeminiStub.enqueue(.stream("TYPE: MCQ\nQ\(idx + 1): A"))
            try await service.sendRESTMessage("giải câu \(idx + 1)", imageData: photo)
            let req = try XCTUnwrap(GeminiStub.captured.last)
            let imageCountInPayload = req.contents.filter { $0.imageData != nil }.count
            XCTAssertEqual(imageCountInPayload, 1, "turn \(idx + 1) must send at most 1 image, not accumulate old photos")
        }
    }

    func testMaxTokensFinishReasonReachesCallbackAndGeneratesTruncationNotice() async throws {
        GeminiStub.enqueue(.stream("TYPE: ESSAY\nL1: Ta có $x = 2$.\nL2: cắt dở", finishReason: "MAX_TOKENS"))
        var receivedReason: String?
        var receivedRaw: String?
        service.onAnswerComplete = { raw, reason in
            receivedRaw = raw
            receivedReason = reason
        }

        try await service.sendRESTMessage("giải bài dài", imageData: nil)
        XCTAssertEqual(receivedReason, "MAX_TOKENS")
        let parsed = AnswerFormat.parse(try XCTUnwrap(receivedRaw), finishReason: receivedReason)
        XCTAssertTrue(parsed.isTruncated)
        let plan = ReplyAssembler(languageCode: "vi").plan(turnID: UUID(), parsed: parsed)
        XCTAssertEqual(plan.segments.last?.kind, .notice)
    }

    func testOfflineNetworkFailsFastWithoutSendingHTTPRequest() async throws {
        service.networkReachableOverride = false
        do {
            try await service.sendRESTMessage("giải câu này", imageData: nil)
            XCTFail("expected offline failure")
        } catch {
            XCTAssertEqual(service.lastFailureKind, .offline)
            XCTAssertEqual(GeminiStub.captured.count, 0)
        }
    }

    func testQuotaAnd503UseKeyFirstRotationBeforeFallbackModel() async throws {
        GeminiStub.enqueue(.status(503, body: #"{"error":{"code":503,"status":"UNAVAILABLE"}}"#))
        GeminiStub.enqueue(.status(429, body: #"{"error":{"code":429,"status":"RESOURCE_EXHAUSTED"}}"#))
        GeminiStub.enqueue(.status(503, body: #"{"error":{"code":503,"status":"UNAVAILABLE"}}"#))
        GeminiStub.enqueue(.stream(answer))

        var retryStatuses: [String] = []
        service.onStatusUpdate = { status in
            if case .retrying(let code, _, _) = status { retryStatuses.append(code) }
        }

        try await service.sendRESTMessage("giải câu này", imageData: nil)
        XCTAssertEqual(GeminiStub.captured.count, 4)
        // First 3 attempts rotate across all 3 keys on primary model 3.5 before falling back to 3.1.
        XCTAssertEqual(Set(GeminiStub.captured.prefix(3).compactMap(\.apiKey)).count, 3)
        XCTAssertTrue(GeminiStub.captured[0].url.path.contains(GeminiLiveService.modelChain[0]))
        XCTAssertTrue(GeminiStub.captured[2].url.path.contains(GeminiLiveService.modelChain[0]))
        XCTAssertTrue(GeminiStub.captured[3].url.path.contains(GeminiLiveService.modelChain[1]))
        XCTAssertEqual(retryStatuses, ["503", "429", "503"])
    }

    func testModelAsksToSeeAndTheAppCapturesThenAsksAgain() async throws {
        let photo = try XCTUnwrap(BlueprintSolverTests.jpeg(width: 2048, height: 1536))
        GeminiStub.enqueue(.stream("[[CAPTURE]]"))
        GeminiStub.enqueue(.stream(answer))
        var captures = 0
        service.onCaptureRequested = { _ in captures += 1; return photo }
        var partialSections: [AnswerSection] = []
        service.onPartialAnswer = { partialSections.append(contentsOf: $0.sections) }

        try await service.sendRESTMessage("câu 3 chọn gì", imageData: nil)

        XCTAssertEqual(captures, 1)
        XCTAssertEqual(GeminiStub.captured.count, 2)
        XCTAssertNotNil(GeminiStub.captured[1].contents.last?.imageData)
        XCTAssertFalse(partialSections.contains { $0.text.contains("CAPTURE") })
    }

    func testRetiredModelAndBadKeysRotateCleanly() async throws {
        GeminiStub.enqueue(.status(404, body: #"{"error":{"code":404,"message":"not found"}}"#))
        GeminiStub.enqueue(.stream(answer))
        try await service.sendRESTMessage("giải câu này", imageData: nil)
        XCTAssertTrue(GeminiStub.captured[1].url.path.contains("/\(GeminiLiveService.modelChain[1]):"))
    }

    func testDroppedStreamRejectsSilentTruncationAndRecoversOnRetry() async throws {
        // v4.0 N-01: a dropped SSE stream without finishReason="STOP" MUST NOT be treated as complete;
        // it retries and seamlessly stitches the continuation after the last complete line.
        let partialReply = "TYPE: MCQ\nQ1: B\nQ2: C\nQ3: đang"
        let continuationReply = "Q3: D"
        GeminiStub.enqueue(.stream(partialReply, dropAtEnd: true))
        GeminiStub.enqueue(.stream(continuationReply))

        var finalText: String?
        service.onTextReceived = { finalText = $0 }
        try await service.sendRESTMessage("câu 1 2 3 chọn gì", imageData: nil)
        XCTAssertEqual(GeminiStub.captured.count, 2, "truncated SSE stream must trigger retry instead of silent success")
        let parsed = AnswerFormat.parse(try XCTUnwrap(finalText))
        XCTAssertGreaterThanOrEqual(parsed.sections.count, 3)

        // When every retry drops without finishReason, the service rejects with .truncatedStream (N-01).
        GeminiStub.reset()
        service.clearConversationHistory()
        for _ in 0...GeminiLiveService.maxNetworkRetries {
            GeminiStub.enqueue(.stream(partialReply, dropAtEnd: true))
        }
        do {
            try await service.sendRESTMessage("câu 1 2 chọn gì", imageData: nil)
            XCTFail("expected truncated stream error when all retries drop without finishReason")
        } catch {
            XCTAssertEqual(service.lastFailureDetail, .truncatedStream)
        }
    }

    func testSpokenAnswerPlaysCompletelyAndBargeInStaysClosedUntilTheEnd() async throws {
        GeminiStub.enqueue(.stream(answer))
        var finalText: String?
        service.onTextReceived = { finalText = $0 }
        try await service.sendRESTMessage("giải câu này", imageData: nil)

        let parsed = AnswerFormat.parse(try XCTUnwrap(finalText))
        let plan = ReplyAssembler(languageCode: "vi").plan(turnID: UUID(), parsed: parsed)
        let spoken = plan.segments.map(\.speechText).joined(separator: " ")

        let tts = TTSService.shared
        let savedEnded = tts.onSpeechEnded
        defer { tts.onSpeechEnded = savedEnded }
        let ended = expectation(description: "speech finished")
        ended.assertForOverFulfill = false
        tts.onSpeechEnded = { ended.fulfill() }

        tts.speak(spoken, languageCode: "vi")
        XCTAssertTrue(tts.isSpeaking)
        XCTAssertGreaterThanOrEqual(tts.pendingUtterances, 2)
        await fulfillment(of: [ended], timeout: 60)
        XCTAssertFalse(tts.isSpeaking)
        XCTAssertEqual(tts.pendingUtterances, 0)
        XCTAssertEqual(SolverIntent.ttsEchoSettleNanoseconds, 350_000_000)
    }
}

// MARK: - Scripted Gemini endpoint

final class GeminiStub: URLProtocol {
    struct Reply {
        var status: Int
        var body: String
        var chunks: [String]
        var dropAtEnd: Bool

        static func stream(_ text: String, dropAtEnd: Bool = false, signature: String? = nil, finishReason: String? = nil) -> Reply {
            var chunks = GeminiStub.sseChunks(text)
            let resolvedFinishReason = finishReason ?? (dropAtEnd ? nil : "STOP")
            if signature != nil || resolvedFinishReason != nil {
                var part: [String: Any] = ["text": ""]
                if let signature { part["thoughtSignature"] = signature }
                var candidate: [String: Any] = ["content": ["role": "model", "parts": [part]]]
                if let resolvedFinishReason { candidate["finishReason"] = resolvedFinishReason }
                let event: [String: Any] = ["candidates": [candidate]]
                let json = (try? JSONSerialization.data(withJSONObject: event)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                chunks.append("data: \(json)\r\n\r\n")
            }
            return Reply(status: 200, body: "", chunks: chunks, dropAtEnd: dropAtEnd)
        }

        static func status(_ code: Int, body: String) -> Reply {
            Reply(status: code, body: body, chunks: [], dropAtEnd: false)
        }
    }

    struct Turn {
        let role: String
        let text: String?
        let imageData: Data?
        let imageMIMEType: String?
        let mediaResolution: String?
        let thoughtSignature: String?
    }

    struct Captured {
        let url: URL
        let apiKey: String?
        let json: [String: Any]

        func query(_ name: String) -> String? {
            URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
        }

        var generationConfig: [String: Any] { json["generationConfig"] as? [String: Any] ?? [:] }

        var systemPrompt: String {
            let parts = (json["systemInstruction"] as? [String: Any])?["parts"] as? [[String: Any]]
            return parts?.compactMap { $0["text"] as? String }.joined() ?? ""
        }

        var contents: [Turn] {
            (json["contents"] as? [[String: Any]] ?? []).map { turn in
                let parts = turn["parts"] as? [[String: Any]] ?? []
                let imagePart = parts.first { $0["inlineData"] != nil }
                let inline = imagePart?["inlineData"] as? [String: Any]
                return Turn(
                    role: turn["role"] as? String ?? "",
                    text: parts.compactMap { $0["text"] as? String }.first,
                    imageData: (inline?["data"] as? String).flatMap { Data(base64Encoded: $0) },
                    imageMIMEType: inline?["mimeType"] as? String,
                    mediaResolution: (imagePart?["mediaResolution"] as? [String: Any])?["level"] as? String,
                    thoughtSignature: parts.compactMap { $0["thoughtSignature"] as? String }.first
                )
            }
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var replies: [Reply] = []
    nonisolated(unsafe) private static var log: [Captured] = []

    static var captured: [Captured] { lock.withLock { log } }

    static func reset() {
        lock.withLock { replies = []; log = [] }
    }

    static func enqueue(_ reply: Reply) {
        lock.withLock { replies.append(reply) }
    }

    static func sseChunks(_ text: String, pieces: Int = 5) -> [String] {
        guard !text.isEmpty else { return [] }
        let characters = Array(text)
        let size = max(1, characters.count / pieces)
        return stride(from: 0, to: characters.count, by: size).map { start in
            let piece = String(characters[start..<min(start + size, characters.count)])
            let event: [String: Any] = ["candidates": [["content": ["role": "model", "parts": [["text": piece]]]]]]
            let json = (try? JSONSerialization.data(withJSONObject: event)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            return "data: \(json)\r\n\r\n"
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "generativelanguage.googleapis.com"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let body = Self.readBody(request)
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        let reply: Reply = Self.lock.withLock {
            Self.log.append(Captured(url: url, apiKey: request.value(forHTTPHeaderField: "x-goog-api-key"), json: json))
            return Self.replies.isEmpty ? .status(500, body: "no scripted reply") : Self.replies.removeFirst()
        }
        let contentType = reply.status == 200 ? "text/event-stream" : "application/json"
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": contentType])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if reply.status != 200 {
            client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        }
        for chunk in reply.chunks {
            client?.urlProtocol(self, didLoad: Data(chunk.utf8))
        }
        if reply.dropAtEnd {
            if !reply.chunks.isEmpty { Thread.sleep(forTimeInterval: 0.3) }
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        } else {
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}

    private static func readBody(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

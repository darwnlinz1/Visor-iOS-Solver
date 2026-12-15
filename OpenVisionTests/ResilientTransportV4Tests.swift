// OpenVision - ResilientTransportV4Tests.swift
// Comprehensive v4.0 unit & mock-URLProtocol integration test suite verifying:
// 1. LosslessJPEGMetadataStripper (0% DCT/scan loss, orientation preservation, non-JPEG passthrough)
// 2. ImagePrepActor (signed vImageConvolve_PlanarF Laplacian, dHash, disk ROI vault + TTL purge)
// 3. ResumableFilesUploader (256 KiB chunks, mid-upload -1005 query offset resume, 47h cache, captive portal)
// 4. InteractionsAPIClient (Api-Revision: 2026-05-20, interaction.completed gate, last_event_id resume, captive portal)
// 5. CircuitBreakerEngine (.staleResourceScope, RFC 7231 HTTP-date Retry-After, 300s cap, 503 storm, 4-rule affinity)
// 6. LocalStoreActor (native SQLite3 WAL, all 8 tables, FTS5 LaTeX-safe & Vietnamese diacritic search, Outbox CRUD)
// 7. NetworkQualityActor (UDP-443/HTTP3 blocklist, handover grace) & ConversationManager async photo loading.

import XCTest
import UIKit
@testable import OpenVision

// MARK: - Scriptable Mock URLProtocol for v4 Transport Tests

private final class TransportV4MockProtocol: URLProtocol {
    struct RecordedRequest: Sendable {
        let method: String
        let url: URL
        let headers: [String: String]
        let body: Data
    }

    enum ScriptedResponse {
        case http(status: Int, headers: [String: String], body: Data)
        case stream(status: Int, headers: [String: String], chunks: [Data], errorAfterChunks: Error?)
        case error(Error)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var recorded: [RecordedRequest] = []
    nonisolated(unsafe) private static var handler: (@Sendable (RecordedRequest) -> ScriptedResponse)?

    static func reset(handler newHandler: (@Sendable (RecordedRequest) -> ScriptedResponse)? = nil) {
        lock.withLock {
            recorded = []
            handler = newHandler
        }
    }

    static var requests: [RecordedRequest] {
        lock.withLock { recorded }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host?.lowercased() else { return false }
        return host.contains("googleapis.com")
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let body = Self.readBody(request)
        var lowerHeaders: [String: String] = [:]
        for (k, v) in request.allHTTPHeaderFields ?? [:] {
            lowerHeaders[k.lowercased()] = v
        }
        let rec = RecordedRequest(
            method: request.httpMethod ?? "GET",
            url: url,
            headers: lowerHeaders,
            body: body
        )
        let responseToServe: ScriptedResponse = Self.lock.withLock {
            Self.recorded.append(rec)
            return Self.handler?(rec) ?? .http(status: 500, headers: ["Content-Type": "application/json"], body: Data("{}".utf8))
        }

        switch responseToServe {
        case .error(let err):
            client?.urlProtocol(self, didFailWithError: err)

        case .http(let status, let headers, let data):
            let http = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            if !data.isEmpty {
                client?.urlProtocol(self, didLoad: data)
            }
            client?.urlProtocolDidFinishLoading(self)

        case .stream(let status, let headers, let chunks, let trailingError):
            let http = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            for chunk in chunks {
                client?.urlProtocol(self, didLoad: chunk)
            }
            if let trailingError {
                client?.urlProtocol(self, didFailWithError: trailingError)
            } else {
                client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    override func stopLoading() {}

    private static func readBody(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 65_536)
        while stream.hasBytesAvailable {
            let n = stream.read(&buf, maxLength: buf.count)
            if n <= 0 { break }
            out.append(buf, count: n)
        }
        return out
    }
}

// MARK: - Sendable Test State Box

private final class LockedTestBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ initial: Value) {
        self.value = initial
    }

    func withValue<R>(_ body: (inout Value) -> R) -> R {
        lock.withLock { body(&value) }
    }

    var current: Value {
        lock.withLock { value }
    }
}

// MARK: - Test Suite

final class ResilientTransportV4Tests: XCTestCase {

    override func tearDown() {
        TransportV4MockProtocol.reset()
        super.tearDown()
    }

    // MARK: - 1. LosslessJPEGMetadataStripper (0% DCT Quality Loss)

    func testLosslessJPEGStripperRemovesEXIFAndCOMWhilePreservingScanBitForBit() throws {
        let rawJPEG = try makeSyntheticJPEGWithMetadata(orientation: 1, bloatBytes: 4096)
        let originalCore = try XCTUnwrap(LosslessJPEGMetadataStripper.extractImageCoreBytes(from: rawJPEG))

        let result = LosslessJPEGMetadataStripper.stripWithStats(rawJPEG, preserveOrientationTag: true)
        let strippedCore = try XCTUnwrap(LosslessJPEGMetadataStripper.extractImageCoreBytes(from: result.data))

        XCTAssertLessThan(result.strippedByteCount, result.originalByteCount)
        XCTAssertGreaterThan(result.bytesSaved, 4000)
        XCTAssertTrue(result.removedMarkers.contains(0xE1), "APP1 EXIF must be stripped")
        XCTAssertTrue(result.removedMarkers.contains(0xE2), "APP2 ICC must be stripped")
        XCTAssertTrue(result.removedMarkers.contains(0xFE), "COM comment must be stripped")
        XCTAssertNil(result.preservedOrientation, "Normal orientation=1 needs no minimal APP1")
        XCTAssertEqual(strippedCore, originalCore, "DQT/DHT/SOF/SOS entropy scan MUST remain 100% bit-for-bit identical")
    }

    func testLosslessJPEGStripperPreservesNonNormalOrientationWhileStrippingBloat() throws {
        let rotatedJPEG = try makeSyntheticJPEGWithMetadata(orientation: 6, bloatBytes: 4096)
        let originalCore = try XCTUnwrap(LosslessJPEGMetadataStripper.extractImageCoreBytes(from: rotatedJPEG))

        let result = LosslessJPEGMetadataStripper.stripWithStats(rotatedJPEG, preserveOrientationTag: true)
        let strippedCore = try XCTUnwrap(LosslessJPEGMetadataStripper.extractImageCoreBytes(from: result.data))

        XCTAssertEqual(result.preservedOrientation, 6)
        XCTAssertGreaterThan(result.bytesSaved, 4000)
        XCTAssertEqual(strippedCore, originalCore)
    }

    func testLosslessJPEGStripperReturnsNonJPEGUntouched() {
        let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01])
        XCTAssertEqual(LosslessJPEGMetadataStripper.strip(pngHeader), pngHeader)
    }

    // MARK: - 2. ImagePrepActor (PlanarF Laplacian + Disk Vault + Zero Lossy Re-encode)

    func testImagePrepActorPlanarFDistinguishesSharpFromFlatAndPreservesLosslessBytes() async throws {
        let tempVault = FileManager.default.temporaryDirectory
            .appendingPathComponent("ov-vault-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempVault) }

        let actor = ImagePrepActor(vaultDirectoryURL: tempVault, enableVisionDPICheck: false)
        let sharpJPEG = try XCTUnwrap(makePatternJPEG(width: 640, height: 480, striped: true))
        let flatJPEG = try XCTUnwrap(makePatternJPEG(width: 640, height: 480, striped: false))

        let bundleID = UUID()
        let sharpPage = try await actor.prepareCapturedFrame(
            sharpJPEG,
            source: .streamStill1440p,
            pageIndex: 1,
            bundleID: bundleID,
            allowLosslessMarginCrop: false
        )
        let flatPage = try await actor.prepareCapturedFrame(
            flatJPEG,
            source: .streamStill1440p,
            pageIndex: 2,
            bundleID: bundleID,
            allowLosslessMarginCrop: false
        )

        XCTAssertGreaterThan(sharpPage.quality.laplacianVariance, flatPage.quality.laplacianVariance + 50.0)
        XCTAssertEqual(flatPage.quality.verdict, .rejectBlurry)
        XCTAssertEqual(sharpPage.sourcePixelSize, PixelSize(width: 640, height: 480))
        XCTAssertEqual(sharpPage.dHash.count, 16)
        XCTAssertEqual(sharpPage.sha256.count, 64)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sharpPage.binaryFileURL.path))

        // Verify vault file preserves image scan 100% bit-for-bit (zero lossy re-encode).
        let storedBytes = try Data(contentsOf: sharpPage.binaryFileURL)
        XCTAssertEqual(
            LosslessJPEGMetadataStripper.extractImageCoreBytes(from: storedBytes),
            LosslessJPEGMetadataStripper.extractImageCoreBytes(from: sharpJPEG)
        )

        await actor.purgeExpiredVaultFiles(olderThan: 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sharpPage.binaryFileURL.path))
    }

    // MARK: - 3. ResumableFilesUploader (256 KiB Chunks + -1005 Query Resume + 47h Cache)

    func testResumableUploaderResumesExactOffsetAfterMidUploadNetworkDropAndCachesFileURI() async throws {
        let tempDB = FileManager.default.temporaryDirectory
            .appendingPathComponent("ov-upload-test-\(UUID().uuidString).sqlite")
        defer { cleanupSQLiteFiles(at: tempDB) }

        let store = LocalStoreActor(databaseURL: tempDB)
        let net = NetworkQualityActor(startMonitor: false)
        let uploader = ResumableFilesUploader(
            store: store,
            networkQuality: net,
            chunkSize: ResumableFilesUploader.defaultChunkSize,
            chunkStallTimeout: 5.0,
            maxChunkRetries: 3,
            protocolClasses: [TransportV4MockProtocol.self]
        )

        // 600 KiB raw binary payload -> 3 chunks: 256 KiB, 256 KiB, 88 KiB
        let totalSize = 600 * 1024
        let payload = Data((0..<totalSize).map { UInt8($0 & 0xFF) })
        let uploadURL = "https://generativelanguage.googleapis.com/upload/v1beta/files?upload_id=sess_42"
        let expectedFileURI = "https://generativelanguage.googleapis.com/v1beta/files/abc123"

        struct UploadSimState {
            var committedBytes = 0
            var didDropChunk2 = false
            var receivedChunks = Data()
        }
        let simState = LockedTestBox(UploadSimState())

        TransportV4MockProtocol.reset { req in
            let cmd = req.headers["x-goog-upload-command"] ?? ""
            if cmd == "start" {
                return .http(
                    status: 200,
                    headers: [
                        "Content-Type": "application/json",
                        "X-Goog-Upload-URL": uploadURL,
                        "X-Goog-Upload-Chunk-Granularity": "262144"
                    ],
                    body: Data("{}".utf8)
                )
            }
            if cmd == "query" {
                let offset = simState.withValue { $0.committedBytes }
                return .http(
                    status: 200,
                    headers: [
                        "Content-Type": "application/json",
                        "X-Goog-Upload-Status": "active",
                        "X-Goog-Upload-Size-Received": "\(offset)"
                    ],
                    body: Data()
                )
            }
            if cmd.hasPrefix("upload") {
                let offset = Int(req.headers["x-goog-upload-offset"] ?? "0") ?? 0
                let shouldFailOnce: Bool = simState.withValue { state in
                    if offset == 262_144 && !state.didDropChunk2 {
                        state.didDropChunk2 = true
                        return true
                    }
                    return false
                }
                if shouldFailOnce {
                    return .error(URLError(.networkConnectionLost))
                }
                simState.withValue { state in
                    if offset == state.receivedChunks.count {
                        state.receivedChunks.append(req.body)
                    }
                    state.committedBytes = offset + req.body.count
                }
                if cmd.contains("finalize") {
                    let json = #"{"file":{"uri":"\#(expectedFileURI)","name":"files/abc123"}}"#
                    return .http(status: 200, headers: ["Content-Type": "application/json"], body: Data(json.utf8))
                }
                return .http(status: 200, headers: ["X-Goog-Upload-Status": "active"], body: Data())
            }
            return .http(status: 400, headers: ["Content-Type": "application/json"], body: Data("{}".utf8))
        }

        let progressEvents = LockedTestBox<[UploadProgressEvent]>([])
        let ref = try await uploader.uploadBinary(
            data: payload,
            mimeType: "image/jpeg",
            apiKey: "test-key-alpha",
            onProgress: { event in
                progressEvents.withValue { $0.append(event) }
            }
        )

        XCTAssertEqual(ref.fileURI, expectedFileURI)
        XCTAssertFalse(ref.fromCache)
        XCTAssertEqual(simState.current.receivedChunks, payload, "Reassembled server bytes MUST match original payload bit-for-bit")

        let reqs = TransportV4MockProtocol.requests
        // Verify key is always in header, never in URL query.
        for req in reqs {
            XCTAssertEqual(req.headers["x-goog-api-key"], "test-key-alpha")
            XCTAssertFalse(req.url.absoluteString.contains("key="))
        }
        // Verify exact sequence included a `query` recovery command after -1005 drop!
        XCTAssertTrue(reqs.contains { $0.headers["x-goog-upload-command"] == "query" })
        // Verify chunk 1 (offset 0) was NEVER re-sent after mid-upload recovery!
        let offsetZeroUploads = reqs.filter {
            ($0.headers["x-goog-upload-command"] ?? "").hasPrefix("upload")
                && $0.headers["x-goog-upload-offset"] == "0"
        }
        XCTAssertEqual(offsetZeroUploads.count, 1, "Chunk 1 must NOT be re-uploaded after mid-upload drop")

        let capturedEvents = progressEvents.current
        XCTAssertTrue(capturedEvents.contains {
            if case .interruptedResuming = $0 { return true }
            return false
        })
        XCTAssertTrue(capturedEvents.contains {
            if case .milestone(let pct, _, _, _) = $0, pct == 100 { return true }
            return false
        })

        // Second upload of identical SHA-256 with same key MUST hit 47h cache with 0 extra HTTP requests!
        let beforeCacheCount = TransportV4MockProtocol.requests.count
        let cachedRef = try await uploader.uploadBinary(
            data: payload,
            mimeType: "image/jpeg",
            apiKey: "test-key-alpha"
        )
        XCTAssertTrue(cachedRef.fromCache)
        XCTAssertEqual(cachedRef.fileURI, expectedFileURI)
        XCTAssertEqual(TransportV4MockProtocol.requests.count, beforeCacheCount)
    }

    // MARK: - 4. InteractionsAPIClient (Api-Revision: 2026-05-20, Truncated EOF vs Completed, Resume, Captive Portal)

    func testInteractionsClientRejectsTruncatedEOFAndResumesViaLastEventID() async {
        let net = NetworkQualityActor(startMonitor: false)
        let client = InteractionsAPIClient(
            networkQuality: net,
            protocolClasses: [TransportV4MockProtocol.self]
        )

        TransportV4MockProtocol.reset { req in
            if req.method == "POST" {
                let chunks: [Data] = [
                    Data("event: interaction.created\nid: ev_1\ndata: {\"event_type\":\"interaction.created\",\"interaction\":{\"id\":\"int_99\"},\"event_id\":\"ev_1\"}\n\n".utf8),
                    Data("event: step.start\nid: ev_2\ndata: {\"event_type\":\"step.start\",\"step\":{\"type\":\"code_execution_call\"},\"event_id\":\"ev_2\"}\n\n".utf8),
                    Data("event: step.start\nid: ev_3\ndata: {\"event_type\":\"step.start\",\"step\":{\"type\":\"model_output\"},\"event_id\":\"ev_3\"}\n\n".utf8),
                    Data("event: step.delta\nid: ev_4\ndata: {\"event_type\":\"step.delta\",\"delta\":{\"text\":\"TYPE: ESSAY\\nL1: Ta có $2x = 4$.\\n\"},\"event_id\":\"ev_4\"}\n\n".utf8)
                ]
                // Drop TCP cleanly (EOF) WITHOUT `interaction.completed` -> MUST fail N-01 completion gate!
                return .stream(status: 200, headers: ["Content-Type": "text/event-stream"], chunks: chunks, errorAfterChunks: nil)
            } else {
                // GET /v1beta/interactions/int_99?stream=true&last_event_id=ev_4
                let chunks: [Data] = [
                    Data("event: step.delta\nid: ev_5\ndata: {\"event_type\":\"step.delta\",\"delta\":{\"text\":\"FINAL: Vậy $x = 2$.\"},\"event_id\":\"ev_5\"}\n\n".utf8),
                    Data("event: interaction.completed\nid: ev_6\ndata: {\"event_type\":\"interaction.completed\",\"interaction\":{\"id\":\"int_99\"},\"finish_reason\":\"STOP\",\"event_id\":\"ev_6\"}\n\n".utf8)
                ]
                return .stream(status: 200, headers: ["Content-Type": "text/event-stream"], chunks: chunks, errorAfterChunks: nil)
            }
        }

        let signals = LockedTestBox<[InteractionStreamSignal]>([])

        let payload = InteractionRequestPayload(
            model: "gemini-3.8-flash",
            systemInstruction: "Solve clearly.",
            promptText: "Giải $2x = 4$.",
            thinkingLevel: "minimal", // Must be auto-promoted to "low" for gemini-3.8-flash!
            enableCodeExecution: true
        )

        // Verify thinkingLevel guard for gemini-3.8-flash
        XCTAssertEqual(InteractionsAPIClient.sanitizedThinkingLevel("minimal", for: "gemini-3.8-flash"), "low")

        let firstOutcome = await client.createInteractionStream(
            payload: payload,
            apiKey: "key-A",
            onSignal: { sig in signals.withValue { $0.append(sig) } }
        )

        guard case .interrupted(_, let intID, let lastEventID, let partial) = firstOutcome else {
            return XCTFail("Truncated SSE EOF without interaction.completed MUST return .interrupted, got \(firstOutcome)")
        }
        XCTAssertEqual(intID, "int_99")
        XCTAssertEqual(lastEventID, "ev_4")
        XCTAssertTrue(partial.contains("L1: Ta có"))

        let postReq = TransportV4MockProtocol.requests.first
        XCTAssertEqual(postReq?.headers["api-revision"], "2026-05-20")
        XCTAssertEqual(postReq?.headers["x-goog-api-key"], "key-A")
        XCTAssertTrue(signals.current.contains {
            if case .verifyingMath = $0 { return true }
            return false
        })

        // Now resume seamlessly via GET ?stream=true&last_event_id=ev_4
        let resumedOutcome = await client.resumeInteractionStream(
            interactionID: "int_99",
            lastEventID: lastEventID,
            priorAccumulatedText: partial,
            apiKey: "key-A"
        )
        guard case .completed(let finalID, let fullText, let finishReason, let finalEventID) = resumedOutcome else {
            return XCTFail("Expected .completed on resumed stream, got \(resumedOutcome)")
        }
        XCTAssertEqual(finalID, "int_99")
        XCTAssertEqual(finishReason, "STOP")
        XCTAssertEqual(finalEventID, "ev_6")
        XCTAssertEqual(fullText, "TYPE: ESSAY\nL1: Ta có $2x = 4$.\nFINAL: Vậy $x = 2$.")

        let getReq = TransportV4MockProtocol.requests.last
        XCTAssertEqual(getReq?.method, "GET")
        XCTAssertEqual(getReq?.headers["api-revision"], "2026-05-20")
        XCTAssertTrue(getReq?.url.absoluteString.contains("last_event_id=ev_4") ?? false)
    }

    func testCaptivePortalHTML200IsRejectedWithoutPoisoningHealthyKeys() async {
        let net = NetworkQualityActor(startMonitor: false)
        let breaker = CircuitBreakerEngine(store: nil)
        let client = InteractionsAPIClient(
            networkQuality: net,
            protocolClasses: [TransportV4MockProtocol.self]
        )

        TransportV4MockProtocol.reset { _ in
            .http(
                status: 200,
                headers: ["Content-Type": "text/html; charset=utf-8"],
                body: Data("<!DOCTYPE html><html><body>Wi-Fi Login Portal</body></html>".utf8)
            )
        }

        let outcome = await client.createInteractionStream(
            payload: InteractionRequestPayload(model: "gemini-4-hydrogen", systemInstruction: "Hi", promptText: "Test"),
            apiKey: "healthy-key-1"
        )

        guard case .captivePortal = outcome else {
            return XCTFail("Expected .captivePortal on HTTP 200 HTML, got \(outcome)")
        }

        // Captive portal MUST NOT poison the API key!
        await breaker.recordFailure(.captivePortal("portal"), model: "gemini-4-hydrogen", apiKey: "healthy-key-1")
        let keyOpen = await breaker.isKeyOpen(apiKey: "healthy-key-1")
        XCTAssertFalse(keyOpen, "Captive portal must NEVER open the API key breaker")
    }

    // MARK: - 5. CircuitBreakerEngine (.staleResourceScope, RFC 7231 Retry-After, 300s Cap, 503 Storm, 4-Rule Affinity)

    func testCircuitBreakerStaleResourceScopeNeverPoisonsHealthyKey() async {
        let breaker = CircuitBreakerEngine(store: nil)

        let cls403 = CircuitBreakerEngine.classifyHTTPFailure(
            status: 403,
            body: #"{"error":{"code":403,"message":"You do not have permission to access files/xyz999"}}"#,
            hasScopedResourceReference: true
        )
        guard case .staleResourceScope(let kind, _) = cls403 else {
            return XCTFail("Expected .staleResourceScope for key-scoped file_uri 403, got \(cls403)")
        }
        XCTAssertEqual(kind, "file_uri")

        let cooldown = await breaker.recordFailure(cls403, model: "gemini-4-hydrogen", apiKey: "healthy-key-A")
        XCTAssertEqual(cooldown, 0)
        let isOpen = await breaker.isKeyOpen(apiKey: "healthy-key-A")
        XCTAssertFalse(isOpen, "Key-scoped 403 on file_uri MUST NOT poison healthy API key")
    }

    func testCircuitBreakerParsesRFC7231HTTPDateAndCapsRetryAfterAt300Seconds() {
        let now = Date(timeIntervalSince1970: 1_796_535_000) // Sun, 06 Dec 2026 05:30:00 GMT
        let in45s = CircuitBreakerEngine.parseRetryAfter(
            header: "Sun, 06 Dec 2026 05:30:45 GMT",
            now: now
        )
        XCTAssertNotNil(in45s)
        XCTAssertEqual(in45s ?? 0, 45.0, accuracy: 1.5)

        let cappedNumeric = CircuitBreakerEngine.parseRetryAfter(header: "1200", now: now)
        XCTAssertEqual(cappedNumeric, 300.0, "Retry-After MUST be capped at 300 seconds (N-07)")

        let cappedDate = CircuitBreakerEngine.parseRetryAfter(
            header: "Sun, 06 Dec 2026 06:30:00 GMT",
            now: now
        )
        XCTAssertEqual(cappedDate, 300.0, "HTTP-date Retry-After > 300s MUST be capped at 300 seconds")
    }

    func testCircuitBreakerCorrelated503StormAndFourRuleMultiKeyAffinity() async {
        let breaker = CircuitBreakerEngine(store: nil)
        let keys = ["key-A", "key-B"]
        let models = ["gemini-4-hydrogen", "gemini-3.8-flash", "gemini-3.5-flash-lite"]
        let keyAHash = CircuitBreakerEngine.keyHash(for: "key-A")
        let t0 = Date()

        // Rule 1: Pinned to key-A -> 429 on primary model rotates MODEL on key-A FIRST (0B photo re-upload!)
        await breaker.recordFailure(.rateLimitedRPM(retryAfter: 60), model: models[0], apiKey: "key-A", now: t0, jitterRange: 0...0)
        let nextSameKey = await breaker.selectCandidate(keys: keys, modelChain: models, originKeyHash: keyAHash, now: t0)
        XCTAssertEqual(nextSameKey?.apiKey, "key-A", "Rule 1 must rotate model on originKeyHash before switching keys")
        XCTAssertEqual(nextSameKey?.model, "gemini-3.8-flash")
        XCTAssertEqual(nextSameKey?.requiresCrossKeyRehydration, false)

        // Exhaust remaining models on key-A -> Rule 3 fails over to key-B with requiresCrossKeyRehydration = true!
        await breaker.recordFailure(.rateLimitedRPM(retryAfter: 60), model: models[1], apiKey: "key-A", now: t0, jitterRange: 0...0)
        await breaker.recordFailure(.rateLimitedRPM(retryAfter: 60), model: models[2], apiKey: "key-A", now: t0, jitterRange: 0...0)
        let crossKey = await breaker.selectCandidate(keys: keys, modelChain: models, originKeyHash: keyAHash, now: t0)
        XCTAssertEqual(crossKey?.apiKey, "key-B")
        XCTAssertEqual(crossKey?.requiresCrossKeyRehydration, true)

        // Correlated 503 storm (2x within 15s) opens model-wide breaker for 45s!
        await breaker.recordFailure(.serverOverloaded("503"), model: "gemini-3.8-flash", apiKey: "key-A", now: t0)
        let openAfterOne = await breaker.isModelOpen(model: "gemini-3.8-flash", now: t0)
        XCTAssertFalse(openAfterOne)
        await breaker.recordFailure(.serverOverloaded("503"), model: "gemini-3.8-flash", apiKey: "key-B", now: t0.addingTimeInterval(3))
        let openAfterTwo = await breaker.isModelOpen(model: "gemini-3.8-flash", now: t0.addingTimeInterval(4))
        XCTAssertTrue(openAfterTwo, "2x correlated 503 within 15s must open model-wide breaker for 45s")
    }

    func testRehydratedProofContextDropsIncompleteTrailingLineAndStaysUnderBudget() {
        let partial = "@META|v=3|type=ESSAY\n@LINE|id=1.1|text=Ta có $x^2 - 3x = 0$.\n@LINE|id=1.2|text=Suy ra $x = "
        let ctx = RehydratedProofContext.build(
            originalQuestion: "Giải phương trình $x^2 - 3x = 0$",
            ocrHint: "x^2 - 3x = 0",
            partialWireText: partial,
            speaksVietnamese: true
        )
        XCTAssertEqual(ctx.lastCompleteLineID, "LINE 1.1")
        XCTAssertFalse(ctx.preservedCompletedPrefix.contains("id=1.2"), "Trailing incomplete line must be trimmed")
        XCTAssertLessThanOrEqual(ctx.prompt.utf8.count, RehydratedProofContext.maxUTF8Bytes)
    }

    // MARK: - 6. LocalStoreActor (SQLite3 WAL + FTS5 LaTeX-Safe Search + Outbox CRUD)

    func testLocalStoreSQLiteWALAndFTS5LaTeXSafeSearchAndOutboxPersistence() async throws {
        let tempDB = FileManager.default.temporaryDirectory
            .appendingPathComponent("ov-store-v4-\(UUID().uuidString).sqlite")
        defer { cleanupSQLiteFiles(at: tempDB) }

        let store = LocalStoreActor(databaseURL: tempDB)
        let mode = try await store.currentJournalMode()
        XCTAssertEqual(mode, "wal", "LocalStoreActor MUST enable SQLite WAL mode")

        let convID = UUID()
        let turnID = UUID()
        try await store.upsertConversation(StoredConversationRecord(
            id: convID,
            title: "Tích phân bất định",
            createdAt: Date(),
            lastActivityAt: Date()
        ))

        let page = StoredTurnPageRecord(
            turnID: turnID,
            pageIndex: 1,
            sha256: "deadbeef01234567",
            fileName: "deadbeef.jpg",
            width: 1440,
            height: 1080,
            qualityScore: 185.0,
            ocrText: #"Tính tích phân \int_0^1 (x^2 - 3x)\,dx"#
        )
        try await store.upsertTurn(
            StoredTurnRecord(
                id: turnID,
                conversationID: convID,
                epoch: 7,
                role: "assistant",
                promptText: "Giải phương trình x^2 - 3x = 0",
                modelUsed: "gemini-4-hydrogen"
            ),
            pages: [page],
            plainSolutionText: "Tích phân của x^2 - 3x trên đoạn từ 0 đến 1."
        )

        // LaTeX operators (`^`, `-`, `\`, `"`, `*`, `(`, `)`, `:`) MUST NEVER throw `fts5: syntax error`!
        let latexHits = try await store.searchTurns(query: #"x^2 - 3x"#, limit: 10)
        XCTAssertEqual(latexHits.count, 1)
        XCTAssertEqual(latexHits.first?.turnID, turnID)

        let hostileHits = try await store.searchTurns(query: #"\frac{1}{x} * "NOT" (a:b) ^ ---"#, limit: 10)
        XCTAssertNotNil(hostileHits)

        // Vietnamese diacritic-insensitive FTS5 (`unicode61 remove_diacritics 2`)
        let vnHits = try await store.searchTurns(query: "tich phan", limit: 10)
        XCTAssertEqual(vnHits.count, 1)
        XCTAssertEqual(vnHits.first?.conversationID, convID)

        // Outbox persistence & incremental cursor updates
        let outboxKey = "req-\(UUID().uuidString)"
        try await store.upsertOutbox(OutboxRecord(
            idempotencyKey: outboxKey,
            turnID: turnID,
            conversationID: convID,
            status: .pending,
            payloadManifestJSON: #"{"prompt":"Giải bài 1"}"#
        ))
        try await store.updateUploadOffset(
            idempotencyKey: outboxKey,
            sessionURL: "https://generativelanguage.googleapis.com/upload/v1beta/files?upload_id=9",
            uploadedBytes: 262_144,
            fileURI: nil,
            fileURIExpiresAt: nil
        )
        try await store.updateStreamCursor(
            idempotencyKey: outboxKey,
            interactionID: "int_55",
            lastEventID: "ev_12",
            partialWireText: "@LINE|id=1.1|text=Bước 1\n",
            lastCompleteLineID: "LINE 1.1",
            originKeyHash: "abc123"
        )

        let pending = try await store.pendingOutboxRequests(asOf: Date().addingTimeInterval(5))
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.uploadedBytes, 262_144)
        XCTAssertEqual(pending.first?.interactionID, "int_55")
        XCTAssertEqual(pending.first?.lastEventID, "ev_12")

        try await store.markOutboxCompleted(idempotencyKey: outboxKey)
        let pendingAfterDone = try await store.pendingOutboxRequests(asOf: Date().addingTimeInterval(5))
        XCTAssertTrue(pendingAfterDone.isEmpty)

        // Perceptual cache Hamming-distance lookup
        try await store.upsertPerceptualCache(PerceptualCacheRecord(
            dHash: "00000000000000ff",
            ocrHash: "h1",
            turnID: turnID,
            essayIRJSON: #"{"ok":true}"#
        ))
        let nearHit = try await store.lookupPerceptualCache(dHash: "00000000000000fe", maxHammingDistance: 4)
        XCTAssertEqual(nearHit?.turnID, turnID)
    }

    // MARK: - 7. NetworkQualityActor & ConversationManager Async Photo Loading

    func testNetworkQualityHTTP3BlocklistAndHandoverGrace() async {
        let net = NetworkQualityActor(startMonitor: false)
        await net.simulatePathUpdate(satisfied: true, interfaceKind: .wifi, signature: "wifi|school")
        var allowH3 = await net.shouldAssumeHTTP3()
        XCTAssertTrue(allowH3)

        // 2 consecutive QUIC timeouts downgrade path to HTTP/2
        await net.recordQUICConnectTimeout()
        await net.recordQUICConnectTimeout()
        allowH3 = await net.shouldAssumeHTTP3()
        XCTAssertFalse(allowH3)

        // Switching to cellular resets HTTP/3 eligibility on new path
        await net.simulatePathUpdate(satisfied: true, interfaceKind: .cellular, isExpensive: true, signature: "cell|5g")
        allowH3 = await net.shouldAssumeHTTP3()
        XCTAssertTrue(allowH3)

        // Transient handover drop recovers inside grace window
        await net.simulatePathUpdate(satisfied: false, interfaceKind: .none, signature: "none")
        Task {
            try? await Task.sleep(nanoseconds: 80_000_000)
            await net.simulatePathUpdate(satisfied: true, interfaceKind: .cellular, isExpensive: true, signature: "cell|4g")
        }
        let recovered = await net.waitForPathSatisfaction(graceSeconds: 1.5)
        XCTAssertTrue(recovered)
    }

    @MainActor
    func testConversationManagerLoadsPhotoAsynchronouslyAndPersistsSHA256Index() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ov-conv-v4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let jpeg = try XCTUnwrap(makePatternJPEG(width: 400, height: 300, striped: true))
        let manager = ConversationManager(storageDirectory: tempDir, loadAsynchronously: false)
        manager.addUserMessage("Giải bài 1", photoData: jpeg)
        await manager.flushPendingSaves()

        let reloaded = ConversationManager(storageDirectory: tempDir, loadAsynchronously: true)
        await reloaded.waitForInitialLoad()
        XCTAssertTrue(reloaded.isLoaded)

        // Adding the exact same photo after relaunch deduplicates via persisted SHA-256 index.
        reloaded.addUserMessage("Hỏi tiếp về ảnh cũ", photoData: jpeg)
        XCTAssertEqual(reloaded.totalPhotoCount, 1, "Persisted SHA-256 index must deduplicate identical photo across launches")

        let firstMsg = try XCTUnwrap(reloaded.currentConversation?.messages.first)
        let loadedBytes = await reloaded.loadPhotoData(for: firstMsg)
        XCTAssertNotNil(loadedBytes)
    }

    // MARK: - Synthetic Test Asset Builders

    private func makePatternJPEG(width: Int, height: Int, striped: Bool) -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let img = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            if striped {
                UIColor.black.setFill()
                for x in stride(from: 8, to: width - 8, by: 12) {
                    ctx.fill(CGRect(x: x, y: 20, width: 4, height: height - 40))
                }
            }
        }
        return img.jpegData(compressionQuality: 0.9)
    }

    /// Injects bloated APP1 (EXIF with configurable orientation), APP2 (ICC), and COM segments into a real JPEG.
    private func makeSyntheticJPEGWithMetadata(orientation: Int, bloatBytes: Int) throws -> Data {
        let base = try XCTUnwrap(makePatternJPEG(width: 128, height: 128, striped: true))
        XCTAssertEqual(base[0], 0xFF)
        XCTAssertEqual(base[1], 0xD8)

        var out = Data([0xFF, 0xD8])

        // Bloated APP1 EXIF segment with valid little-endian TIFF Orientation tag + dummy thumbnail padding
        var exifPayload = Data([
            0x45, 0x78, 0x69, 0x66, 0x00, 0x00, // "Exif\0\0"
            0x49, 0x49,                         // "II"
            0x2A, 0x00,                         // 42
            0x08, 0x00, 0x00, 0x00,             // IFD0 offset 8
            0x01, 0x00,                         // 1 entry
            0x12, 0x01,                         // Tag 0x0112 Orientation
            0x03, 0x00,                         // SHORT
            0x01, 0x00, 0x00, 0x00,             // Count 1
            UInt8(orientation), 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00              // Next IFD 0
        ])
        exifPayload.append(Data(repeating: 0xAA, count: bloatBytes))
        let app1Len = UInt16(exifPayload.count + 2)
        out.append(contentsOf: [0xFF, 0xE1, UInt8(app1Len >> 8), UInt8(app1Len & 0xFF)])
        out.append(exifPayload)

        // APP2 ICC dummy profile (256 B)
        let app2Payload = Data(repeating: 0x55, count: 256)
        let app2Len = UInt16(app2Payload.count + 2)
        out.append(contentsOf: [0xFF, 0xE2, UInt8(app2Len >> 8), UInt8(app2Len & 0xFF)])
        out.append(app2Payload)

        // COM comment segment
        let comPayload = Data("Synthetic camera metadata comment".utf8)
        let comLen = UInt16(comPayload.count + 2)
        out.append(contentsOf: [0xFF, 0xFE, UInt8(comLen >> 8), UInt8(comLen & 0xFF)])
        out.append(comPayload)

        // Append original JPEG body (after SOI)
        out.append(base.dropFirst(2))
        return out
    }

    private func cleanupSQLiteFiles(at url: URL) {
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            try? fm.removeItem(atPath: url.path + suffix)
        }
    }
}

// OpenVision - GeminiLiveService.swift
// v4.0 Resilient Gemini Transport Service:
// - 100% Zero-Quality-Loss media upload (LosslessJPEGMetadataStripper + Binary Resumable Files API 256 KiB chunks).
// - Primary plane: Gemini Interactions API (`Api-Revision: 2026-05-20`, store+background+last_event_id resume)
//   with seamless capability downgrade to `:streamGenerateContent?alt=sse`.
// - 4-Rule Multi-Key Affinity (same-key model-first rotation -> GET cursor pinning -> ~2 KB UTF-8
//   RehydratedProofContext cross-key failover -> .staleResourceScope guard).
// - Closes N-01..N-09 while preserving backward-compatible callbacks/signatures for existing callers.

import Foundation
import Network
import UIKit
import AVFoundation

/// Real-time transport & model status emitted by `GeminiLiveService` for live UI + spoken progress.
/// Existing 5 cases preserved intact for backward compatibility with callers switching exhaustively.
enum GeminiLiveStatus: Equatable, Sendable {
    case preparingImage
    case uploading(progress: Double, kilobytes: Int)
    case waitingForModel(model: String, keyLabel: String)
    case streaming(model: String)
    case retrying(code: String, reason: String, spokenCue: String)
}

/// Machine-readable cause of the final failure so the app always reports the real root cause.
/// Existing 7 cases preserved intact for backward compatibility with callers switching exhaustively.
enum GeminiFailureKind: Equatable, Sendable {
    case offline
    case rateLimited
    case serverOverloaded
    case badAPIKey
    case modelUnavailable
    case network
    case blockedOrInvalid
}

/// Granular v4.0 failure detail supplementing `GeminiFailureKind` without breaking exhaustive switches.
public enum GeminiFailureDetail: Equatable, Sendable {
    case offline
    case captivePortal
    case truncatedStream
    case rateLimited
    case serverOverloaded
    case badAPIKey
    case modelUnavailable
    case staleResource
    case timeout
    case network
    case blockedOrInvalid
}

/// Rich v4.0 Continuous Spoken Pipeline Telemetry events emitted throughout every turn lifecycle.
public enum GeminiTelemetryEvent: Equatable, Sendable {
    case preparingLosslessMedia(pageCount: Int, totalKB: Int)
    case uploadStarted(totalKB: Int, resumedFromKB: Int)
    case uploadProgress(percent: Int, uploadedKB: Int, totalKB: Int, resumed: Bool)
    case uploadInterruptedResuming(percent: Int, attempt: Int)
    case uploadCompleted(totalKB: Int, fromCache: Bool)
    case handoverWaiting(graceSeconds: Int)
    case waitingForModel(model: String, keyLabel: String)
    case verifyingMath(toolName: String)
    case reasoningHeartbeat(elapsedSeconds: Int)
    case streamingStarted(model: String)
    case streamingProgress(receivedChars: Int, completedLines: Int)
    case resumingStream(interactionID: String, lastEventID: String?)
    case keyFailoverRehydrating(fromKeyLabel: String, toKeyLabel: String)
    case modelFallback(fromModel: String, toModel: String, reasonCode: String)
    case streamingCompleted(model: String, finishReason: String)
    case captivePortalDetected
    case queuedOffline(idempotencyKey: String)
    case failed(detail: GeminiFailureDetail, message: String)
}

/// Compact (~1.5-2.4 KB UTF-8) text-only continuation context for Rule 3 cross-key failover (0 B image re-upload).
public struct RehydratedProofContext: Equatable, Sendable {
    public static let maxUTF8Bytes = 2400

    public let prompt: String
    public let lastCompleteLineID: String?
    public let preservedCompletedPrefix: String

    public init(prompt: String, lastCompleteLineID: String?, preservedCompletedPrefix: String) {
        self.prompt = prompt
        self.lastCompleteLineID = lastCompleteLineID
        self.preservedCompletedPrefix = preservedCompletedPrefix
    }

    /// Trims any incomplete trailing line after the last newline and builds a bounded UTF-8 continuation prompt.
    public static func build(
        originalQuestion: String,
        ocrHint: String? = nil,
        partialWireText: String,
        speaksVietnamese: Bool
    ) -> RehydratedProofContext {
        let completedPrefix = trimToLastCompleteLine(partialWireText)
        let lastLineID = extractLastLineID(from: completedPrefix)

        var sections: [String] = []
        sections.append("QUESTION: \(originalQuestion.prefix(320))")
        if let ocr = ocrHint?.trimmingCharacters(in: .whitespacesAndNewlines), !ocr.isEmpty {
            sections.append("OCR_HINT: \(ocr.prefix(420))")
        }
        if !completedPrefix.isEmpty {
            let tailWindow = String(completedPrefix.suffix(1100))
            sections.append("ALREADY_DELIVERED:\n\(tailWindow)")
        }
        let anchor = lastLineID.map { " (after \($0))" } ?? ""
        if speaksVietnamese {
            sections.append("INSTRUCTION: Tiếp tục giải chính xác ngay sau dòng cuối cùng đã gửi\(anchor). Tuyệt đối không lặp lại các bước trước và giữ nguyên định dạng đầu ra.")
        } else {
            sections.append("INSTRUCTION: Continue solving immediately after the last delivered line\(anchor). Do not repeat earlier steps and keep the same output format.")
        }

        var combined = sections.joined(separator: "\n")
        if combined.utf8.count > maxUTF8Bytes {
            combined = truncateUTF8(combined, maxBytes: maxUTF8Bytes)
        }
        return RehydratedProofContext(
            prompt: combined,
            lastCompleteLineID: lastLineID,
            preservedCompletedPrefix: completedPrefix
        )
    }

    public static func trimToLastCompleteLine(_ text: String) -> String {
        guard let lastNewline = text.lastIndex(of: "\n") else { return "" }
        return String(text[...lastNewline])
    }

    public static func extractLastLineID(from completedText: String) -> String? {
        let lines = completedText.split(separator: "\n", omittingEmptySubsequences: true)
        for rawLine in lines.reversed() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("@LINE|"), let range = line.range(of: "id=") {
                let tail = line[range.upperBound...]
                let idVal = tail.prefix { $0 != "|" && !$0.isWhitespace }
                if !idVal.isEmpty { return "LINE \(idVal)" }
            }
            if line.hasPrefix("L"), let colon = line.firstIndex(of: ":") {
                let token = String(line[..<colon])
                if token.dropFirst().allSatisfy(\.isNumber) && !token.dropFirst().isEmpty {
                    return token
                }
            }
            if line.hasPrefix("Q"), let colon = line.firstIndex(of: ":") {
                let token = String(line[..<colon])
                if token.dropFirst().allSatisfy(\.isNumber) && !token.dropFirst().isEmpty {
                    return token
                }
            }
        }
        return nil
    }

    private static func truncateUTF8(_ input: String, maxBytes: Int) -> String {
        var result = ""
        var byteCount = 0
        for char in input {
            let charBytes = String(char).utf8.count
            if byteCount + charBytes > maxBytes { break }
            result.append(char)
            byteCount += charBytes
        }
        return result
    }
}

/// Prepared off-main-thread lossless media bundle ready to be referenced across retries without re-encoding (N-04).
private struct PreparedMediaItem: Sendable {
    let data: Data
    let mimeType: String
    let sha256: String
    let displayName: String
    let ocrPreview: String?
    let isAudio: Bool
}

/// Bridge delegate for fallback `:streamGenerateContent?alt=sse` providing real task cancellation,
/// redirect blocking, passive metrics, and upload progress tracking.
private final class FallbackStreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let allowedHost: String
    private let onUploadActivity: (@Sendable () -> Void)?
    private let onUploadProgress: (@Sendable (Double) -> Void)?
    private let onSample: (@Sendable (TransportTransactionSample) -> Void)?

    private let lock = NSLock()
    private var responseContinuation: CheckedContinuation<HTTPURLResponse, Error>?
    private var bufferedResponse: Result<HTTPURLResponse, Error>?
    private var bodyContinuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var _blockedRedirect: URL?
    private var _receivedResponse = false
    private var lastReportedBucket: Int = -1

    let bodyStream: AsyncThrowingStream<Data, Error>

    init(
        allowedHost: String,
        onUploadActivity: (@Sendable () -> Void)? = nil,
        onUploadProgress: (@Sendable (Double) -> Void)? = nil,
        onSample: (@Sendable (TransportTransactionSample) -> Void)? = nil
    ) {
        self.allowedHost = allowedHost.lowercased()
        self.onUploadActivity = onUploadActivity
        self.onUploadProgress = onUploadProgress
        self.onSample = onSample
        var captured: AsyncThrowingStream<Data, Error>.Continuation?
        self.bodyStream = AsyncThrowingStream { cont in captured = cont }
        self.bodyContinuation = captured
    }

    var blockedRedirect: URL? { lock.withLock { _blockedRedirect } }

    func waitForResponse() async throws -> HTTPURLResponse {
        try await withCheckedThrowingContinuation { cont in
            let ready: Result<HTTPURLResponse, Error>? = lock.withLock {
                if let buffered = bufferedResponse {
                    bufferedResponse = nil
                    return buffered
                }
                responseContinuation = cont
                return nil
            }
            if let ready { cont.resume(with: ready) }
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url,
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              host == allowedHost else {
            if let bad = request.url { lock.withLock { _blockedRedirect = bad } }
            AppLog.warning(.gemini, "Blocked cross-host redirect on streamGenerateContent (possible captive portal)")
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        if bytesSent > 0 {
            onUploadActivity?()
        }
        guard totalBytesExpectedToSend > 0 else { return }
        let fraction = min(1.0, max(0.0, Double(totalBytesSent) / Double(totalBytesExpectedToSend)))
        let bucket = fraction >= 0.999 ? 10 : Int(fraction * 4.0)
        let shouldEmit = lock.withLock { () -> Bool in
            guard bucket > lastReportedBucket else { return false }
            lastReportedBucket = bucket
            return true
        }
        if shouldEmit {
            onUploadProgress?(fraction)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            let err = URLError(.badServerResponse)
            let cont = lock.withLock { () -> CheckedContinuation<HTTPURLResponse, Error>? in
                let c = responseContinuation
                responseContinuation = nil
                if c == nil && bufferedResponse == nil { bufferedResponse = .failure(err) }
                return c
            }
            cont?.resume(throwing: err)
            bodyContinuation?.finish(throwing: err)
            completionHandler(.cancel)
            return
        }
        let cont = lock.withLock { () -> CheckedContinuation<HTTPURLResponse, Error>? in
            _receivedResponse = true
            let c = responseContinuation
            responseContinuation = nil
            if c == nil && bufferedResponse == nil { bufferedResponse = .success(http) }
            return c
        }
        cont?.resume(returning: http)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        bodyContinuation?.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let fallbackError: Error = error ?? URLError(.badServerResponse)
        let pending = lock.withLock { () -> CheckedContinuation<HTTPURLResponse, Error>? in
            let c = responseContinuation
            responseContinuation = nil
            if c == nil && !_receivedResponse && bufferedResponse == nil {
                bufferedResponse = .failure(fallbackError)
            }
            return c
        }
        if let error {
            pending?.resume(throwing: error)
            bodyContinuation?.finish(throwing: error)
        } else {
            pending?.resume(throwing: fallbackError)
            bodyContinuation?.finish()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        if let sample = TransportTransactionSample(metrics: metrics) {
            onSample?(sample)
        }
    }
}

private final class FallbackWatchdogClock: @unchecked Sendable {
    private let lock = NSLock()
    private var lastTouch = Date()
    private var limitSeconds: TimeInterval = 15.0
    private var timedOutReason: String?

    func configure(limit: TimeInterval) {
        lock.withLock {
            limitSeconds = limit
            lastTouch = Date()
        }
    }

    func touch() {
        lock.withLock { lastTouch = Date() }
    }

    func checkExpired() -> String? {
        lock.withLock {
            if Date().timeIntervalSince(lastTouch) >= limitSeconds {
                let reason = "SSE watchdog timeout (\(Int(limitSeconds))s)"
                timedOutReason = reason
                return reason
            }
            return nil
        }
    }

    var reason: String? { lock.withLock { timedOutReason } }
}

@MainActor
final class GeminiLiveService: ObservableObject {
    // MARK: - Singleton

    static let shared = GeminiLiveService()

    // MARK: - Published State

    @Published var connectionState: AIConnectionState = .disconnected
    @Published var isProcessing: Bool = false
    @Published var isModelSpeaking: Bool = false
    @Published var lastError: String?
    @Published private(set) var lastFailureKind: GeminiFailureKind?
    @Published private(set) var lastFailureDetail: GeminiFailureDetail?

    /// Diagnostics for Debug -> "Câu trả lời thô" inspector (PLAN.md §4.7).
    @Published private(set) var lastRawReply: String = ""
    @Published private(set) var lastFinishReason: String?
    @Published private(set) var lastUsedModel: String?
    @Published private(set) var lastInteractionID: String?

    // MARK: - Endpoint & Dec 2026 Models (N-02, Settings-overridable)

    nonisolated static let apiHost = "generativelanguage.googleapis.com"
    nonisolated static let defaultModelChain = [
        "gemini-4-hydrogen",
        "gemini-3.8-flash",
        "gemini-3.5-flash-lite",
        "gemini-3.1-flash-lite"
    ]
    private nonisolated static let customModelChainDefaultsKey = "openvision.v4.customModelChain"

    /// Settings-overridable active model chain (Dec 2026 default).
    nonisolated static var modelChain: [String] {
        get {
            if let saved = UserDefaults.standard.stringArray(forKey: customModelChainDefaultsKey) {
                let cleaned = saved.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                if !cleaned.isEmpty { return cleaned }
            }
            return defaultModelChain
        }
        set {
            let cleaned = newValue.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if cleaned.isEmpty {
                UserDefaults.standard.removeObject(forKey: customModelChainDefaultsKey)
            } else {
                UserDefaults.standard.set(cleaned, forKey: customModelChainDefaultsKey)
            }
        }
    }

    nonisolated static var modelName: String { modelChain.first ?? defaultModelChain[0] }

    /// Payloads strictly larger than 128 KiB upload as raw binary via Gemini Resumable Files API (N-08).
    nonisolated static let resumableUploadThresholdBytes = 128 * 1024

    // MARK: - Multi-turn Conversation History

    /// Entries kept for follow-up questions: 3 user/model exchanges (Blueprint lesson 7).
    static let maxHistoryEntries = 6

    private var conversationHistory: [[String: Any]] = []
    var conversationHistoryCount: Int { conversationHistory.count }

    /// Test & runtime overrides (backward compatible).
    var perPhotoCleanContextOverride: Bool?
    var uploadProfileOverride: PhotoUploadProfile?
    var networkReachableOverride: Bool?
    var modelChainOverride: [String]?
    var useInteractionsAPI: Bool = true
    var useResumableFilesUpload: Bool = true
    var handoverGraceSeconds: TimeInterval = NetworkQualityActor.defaultHandoverGraceSeconds

    // v4.0 Actor Dependencies
    private let networkQuality: NetworkQualityActor
    private let circuitBreaker: CircuitBreakerEngine
    private let resumableUploader: ResumableFilesUploader
    private let interactionsClient: InteractionsAPIClient
    private let localStore: any LocalStoring

    // Key-affinity & stateful interaction tracking
    private var originKeyHash: String?
    private var interactionsEndpointSupported = true
    private var interactionsBackgroundSupported = true
    private var codeExecutionSupported = true

    public func clearConversationHistory() {
        conversationHistory.removeAll()
        imageFingerprintInHistory = nil
        lastInteractionID = nil
        originKeyHash = nil
    }

    /// Continue a past conversation from History preserving latest problem photo & v2.1/v4 format.
    func seedHistory(from messages: [(isUser: Bool, text: String, reading: ReadingRecord?, photoData: Data?)]) {
        clearConversationHistory()
        let recent = Array(messages.suffix(Self.maxHistoryEntries))
        let lastPhotoIdx = recent.lastIndex { $0.isUser && $0.photoData != nil }
        var turns: [[String: Any]] = []
        var preservedPhoto: Data?

        for (idx, message) in recent.enumerated() {
            if message.isUser {
                let attachPhoto: Data?
                if let data = message.photoData, !data.isEmpty,
                   (!usePerPhotoCleanContext || idx == lastPhotoIdx) {
                    attachPhoto = data
                    preservedPhoto = data
                } else {
                    attachPhoto = nil
                }
                turns.append(Self.userTurn(text: message.text, imageData: attachPhoto))
            } else {
                let modelText = message.reading.map { AnswerFormat.text(for: $0) }
                    ?? AnswerFormat.text(forLegacyHistory: message.text)
                turns.append(Self.modelTurn(text: modelText, signature: nil))
            }
        }
        while let first = turns.first, (first["role"] as? String) != "user" { turns.removeFirst() }
        conversationHistory = turns
        if let preservedPhoto {
            imageFingerprintInHistory = PhotoPayload.fingerprint(preservedPhoto)
        }
    }

    func seedHistory(from messages: [(isUser: Bool, text: String, reading: ReadingRecord?)]) {
        seedHistory(from: messages.map { (isUser: $0.isUser, text: $0.text, reading: $0.reading, photoData: nil) })
    }

    func seedHistory(from messages: [(isUser: Bool, text: String)]) {
        seedHistory(from: messages.map { (isUser: $0.isUser, text: $0.text, reading: nil, photoData: nil) })
    }

    // MARK: - Callbacks

    var onTextReceived: ((String) -> Void)?
    var onAudioReceived: ((Data) -> Void)?
    var onTurnComplete: (() -> Void)?
    var onInputTranscription: ((String) -> Void)?
    var onOutputTranscription: ((String) -> Void)?
    var onConnectionStateChanged: ((AIConnectionState) -> Void)?
    var onDisconnected: (() -> Void)?

    var agentMessageCallback: ((String) -> Void)?
    var processingChangedCallback: ((Bool) -> Void)?
    var onPartialAnswer: ((ParsedAnswer) -> Void)?
    /// v4.0 streaming callback for `EssayWireV3` replies (never routes raw `@META|` tags through `AnswerFormat`).
    var onPartialEssayWire: ((EssayProofIR) -> Void)?
    var onAnswerComplete: ((_ raw: String, _ finishReason: String?) -> Void)?
    var onCaptureRequested: ((_ question: String) async -> Data?)?
    var onStatusUpdate: ((GeminiLiveStatus) -> Void)?

    /// v4.0 rich telemetry stream feeding Continuous Spoken Pipeline Telemetry.
    var onTelemetryEvent: ((GeminiTelemetryEvent) -> Void)?

    // MARK: - Active Request Tracking

    private var activeTask: Task<Void, Error>?
    private var pendingResetTask: Task<Void, Never>?
    private var pendingSessionUpdateTask: Task<Void, Never>?

    private init() {
        self.networkQuality = .shared
        self.circuitBreaker = .shared
        self.localStore = LocalStoreActor.shared
        self.resumableUploader = ResumableFilesUploader(
            store: LocalStoreActor.shared,
            networkQuality: .shared
        )
        self.interactionsClient = InteractionsAPIClient(networkQuality: .shared)
        // Warm up NetworkQualityActor early so NWPathMonitor state is populated before turn 1.
        Task { [networkQuality, circuitBreaker] in
            _ = await networkQuality.currentSnapshot()
            await circuitBreaker.hydrateIfNeeded()
        }
    }

    /// Designated test initializer allowing isolated store, network actor, breaker, and mock URLProtocol injection.
    init(
        networkQuality: NetworkQualityActor,
        circuitBreaker: CircuitBreakerEngine,
        localStore: any LocalStoring,
        protocolClasses: [AnyClass] = []
    ) {
        self.networkQuality = networkQuality
        self.circuitBreaker = circuitBreaker
        self.localStore = localStore
        self.resumableUploader = ResumableFilesUploader(
            store: localStore,
            networkQuality: networkQuality,
            protocolClasses: protocolClasses
        )
        self.interactionsClient = InteractionsAPIClient(
            networkQuality: networkQuality,
            protocolClasses: protocolClasses
        )
        self.urlProtocolClasses = protocolClasses
        self.session = Self.makeSession(protocolClasses: protocolClasses)
    }

    // MARK: - Connection Lifecycle & Pre-Warming

    func connect() async throws {
        let keys = getAvailableKeyList()
        guard !keys.isEmpty else {
            throw AIBackendError.notConfigured
        }
        await circuitBreaker.hydrateIfNeeded()
        connectionState = .connected
        onConnectionStateChanged?(connectionState)
        AppLog.info(.gemini, "Connected to v4 resilient Gemini transport with \(keys.count) API key(s)")
    }

    func disconnect() async {
        guard connectionState != .disconnected || activeTask != nil else { return }
        AppLog.info(.gemini, "Disconnecting Gemini service")
        requestGeneration += 1
        activeTask?.cancel()
        activeTask = nil
        isProcessing = false
        isModelSpeaking = false
        connectionState = .disconnected
        onConnectionStateChanged?(connectionState)
        processingChangedCallback?(false)
        onDisconnected?()
    }

    func interrupt() async {
        AppLog.info(.gemini, "Interrupted in-flight Gemini request")
        requestGeneration += 1
        activeTask?.cancel()
        activeTask = nil
        isProcessing = false
        isModelSpeaking = false
        processingChangedCallback?(false)
    }

    /// Pre-warms DNS + TLS 1.3 / HTTP/3 QUIC connection while glasses photo transfers over Bluetooth.
    func prewarmConnection() async {
        guard let url = URL(string: "https://\(Self.apiHost)/v1beta/models?pageSize=1") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 4.0
        request.assumesHTTP3Capable = await networkQuality.shouldAssumeHTTP3()
        let prewarmRequest = request
        let activeSession = session
        Task.detached(priority: .utility) {
            let task = activeSession.dataTask(with: prewarmRequest) { _, _, _ in }
            task.resume()
        }
    }

    /// Runs a lightweight live probe for `ConnectionHealthCheckService`.
    func probeNetworkHealth() async -> ConnectionProbeResult {
        let firstKey = getAvailableKeyList().first
        return await networkQuality.probeConnection(apiKey: firstKey, protocolClasses: urlProtocolClasses)
    }

    /// Returns the number of configured API keys whose Key Breaker is currently healthy.
    func healthyAPIKeyCount() async -> Int {
        await circuitBreaker.healthyKeyCount(from: getAvailableKeyList())
    }

    // MARK: - Messaging Entrypoints

    func sendText(_ text: String) async throws {
        try await sendRESTMessage(text, imageData: nil)
    }

    /// Primary solver entrypoint (backward-compatible signature): sends wearer's words + optional full-quality photo.
    /// Applies 100% Zero-Quality-Loss lossless metadata stripping & Binary Resumable Upload (>128 KiB).
    func sendRESTMessage(_ text: String, imageData: Data?) async throws {
        activeTask?.cancel()
        requestGeneration += 1
        let generation = requestGeneration
        isProcessing = true
        processingChangedCallback?(true)
        lastError = nil
        lastFailureKind = nil
        lastFailureDetail = nil

        let task = Task<Void, Error> { @MainActor [weak self] in
            guard let self else { throw CancellationError() }
            try await self.executeTurn(
                text: text,
                rawImageData: imageData,
                bundle: nil,
                audio: nil,
                complexity: .auto,
                epoch: TurnEpoch(value: UInt64(generation)),
                conversationID: UUID(),
                idempotencyKey: UUID().uuidString,
                generation: generation
            )
        }
        activeTask = task

        defer {
            if generation == requestGeneration {
                activeTask = nil
                isProcessing = false
                processingChangedCallback?(false)
            }
        }

        try await task.value
    }

    /// v4.0 multi-page zero-quality-loss turn entrypoint supporting `CaptureBundle` (1..4 pages),
    /// hardware AAC `.m4a` audio (`EncodedAudioPayload`), `TurnEpoch`, and durable SQLite Outbox tracking.
    func sendBundleTurn(
        prompt: String,
        bundle: CaptureBundle?,
        audio: EncodedAudioPayload? = nil,
        complexity: MathComplexityHint = .auto,
        epoch: TurnEpoch = TurnEpoch(0),
        conversationID: UUID = UUID(),
        idempotencyKey: String? = nil
    ) async throws {
        activeTask?.cancel()
        requestGeneration += 1
        let generation = requestGeneration
        isProcessing = true
        processingChangedCallback?(true)
        lastError = nil
        lastFailureKind = nil
        lastFailureDetail = nil

        let resolvedKey = idempotencyKey ?? UUID().uuidString
        let task = Task<Void, Error> { @MainActor [weak self] in
            guard let self else { throw CancellationError() }
            try await self.executeTurn(
                text: prompt,
                rawImageData: nil,
                bundle: bundle,
                audio: audio,
                complexity: complexity,
                epoch: epoch,
                conversationID: conversationID,
                idempotencyKey: resolvedKey,
                generation: generation
            )
        }
        activeTask = task

        defer {
            if generation == requestGeneration {
                activeTask = nil
                isProcessing = false
                processingChangedCallback?(false)
            }
        }

        try await task.value
    }

    /// Flushes pending offline Outbox entries once `NWPathMonitor` reports connectivity.
    func flushPendingOutbox() async {
        guard await checkReachabilityWithHandoverGrace(generation: requestGeneration) else { return }
        guard let pending = try? await localStore.pendingOutboxRequests(asOf: Date()), !pending.isEmpty else {
            return
        }
        AppLog.info(.gemini, "Found \(pending.count) pending Outbox request(s) ready to resume")
        for record in pending {
            guard !Task.isCancelled else { break }
            guard let manifestData = record.payloadManifestJSON.data(using: .utf8),
                  let manifest = try? JSONDecoder().decode(OutboxPayloadManifest.self, from: manifestData) else {
                try? await localStore.markOutboxFailed(
                    idempotencyKey: record.idempotencyKey,
                    attemptCount: record.attemptCount + 1,
                    nextRetryAt: Date().addingTimeInterval(3600),
                    permanent: true
                )
                continue
            }
            var rawImage: Data?
            if let path = manifest.firstImagePath, !path.isEmpty {
                rawImage = try? Data(contentsOf: URL(fileURLWithPath: path))
            }
            do {
                try await sendRESTMessage(manifest.prompt, imageData: rawImage)
                try? await localStore.markOutboxCompleted(idempotencyKey: record.idempotencyKey)
            } catch {
                let nextAttempt = record.attemptCount + 1
                let delay = min(300.0, pow(2.0, Double(nextAttempt)) * 5.0)
                try? await localStore.markOutboxFailed(
                    idempotencyKey: record.idempotencyKey,
                    attemptCount: nextAttempt,
                    nextRetryAt: Date().addingTimeInterval(delay),
                    permanent: nextAttempt >= 6
                )
            }
        }
    }

    // MARK: - Core Turn Execution (Shared Outer Deadline Across [[CAPTURE]], N-07)

    private struct OutboxPayloadManifest: Codable {
        let prompt: String
        let firstImagePath: String?
    }

    private struct TurnResult {
        var rawText: String
        var sentImage: Data?
        var sentFileURIs: [(uri: String, mimeType: String)] = []
        var signature: String? = nil
        var finishReason: String? = nil
        var interactionID: String? = nil
    }

    private func executeTurn(
        text: String,
        rawImageData: Data?,
        bundle: CaptureBundle?,
        audio: EncodedAudioPayload?,
        complexity: MathComplexityHint,
        epoch: TurnEpoch,
        conversationID: UUID,
        idempotencyKey: String,
        generation: Int
    ) async throws {
        if let pending = pendingResetTask {
            await pending.value
            pendingResetTask = nil
        }
        if let pendingSession = pendingSessionUpdateTask {
            await pendingSession.value
            pendingSessionUpdateTask = nil
        }

        guard !getAvailableKeyList().isEmpty else {
            lastError = "Chưa có API key Gemini — vào Cài đặt → Gemini để dán key"
            lastFailureKind = .badAPIKey
            lastFailureDetail = .badAPIKey
            throw AIBackendError.notConfigured
        }

        // Single shared outer deadline covering BOTH initial turn AND any `[[CAPTURE]]` follow-up (fixes N-07).
        let outerDeadline = Date().addingTimeInterval(Self.overallDeadline)

        let question = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? ((rawImageData != nil || !(bundle?.pages.isEmpty ?? true))
                ? "Giải giúp tôi bài toán hoặc câu hỏi trong ảnh này"
                : "Xin chào")
            : text

        // N-03: 3-5s cellular handover grace before declaring offline.
        let reachable = await checkReachabilityWithHandoverGrace(generation: generation)
        if !reachable {
            await persistOfflineOutbox(
                idempotencyKey: idempotencyKey,
                conversationID: conversationID,
                question: question,
                firstImagePath: bundle?.pages.first?.binaryFileURL.path
            )
            lastFailureKind = .offline
            lastFailureDetail = .offline
            lastError = "iPhone đang không có kết nối mạng — bài đã được lưu vào hàng đợi"
            onTelemetryEvent?(.queuedOffline(idempotencyKey: idempotencyKey))
            AppLog.error(.gemini, "Aborted request after handover grace — offline, queued outbox \(idempotencyKey.prefix(8))")
            throw AIBackendError.requestFailed("Không có kết nối mạng (offline)")
        }

        // Persist outbox entry for crash/elevator durability.
        let manifest = OutboxPayloadManifest(prompt: question, firstImagePath: bundle?.pages.first?.binaryFileURL.path)
        let manifestJSON = (try? String(data: JSONEncoder().encode(manifest), encoding: .utf8)) ?? "{}"
        let outboxEntry = OutboxRecord(
            idempotencyKey: idempotencyKey,
            turnID: UUID(),
            conversationID: conversationID,
            status: .pending,
            originKeyHash: originKeyHash,
            payloadManifestJSON: manifestJSON,
            transportMode: (useInteractionsAPI && interactionsEndpointSupported) ? "interactions" : "streamGenerateContent"
        )
        try? await localStore.upsertOutbox(outboxEntry)

        // Prepare zero-quality-loss media ONCE off @MainActor outside retryLoop (fixes N-04 & N-08).
        let preparedMedia = await prepareMediaOffMainActor(
            rawImageData: rawImageData,
            bundle: bundle,
            audio: audio
        )
        let hasInitialImage = preparedMedia.contains { !$0.isAudio }

        var turn = try await performTurn(
            question: question,
            mediaItems: preparedMedia,
            complexity: complexity,
            idempotencyKey: idempotencyKey,
            deadline: outerDeadline,
            generation: generation
        )

        if Self.isCaptureRequest(turn.rawText), !hasInitialImage, let capture = onCaptureRequested {
            AppLog.info(.gemini, "Model asked to see — capturing a photo under shared outer deadline")
            if let photo = await capture(question) {
                guard generation == requestGeneration, !Task.isCancelled else { throw CancellationError() }
                let capturedMedia = await prepareMediaOffMainActor(
                    rawImageData: photo,
                    bundle: nil,
                    audio: nil
                )
                turn = try await performTurn(
                    question: question,
                    mediaItems: capturedMedia,
                    complexity: complexity,
                    idempotencyKey: "\(idempotencyKey)_cap",
                    deadline: outerDeadline,
                    generation: generation
                )
            } else {
                let message = SolverIntent.missingPhotoMessage(for: question)
                turn = TurnResult(rawText: "TYPE: OTHER\nANSWER: \(message)", sentImage: nil, finishReason: "STOP")
            }
        }
        if Self.isCaptureRequest(turn.rawText) {
            let message = SolverIntent.missingPhotoMessage(for: question)
            turn.rawText = "TYPE: OTHER\nANSWER: \(message)"
            turn.finishReason = "STOP"
        }

        try? await localStore.markOutboxCompleted(idempotencyKey: idempotencyKey)
        if let intID = turn.interactionID, !intID.isEmpty {
            lastInteractionID = intID
        }
        lastRawReply = turn.rawText
        lastFinishReason = turn.finishReason
        deliver(turn.rawText, finishReason: turn.finishReason)
        recordTurn(
            userText: question,
            sentImage: turn.sentImage,
            sentFileURIs: turn.sentFileURIs,
            rawText: turn.rawText,
            signature: turn.signature
        )
    }

    // MARK: - Zero-Quality-Loss Media Preparation (Off MainActor, Once Outside Retry Loop)

    private func prepareMediaOffMainActor(
        rawImageData: Data?,
        bundle: CaptureBundle?,
        audio: EncodedAudioPayload?
    ) async -> [PreparedMediaItem] {
        var items: [PreparedMediaItem] = []

        if let bundle, !bundle.pages.isEmpty {
            onStatusUpdate?(.preparingImage)
            let totalKB = max(1, bundle.totalByteCount / 1024)
            onTelemetryEvent?(.preparingLosslessMedia(pageCount: bundle.pages.count, totalKB: totalKB))
            let pages = bundle.pages
            let loadedPages: [PreparedMediaItem] = await Task.detached(priority: .userInitiated) {
                pages.compactMap { page in
                    guard let bytes = try? Data(contentsOf: page.binaryFileURL, options: .mappedIfSafe),
                          !bytes.isEmpty else { return nil }
                    return PreparedMediaItem(
                        data: bytes,
                        mimeType: page.mimeType,
                        sha256: page.sha256,
                        displayName: "page_\(page.pageIndex)_\(page.sha256.prefix(8))",
                        ocrPreview: page.localOCRPreview,
                        isAudio: false
                    )
                }
            }.value
            items.append(contentsOf: loadedPages)
        } else if let rawImageData, !rawImageData.isEmpty {
            onStatusUpdate?(.preparingImage)
            let lossless: PreparedMediaItem = await Task.detached(priority: .userInitiated) {
                let mime = ImagePrepActor.detectMIMEType(for: rawImageData)
                // ZERO-QUALITY-LOSS: Strip EXIF/COM markers without decoding DCT; never resize or re-encode!
                let stripped = (mime == "image/jpeg")
                    ? LosslessJPEGMetadataStripper.strip(rawImageData, preserveOrientationTag: true)
                    : rawImageData
                let sha = ImagePrepActor.sha256Hex(stripped)
                return PreparedMediaItem(
                    data: stripped,
                    mimeType: mime,
                    sha256: sha,
                    displayName: "photo_\(sha.prefix(8))",
                    ocrPreview: nil,
                    isAudio: false
                )
            }.value
            onTelemetryEvent?(.preparingLosslessMedia(pageCount: 1, totalKB: max(1, lossless.data.count / 1024)))
            items.append(lossless)
        }

        if let audio, !audio.data.isEmpty {
            let audioSHA = ImagePrepActor.sha256Hex(audio.data)
            items.append(PreparedMediaItem(
                data: audio.data,
                mimeType: audio.mimeType,
                sha256: audioSHA,
                displayName: "voice_\(audioSHA.prefix(8))",
                ocrPreview: nil,
                isAudio: true
            ))
        }

        return items
    }

    // MARK: - Resilient Turn Orchestrator (Interactions 2026-05-20 + Resumable Upload + 4-Rule Affinity)

    private func performTurn(
        question: String,
        mediaItems: [PreparedMediaItem],
        complexity: MathComplexityHint,
        idempotencyKey: String,
        deadline: Date,
        generation: Int
    ) async throws -> TurnResult {
        let allKeys = getAvailableKeyList()
        await circuitBreaker.hydrateIfNeeded()

        var activeMedia = mediaItems
        let firstImageData = activeMedia.first(where: { !$0.isAudio })?.data

        // Deduplicate identical image already present in history (or apply Per-Photo Clean Context).
        if let firstImg = firstImageData {
            let fp = PhotoPayload.fingerprint(firstImg)
            if historyContainsImage && imageFingerprintInHistory == fp && activeMedia.filter({ !$0.isAudio }).count == 1 {
                activeMedia.removeAll { !$0.isAudio }
                AppLog.info(.gemini, "Photo already in conversation history — skipping redundant upload")
            } else if usePerPhotoCleanContext && historyContainsImage {
                stripInlineImagesFromHistory()
                AppLog.info(.gemini, "New photo attached — cleared older images from history (Per-Photo Clean Context)")
            }
        }
        let uploadedImageData = activeMedia.first(where: { !$0.isAudio })?.data

        let started = Date()
        let currentTier = await networkQuality.currentTier()
        let activeChain = resolvedModelChain(for: currentTier, complexity: complexity)
        let maxAttempts = max(6, allKeys.count * activeChain.count + 4)

        var attempt = 0
        var networkFailures = 0
        var staleResourceRetries = 0
        var healedSignatures = false
        var lastErrorMessage = "Không nhận được phản hồi từ Gemini API"
        var finalFailureKind: GeminiFailureKind = .network
        var finalFailureDetail: GeminiFailureDetail = .network

        // Mid-turn resumable & cross-key rehydration state
        var activeInteractionID: String?
        var activeLastEventID: String?
        var accumulatedPartialText = ""
        var activeOriginKeyHash = originKeyHash
        var uploadedFileRefsByKeyHash: [String: [String: UploadedFileRef]] = [:] // [keyHash: [sha256: ref]]
        let ocrHint = mediaItems.compactMap(\.ocrPreview).first
        let imagePageCount = max(1, mediaItems.filter { !$0.isAudio }.count)
        let systemPromptSnapshot = buildSystemPrompt(pageCount: imagePageCount)

        retryLoop: while attempt < maxAttempts && Date() < deadline {
            guard generation == requestGeneration, !Task.isCancelled else {
                throw CancellationError()
            }

            if !(await checkReachabilityWithHandoverGrace(generation: generation)) {
                finalFailureKind = .offline
                finalFailureDetail = .offline
                lastErrorMessage = "Mất kết nối mạng Internet"
                break retryLoop
            }

            // Rule 2: If an interaction was already created and dropped mid-stream, resume via GET on originKeyHash FIRST!
            if useInteractionsAPI && interactionsEndpointSupported,
               let resumeIntID = activeInteractionID,
               let pinnedHash = activeOriginKeyHash,
               let pinned = CircuitBreakerEngine.key(matchingHash: pinnedHash, in: allKeys),
               !(await circuitBreaker.isKeyOpen(apiKey: pinned.key)) {
                attempt += 1
                onTelemetryEvent?(.resumingStream(interactionID: resumeIntID, lastEventID: activeLastEventID))
                let watchdog = InteractionWatchdogConfig.forTier(currentTier, highThinking: complexity == .deepVerification)
                let resumeOutcome = await interactionsClient.resumeInteractionStream(
                    interactionID: resumeIntID,
                    lastEventID: activeLastEventID,
                    priorAccumulatedText: accumulatedPartialText,
                    apiKey: pinned.key,
                    watchdogConfig: watchdog,
                    onSignal: makeInteractionSignalHandler(model: lastUsedModel ?? activeChain[0], generation: generation)
                )
                switch resumeOutcome {
                case .completed(let intID, let fullText, let finishReason, _):
                    lastFailureKind = nil
                    lastFailureDetail = nil
                    originKeyHash = pinnedHash
                    onTelemetryEvent?(.streamingCompleted(model: lastUsedModel ?? activeChain[0], finishReason: finishReason))
                    return TurnResult(
                        rawText: fullText,
                        sentImage: uploadedImageData,
                        signature: nil,
                        finishReason: finishReason,
                        interactionID: intID ?? resumeIntID
                    )
                case .interrupted(let reason, let intID, let evID, let partial):
                    activeInteractionID = intID ?? resumeIntID
                    if let evID { activeLastEventID = evID }
                    if partial.count > accumulatedPartialText.count { accumulatedPartialText = partial }
                    try? await localStore.updateStreamCursor(
                        idempotencyKey: idempotencyKey,
                        interactionID: activeInteractionID,
                        lastEventID: activeLastEventID,
                        partialWireText: accumulatedPartialText,
                        lastCompleteLineID: RehydratedProofContext.extractLastLineID(from: accumulatedPartialText),
                        originKeyHash: pinnedHash
                    )
                    networkFailures += 1
                    lastErrorMessage = reason
                    finalFailureKind = .network
                    finalFailureDetail = .truncatedStream
                    if networkFailures <= Self.maxNetworkRetries {
                        await backoff(attempt: networkFailures)
                        continue retryLoop
                    }
                    // Exhausted direct GET resume -> fall through to Rule 3 RehydratedProofContext!
                    activeInteractionID = nil
                case .httpFailure(_, let classification, let body, _):
                    if case .staleResourceScope = classification {
                        // Rule 4: Stale interaction ID — clear without poisoning healthy key!
                        AppLog.warning(.gemini, "GET resume returned staleResourceScope — clearing interaction ID without tripping key breaker")
                        activeInteractionID = nil
                        lastInteractionID = nil
                    } else {
                        await circuitBreaker.recordFailure(classification, model: activeChain[0], apiKey: pinned.key)
                        activeInteractionID = nil
                        lastErrorMessage = body
                    }
                case .captivePortal(let msg):
                    finalFailureKind = .offline
                    finalFailureDetail = .captivePortal
                    lastErrorMessage = msg
                    onTelemetryEvent?(.captivePortalDetected)
                    break retryLoop
                case .capabilityDowngrade:
                    activeInteractionID = nil
                case .cancelled:
                    throw CancellationError()
                }
            }

            // Select next (model, key) candidate via 4-Rule Multi-Key Affinity!
            guard let candidate = await circuitBreaker.selectCandidate(
                keys: allKeys,
                modelChain: activeChain,
                originKeyHash: activeOriginKeyHash
            ) else {
                lastErrorMessage = "Không có khóa API hoặc model khả dụng."
                break retryLoop
            }

            attempt += 1
            let model = candidate.model
            let key = candidate.apiKey
            let keyHash = candidate.keyHash
            let keyLabel = "key \(candidate.keyNumber)/\(allKeys.count)"

            // Rule 3: Zero-image cross-key rehydration when rotating away from originKeyHash with partial progress!
            var promptForAttempt = question
            var mediaForAttempt = activeMedia
            var prevInteractionForAttempt: String? = (activeOriginKeyHash == keyHash) ? lastInteractionID : nil
            var prefixToPrepend = ""

            if candidate.requiresCrossKeyRehydration || !accumulatedPartialText.isEmpty {
                if !accumulatedPartialText.isEmpty || (candidate.requiresCrossKeyRehydration && lastInteractionID != nil) {
                    let rehydrated = RehydratedProofContext.build(
                        originalQuestion: question,
                        ocrHint: ocrHint,
                        partialWireText: accumulatedPartialText,
                        speaksVietnamese: SolverIntent.speaksVietnamese
                    )
                    promptForAttempt = rehydrated.prompt
                    prefixToPrepend = rehydrated.preservedCompletedPrefix
                    prevInteractionForAttempt = nil
                    if !accumulatedPartialText.isEmpty || ocrHint != nil {
                        // Zero-image rehydration: 0 image bytes re-uploaded on cross-key continuation!
                        mediaForAttempt = mediaForAttempt.filter { $0.isAudio }
                    }
                    if candidate.requiresCrossKeyRehydration {
                        onTelemetryEvent?(.keyFailoverRehydrating(fromKeyLabel: "key cũ", toKeyLabel: keyLabel))
                    }
                }
            }

            // Upload media > 128 KiB via Binary Resumable Files API (256 KiB chunks + 47h file_uri_cache).
            var interactionMediaParts: [InteractionMediaInput] = []
            var fallbackFileURIs: [(uri: String, mimeType: String)] = []
            var fallbackInlineMedia: [PreparedMediaItem] = []

            if useResumableFilesUpload && !mediaForAttempt.isEmpty {
                var keyFileCache = uploadedFileRefsByKeyHash[keyHash] ?? [:]
                var uploadAborted = false

                for item in mediaForAttempt {
                    let needsResumable = item.data.count > Self.resumableUploadThresholdBytes
                        || mediaForAttempt.filter({ !$0.isAudio }).count >= 2
                    if needsResumable {
                        if let cached = keyFileCache[item.sha256], cached.expiresAt > Date() {
                            if item.isAudio {
                                interactionMediaParts.append(.audioURI(uri: cached.fileURI, mimeType: item.mimeType))
                            } else {
                                interactionMediaParts.append(.imageURI(uri: cached.fileURI, mimeType: item.mimeType))
                            }
                            fallbackFileURIs.append((cached.fileURI, item.mimeType))
                            continue
                        }
                        do {
                            let ref = try await resumableUploader.uploadBinary(
                                data: item.data,
                                mimeType: item.mimeType,
                                sha256: item.sha256,
                                displayName: item.displayName,
                                apiKey: key,
                                idempotencyKey: idempotencyKey,
                                onProgress: { [weak self] event in
                                    Task { @MainActor [weak self] in
                                        guard let self, self.requestGeneration == generation else { return }
                                        self.handleUploadProgress(event)
                                    }
                                }
                            )
                            keyFileCache[item.sha256] = ref
                            uploadedFileRefsByKeyHash[keyHash] = keyFileCache
                            // Pin originKeyHash to the key owning this uploaded file_uri (Rule 1)!
                            if activeOriginKeyHash == nil {
                                activeOriginKeyHash = keyHash
                            }
                            if item.isAudio {
                                interactionMediaParts.append(.audioURI(uri: ref.fileURI, mimeType: item.mimeType))
                            } else {
                                interactionMediaParts.append(.imageURI(uri: ref.fileURI, mimeType: item.mimeType))
                            }
                            fallbackFileURIs.append((ref.fileURI, item.mimeType))
                        } catch let uploadErr as ResumableUploadError {
                            uploadAborted = true
                            switch uploadErr {
                            case .captivePortal(let msg):
                                finalFailureKind = .offline
                                finalFailureDetail = .captivePortal
                                lastErrorMessage = msg
                                onTelemetryEvent?(.captivePortalDetected)
                                break retryLoop
                            case .cancelled:
                                throw CancellationError()
                            case .httpFailure(let status, let body, let retryAfter):
                                let cls = CircuitBreakerEngine.classifyHTTPFailure(
                                    status: status,
                                    body: body,
                                    retryAfterHeader: retryAfter
                                )
                                await circuitBreaker.recordFailure(cls, model: model, apiKey: key)
                                lastErrorMessage = uploadErr.localizedDescription
                                finalFailureKind = Self.failureKind(for: cls)
                                finalFailureDetail = Self.failureDetail(for: cls)
                            default:
                                networkFailures += 1
                                lastErrorMessage = uploadErr.localizedDescription
                                finalFailureKind = .network
                                finalFailureDetail = .network
                                if networkFailures > Self.maxNetworkRetries {
                                    break retryLoop
                                }
                                await backoff(attempt: networkFailures)
                            }
                            break
                        } catch {
                            uploadAborted = true
                            networkFailures += 1
                            lastErrorMessage = error.localizedDescription
                            finalFailureKind = .network
                            finalFailureDetail = .network
                            if networkFailures > Self.maxNetworkRetries { break retryLoop }
                            await backoff(attempt: networkFailures)
                            break
                        }
                    } else {
                        if item.isAudio {
                            interactionMediaParts.append(.audioInline(data: item.data, mimeType: item.mimeType))
                        } else {
                            interactionMediaParts.append(.imageInline(data: item.data, mimeType: item.mimeType))
                        }
                        fallbackInlineMedia.append(item)
                    }
                }
                if uploadAborted {
                    continue retryLoop
                }
            } else {
                for item in mediaForAttempt {
                    if item.isAudio {
                        interactionMediaParts.append(.audioInline(data: item.data, mimeType: item.mimeType))
                    } else {
                        interactionMediaParts.append(.imageInline(data: item.data, mimeType: item.mimeType))
                    }
                    fallbackInlineMedia.append(item)
                }
            }

            // Start 9.5s reasoning heartbeat task so long thinking/SymPy passes never stay silent.
            let heartbeatTask = startReasoningHeartbeat(generation: generation)
            defer { heartbeatTask.cancel() }

            onStatusUpdate?(.waitingForModel(model: model, keyLabel: keyLabel))
            onTelemetryEvent?(.waitingForModel(model: model, keyLabel: keyLabel))

            // Primary Plane: Interactions API (`Api-Revision: 2026-05-20`)
            if useInteractionsAPI && interactionsEndpointSupported {
                let enableCodeExec = codeExecutionSupported
                    && currentTier <= .fair
                    && (complexity == .standardEssay || complexity == .deepVerification)
                let requestedThinking: String? = thinkingSupported
                    ? Self.recommendedThinkingLevel(for: model, tier: currentTier, complexity: complexity)
                    : nil

                let payload = InteractionRequestPayload(
                    model: model,
                    systemInstruction: systemPromptSnapshot,
                    promptText: promptForAttempt,
                    media: interactionMediaParts,
                    previousInteractionID: prevInteractionForAttempt,
                    store: true,
                    background: interactionsBackgroundSupported,
                    thinkingLevel: requestedThinking,
                    enableCodeExecution: enableCodeExec
                )
                let watchdog = InteractionWatchdogConfig.forTier(currentTier, highThinking: complexity == .deepVerification)

                AppLog.info(.gemini, "Sending Interactions 2026-05-20 request (attempt \(attempt)/\(maxAttempts)) to \(model) with \(keyLabel)")
                let outcome = await interactionsClient.createInteractionStream(
                    payload: payload,
                    apiKey: key,
                    watchdogConfig: watchdog,
                    onSignal: makeInteractionSignalHandler(model: model, generation: generation)
                )
                heartbeatTask.cancel()

                switch outcome {
                case .completed(let intID, let text, let finishReason, let lastEvID):
                    await circuitBreaker.recordSuccess(model: model, apiKey: key)
                    lastUsedModel = model
                    lastFailureKind = nil
                    lastFailureDetail = nil
                    originKeyHash = keyHash
                    if let intID { lastInteractionID = intID }
                    let mergedText = prefixToPrepend.isEmpty ? text : (prefixToPrepend + text)
                    let elapsed = String(format: "%.1f", Date().timeIntervalSince(started))
                    AppLog.info(.gemini, "Interactions \(model) completed (\(mergedText.count) chars, finish=\(finishReason), ev=\(lastEvID ?? "none")) in \(elapsed)s")
                    onTelemetryEvent?(.streamingCompleted(model: model, finishReason: finishReason))
                    return TurnResult(
                        rawText: mergedText,
                        sentImage: uploadedImageData,
                        sentFileURIs: fallbackFileURIs,
                        signature: nil,
                        finishReason: finishReason,
                        interactionID: intID
                    )

                case .interrupted(let reason, let intID, let evID, let partial):
                    // N-01: NEVER treat truncated stream without `interaction.completed` as success!
                    if let intID, !intID.isEmpty {
                        activeInteractionID = intID
                        activeOriginKeyHash = keyHash
                    }
                    if let evID, !evID.isEmpty { activeLastEventID = evID }
                    let combinedPartial = prefixToPrepend.isEmpty ? partial : (prefixToPrepend + partial)
                    if combinedPartial.count > accumulatedPartialText.count {
                        accumulatedPartialText = combinedPartial
                    }
                    try? await localStore.updateStreamCursor(
                        idempotencyKey: idempotencyKey,
                        interactionID: activeInteractionID,
                        lastEventID: activeLastEventID,
                        partialWireText: accumulatedPartialText,
                        lastCompleteLineID: RehydratedProofContext.extractLastLineID(from: accumulatedPartialText),
                        originKeyHash: activeOriginKeyHash
                    )
                    lastErrorMessage = reason
                    finalFailureKind = .network
                    finalFailureDetail = .truncatedStream
                    networkFailures += 1
                    if networkFailures > Self.maxNetworkRetries && activeInteractionID == nil {
                        break retryLoop
                    }
                    let screen = "Mạng chập chờn — đang nối lại lời giải (\(networkFailures)/\(Self.maxNetworkRetries))…"
                    let spoken = SolverIntent.speaksVietnamese
                        ? "Mạng đang chập chờn, đang nối tiếp phần còn lại."
                        : "The network dropped, resuming the stream."
                    onStatusUpdate?(.retrying(code: "NET", reason: screen, spokenCue: spoken))
                    await backoff(attempt: networkFailures)
                    continue retryLoop

                case .capabilityDowngrade(let downgradeKind, let detail):
                    AppLog.info(.gemini, "Interactions capability downgrade (\(downgradeKind)): \(detail.prefix(160))")
                    var didDowngrade = false
                    switch downgradeKind {
                    case .backgroundUnsupported:
                        if interactionsBackgroundSupported {
                            interactionsBackgroundSupported = false
                            didDowngrade = true
                        }
                    case .thinkingUnsupported:
                        if thinkingSupported {
                            thinkingSupported = false
                            didDowngrade = true
                        }
                    case .codeExecutionUnsupported:
                        if codeExecutionSupported {
                            codeExecutionSupported = false
                            didDowngrade = true
                        }
                    case .interactionsEndpointUnsupported:
                        if interactionsEndpointSupported {
                            interactionsEndpointSupported = false
                            didDowngrade = true
                        }
                    }
                    if didDowngrade {
                        attempt -= 1
                        continue retryLoop
                    }
                    lastErrorMessage = "HTTP 400: \(detail.prefix(300))"
                    finalFailureKind = .blockedOrInvalid
                    finalFailureDetail = .blockedOrInvalid
                    break retryLoop

                case .captivePortal(let msg):
                    finalFailureKind = .offline
                    finalFailureDetail = .captivePortal
                    lastErrorMessage = msg
                    onTelemetryEvent?(.captivePortalDetected)
                    break retryLoop

                case .httpFailure(let status, let classification, let body, _):
                    if case .staleResourceScope(let kind, _) = classification {
                        // Rule 4: Evict stale file_uri / interaction_id WITHOUT poisoning healthy key!
                        AppLog.warning(.gemini, "Stale resource scope (\(kind)) on \(keyLabel) — evicting without tripping key breaker")
                        if kind == "interaction_id" {
                            lastInteractionID = nil
                            activeInteractionID = nil
                        } else {
                            uploadedFileRefsByKeyHash.removeValue(forKey: keyHash)
                            for item in mediaForAttempt {
                                await resumableUploader.invalidateCache(sha256: item.sha256, apiKey: key)
                            }
                        }
                        staleResourceRetries += 1
                        if staleResourceRetries <= 2 {
                            attempt -= 1
                            continue retryLoop
                        }
                        lastErrorMessage = "HTTP \(status): \(body.prefix(300))"
                        finalFailureKind = .blockedOrInvalid
                        finalFailureDetail = .staleResource
                        break retryLoop
                    }

                    await circuitBreaker.recordFailure(classification, model: model, apiKey: key)
                    lastErrorMessage = "HTTP \(status): \(body.prefix(300))"
                    finalFailureKind = Self.failureKind(for: classification)
                    finalFailureDetail = Self.failureDetail(for: classification)

                    if case .fatal = classification {
                        break retryLoop
                    }
                    let nextPeek = await circuitBreaker.peekNextCandidate(
                        keys: allKeys,
                        modelChain: activeChain,
                        originKeyHash: activeOriginKeyHash
                    )
                    if let nextPeek, nextPeek.model != model {
                        onTelemetryEvent?(.modelFallback(fromModel: model, toModel: nextPeek.model, reasonCode: "\(status)"))
                    }
                    let cue = Self.rotationNotice(
                        code: "\(status)",
                        currentModel: model,
                        currentKeyNumber: candidate.keyNumber,
                        next: nextPeek,
                        speaksVietnamese: SolverIntent.speaksVietnamese
                    )
                    onStatusUpdate?(.retrying(code: "\(status)", reason: cue.screen, spokenCue: cue.spoken))
                    if candidate.allCandidatesCoolingDown {
                        await backoff(attempt: attempt)
                    }
                    continue retryLoop

                case .cancelled:
                    throw CancellationError()
                }
            }

            // Fallback Plane: Stateless `:streamGenerateContent?alt=sse` (N-01..N-09 all enforced!)
            let bodyData: Data
            do {
                let historyBox = SendableHistoryBox(conversationHistory)
                let promptSnapshot = promptForAttempt
                let fileURIsSnapshot = fallbackFileURIs
                let inlineMediaSnapshot = fallbackInlineMedia
                let perPartRes = mediaResolutionMode == .perPartUltraHigh
                let configHigh = mediaResolutionMode == .configHigh
                let allowThinking = thinkingSupported
                bodyData = try await Task.detached(priority: .userInitiated) {
                    let userPartTurn = Self.makeFallbackUserTurn(
                        text: promptSnapshot,
                        fileURIs: fileURIsSnapshot,
                        inlineMedia: inlineMediaSnapshot,
                        perPartMediaResolution: perPartRes
                    )
                    return try Self.buildFallbackRequestBody(
                        conversationHistory: historyBox.entries,
                        userTurn: userPartTurn,
                        systemPrompt: systemPromptSnapshot,
                        model: model,
                        configHighMediaResolution: configHigh,
                        thinkingSupported: allowThinking
                    )
                }.value
            } catch {
                heartbeatTask.cancel()
                lastErrorMessage = error.localizedDescription
                finalFailureKind = .blockedOrInvalid
                finalFailureDetail = .blockedOrInvalid
                break retryLoop
            }

            AppLog.info(.gemini, "Sending fallback streamGenerateContent (attempt \(attempt)/\(maxAttempts), \(max(1, bodyData.count / 1024)) KB) to \(model) with \(keyLabel)")

            let outcome = await performStreamingRequest(
                body: bodyData,
                model: model,
                key: key,
                keyLabel: keyLabel,
                hasScopedResourceReference: !fallbackFileURIs.isEmpty,
                generation: generation
            )
            heartbeatTask.cancel()

            switch outcome {
            case .success(let rawText, let signature, let finishReason):
                await circuitBreaker.recordSuccess(model: model, apiKey: key)
                lastUsedModel = model
                lastFailureKind = nil
                lastFailureDetail = nil
                let merged = prefixToPrepend.isEmpty ? rawText : (prefixToPrepend + rawText)
                let elapsed = String(format: "%.1f", Date().timeIntervalSince(started))
                AppLog.info(.gemini, "\(model) answered (\(merged.count) chars, finish=\(finishReason ?? "none")) in \(elapsed)s")
                onTelemetryEvent?(.streamingCompleted(model: model, finishReason: finishReason ?? "STOP"))
                return TurnResult(
                    rawText: merged,
                    sentImage: uploadedImageData,
                    sentFileURIs: fallbackFileURIs,
                    signature: signature,
                    finishReason: finishReason
                )

            case .cancelled:
                throw CancellationError()

            case .captivePortal(let message):
                finalFailureKind = .offline
                finalFailureDetail = .captivePortal
                lastErrorMessage = message
                onTelemetryEvent?(.captivePortalDetected)
                break retryLoop

            case .staleResourceScope(let kind, let message):
                AppLog.warning(.gemini, "Fallback streamGenerateContent hit staleResourceScope (\(kind)) — evicting without poisoning key")
                uploadedFileRefsByKeyHash.removeValue(forKey: keyHash)
                for item in mediaForAttempt {
                    await resumableUploader.invalidateCache(sha256: item.sha256, apiKey: key)
                }
                staleResourceRetries += 1
                if staleResourceRetries <= 2 {
                    attempt -= 1
                } else {
                    lastErrorMessage = message
                    finalFailureKind = .blockedOrInvalid
                    finalFailureDetail = .staleResource
                    break retryLoop
                }

            case .rateLimited(let retryAfter):
                AppLog.warning(.gemini, "\(model) quota exhausted (429) for \(keyLabel)")
                await circuitBreaker.recordFailure(.rateLimitedRPM(retryAfter: retryAfter), model: model, apiKey: key)
                lastErrorMessage = "Gemini API hết hạn mức (HTTP 429) trên \(model) (\(keyLabel))"
                finalFailureKind = .rateLimited
                finalFailureDetail = .rateLimited
                let next = await circuitBreaker.peekNextCandidate(keys: allKeys, modelChain: activeChain, originKeyHash: activeOriginKeyHash)
                let cue = Self.rotationNotice(
                    code: "429",
                    currentModel: model,
                    currentKeyNumber: candidate.keyNumber,
                    next: next,
                    speaksVietnamese: SolverIntent.speaksVietnamese
                )
                onStatusUpdate?(.retrying(code: "429", reason: cue.screen, spokenCue: cue.spoken))
                if candidate.allCandidatesCoolingDown {
                    await backoff(attempt: attempt)
                }

            case .badKey(let message):
                AppLog.warning(.gemini, "\(keyLabel) rejected by Google — opening 60m key breaker")
                await circuitBreaker.recordFailure(.badKey(message), model: model, apiKey: key)
                lastErrorMessage = "API \(keyLabel) bị Google từ chối: \(message)"
                finalFailureKind = .badAPIKey
                finalFailureDetail = .badAPIKey
                if let next = await circuitBreaker.peekNextCandidate(keys: allKeys, modelChain: activeChain, originKeyHash: activeOriginKeyHash) {
                    let screen = "API key \(candidate.keyNumber) bị từ chối — đổi sang key \(next.keyNumber)"
                    let spoken = SolverIntent.speaksVietnamese
                        ? "API key \(candidate.keyNumber) không hợp lệ, đang đổi sang key \(next.keyNumber)."
                        : "API key \(candidate.keyNumber) was rejected, switching to key \(next.keyNumber)."
                    onStatusUpdate?(.retrying(code: "403", reason: screen, spokenCue: spoken))
                } else {
                    break retryLoop
                }

            case .modelUnavailable(let message):
                AppLog.warning(.gemini, "\(model) unavailable (404) — opening 6h model breaker")
                await circuitBreaker.recordFailure(.modelUnavailable(message), model: model, apiKey: key)
                lastErrorMessage = "Model \(model) không khả dụng (404): \(message)"
                finalFailureKind = .modelUnavailable
                finalFailureDetail = .modelUnavailable
                if let next = await circuitBreaker.peekNextCandidate(keys: allKeys, modelChain: activeChain, originKeyHash: activeOriginKeyHash) {
                    onTelemetryEvent?(.modelFallback(fromModel: model, toModel: next.model, reasonCode: "404"))
                    let screen = "\(model) không khả dụng (404) — hạ xuống \(next.model)"
                    let spoken = SolverIntent.speaksVietnamese
                        ? "Model \(Self.shortModelLabel(model)) không khả dụng, đang hạ xuống model \(Self.shortModelLabel(next.model))."
                        : "Model \(Self.shortModelLabel(model)) is unavailable, falling back to model \(Self.shortModelLabel(next.model))."
                    onStatusUpdate?(.retrying(code: "404", reason: screen, spokenCue: spoken))
                } else {
                    break retryLoop
                }

            case .unsupportedField(let capability, let message):
                guard downgrade(capability) else {
                    lastErrorMessage = message
                    finalFailureKind = .blockedOrInvalid
                    finalFailureDetail = .blockedOrInvalid
                    break retryLoop
                }
                AppLog.info(.gemini, "Model rejected \(capability) — retrying without it")
                attempt -= 1

            case .staleSignature(let message):
                guard !healedSignatures else {
                    lastErrorMessage = message
                    finalFailureKind = .blockedOrInvalid
                    finalFailureDetail = .blockedOrInvalid
                    break retryLoop
                }
                healedSignatures = true
                AppLog.warning(.gemini, "History rejected (\(message)) — clearing it and retrying")
                clearConversationHistory()
                attempt -= 1

            case .serverError(let message):
                AppLog.warning(.gemini, "Server error from \(model) (\(keyLabel)): \(message)")
                lastErrorMessage = message
                finalFailureKind = .serverOverloaded
                finalFailureDetail = .serverOverloaded
                let isOverloaded = message.contains("503")
                    || message.localizedCaseInsensitiveContains("high demand")
                    || message.localizedCaseInsensitiveContains("unavailable")
                    || message.localizedCaseInsensitiveContains("overloaded")
                let cls: HTTPFailureClass = isOverloaded ? .serverOverloaded(message) : .serverError(message)
                await circuitBreaker.recordFailure(cls, model: model, apiKey: key)
                let code = isOverloaded ? "503" : "5xx"
                let next = await circuitBreaker.peekNextCandidate(keys: allKeys, modelChain: activeChain, originKeyHash: activeOriginKeyHash)
                if let next, next.model != model {
                    onTelemetryEvent?(.modelFallback(fromModel: model, toModel: next.model, reasonCode: code))
                }
                let cue = Self.rotationNotice(
                    code: code,
                    currentModel: model,
                    currentKeyNumber: candidate.keyNumber,
                    next: next,
                    speaksVietnamese: SolverIntent.speaksVietnamese
                )
                onStatusUpdate?(.retrying(code: code, reason: cue.screen, spokenCue: cue.spoken))
                if candidate.allCandidatesCoolingDown {
                    await backoff(attempt: attempt)
                }

            case .network(let message, let partial, _, _):
                // N-01 FIX: NEVER accept truncated partial SSE stream without explicit finishReason!
                // Save completed lines for semantic continuation and retry cleanly!
                let mergedPartial = prefixToPrepend.isEmpty ? partial : (prefixToPrepend + partial)
                if mergedPartial.count > accumulatedPartialText.count {
                    accumulatedPartialText = mergedPartial
                }
                lastErrorMessage = message
                finalFailureKind = .network
                finalFailureDetail = .truncatedStream
                networkFailures += 1
                if networkFailures > Self.maxNetworkRetries { break retryLoop }
                let screen = "Mạng chập chờn — đang thử kết nối lại (\(networkFailures)/\(Self.maxNetworkRetries))…"
                let spoken = SolverIntent.speaksVietnamese
                    ? "Mạng đang chập chờn, đang thử kết nối lại."
                    : "The network dropped, retrying connection."
                onStatusUpdate?(.retrying(code: "NET", reason: screen, spokenCue: spoken))
                await backoff(attempt: networkFailures)

            case .fatal(let message):
                lastErrorMessage = message
                finalFailureKind = .blockedOrInvalid
                finalFailureDetail = .blockedOrInvalid
                break retryLoop
            }
        }

        let elapsed = String(format: "%.1f", Date().timeIntervalSince(started))
        AppLog.error(.gemini, "Giving up after \(attempt) attempt(s), \(elapsed)s [kind=\(finalFailureKind), detail=\(finalFailureDetail)]: \(lastErrorMessage)")
        self.lastError = lastErrorMessage
        self.lastFailureKind = finalFailureKind
        self.lastFailureDetail = finalFailureDetail
        onTelemetryEvent?(.failed(detail: finalFailureDetail, message: lastErrorMessage))
        throw AIBackendError.requestFailed(lastErrorMessage)
    }

    // MARK: - Agent protocol

    static let captureToken = AnswerFormat.captureToken
    static let endToken = AnswerFormat.endToken

    static func endsConversation(_ raw: String) -> Bool {
        AnswerFormat.endsConversation(raw)
    }

    static func isCaptureRequest(_ raw: String) -> Bool {
        AnswerFormat.parse(raw).requestsCapture
    }

    // MARK: - Request plumbing

    nonisolated static let overallDeadline: TimeInterval = 95
    nonisolated static let idleTimeout: TimeInterval = 45
    nonisolated static let maxNetworkRetries = 2

    /// Replaces URLSession cleanly, calling `invalidateAndCancel()` on the previous session (fixes N-09!).
    var urlProtocolClasses: [AnyClass] = [] {
        didSet {
            let oldSession = session
            session = Self.makeSession(protocolClasses: urlProtocolClasses)
            oldSession.invalidateAndCancel()
            let updatedClasses = urlProtocolClasses
            pendingSessionUpdateTask = Task { [resumableUploader, interactionsClient] in
                await resumableUploader.updateProtocolClasses(updatedClasses)
                await interactionsClient.updateProtocolClasses(updatedClasses)
            }
        }
    }

    var apiKeysOverride: [String]?

    enum MediaResolutionMode: Equatable {
        case perPartUltraHigh, configHigh, none
    }

    enum Capability: Equatable {
        case mediaResolution, thinking
    }

    private(set) var mediaResolutionMode: MediaResolutionMode = .perPartUltraHigh
    private(set) var thinkingSupported = true

    private var session: URLSession = GeminiLiveService.makeSession(protocolClasses: [])
    private var requestGeneration = 0
    private var imageFingerprintInHistory: Int?

    private nonisolated static func makeSession(protocolClasses: [AnyClass]) -> URLSession {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = idleTimeout
        config.timeoutIntervalForResource = overallDeadline + 20
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        if !protocolClasses.isEmpty {
            config.protocolClasses = protocolClasses + (config.protocolClasses ?? [])
        }
        return URLSession(configuration: config)
    }

    private func downgrade(_ capability: Capability) -> Bool {
        switch capability {
        case .mediaResolution:
            switch mediaResolutionMode {
            case .perPartUltraHigh: mediaResolutionMode = .configHigh
            case .configHigh: mediaResolutionMode = .none
            case .none: return false
            }
        case .thinking:
            guard thinkingSupported else { return false }
            thinkingSupported = false
        }
        return true
    }

    enum AttemptOutcome: Equatable {
        case success(String, signature: String?, finishReason: String?)
        case cancelled
        case rateLimited(retryAfter: TimeInterval?)
        case badKey(String)
        case modelUnavailable(String)
        case staleResourceScope(resourceKind: String, detail: String)
        case captivePortal(String)
        case unsupportedField(Capability, String)
        case staleSignature(String)
        case serverError(String)
        case network(String, partial: String, signature: String?, finishReason: String?)
        case fatal(String)
    }

    private var usePerPhotoCleanContext: Bool {
        perPhotoCleanContextOverride ?? SettingsManager.shared.settings.perPhotoCleanContext
    }

    var historyContainsImage: Bool {
        conversationHistory.contains { turn in
            (turn["parts"] as? [[String: Any]])?.contains { $0["inlineData"] != nil || $0["fileData"] != nil } ?? false
        }
    }

    private func stripInlineImagesFromHistory() {
        conversationHistory = conversationHistory.map { turn in
            guard var parts = turn["parts"] as? [[String: Any]] else { return turn }
            parts.removeAll { $0["inlineData"] != nil || $0["fileData"] != nil }
            if parts.isEmpty { parts = [["text": "(previous photo)"]] }
            var copy = turn
            copy["parts"] = parts
            return copy
        }
        imageFingerprintInHistory = nil
    }

    nonisolated static func userTurn(text: String, imageData: Data?, perPartMediaResolution: Bool = false) -> [String: Any] {
        var parts: [[String: Any]] = []
        if let imageData {
            var part: [String: Any] = [
                "inlineData": [
                    "mimeType": ImagePrepActor.detectMIMEType(for: imageData),
                    "data": imageData.base64EncodedString()
                ]
            ]
            if perPartMediaResolution {
                part["mediaResolution"] = ["level": "MEDIA_RESOLUTION_ULTRA_HIGH"]
            }
            parts.append(part)
        }
        parts.append(["text": text])
        return ["role": "user", "parts": parts]
    }

    private nonisolated static func makeFallbackUserTurn(
        text: String,
        fileURIs: [(uri: String, mimeType: String)],
        inlineMedia: [PreparedMediaItem],
        perPartMediaResolution: Bool
    ) -> [String: Any] {
        var parts: [[String: Any]] = []
        for file in fileURIs {
            var part: [String: Any] = [
                "fileData": [
                    "mimeType": file.mimeType,
                    "fileUri": file.uri
                ]
            ]
            if perPartMediaResolution && file.mimeType.hasPrefix("image/") {
                part["mediaResolution"] = ["level": "MEDIA_RESOLUTION_ULTRA_HIGH"]
            }
            parts.append(part)
        }
        for item in inlineMedia {
            var part: [String: Any] = [
                "inlineData": [
                    "mimeType": item.mimeType,
                    "data": item.data.base64EncodedString()
                ]
            ]
            if perPartMediaResolution && !item.isAudio {
                part["mediaResolution"] = ["level": "MEDIA_RESOLUTION_ULTRA_HIGH"]
            }
            parts.append(part)
        }
        parts.append(["text": text])
        return ["role": "user", "parts": parts]
    }

    nonisolated static func modelTurn(text: String, signature: String?) -> [String: Any] {
        var parts: [[String: Any]] = [["text": text]]
        if let signature, !signature.isEmpty {
            parts.append(["text": "", "thoughtSignature": signature])
        }
        return ["role": "model", "parts": parts]
    }

    private nonisolated static func buildFallbackRequestBody(
        conversationHistory: [[String: Any]],
        userTurn: [String: Any],
        systemPrompt: String,
        model: String,
        configHighMediaResolution: Bool,
        thinkingSupported: Bool
    ) throws -> Data {
        let contents = conversationHistory + [userTurn]
        var generationConfig: [String: Any] = [
            "temperature": 0.2,
            "maxOutputTokens": 8192
        ]
        if configHighMediaResolution {
            generationConfig["mediaResolution"] = "MEDIA_RESOLUTION_HIGH"
        }
        if thinkingSupported {
            // Never send MINIMAL to gemini-3.8-flash!
            let level = InteractionsAPIClient.sanitizedThinkingLevel("low", for: model)?.uppercased() ?? "LOW"
            generationConfig["thinkingConfig"] = ["thinkingLevel": level]
        }
        let body: [String: Any] = [
            "systemInstruction": ["parts": [["text": systemPrompt]]],
            "contents": contents,
            "generationConfig": generationConfig
        ]
        return try JSONSerialization.data(withJSONObject: body, options: [])
    }

    private func performStreamingRequest(
        body: Data,
        model: String,
        key: String,
        keyLabel: String,
        hasScopedResourceReference: Bool,
        generation: Int
    ) async -> AttemptOutcome {
        let endpoint = "https://\(Self.apiHost)/v1beta/models/\(model):streamGenerateContent?alt=sse"
        guard let url = URL(string: endpoint) else { return .fatal("Invalid Gemini URL") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        request.httpBody = body
        request.timeoutInterval = Self.idleTimeout
        request.assumesHTTP3Capable = await networkQuality.shouldAssumeHTTP3()

        let payloadKB = max(1, body.count / 1024)
        let hasLargePayload = body.count >= 16 * 1024
        if hasLargePayload {
            onStatusUpdate?(.uploading(progress: 0.05, kilobytes: payloadKB))
        } else {
            onStatusUpdate?(.waitingForModel(model: model, keyLabel: keyLabel))
        }

        let clock = FallbackWatchdogClock()
        clock.configure(limit: 15.0) // connect phase

        let delegate = FallbackStreamDelegate(
            allowedHost: Self.apiHost,
            onUploadActivity: { [clock] in
                clock.touch()
            },
            onUploadProgress: { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard let self, self.requestGeneration == generation else { return }
                    if fraction >= 0.999 {
                        self.onStatusUpdate?(.waitingForModel(model: model, keyLabel: keyLabel))
                    } else if hasLargePayload {
                        self.onStatusUpdate?(.uploading(progress: fraction, kilobytes: payloadKB))
                    }
                }
            },
            onSample: { [networkQuality] sample in
                Task { await networkQuality.recordTransactionSample(sample) }
            }
        )

        let dataTask = session.dataTask(with: request)
        dataTask.delegate = delegate
        let watchdog = Task {
            let pollNs: UInt64 = 200_000_000
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: pollNs)
                guard !Task.isCancelled else { return }
                if clock.checkExpired() != nil {
                    dataTask.cancel()
                    return
                }
            }
        }
        defer { watchdog.cancel() }

        var accumulated = ""
        var signature: String?
        var finishReason: String?
        var didNotifyStreaming = false

        return await withTaskCancellationHandler {
            dataTask.resume()

            let http: HTTPURLResponse
            do {
                http = try await delegate.waitForResponse()
            } catch {
                if delegate.blockedRedirect != nil {
                    await networkQuality.markCaptivePortalDetected()
                    return .captivePortal("Wi-Fi chuyển hướng sang cổng đăng nhập (Captive Portal).")
                }
                if let reason = clock.reason {
                    if await networkQuality.shouldAssumeHTTP3() {
                        await networkQuality.recordQUICConnectTimeout()
                    }
                    return .network(reason, partial: accumulated, signature: signature, finishReason: finishReason)
                }
                if Task.isCancelled || (error as? URLError)?.code == .cancelled { return .cancelled }
                return .network(error.localizedDescription, partial: accumulated, signature: signature, finishReason: finishReason)
            }

            if delegate.blockedRedirect != nil {
                dataTask.cancel()
                await networkQuality.markCaptivePortalDetected()
                return .captivePortal("Wi-Fi chuyển hướng sang cổng đăng nhập (Captive Portal).")
            }

            let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()

            // Non-2xx: read error body with strict 5s timeout (fixes N-06!).
            guard (200...299).contains(http.statusCode) else {
                clock.configure(limit: 5.0)
                var errorData = Data()
                do {
                    for try await chunk in delegate.bodyStream {
                        clock.touch()
                        errorData.append(chunk)
                        if errorData.count >= 4096 {
                            dataTask.cancel()
                            break
                        }
                    }
                } catch {}
                let errorBody = String(decoding: errorData.prefix(4096), as: UTF8.self)
                AppLog.error(.gemini, "HTTP error \(http.statusCode): \(String(errorBody.prefix(300)))")
                return Self.classifyHTTPError(
                    status: http.statusCode,
                    body: errorBody,
                    retryAfter: http.value(forHTTPHeaderField: "Retry-After"),
                    contentType: contentType,
                    hasScopedResourceReference: hasScopedResourceReference
                )
            }

            // Captive Portal HTTP 200 HTML guard (fixes N-06!).
            if contentType.contains("text/html") || (!contentType.isEmpty && !contentType.contains("text/event-stream") && !contentType.contains("json")) {
                dataTask.cancel()
                await networkQuality.markCaptivePortalDetected()
                return .captivePortal("Wi-Fi trả về trang HTML thay vì luồng Gemini (Captive Portal).")
            }

            onStatusUpdate?(.waitingForModel(model: model, keyLabel: keyLabel))
            clock.configure(limit: 30.0) // thinking / TTFB phase

            var rawLineBuffer = Data()
            var checkedHTMLPrefix = false

            do {
                for try await chunk in delegate.bodyStream {
                    guard generation == requestGeneration, !Task.isCancelled else {
                        dataTask.cancel()
                        return .cancelled
                    }
                    clock.touch()
                    rawLineBuffer.append(chunk)

                    if !checkedHTMLPrefix && rawLineBuffer.count >= 16 {
                        checkedHTMLPrefix = true
                        let head = String(decoding: rawLineBuffer.prefix(128), as: UTF8.self).lowercased()
                        if head.contains("<!doctype html") || head.contains("<html") {
                            dataTask.cancel()
                            await networkQuality.markCaptivePortalDetected()
                            return .captivePortal("Wi-Fi trả về HTML Captive Portal.")
                        }
                    }

                    while let nl = rawLineBuffer.firstIndex(of: 0x0A) {
                        var lineBytes = rawLineBuffer[rawLineBuffer.startIndex..<nl]
                        rawLineBuffer.removeSubrange(rawLineBuffer.startIndex...nl)
                        if lineBytes.last == 0x0D { lineBytes = lineBytes.dropLast() }
                        let line = String(decoding: lineBytes, as: UTF8.self)
                        guard let parsedChunk = Self.parseSSELine(line) else { continue }
                        if let reason = parsedChunk.blockReason {
                            dataTask.cancel()
                            return .fatal("Gemini blocked the request (\(reason))")
                        }
                        if let sig = parsedChunk.thoughtSignature { signature = sig }
                        if let reason = parsedChunk.finishReason, !reason.isEmpty { finishReason = reason }
                        guard !parsedChunk.text.isEmpty else { continue }
                        if !didNotifyStreaming {
                            didNotifyStreaming = true
                            clock.configure(limit: 12.0) // active SSE text delta phase
                            onStatusUpdate?(.streaming(model: model))
                            onTelemetryEvent?(.streamingStarted(model: model))
                        }
                        accumulated += parsedChunk.text
                        emitPartialStreamUpdate(accumulated: accumulated)
                    }
                }

                if !rawLineBuffer.isEmpty {
                    var lineBytes = rawLineBuffer[...]
                    if lineBytes.last == 0x0D { lineBytes = lineBytes.dropLast() }
                    let line = String(decoding: lineBytes, as: UTF8.self)
                    if let parsedChunk = Self.parseSSELine(line) {
                        if let sig = parsedChunk.thoughtSignature { signature = sig }
                        if let reason = parsedChunk.finishReason, !reason.isEmpty { finishReason = reason }
                        if !parsedChunk.text.isEmpty { accumulated += parsedChunk.text }
                    }
                }

                if accumulated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return .serverError("Empty response from Gemini")
                }

                // N-01 STRICT COMPLETION GATE:
                // Only treat SSE stream as complete when Google explicitly sent finishReason ("STOP" or "MAX_TOKENS").
                let normalizedFinish = finishReason?.uppercased()
                if normalizedFinish != "STOP" && normalizedFinish != "MAX_TOKENS" {
                    AppLog.warning(.gemini, "SSE EOF without STOP/MAX_TOKENS finishReason (got \(finishReason ?? "nil")) — rejecting silent truncation (N-01)")
                    return .network(
                        "Luồng SSE kết thúc sớm khi chưa hoàn tất (thiếu finishReason=STOP)",
                        partial: accumulated,
                        signature: signature,
                        finishReason: finishReason
                    )
                }

                return .success(accumulated, signature: signature, finishReason: finishReason)
            } catch {
                if let reason = clock.reason {
                    return .network(reason, partial: accumulated, signature: signature, finishReason: finishReason)
                }
                if Task.isCancelled || (error as? URLError)?.code == .cancelled { return .cancelled }
                AppLog.error(.gemini, "Request error: \(error.localizedDescription)")
                return .network(error.localizedDescription, partial: accumulated, signature: signature, finishReason: finishReason)
            }
        } onCancel: {
            dataTask.cancel()
        }
    }

    // MARK: - Delivery & History

    private func deliver(_ rawText: String, finishReason: String?) {
        if let onAnswerComplete {
            onAnswerComplete(rawText, finishReason)
        } else if let agentMessage = agentMessageCallback {
            agentMessage(rawText)
        } else {
            let parsed = AnswerFormat.parse(rawText, finishReason: finishReason)
            let summary = parsed.sections.map(\.text).joined(separator: " ")
            onOutputTranscription?(summary)
        }
        onTextReceived?(rawText)
    }

    private func recordTurn(
        userText: String,
        sentImage: Data?,
        sentFileURIs: [(uri: String, mimeType: String)] = [],
        rawText: String,
        signature: String?
    ) {
        if (sentImage != nil || !sentFileURIs.isEmpty) && usePerPhotoCleanContext {
            stripInlineImagesFromHistory()
        }
        // Preserve follow-up photo context on BOTH primary (fileData / previous_interaction_id)
        // and fallback `:streamGenerateContent` paths without lossy re-encoding.
        let userHistoryTurn: [String: Any]
        if !sentFileURIs.isEmpty {
            userHistoryTurn = Self.makeFallbackUserTurn(
                text: userText,
                fileURIs: sentFileURIs,
                inlineMedia: [],
                perPartMediaResolution: false
            )
        } else if let sentImage, (!useResumableFilesUpload || sentImage.count <= Self.resumableUploadThresholdBytes) {
            userHistoryTurn = Self.userTurn(text: userText, imageData: sentImage)
        } else {
            userHistoryTurn = Self.userTurn(text: userText, imageData: nil)
        }
        conversationHistory.append(userHistoryTurn)
        conversationHistory.append(Self.modelTurn(text: rawText, signature: signature))
        if conversationHistory.count > Self.maxHistoryEntries {
            conversationHistory.removeFirst(conversationHistory.count - Self.maxHistoryEntries)
        }
        if let sentImage {
            imageFingerprintInHistory = PhotoPayload.fingerprint(sentImage)
        }
        if !historyContainsImage && lastInteractionID == nil {
            imageFingerprintInHistory = nil
        }
    }

    private func backoff(attempt: Int) async {
        let base = min(6.0, pow(2.0, Double(max(0, attempt - 1))))
        let delay = base + Double.random(in: 0...0.4)
        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
    }

    // MARK: - Telemetry & Handover Helpers

    private func checkReachabilityWithHandoverGrace(generation: Int) async -> Bool {
        if let override = networkReachableOverride { return override }
        if !urlProtocolClasses.isEmpty { return true }
        let snap = await networkQuality.currentSnapshot()
        if snap.isSatisfied { return true }

        let grace = max(0, handoverGraceSeconds)
        guard grace > 0 else { return false }
        onTelemetryEvent?(.handoverWaiting(graceSeconds: Int(grace.rounded())))
        AppLog.info(.gemini, "Network path unsatisfied — waiting up to \(String(format: "%.1f", grace))s handover grace")
        let recovered = await networkQuality.waitForPathSatisfaction(graceSeconds: grace)
        guard generation == requestGeneration, !Task.isCancelled else { return false }
        return recovered
    }

    private func handleUploadProgress(_ event: UploadProgressEvent) {
        switch event {
        case .started(let totalBytes, let resumedFromBytes):
            let totalKB = max(1, totalBytes / 1024)
            let resumedKB = resumedFromBytes / 1024
            onStatusUpdate?(.uploading(progress: Double(resumedFromBytes) / Double(max(1, totalBytes)), kilobytes: totalKB))
            onTelemetryEvent?(.uploadStarted(totalKB: totalKB, resumedFromKB: resumedKB))

        case .milestone(let percent, let uploadedBytes, let totalBytes, let resumed):
            let totalKB = max(1, totalBytes / 1024)
            let uploadedKB = max(0, uploadedBytes / 1024)
            onStatusUpdate?(.uploading(progress: Double(percent) / 100.0, kilobytes: totalKB))
            onTelemetryEvent?(.uploadProgress(percent: percent, uploadedKB: uploadedKB, totalKB: totalKB, resumed: resumed))

        case .interruptedResuming(let percent, _, _, let attempt):
            onTelemetryEvent?(.uploadInterruptedResuming(percent: percent, attempt: attempt))

        case .completed(_, let totalBytes, let fromCache):
            let totalKB = max(1, totalBytes / 1024)
            onTelemetryEvent?(.uploadCompleted(totalKB: totalKB, fromCache: fromCache))
        }
    }

    private func makeInteractionSignalHandler(model: String, generation: Int) -> @Sendable (InteractionStreamSignal) -> Void {
        let notifiedStream = LockedBool()
        let lastProgressChars = LockedInt()
        return { [weak self] signal in
            Task { @MainActor [weak self] in
                guard let self, self.requestGeneration == generation else { return }
                switch signal {
                case .created(let intID):
                    self.lastInteractionID = intID
                case .verifyingMath(let toolName):
                    self.onTelemetryEvent?(.verifyingMath(toolName: toolName))
                case .textDelta(_, let accumulated, _):
                    if notifiedStream.setIfFalse() {
                        self.onStatusUpdate?(.streaming(model: model))
                        self.onTelemetryEvent?(.streamingStarted(model: model))
                    }
                    if lastProgressChars.advanceIfDeltaAtLeast(300, current: accumulated.count) {
                        let lines = accumulated.reduce(0) { $0 + ($1 == "\n" ? 1 : 0) }
                        self.onTelemetryEvent?(.streamingProgress(receivedChars: accumulated.count, completedLines: lines))
                    }
                    self.emitPartialStreamUpdate(accumulated: accumulated)
                case .completed:
                    break
                }
            }
        }
    }

    private func startReasoningHeartbeat(generation: Int) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            var elapsed = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 9_500_000_000)
                guard !Task.isCancelled, let self, self.requestGeneration == generation else { return }
                elapsed += 10
                self.onTelemetryEvent?(.reasoningHeartbeat(elapsedSeconds: elapsed))
            }
        }
    }

    private func persistOfflineOutbox(
        idempotencyKey: String,
        conversationID: UUID,
        question: String,
        firstImagePath: String?
    ) async {
        let manifest = OutboxPayloadManifest(prompt: question, firstImagePath: firstImagePath)
        let manifestJSON = (try? String(data: JSONEncoder().encode(manifest), encoding: .utf8)) ?? "{}"
        let record = OutboxRecord(
            idempotencyKey: idempotencyKey,
            turnID: UUID(),
            conversationID: conversationID,
            status: .pending,
            payloadManifestJSON: manifestJSON,
            transportMode: "interactions",
            attemptCount: 0,
            nextRetryAt: Date()
        )
        try? await localStore.upsertOutbox(record)
    }

    private func resolvedModelChain(for tier: NetworkTier, complexity: MathComplexityHint) -> [String] {
        if let override = modelChainOverride, !override.isEmpty {
            return override
        }
        let configured = Self.modelChain
        guard configured == Self.defaultModelChain else {
            return configured
        }
        if tier == .extreme || complexity == .quickMCQ {
            return [
                "gemini-3.5-flash-lite",
                "gemini-3.8-flash",
                "gemini-3.1-flash-lite",
                "gemini-4-hydrogen"
            ]
        }
        return configured
    }

    private static func recommendedThinkingLevel(
        for model: String,
        tier: NetworkTier,
        complexity: MathComplexityHint
    ) -> String? {
        let requested: String
        switch complexity {
        case .quickMCQ:
            requested = "low"
        case .deepVerification:
            requested = tier <= .fair ? "high" : "medium"
        case .standardEssay, .auto:
            requested = tier <= .fair ? "medium" : "low"
        }
        // Guarantees gemini-3.8-flash NEVER receives "minimal".
        return InteractionsAPIClient.sanitizedThinkingLevel(requested, for: model)
    }

    private static func failureKind(for classification: HTTPFailureClass) -> GeminiFailureKind {
        switch classification {
        case .rateLimitedRPM, .rateLimitedRPD: return .rateLimited
        case .badKey: return .badAPIKey
        case .modelUnavailable: return .modelUnavailable
        case .serverOverloaded, .serverError: return .serverOverloaded
        case .captivePortal: return .offline
        case .staleResourceScope, .unsupportedCapability, .staleSignature, .fatal: return .blockedOrInvalid
        }
    }

    private static func failureDetail(for classification: HTTPFailureClass) -> GeminiFailureDetail {
        switch classification {
        case .rateLimitedRPM, .rateLimitedRPD: return .rateLimited
        case .badKey: return .badAPIKey
        case .modelUnavailable: return .modelUnavailable
        case .serverOverloaded, .serverError: return .serverOverloaded
        case .captivePortal: return .captivePortal
        case .staleResourceScope: return .staleResource
        case .unsupportedCapability, .staleSignature, .fatal: return .blockedOrInvalid
        }
    }

    // MARK: - Response parsing (pure, unit-testable)

    struct StreamChunk: Equatable {
        var text: String
        var finishReason: String?
        var blockReason: String?
        var thoughtSignature: String? = nil
    }

    nonisolated static func parseSSELine(_ line: String) -> StreamChunk? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("data:") else { return nil }
        let payload = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
        guard payload != "[DONE]",
              let data = payload.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return parseResponseObject(json)
    }

    nonisolated static func parseResponseObject(_ json: [String: Any]) -> StreamChunk {
        var text = ""
        var finishReason: String?
        var signature: String?
        if let candidates = json["candidates"] as? [[String: Any]], let first = candidates.first {
            finishReason = first["finishReason"] as? String
            if let content = first["content"] as? [String: Any],
               let parts = content["parts"] as? [[String: Any]] {
                for part in parts {
                    if let sig = part["thoughtSignature"] as? String, !sig.isEmpty { signature = sig }
                    guard (part["thought"] as? Bool) != true else { continue }
                    if let t = part["text"] as? String { text += t }
                }
            }
        }
        let blockReason = (json["promptFeedback"] as? [String: Any])?["blockReason"] as? String
        return StreamChunk(text: text, finishReason: finishReason, blockReason: blockReason, thoughtSignature: signature)
    }

    nonisolated static func classifyHTTPError(
        status: Int,
        body: String,
        retryAfter: String?,
        contentType: String? = nil,
        hasScopedResourceReference: Bool = false
    ) -> AttemptOutcome {
        let classified = CircuitBreakerEngine.classifyHTTPFailure(
            status: status,
            body: body,
            contentType: contentType,
            retryAfterHeader: retryAfter,
            hasScopedResourceReference: hasScopedResourceReference
        )
        switch classified {
        case .rateLimitedRPM(let seconds):
            return .rateLimited(retryAfter: seconds)
        case .rateLimitedRPD:
            return .rateLimited(retryAfter: CircuitBreakerEngine.maxRetryAfterCapSeconds)
        case .badKey(let detail):
            return .badKey(detail)
        case .modelUnavailable(let detail):
            return .modelUnavailable(detail)
        case .staleResourceScope(let kind, let detail):
            return .staleResourceScope(resourceKind: kind, detail: detail)
        case .captivePortal(let msg):
            return .captivePortal(msg)
        case .unsupportedCapability(let cap, let detail):
            if cap == "mediaResolution" { return .unsupportedField(.mediaResolution, detail) }
            if cap == "thinking" { return .unsupportedField(.thinking, detail) }
            return .fatal(detail)
        case .staleSignature(let detail):
            return .staleSignature(detail)
        case .serverOverloaded(let detail), .serverError(let detail):
            return .serverError(detail)
        case .fatal(let detail):
            return .fatal(detail)
        }
    }

    // MARK: - Keys, models, rotation & reset

    nonisolated static func parseKeys(_ raw: String) -> [String] {
        var seen = Set<String>()
        return raw.components(separatedBy: CharacterSet(charactersIn: ",; \n\r\t"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private func getAvailableKeyList() -> [String] {
        if let apiKeysOverride { return apiKeysOverride }
        return Self.parseKeys(SettingsManager.shared.settings.geminiAPIKey)
    }

    nonisolated static func shortModelLabel(_ model: String) -> String {
        if model.contains("4-hydrogen") { return "4 Hydrogen" }
        if model.contains("3.8") { return "3.8" }
        if model.contains("3.5") { return "3.5" }
        if model.contains("3.1") { return "3.1" }
        if model.contains("2.5") { return "2.5" }
        return model.replacingOccurrences(of: "gemini-", with: "")
    }

    nonisolated static func rotationNotice(
        code: String,
        currentModel: String,
        currentKeyNumber: Int,
        next: (model: String, keyNumber: Int)?,
        speaksVietnamese: Bool
    ) -> (screen: String, spoken: String) {
        let curShort = shortModelLabel(currentModel)
        if let next {
            if next.model == currentModel {
                let screen = "\(currentModel) · key \(currentKeyNumber) lỗi \(code) — đổi sang key \(next.keyNumber)"
                let spoken = speaksVietnamese
                    ? "Key \(currentKeyNumber) đang bận lỗi \(code), đang đổi sang key \(next.keyNumber)."
                    : "Key \(currentKeyNumber) returned \(code), switching to key \(next.keyNumber)."
                return (screen, spoken)
            } else {
                let nextShort = shortModelLabel(next.model)
                let screen = "Hết key cho \(currentModel) (\(code)) — hạ xuống \(next.model) (key \(next.keyNumber))"
                let spoken = speaksVietnamese
                    ? "Hết key cho model \(curShort), đang hạ xuống model \(nextShort)."
                    : "All keys for model \(curShort) hit \(code), falling back to model \(nextShort)."
                return (screen, spoken)
            }
        }
        let screen = "Tất cả API key đều gặp lỗi \(code) — đang chờ thử lại…"
        let spoken = speaksVietnamese
            ? "Tất cả API key đang gặp lỗi \(code), đang thử lại."
            : "All API keys hit \(code), retrying."
        return (screen, spoken)
    }

    func resetNetworkState() {
        mediaResolutionMode = .perPartUltraHigh
        thinkingSupported = true
        interactionsEndpointSupported = true
        interactionsBackgroundSupported = true
        codeExecutionSupported = true
        originKeyHash = nil
        lastInteractionID = nil
        pendingResetTask = Task { [circuitBreaker, networkQuality] in
            await circuitBreaker.resetAll()
            await networkQuality.resetTelemetry()
        }
    }

    func resetNetworkStateAsync() async {
        resetNetworkState()
        if let pending = pendingResetTask {
            await pending.value
            pendingResetTask = nil
        }
        if let pendingSession = pendingSessionUpdateTask {
            await pendingSession.value
            pendingSessionUpdateTask = nil
        }
    }

    private func emitPartialStreamUpdate(accumulated: String) {
        if EssayWireV3Parser.isEssayWireV3(accumulated) {
            let partialIR = EssayWireV3Parser.partialParse(in: accumulated)
            if !partialIR.requestsCapture {
                onPartialEssayWire?(partialIR)
            }
            return
        }
        // Hold back an incomplete leading `@...` EssayWireV3 tag until its `|` arrives so AnswerFormat never treats it as prose.
        let trimmed = accumulated.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("@") {
            return
        }
        let partial = AnswerFormat.partialAnswer(in: accumulated)
        if !partial.requestsCapture && (!partial.sections.isEmpty || partial.isTypeKnown) {
            onPartialAnswer?(partial)
        }
    }

    // MARK: - System Prompt (v2.1 + v4.0 EssayWireV3, PLAN.md §4.2, T4.1)

    func buildSystemPrompt(pageCount: Int = 1) -> String {
        let settings = SettingsManager.shared.settings
        return PromptV2.systemPrompt(
            now: Date(),
            timeZone: .current,
            userPrompt: settings.userPrompt,
            memories: settings.memories,
            modeHint: settings.usageMode.systemPromptHint,
            preferEssayWireV3: settings.preferEssayWireV3,
            mathLevel: settings.mathEducationLevel,
            pageCount: max(1, pageCount)
        )
    }
}

private struct SendableHistoryBox: @unchecked Sendable {
    let entries: [[String: Any]]

    init(_ entries: [[String: Any]]) {
        self.entries = entries
    }
}

private final class LockedBool: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func setIfFalse() -> Bool {
        lock.withLock {
            if value { return false }
            value = true
            return true
        }
    }
}

private final class LockedInt: @unchecked Sendable {
    private let lock = NSLock()
    private var lastValue = 0

    func advanceIfDeltaAtLeast(_ delta: Int, current: Int) -> Bool {
        lock.withLock {
            if current - lastValue >= delta {
                lastValue = current
                return true
            }
            return false
        }
    }
}

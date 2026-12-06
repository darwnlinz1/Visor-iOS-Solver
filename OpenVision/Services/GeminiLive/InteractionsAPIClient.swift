// OpenVision - InteractionsAPIClient.swift
// Gemini Interactions API (`Api-Revision: 2026-05-20`) streaming & lossless resume client (v4.0).
// - POST /v1beta/interactions with `store: true`, `background: true`, `previous_interaction_id`.
// - GET  /v1beta/interactions/{id}?stream=true&last_event_id=... lossless cursor resume across drops.
// - Parses May 2026 SSE events (`interaction.created`, `interaction.status_update`, `step.start`,
//   `step.delta`, `step.stop`, `interaction.completed` as SOLE completion gate closing N-01!).
// - Phase-aware watchdogs (8-15s connect, 30-40s open thought/code_execution_call, 12s active text
//   delta, 5s error body) backed by real URLSessionDataTask cancellation.
// - HTTP/3 QUIC (`assumesHTTP3Capable`), strict redirect & Captive Portal Content-Type guard,
//   and clean capability downgrade signals to `:streamGenerateContent?alt=sse`.

import Foundation

public enum InteractionMediaInput: Equatable, Sendable {
    case imageURI(uri: String, mimeType: String)
    case imageInline(data: Data, mimeType: String)
    case audioURI(uri: String, mimeType: String)
    case audioInline(data: Data, mimeType: String)
}

public struct InteractionRequestPayload: Equatable, Sendable {
    public let model: String
    public let systemInstruction: String
    public let promptText: String
    public let media: [InteractionMediaInput]
    public let previousInteractionID: String?
    public let store: Bool
    public let background: Bool
    public let thinkingLevel: String?
    public let enableCodeExecution: Bool
    public let temperature: Double
    public let maxOutputTokens: Int

    public init(
        model: String,
        systemInstruction: String,
        promptText: String,
        media: [InteractionMediaInput] = [],
        previousInteractionID: String? = nil,
        store: Bool = true,
        background: Bool = true,
        thinkingLevel: String? = "medium",
        enableCodeExecution: Bool = false,
        temperature: Double = 0.2,
        maxOutputTokens: Int = 8192
    ) {
        self.model = model
        self.systemInstruction = systemInstruction
        self.promptText = promptText
        self.media = media
        self.previousInteractionID = previousInteractionID
        self.store = store
        self.background = background
        self.thinkingLevel = thinkingLevel
        self.enableCodeExecution = enableCodeExecution
        self.temperature = temperature
        self.maxOutputTokens = maxOutputTokens
    }
}

/// Watchdog phase timeouts tailored to `Api-Revision: 2026-05-20` lifecycle events.
public struct InteractionWatchdogConfig: Equatable, Sendable {
    public let connectSeconds: TimeInterval
    public let thoughtOrToolSeconds: TimeInterval
    public let textDeltaSeconds: TimeInterval
    public let interStepSeconds: TimeInterval
    public let errorBodySeconds: TimeInterval

    public init(
        connectSeconds: TimeInterval = 12.0,
        thoughtOrToolSeconds: TimeInterval = 35.0,
        textDeltaSeconds: TimeInterval = 12.0,
        interStepSeconds: TimeInterval = 15.0,
        errorBodySeconds: TimeInterval = 5.0
    ) {
        self.connectSeconds = connectSeconds
        self.thoughtOrToolSeconds = thoughtOrToolSeconds
        self.textDeltaSeconds = textDeltaSeconds
        self.interStepSeconds = interStepSeconds
        self.errorBodySeconds = errorBodySeconds
    }

    public static func forTier(_ tier: NetworkTier, highThinking: Bool = false) -> InteractionWatchdogConfig {
        let connect: TimeInterval = tier >= .poor ? 15.0 : 8.0
        let thoughtTool: TimeInterval = highThinking ? 40.0 : 30.0
        return InteractionWatchdogConfig(
            connectSeconds: connect,
            thoughtOrToolSeconds: thoughtTool,
            textDeltaSeconds: 12.0,
            interStepSeconds: 15.0,
            errorBodySeconds: 5.0
        )
    }
}

/// Decoded May 2026 SSE event from `/v1beta/interactions`.
public enum InteractionSSEEvent: Equatable, Sendable {
    case created(interactionID: String, eventID: String?)
    case statusUpdate(interactionID: String?, status: String, eventID: String?)
    case stepStart(stepType: String, stepID: String?, eventID: String?)
    case stepDelta(text: String?, thoughtSummary: String?, stepType: String?, eventID: String?)
    case stepStop(stepType: String?, stepID: String?, eventID: String?)
    case completed(interactionID: String?, finishReason: String, finalText: String?, eventID: String?)
    case failed(message: String, eventID: String?)
}

/// Incremental callbacks emitted while an interaction stream is active.
public enum InteractionStreamSignal: Equatable, Sendable {
    case created(interactionID: String)
    case verifyingMath(toolName: String)
    case textDelta(delta: String, accumulated: String, eventID: String?)
    case completed(interactionID: String?, fullText: String, finishReason: String)
}

public enum InteractionCapabilityDowngrade: Equatable, Sendable {
    case backgroundUnsupported
    case thinkingUnsupported
    case codeExecutionUnsupported
    case interactionsEndpointUnsupported
}

public enum InteractionStreamOutcome: Equatable, Sendable {
    case completed(
        interactionID: String?,
        text: String,
        finishReason: String,
        lastEventID: String?
    )
    case interrupted(
        reason: String,
        interactionID: String?,
        lastEventID: String?,
        partialText: String
    )
    case httpFailure(
        status: Int,
        classification: HTTPFailureClass,
        rawBody: String,
        retryAfterHeader: String?
    )
    case capabilityDowngrade(InteractionCapabilityDowngrade, detail: String)
    case captivePortal(String)
    case cancelled
}

// MARK: - Streaming URLSessionDataTask Bridge (Real Task Cancel + Watchdogs + Redirect Guard)

private final class StreamingHTTPDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let allowedHost: String
    private let onSample: (@Sendable (TransportTransactionSample) -> Void)?

    private let lock = NSLock()
    private var responseContinuation: CheckedContinuation<HTTPURLResponse, Error>?
    private var bufferedResponse: Result<HTTPURLResponse, Error>?
    private var bodyContinuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var _blockedRedirect: URL?
    private var _receivedResponse = false

    let bodyStream: AsyncThrowingStream<Data, Error>

    init(
        allowedHost: String,
        onSample: (@Sendable (TransportTransactionSample) -> Void)? = nil
    ) {
        self.allowedHost = allowedHost.lowercased()
        self.onSample = onSample
        var captured: AsyncThrowingStream<Data, Error>.Continuation?
        self.bodyStream = AsyncThrowingStream { cont in
            captured = cont
        }
        self.bodyContinuation = captured
    }

    var blockedRedirect: URL? {
        lock.withLock { _blockedRedirect }
    }

    func waitForResponse() async throws -> HTTPURLResponse {
        try await withCheckedThrowingContinuation { cont in
            let ready: Result<HTTPURLResponse, Error>? = lock.withLock {
                if let buffered = bufferedResponse {
                    bufferedResponse = nil
                    return buffered
                }
                self.responseContinuation = cont
                return nil
            }
            if let ready {
                cont.resume(with: ready)
            }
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
            if let bad = request.url {
                lock.withLock { _blockedRedirect = bad }
            }
            AppLog.warning(.gemini, "Blocked cross-host redirect on Interactions API (possible captive portal)")
            completionHandler(nil)
            return
        }
        completionHandler(request)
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
                if c == nil && bufferedResponse == nil {
                    bufferedResponse = .failure(err)
                }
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
            if c == nil && bufferedResponse == nil {
                bufferedResponse = .success(http)
            }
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
        let pendingResp = lock.withLock { () -> CheckedContinuation<HTTPURLResponse, Error>? in
            let c = responseContinuation
            responseContinuation = nil
            if c == nil && !_receivedResponse && bufferedResponse == nil {
                bufferedResponse = .failure(fallbackError)
            }
            return c
        }
        if let error {
            pendingResp?.resume(throwing: error)
            bodyContinuation?.finish(throwing: error)
        } else {
            pendingResp?.resume(throwing: fallbackError)
            bodyContinuation?.finish()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        if let sample = TransportTransactionSample(metrics: metrics) {
            onSample?(sample)
        }
    }
}

private enum StreamWatchdogPhase: Sendable {
    case connecting
    case executingToolOrThought
    case streamingText
    case interStep
    case readingErrorBody
}

private final class PhaseWatchdogState: @unchecked Sendable {
    private let lock = NSLock()
    private var phase: StreamWatchdogPhase = .connecting
    private var lastTouch: Date = Date()
    private var triggeredReason: String?

    func setPhase(_ newPhase: StreamWatchdogPhase) {
        lock.withLock {
            phase = newPhase
            lastTouch = Date()
        }
    }

    func touch() {
        lock.withLock { lastTouch = Date() }
    }

    func checkTimeout(config: InteractionWatchdogConfig) -> String? {
        lock.withLock {
            let limit: TimeInterval
            let label: String
            switch phase {
            case .connecting:
                limit = config.connectSeconds
                label = "connect timeout (\(Int(limit))s)"
            case .executingToolOrThought:
                limit = config.thoughtOrToolSeconds
                label = "thought/code_execution timeout (\(Int(limit))s)"
            case .streamingText:
                limit = config.textDeltaSeconds
                label = "SSE text delta stall (\(Int(limit))s)"
            case .interStep:
                limit = config.interStepSeconds
                label = "SSE inter-step stall (\(Int(limit))s)"
            case .readingErrorBody:
                limit = config.errorBodySeconds
                label = "error body timeout (\(Int(limit))s)"
            }
            if Date().timeIntervalSince(lastTouch) >= limit {
                triggeredReason = label
                return label
            }
            return nil
        }
    }

    var timeoutReason: String? {
        lock.withLock { triggeredReason }
    }
}

private final class ManagedInteractionsSessionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var session: URLSession

    init(session: URLSession) {
        self.session = session
    }

    var current: URLSession {
        lock.withLock { session }
    }

    func replace(with newSession: URLSession) {
        let old = lock.withLock { () -> URLSession in
            let prev = session
            session = newSession
            return prev
        }
        old.invalidateAndCancel()
    }

    deinit {
        session.invalidateAndCancel()
    }
}

// MARK: - InteractionsAPIClient

public actor InteractionsAPIClient {
    public static let apiRevision = "2026-05-20"
    public static let apiHost = "generativelanguage.googleapis.com"
    public static let interactionsBaseURL = URL(string: "https://generativelanguage.googleapis.com/v1beta/interactions")!

    private let networkQuality: NetworkQualityActor
    private let baseURL: URL
    private let sessionBox: ManagedInteractionsSessionBox

    public init(
        networkQuality: NetworkQualityActor = .shared,
        baseURL: URL = InteractionsAPIClient.interactionsBaseURL,
        protocolClasses: [AnyClass] = []
    ) {
        self.networkQuality = networkQuality
        self.baseURL = baseURL
        self.sessionBox = ManagedInteractionsSessionBox(session: Self.makeSession(protocolClasses: protocolClasses))
    }

    public func updateProtocolClasses(_ classes: [AnyClass]) {
        sessionBox.replace(with: Self.makeSession(protocolClasses: classes))
    }

    /// Sanitizes thinking level so `gemini-3.8-flash` NEVER receives `"minimal"` (which returns HTTP 400).
    public static func sanitizedThinkingLevel(_ requested: String?, for model: String) -> String? {
        guard let raw = requested?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return nil
        }
        if model.lowercased().contains("3.8-flash") && raw == "minimal" {
            return "low"
        }
        return raw
    }

    /// Builds the `Api-Revision: 2026-05-20` JSON body for `POST /v1beta/interactions`.
    public static func makeCreateBody(for payload: InteractionRequestPayload) throws -> Data {
        var inputParts: [[String: Any]] = []
        for item in payload.media {
            switch item {
            case .imageURI(let uri, let mimeType):
                inputParts.append([
                    "type": "image",
                    "uri": uri,
                    "mime_type": mimeType
                ])
            case .imageInline(let data, let mimeType):
                inputParts.append([
                    "type": "image",
                    "data": data.base64EncodedString(),
                    "mime_type": mimeType
                ])
            case .audioURI(let uri, let mimeType):
                inputParts.append([
                    "type": "audio",
                    "uri": uri,
                    "mime_type": mimeType
                ])
            case .audioInline(let data, let mimeType):
                inputParts.append([
                    "type": "audio",
                    "data": data.base64EncodedString(),
                    "mime_type": mimeType
                ])
            }
        }
        inputParts.append([
            "type": "text",
            "text": payload.promptText
        ])

        var generationConfig: [String: Any] = [
            "temperature": payload.temperature,
            "max_output_tokens": payload.maxOutputTokens
        ]
        if let safeThinking = sanitizedThinkingLevel(payload.thinkingLevel, for: payload.model) {
            generationConfig["thinking_level"] = safeThinking
        }

        var body: [String: Any] = [
            "model": payload.model,
            "system_instruction": payload.systemInstruction,
            "input": inputParts,
            "store": payload.store,
            "background": payload.background,
            "stream": true,
            "generation_config": generationConfig
        ]
        if let prevID = payload.previousInteractionID, !prevID.isEmpty {
            body["previous_interaction_id"] = prevID
        }
        if payload.enableCodeExecution {
            body["tools"] = [["type": "code_execution"]]
        }
        return try JSONSerialization.data(withJSONObject: body, options: [])
    }

    /// Starts a streaming `POST /v1beta/interactions` request (`Api-Revision: 2026-05-20`).
    public func createInteractionStream(
        payload: InteractionRequestPayload,
        apiKey: String,
        watchdogConfig: InteractionWatchdogConfig = InteractionWatchdogConfig(),
        onSignal: (@Sendable (InteractionStreamSignal) -> Void)? = nil
    ) async -> InteractionStreamOutcome {
        let bodyData: Data
        do {
            bodyData = try Self.makeCreateBody(for: payload)
        } catch {
            return .httpFailure(
                status: 400,
                classification: .fatal("JSON encode error: \(error.localizedDescription)"),
                rawBody: error.localizedDescription,
                retryAfterHeader: nil
            )
        }

        var request = URLRequest(url: baseURL)
        request.httpMethod = "POST"
        request.setValue(Self.apiRevision, forHTTPHeaderField: "Api-Revision")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
        request.httpBody = bodyData
        request.assumesHTTP3Capable = await networkQuality.shouldAssumeHTTP3()
        request.timeoutInterval = max(watchdogConfig.thoughtOrToolSeconds + 20.0, 60.0)

        let hasScopedRef = (payload.previousInteractionID != nil) || payload.media.contains {
            switch $0 {
            case .imageURI, .audioURI: return true
            case .imageInline, .audioInline: return false
            }
        }

        return await runStream(
            request: request,
            initialInteractionID: nil,
            initialLastEventID: nil,
            initialAccumulatedText: "",
            hasScopedResourceReference: hasScopedRef,
            watchdogConfig: watchdogConfig,
            onSignal: onSignal
        )
    }

    /// Resumes an interrupted interaction stream losslessly via
    /// `GET /v1beta/interactions/{id}?stream=true&last_event_id=...` pinned to `originKey`.
    public func resumeInteractionStream(
        interactionID: String,
        lastEventID: String?,
        priorAccumulatedText: String = "",
        apiKey: String,
        watchdogConfig: InteractionWatchdogConfig = InteractionWatchdogConfig(),
        onSignal: (@Sendable (InteractionStreamSignal) -> Void)? = nil
    ) async -> InteractionStreamOutcome {
        var components = URLComponents(
            url: baseURL.appendingPathComponent(interactionID),
            resolvingAgainstBaseURL: false
        )
        var queryItems = [URLQueryItem(name: "stream", value: "true")]
        if let lastEventID, !lastEventID.isEmpty {
            queryItems.append(URLQueryItem(name: "last_event_id", value: lastEventID))
        }
        components?.queryItems = queryItems

        guard let url = components?.url else {
            return .httpFailure(
                status: 400,
                classification: .fatal("Invalid interaction resume URL"),
                rawBody: "Invalid interaction resume URL",
                retryAfterHeader: nil
            )
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(Self.apiRevision, forHTTPHeaderField: "Api-Revision")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
        request.assumesHTTP3Capable = await networkQuality.shouldAssumeHTTP3()
        request.timeoutInterval = max(watchdogConfig.thoughtOrToolSeconds + 20.0, 60.0)

        return await runStream(
            request: request,
            initialInteractionID: interactionID,
            initialLastEventID: lastEventID,
            initialAccumulatedText: priorAccumulatedText,
            hasScopedResourceReference: true,
            watchdogConfig: watchdogConfig,
            onSignal: onSignal
        )
    }

    // MARK: - Pure May 2026 SSE Event Parser (Unit-Testable)

    /// Parses one complete SSE event frame (`event:`, `id:`, `data:`) into an `InteractionSSEEvent`.
    public static func parseSSEFrame(
        eventName: String?,
        sseID: String?,
        dataPayload: String
    ) -> InteractionSSEEvent? {
        let trimmedData = dataPayload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedData.isEmpty, trimmedData != "[DONE]",
              let jsonData = trimmedData.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            return nil
        }

        let eventType = ((json["event_type"] as? String)
            ?? (json["type"] as? String)
            ?? eventName
            ?? "").lowercased()
        let eventID = (json["event_id"] as? String) ?? sseID
        let interactionObj = json["interaction"] as? [String: Any]
        let interactionID = (interactionObj?["id"] as? String) ?? (json["interaction_id"] as? String)

        switch eventType {
        case "interaction.created", "interaction.start":
            if let id = interactionID ?? (json["id"] as? String), !id.isEmpty {
                return .created(interactionID: id, eventID: eventID)
            }
            return nil

        case "interaction.status_update":
            let status = (json["status"] as? String)
                ?? (interactionObj?["status"] as? String)
                ?? "in_progress"
            return .statusUpdate(interactionID: interactionID, status: status, eventID: eventID)

        case "step.start", "content.start":
            let stepObj = (json["step"] as? [String: Any]) ?? (json["content"] as? [String: Any])
            let stepType = ((stepObj?["type"] as? String)
                ?? (json["step_type"] as? String)
                ?? (json["content_type"] as? String)
                ?? "model_output").lowercased()
            let stepID = (stepObj?["id"] as? String)
                ?? (json["step_id"] as? String)
                ?? (json["index"].map { "\($0)" })
            return .stepStart(stepType: stepType, stepID: stepID, eventID: eventID)

        case "step.delta", "content.delta":
            let deltaObj = json["delta"] as? [String: Any]
            let stepType = ((deltaObj?["type"] as? String)
                ?? (json["step_type"] as? String))?.lowercased()

            let text = (deltaObj?["text"] as? String)
                ?? ((deltaObj?["content"] as? [String: Any])?["text"] as? String)
                ?? (json["text"] as? String)
            let thoughtSummary = (deltaObj?["thought_summary"] as? String)
                ?? (deltaObj?["thought"] as? String)
            return .stepDelta(
                text: text,
                thoughtSummary: thoughtSummary,
                stepType: stepType,
                eventID: eventID
            )

        case "step.stop", "content.stop":
            let stepObj = json["step"] as? [String: Any]
            let stepType = ((stepObj?["type"] as? String) ?? (json["step_type"] as? String))?.lowercased()
            let stepID = (stepObj?["id"] as? String) ?? (json["step_id"] as? String)
            return .stepStop(stepType: stepType, stepID: stepID, eventID: eventID)

        case "interaction.completed", "interaction.complete":
            let finishReason = (json["finish_reason"] as? String)
                ?? (interactionObj?["finish_reason"] as? String)
                ?? "STOP"
            let finalText = extractFinalText(from: interactionObj ?? json)
            return .completed(
                interactionID: interactionID,
                finishReason: finishReason,
                finalText: finalText,
                eventID: eventID
            )

        case "interaction.failed", "error":
            let errObj = json["error"] as? [String: Any]
            let message = (errObj?["message"] as? String)
                ?? (json["message"] as? String)
                ?? "Interaction failed"
            return .failed(message: message, eventID: eventID)

        default:
            // Graceful fallback if delta text arrives without explicit event_type wrapper.
            if let deltaObj = json["delta"] as? [String: Any], let text = deltaObj["text"] as? String {
                return .stepDelta(text: text, thoughtSummary: nil, stepType: nil, eventID: eventID)
            }
            return nil
        }
    }

    // MARK: - Core Streaming Engine

    private func runStream(
        request: URLRequest,
        initialInteractionID: String?,
        initialLastEventID: String?,
        initialAccumulatedText: String,
        hasScopedResourceReference: Bool,
        watchdogConfig: InteractionWatchdogConfig,
        onSignal: (@Sendable (InteractionStreamSignal) -> Void)?
    ) async -> InteractionStreamOutcome {
        let allowedHost = request.url?.host ?? Self.apiHost
        let delegate = StreamingHTTPDelegate(
            allowedHost: allowedHost,
            onSample: { [networkQuality] sample in
                Task { await networkQuality.recordTransactionSample(sample) }
            }
        )

        let watchdogState = PhaseWatchdogState()
        let dataTask = sessionBox.current.dataTask(with: request)
        dataTask.delegate = delegate

        let watchdogTask = Task {
            let pollNs: UInt64 = 200_000_000 // 200ms
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: pollNs)
                guard !Task.isCancelled else { return }
                if watchdogState.checkTimeout(config: watchdogConfig) != nil {
                    dataTask.cancel()
                    return
                }
            }
        }
        defer { watchdogTask.cancel() }

        var interactionID = initialInteractionID
        var lastEventID = initialLastEventID
        var accumulated = initialAccumulatedText
        var sawCompletedEvent = false
        var finalFinishReason = "STOP"

        return await withTaskCancellationHandler {
            dataTask.resume()

            // 1. Wait for HTTP response headers under connect watchdog.
            let http: HTTPURLResponse
            do {
                http = try await delegate.waitForResponse()
            } catch {
                if delegate.blockedRedirect != nil {
                    await networkQuality.markCaptivePortalDetected()
                    return .captivePortal("Wi-Fi chuyển hướng sang cổng đăng nhập (Captive Portal).")
                }
                if let reason = watchdogState.timeoutReason {
                    if await networkQuality.shouldAssumeHTTP3() {
                        await networkQuality.recordQUICConnectTimeout()
                    }
                    return .interrupted(
                        reason: reason,
                        interactionID: interactionID,
                        lastEventID: lastEventID,
                        partialText: accumulated
                    )
                }
                if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                    return .cancelled
                }
                return .interrupted(
                    reason: error.localizedDescription,
                    interactionID: interactionID,
                    lastEventID: lastEventID,
                    partialText: accumulated
                )
            }

            if delegate.blockedRedirect != nil {
                dataTask.cancel()
                await networkQuality.markCaptivePortalDetected()
                return .captivePortal("Wi-Fi chuyển hướng sang cổng đăng nhập (Captive Portal).")
            }

            let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()

            // 2. Non-2xx status: read error body with strict 5s watchdog (fixes N-06!).
            guard (200...299).contains(http.statusCode) else {
                watchdogState.setPhase(.readingErrorBody)
                var errorData = Data()
                do {
                    for try await chunk in delegate.bodyStream {
                        watchdogState.touch()
                        errorData.append(chunk)
                        if errorData.count >= 4096 {
                            dataTask.cancel()
                            break
                        }
                    }
                } catch {
                    // Use whatever error bytes arrived before timeout/cancel.
                }
                let errorBody = String(decoding: errorData.prefix(4096), as: UTF8.self)
                let retryAfter = http.value(forHTTPHeaderField: "Retry-After")
                let classified = CircuitBreakerEngine.classifyHTTPFailure(
                    status: http.statusCode,
                    body: errorBody,
                    contentType: contentType,
                    retryAfterHeader: retryAfter,
                    hasScopedResourceReference: hasScopedResourceReference
                )

                if case .captivePortal(let msg) = classified {
                    await networkQuality.markCaptivePortalDetected()
                    return .captivePortal(msg)
                }
                if let downgrade = Self.detectCapabilityDowngrade(status: http.statusCode, body: errorBody, classification: classified) {
                    return .capabilityDowngrade(downgrade, detail: errorBody)
                }
                return .httpFailure(
                    status: http.statusCode,
                    classification: classified,
                    rawBody: errorBody,
                    retryAfterHeader: retryAfter
                )
            }

            // 3. Captive Portal HTTP 200 HTML guard BEFORE parsing any SSE bytes!
            if contentType.contains("text/html") || (!contentType.isEmpty && !contentType.contains("text/event-stream") && !contentType.contains("json")) {
                dataTask.cancel()
                await networkQuality.markCaptivePortalDetected()
                return .captivePortal("Wi-Fi trả về trang đăng nhập thay vì luồng Gemini (Captive Portal).")
            }

            // 4. Parse UTF-8 SSE frames line-by-line (byte-buffered to protect multi-byte Vietnamese chars).
            watchdogState.setPhase(.interStep)
            var rawLineBuffer = Data()
            var currentEventName: String?
            var currentSSEID: String?
            var currentDataLines: [String] = []
            var didInspectPrefixForHTML = false

            func dispatchCurrentFrame() -> InteractionStreamOutcome? {
                guard !currentDataLines.isEmpty else {
                    currentEventName = nil
                    currentSSEID = nil
                    return nil
                }
                let payload = currentDataLines.joined(separator: "\n")
                let evName = currentEventName
                let evID = currentSSEID
                currentEventName = nil
                currentSSEID = nil
                currentDataLines.removeAll(keepingCapacity: true)

                guard let event = Self.parseSSEFrame(eventName: evName, sseID: evID, dataPayload: payload) else {
                    return nil
                }

                switch event {
                case .created(let id, let eID):
                    interactionID = id
                    if let eID, !eID.isEmpty { lastEventID = eID }
                    watchdogState.setPhase(.interStep)
                    onSignal?(.created(interactionID: id))

                case .statusUpdate(let id, _, let eID):
                    if let id, !id.isEmpty { interactionID = id }
                    if let eID, !eID.isEmpty { lastEventID = eID }
                    watchdogState.touch()

                case .stepStart(let stepType, _, let eID):
                    if let eID, !eID.isEmpty { lastEventID = eID }
                    if stepType == "thought" || stepType == "code_execution_call" || stepType.contains("code_execution") || stepType.contains("tool") {
                        watchdogState.setPhase(.executingToolOrThought)
                        onSignal?(.verifyingMath(toolName: stepType))
                    } else if stepType == "model_output" || stepType == "text" {
                        watchdogState.setPhase(.streamingText)
                    } else {
                        watchdogState.setPhase(.interStep)
                    }

                case .stepDelta(let text, let thoughtSummary, let stepType, let eID):
                    if let eID, !eID.isEmpty { lastEventID = eID }
                    if let stepType, stepType == "thought" || stepType.contains("code_execution") {
                        watchdogState.setPhase(.executingToolOrThought)
                    } else if let text, !text.isEmpty {
                        watchdogState.setPhase(.streamingText)
                        accumulated += text
                        onSignal?(.textDelta(delta: text, accumulated: accumulated, eventID: lastEventID))
                    } else if thoughtSummary != nil {
                        watchdogState.setPhase(.executingToolOrThought)
                    } else {
                        watchdogState.touch()
                    }

                case .stepStop(_, _, let eID):
                    if let eID, !eID.isEmpty { lastEventID = eID }
                    watchdogState.setPhase(.interStep)

                case .completed(let id, let finishReason, let finalText, let eID):
                    if let id, !id.isEmpty { interactionID = id }
                    if let eID, !eID.isEmpty { lastEventID = eID }
                    if accumulated.isEmpty, let finalText, !finalText.isEmpty {
                        accumulated = finalText
                    }
                    finalFinishReason = finishReason
                    sawCompletedEvent = true
                    onSignal?(.completed(interactionID: interactionID, fullText: accumulated, finishReason: finishReason))

                case .failed(let message, let eID):
                    if let eID, !eID.isEmpty { lastEventID = eID }
                    return .interrupted(
                        reason: "Interaction failed: \(message)",
                        interactionID: interactionID,
                        lastEventID: lastEventID,
                        partialText: accumulated
                    )
                }
                return nil
            }

            func processLine(_ line: String) -> InteractionStreamOutcome? {
                if line.isEmpty {
                    return dispatchCurrentFrame()
                }
                if line.hasPrefix(":") {
                    // SSE comment / keep-alive heartbeat resets silence watchdog.
                    watchdogState.touch()
                    return nil
                }
                if line.hasPrefix("event:") {
                    currentEventName = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                } else if line.hasPrefix("id:") {
                    currentSSEID = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                } else if line.hasPrefix("data:") {
                    let value = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                    currentDataLines.append(value)
                }
                return nil
            }

            do {
                for try await chunk in delegate.bodyStream {
                    guard !Task.isCancelled else {
                        dataTask.cancel()
                        return .cancelled
                    }
                    watchdogState.touch()
                    rawLineBuffer.append(chunk)

                    if !didInspectPrefixForHTML && rawLineBuffer.count >= 16 {
                        didInspectPrefixForHTML = true
                        let head = String(decoding: rawLineBuffer.prefix(128), as: UTF8.self).lowercased()
                        if head.contains("<!doctype html") || head.contains("<html") {
                            dataTask.cancel()
                            await networkQuality.markCaptivePortalDetected()
                            return .captivePortal("Wi-Fi trả về nội dung HTML (Captive Portal).")
                        }
                    }

                    // Extract every complete `\n`-delimited line from rawLineBuffer.
                    while let newlineIndex = rawLineBuffer.firstIndex(of: 0x0A) {
                        var lineBytes = rawLineBuffer[rawLineBuffer.startIndex..<newlineIndex]
                        rawLineBuffer.removeSubrange(rawLineBuffer.startIndex...newlineIndex)
                        if lineBytes.last == 0x0D {
                            lineBytes = lineBytes.dropLast()
                        }
                        let line = String(decoding: lineBytes, as: UTF8.self)
                        if let earlyOutcome = processLine(line) {
                            dataTask.cancel()
                            return earlyOutcome
                        }
                    }
                }

                // Flush any trailing line without final newline, then dispatch any pending frame.
                if !rawLineBuffer.isEmpty {
                    var lineBytes = rawLineBuffer[...]
                    if lineBytes.last == 0x0D { lineBytes = lineBytes.dropLast() }
                    let line = String(decoding: lineBytes, as: UTF8.self)
                    if let earlyOutcome = processLine(line) {
                        return earlyOutcome
                    }
                }
                if let finalOutcome = dispatchCurrentFrame() {
                    return finalOutcome
                }

                // CRITICAL N-01 GATE: `interaction.completed` is the SOLE completion gate!
                // EOF without `interaction.completed` is NEVER treated as success!
                guard sawCompletedEvent else {
                    return .interrupted(
                        reason: "Luồng SSE kết thúc sớm khi chưa có interaction.completed",
                        interactionID: interactionID,
                        lastEventID: lastEventID,
                        partialText: accumulated
                    )
                }

                guard !accumulated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return .interrupted(
                        reason: "Phản hồi rỗng từ Interactions API",
                        interactionID: interactionID,
                        lastEventID: lastEventID,
                        partialText: accumulated
                    )
                }

                return .completed(
                    interactionID: interactionID,
                    text: accumulated,
                    finishReason: finalFinishReason,
                    lastEventID: lastEventID
                )
            } catch {
                if let reason = watchdogState.timeoutReason {
                    return .interrupted(
                        reason: reason,
                        interactionID: interactionID,
                        lastEventID: lastEventID,
                        partialText: accumulated
                    )
                }
                if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                    return .cancelled
                }
                return .interrupted(
                    reason: error.localizedDescription,
                    interactionID: interactionID,
                    lastEventID: lastEventID,
                    partialText: accumulated
                )
            }
        } onCancel: {
            dataTask.cancel()
        }
    }

    // MARK: - Helpers

    private static func detectCapabilityDowngrade(
        status: Int,
        body: String,
        classification: HTTPFailureClass
    ) -> InteractionCapabilityDowngrade? {
        let lower = body.lowercased()
        switch classification {
        case .unsupportedCapability(let cap, _):
            switch cap {
            case "background": return .backgroundUnsupported
            case "thinking": return .thinkingUnsupported
            case "codeExecution": return .codeExecutionUnsupported
            default: return nil
            }
        default:
            break
        }
        if (status == 404 || status == 400 || status == 501)
            && (lower.contains("interactions") && (lower.contains("not found") || lower.contains("unsupported") || lower.contains("unimplemented") || lower.contains("unknown"))) {
            return .interactionsEndpointUnsupported
        }
        return nil
    }

    private static func extractFinalText(from dict: [String: Any]) -> String? {
        if let outputs = dict["outputs"] as? [[String: Any]] {
            let texts = outputs.compactMap { item -> String? in
                if let t = item["text"] as? String { return t }
                if let content = item["content"] as? [[String: Any]] {
                    let joined = content.compactMap { $0["text"] as? String }.joined()
                    return joined.isEmpty ? nil : joined
                }
                return nil
            }
            let combined = texts.joined()
            if !combined.isEmpty { return combined }
        }
        if let steps = dict["steps"] as? [[String: Any]] {
            let texts = steps.compactMap { step -> String? in
                let kind = (step["type"] as? String)?.lowercased() ?? ""
                guard kind != "thought" else { return nil }
                return step["text"] as? String
            }
            let combined = texts.joined()
            if !combined.isEmpty { return combined }
        }
        return dict["text"] as? String
    }

    private static func makeSession(protocolClasses: [AnyClass]) -> URLSession {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 150
        if !protocolClasses.isEmpty {
            config.protocolClasses = protocolClasses + (config.protocolClasses ?? [])
        }
        return URLSession(configuration: config)
    }
}

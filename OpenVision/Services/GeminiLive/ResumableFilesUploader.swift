// OpenVision - ResumableFilesUploader.swift
// Direct-to-Google Gemini Resumable Files API binary uploader (v4.0):
// - Zero-Quality-Loss raw binary transfer (eliminates +33% Base64 JSON bloat).
// - 256 KiB (262_144 B) chunked uploads using `X-Goog-Upload-Protocol: resumable`.
// - Mid-upload drop / -1005 / 10s-stall recovery via `X-Goog-Upload-Command: query` exact offset resume.
// - Backed by 47h `file_uri_cache[(sha256, keyHash)]` in `LocalStoring`.
// - Strict same-host redirect blocker & Captive Portal HTML detection; API key strictly in `x-goog-api-key`.

import Foundation
import CryptoKit

public struct UploadedFileRef: Codable, Equatable, Sendable {
    public let fileURI: String
    public let fileName: String?
    public let mimeType: String
    public let sha256: String
    public let keyHash: String
    public let byteCount: Int
    public let expiresAt: Date
    public let fromCache: Bool

    public init(
        fileURI: String,
        fileName: String?,
        mimeType: String,
        sha256: String,
        keyHash: String,
        byteCount: Int,
        expiresAt: Date,
        fromCache: Bool
    ) {
        self.fileURI = fileURI
        self.fileName = fileName
        self.mimeType = mimeType
        self.sha256 = sha256
        self.keyHash = keyHash
        self.byteCount = byteCount
        self.expiresAt = expiresAt
        self.fromCache = fromCache
    }
}

public enum UploadProgressEvent: Equatable, Sendable {
    case started(totalBytes: Int, resumedFromBytes: Int)
    case milestone(percent: Int, uploadedBytes: Int, totalBytes: Int, resumed: Bool)
    case interruptedResuming(percent: Int, uploadedBytes: Int, totalBytes: Int, attempt: Int)
    case completed(fileURI: String, totalBytes: Int, fromCache: Bool)
}

public enum ResumableUploadError: LocalizedError, Equatable, Sendable {
    case emptyPayload
    case captivePortal(String)
    case httpFailure(status: Int, body: String, retryAfter: String?)
    case missingUploadURL
    case missingFileURI
    case invalidUploadHost(String)
    case stalled(offset: Int, totalBytes: Int)
    case networkFailure(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .emptyPayload: return "Không có dữ liệu nhị phân để tải lên."
        case .captivePortal(let msg): return msg
        case .httpFailure(let status, let body, _): return "Tải tệp lên Gemini lỗi HTTP \(status): \(body.prefix(200))"
        case .missingUploadURL: return "Gemini không trả về địa chỉ phiên tải lên (X-Goog-Upload-URL)."
        case .missingFileURI: return "Gemini không trả về file_uri sau khi hoàn tất tải lên."
        case .invalidUploadHost(let host): return "Từ chối gửi khóa API tới máy chủ không hợp lệ: \(host)"
        case .stalled(let offset, let total): return "Kết nối tải lên bị treo tại \(offset)/\(total) byte."
        case .networkFailure(let detail): return "Lỗi mạng khi tải tệp lên: \(detail)"
        case .cancelled: return "Đã hủy tải tệp lên."
        }
    }
}

/// Delegate for a single upload/query HTTP call providing same-host redirect enforcement,
/// byte-advance watchdog tracking, and passive `URLSessionTaskMetrics`.
private final class UploadTaskGuardDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let allowedHostSuffix: String
    private let onByteAdvance: (@Sendable (Int64) -> Void)?
    private let onSample: (@Sendable (TransportTransactionSample) -> Void)?

    private let lock = NSLock()
    private var _blockedRedirect: URL?
    private var _lastTotalSent: Int64 = 0

    init(
        allowedHostSuffix: String = "googleapis.com",
        onByteAdvance: (@Sendable (Int64) -> Void)? = nil,
        onSample: (@Sendable (TransportTransactionSample) -> Void)? = nil
    ) {
        self.allowedHostSuffix = allowedHostSuffix.lowercased()
        self.onByteAdvance = onByteAdvance
        self.onSample = onSample
    }

    var blockedRedirect: URL? {
        lock.withLock { _blockedRedirect }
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
              host == allowedHostSuffix || host.hasSuffix("." + allowedHostSuffix) else {
            if let bad = request.url {
                lock.withLock { _blockedRedirect = bad }
            }
            AppLog.warning(.gemini, "Blocked cross-host redirect during resumable upload (possible captive portal)")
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
        var advanced = false
        lock.withLock {
            if totalBytesSent > _lastTotalSent {
                _lastTotalSent = totalBytesSent
                advanced = true
            }
        }
        if advanced {
            onByteAdvance?(totalBytesSent)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        if let sample = TransportTransactionSample(metrics: metrics) {
            onSample?(sample)
        }
    }
}

private final class UploadActivityTimestamp: @unchecked Sendable {
    private let lock = NSLock()
    private var lastActivity: Date = Date()

    func touch() {
        lock.withLock { lastActivity = Date() }
    }

    func elapsed() -> TimeInterval {
        lock.withLock { Date().timeIntervalSince(lastActivity) }
    }
}

public actor ResumableFilesUploader {
    public static let defaultChunkSize = 262_144                 // 256 KiB
    public static let defaultFileURITTL: TimeInterval = 47 * 3600 // 47 hours (1h safety margin < 48h Google TTL)
    public static let defaultChunkStallTimeout: TimeInterval = 10.0
    public static let defaultMaxChunkRetries = 5
    public static let defaultUploadEndpoint = URL(string: "https://generativelanguage.googleapis.com/upload/v1beta/files")!

    private let store: (any LocalStoring)?
    private let networkQuality: NetworkQualityActor
    private let uploadEndpoint: URL
    private let chunkSize: Int
    private let chunkStallTimeout: TimeInterval
    private let maxChunkRetries: Int
    private var protocolClasses: [AnyClass]
    private let sessionBox: ManagedUploadSessionBox

    // Fast in-memory L1 cache mirroring `file_uri_cache[(sha256, keyHash)]`.
    private var memoryCache: [String: UploadedFileRef] = [:]

    public init(
        store: (any LocalStoring)? = LocalStoreActor.shared,
        networkQuality: NetworkQualityActor = .shared,
        uploadEndpoint: URL = ResumableFilesUploader.defaultUploadEndpoint,
        chunkSize: Int = ResumableFilesUploader.defaultChunkSize,
        chunkStallTimeout: TimeInterval = ResumableFilesUploader.defaultChunkStallTimeout,
        maxChunkRetries: Int = ResumableFilesUploader.defaultMaxChunkRetries,
        protocolClasses: [AnyClass] = []
    ) {
        self.store = store
        self.networkQuality = networkQuality
        self.uploadEndpoint = uploadEndpoint
        self.chunkSize = max(1, chunkSize)
        self.chunkStallTimeout = max(0.5, chunkStallTimeout)
        self.maxChunkRetries = max(1, maxChunkRetries)
        self.protocolClasses = protocolClasses
        self.sessionBox = ManagedUploadSessionBox(session: Self.makeSession(protocolClasses: protocolClasses))
    }

    public func updateProtocolClasses(_ classes: [AnyClass]) {
        protocolClasses = classes
        sessionBox.replace(with: Self.makeSession(protocolClasses: classes))
    }

    public func invalidateCache(sha256: String, apiKey: String) async {
        let kh = CircuitBreakerEngine.keyHash(for: apiKey)
        memoryCache.removeValue(forKey: "\(sha256)|\(kh)")
        if let store {
            try? await store.deleteFileURI(sha256: sha256, keyHash: kh)
        }
    }

    /// Uploads a disk-backed `PreparedPage` without downscaling or re-encoding (0% quality loss).
    public func uploadPage(
        _ page: PreparedPage,
        apiKey: String,
        idempotencyKey: String? = nil,
        existingSessionURL: String? = nil,
        initialOffset: Int = 0,
        onProgress: (@Sendable (UploadProgressEvent) -> Void)? = nil
    ) async throws -> UploadedFileRef {
        let rawBytes = try Data(contentsOf: page.binaryFileURL, options: .mappedIfSafe)
        return try await uploadBinary(
            data: rawBytes,
            mimeType: page.mimeType,
            sha256: page.sha256,
            displayName: "page_\(page.pageIndex)_\(page.sha256.prefix(8))",
            apiKey: apiKey,
            idempotencyKey: idempotencyKey,
            existingSessionURL: existingSessionURL,
            initialOffset: initialOffset,
            onProgress: onProgress
        )
    }

    /// Uploads raw binary bytes via Gemini Resumable Files API in `256 KiB` chunks with exact offset resume.
    public func uploadBinary(
        data: Data,
        mimeType: String,
        sha256: String? = nil,
        displayName: String = "openvision_media",
        apiKey: String,
        idempotencyKey: String? = nil,
        existingSessionURL: String? = nil,
        initialOffset: Int = 0,
        onProgress: (@Sendable (UploadProgressEvent) -> Void)? = nil
    ) async throws -> UploadedFileRef {
        guard !data.isEmpty else {
            throw ResumableUploadError.emptyPayload
        }

        let resolvedSHA = sha256 ?? ImagePrepActor.sha256Hex(data)
        let keyHash = CircuitBreakerEngine.keyHash(for: apiKey)
        let cacheKey = "\(resolvedSHA)|\(keyHash)"
        let now = Date()

        // 1. Check 47h `file_uri_cache[(sha256, keyHash)]` (L1 memory + L2 SQLite).
        if let cached = memoryCache[cacheKey], cached.expiresAt > now {
            let cachedHit = UploadedFileRef(
                fileURI: cached.fileURI,
                fileName: cached.fileName,
                mimeType: cached.mimeType,
                sha256: cached.sha256,
                keyHash: cached.keyHash,
                byteCount: cached.byteCount,
                expiresAt: cached.expiresAt,
                fromCache: true
            )
            onProgress?(.milestone(percent: 100, uploadedBytes: data.count, totalBytes: data.count, resumed: false))
            onProgress?(.completed(fileURI: cachedHit.fileURI, totalBytes: data.count, fromCache: true))
            return cachedHit
        }
        if let store,
           let dbCached = try? await store.lookupFileURI(sha256: resolvedSHA, keyHash: keyHash, now: now) {
            let ref = UploadedFileRef(
                fileURI: dbCached.fileURI,
                fileName: nil,
                mimeType: mimeType,
                sha256: resolvedSHA,
                keyHash: keyHash,
                byteCount: data.count,
                expiresAt: dbCached.expiresAt,
                fromCache: true
            )
            memoryCache[cacheKey] = ref
            onProgress?(.milestone(percent: 100, uploadedBytes: data.count, totalBytes: data.count, resumed: false))
            onProgress?(.completed(fileURI: ref.fileURI, totalBytes: data.count, fromCache: true))
            AppLog.info(.gemini, "Resumable upload skipped — 47h file_uri_cache hit (\(data.count) B saved)")
            return ref
        }

        // 2. Establish or resume upload session URL.
        let totalBytes = data.count
        var sessionURL: URL
        var effectiveChunkSize = chunkSize
        var offset = max(0, min(initialOffset, totalBytes))
        var wasResumed = false

        if let existingSessionURL, let parsedURL = URL(string: existingSessionURL), Self.isAllowedGoogleHost(parsedURL) {
            sessionURL = parsedURL
            if let query = try? await queryUploadOffset(sessionURL: sessionURL, apiKey: apiKey) {
                switch query {
                case .finalized(let fileURI, let fileName, let expiresAt):
                    let ref = await persistAndBuildRef(
                        fileURI: fileURI,
                        fileName: fileName,
                        mimeType: mimeType,
                        sha256: resolvedSHA,
                        keyHash: keyHash,
                        byteCount: totalBytes,
                        expiresAt: expiresAt,
                        idempotencyKey: idempotencyKey
                    )
                    onProgress?(.milestone(percent: 100, uploadedBytes: totalBytes, totalBytes: totalBytes, resumed: true))
                    onProgress?(.completed(fileURI: ref.fileURI, totalBytes: totalBytes, fromCache: false))
                    return ref
                case .active(let received):
                    offset = min(received, totalBytes)
                    wasResumed = offset > 0
                case .cancelled:
                    let started = try await startUploadSession(
                        totalBytes: totalBytes,
                        mimeType: mimeType,
                        displayName: displayName,
                        apiKey: apiKey
                    )
                    sessionURL = started.sessionURL
                    effectiveChunkSize = alignChunkSize(requested: chunkSize, granularity: started.granularity)
                    offset = 0
                }
            } else {
                let started = try await startUploadSession(
                    totalBytes: totalBytes,
                    mimeType: mimeType,
                    displayName: displayName,
                    apiKey: apiKey
                )
                sessionURL = started.sessionURL
                effectiveChunkSize = alignChunkSize(requested: chunkSize, granularity: started.granularity)
                offset = 0
            }
        } else {
            let started = try await startUploadSession(
                totalBytes: totalBytes,
                mimeType: mimeType,
                displayName: displayName,
                apiKey: apiKey
            )
            sessionURL = started.sessionURL
            effectiveChunkSize = alignChunkSize(requested: chunkSize, granularity: started.granularity)
            offset = 0
        }

        if let idempotencyKey, let store {
            try? await store.updateUploadOffset(
                idempotencyKey: idempotencyKey,
                sessionURL: sessionURL.absoluteString,
                uploadedBytes: Int64(offset),
                fileURI: nil,
                fileURIExpiresAt: nil
            )
        }

        onProgress?(.started(totalBytes: totalBytes, resumedFromBytes: offset))
        var emittedMilestones = Set<Int>()
        emitMilestonesIfCrossed(
            uploaded: offset,
            total: totalBytes,
            resumed: wasResumed,
            emitted: &emittedMilestones,
            onProgress: onProgress
        )

        // 3. Stream raw binary bytes in 256 KiB chunks with mid-upload query offset resume.
        var consecutiveRetries = 0
        var sessionRestarts = 0

        while offset < totalBytes {
            try Task.checkCancellation()

            let chunkEnd = min(offset + effectiveChunkSize, totalBytes)
            let isFinalChunk = (chunkEnd == totalBytes)
            let chunkSlice = data.subdata(in: offset..<chunkEnd)

            do {
                let chunkOutcome = try await sendChunk(
                    chunk: chunkSlice,
                    offset: offset,
                    isFinal: isFinalChunk,
                    mimeType: mimeType,
                    sessionURL: sessionURL,
                    apiKey: apiKey
                )
                consecutiveRetries = 0
                offset = chunkEnd

                if let idempotencyKey, let store {
                    try? await store.updateUploadOffset(
                        idempotencyKey: idempotencyKey,
                        sessionURL: sessionURL.absoluteString,
                        uploadedBytes: Int64(offset),
                        fileURI: nil,
                        fileURIExpiresAt: nil
                    )
                }

                emitMilestonesIfCrossed(
                    uploaded: offset,
                    total: totalBytes,
                    resumed: wasResumed,
                    emitted: &emittedMilestones,
                    onProgress: onProgress
                )

                if isFinalChunk {
                    guard let finalized = chunkOutcome else {
                        throw ResumableUploadError.missingFileURI
                    }
                    let ref = await persistAndBuildRef(
                        fileURI: finalized.fileURI,
                        fileName: finalized.fileName,
                        mimeType: mimeType,
                        sha256: resolvedSHA,
                        keyHash: keyHash,
                        byteCount: totalBytes,
                        expiresAt: finalized.expiresAt,
                        idempotencyKey: idempotencyKey
                    )
                    onProgress?(.completed(fileURI: ref.fileURI, totalBytes: totalBytes, fromCache: false))
                    return ref
                }
            } catch let uploadErr as ResumableUploadError {
                switch uploadErr {
                case .captivePortal, .cancelled, .emptyPayload, .invalidUploadHost:
                    throw uploadErr
                case .httpFailure(let status, _, _):
                    // Non-retryable auth/client errors fail fast so CircuitBreaker handles key/model rotation.
                    if status == 400 || status == 401 || status == 403 || status == 429 {
                        throw uploadErr
                    }
                    if (status == 404 || status == 410) && sessionRestarts < 1 {
                        sessionRestarts += 1
                        let restarted = try await startUploadSession(
                            totalBytes: totalBytes,
                            mimeType: mimeType,
                            displayName: displayName,
                            apiKey: apiKey
                        )
                        sessionURL = restarted.sessionURL
                        effectiveChunkSize = alignChunkSize(requested: chunkSize, granularity: restarted.granularity)
                        offset = 0
                        continue
                    }
                    if status < 500 && status != 408 {
                        throw uploadErr
                    }
                default:
                    break
                }

                consecutiveRetries += 1
                guard consecutiveRetries <= maxChunkRetries else {
                    throw uploadErr
                }

                let pct = Int((Double(offset) / Double(max(1, totalBytes)) * 100.0).rounded())
                onProgress?(.interruptedResuming(
                    percent: pct,
                    uploadedBytes: offset,
                    totalBytes: totalBytes,
                    attempt: consecutiveRetries
                ))
                AppLog.warning(
                    .gemini,
                    "Resumable upload interrupted at \(offset)/\(totalBytes) B (attempt \(consecutiveRetries)/\(maxChunkRetries)) — querying server offset"
                )

                // Wait for transient Wi-Fi<->4G handover grace if needed (only on real network sessions).
                if protocolClasses.isEmpty {
                    _ = await networkQuality.waitForPathSatisfaction(graceSeconds: NetworkQualityActor.defaultHandoverGraceSeconds)
                }

                let jitterDelay = min(4.0, 0.35 * pow(2.0, Double(consecutiveRetries - 1)))
                    + Double.random(in: 0...0.25)
                try? await Task.sleep(nanoseconds: UInt64(jitterDelay * 1_000_000_000))

                // Query Google for exact committed byte offset!
                let queryResult = try await queryUploadOffset(sessionURL: sessionURL, apiKey: apiKey)
                switch queryResult {
                case .finalized(let fileURI, let fileName, let expiresAt):
                    let ref = await persistAndBuildRef(
                        fileURI: fileURI,
                        fileName: fileName,
                        mimeType: mimeType,
                        sha256: resolvedSHA,
                        keyHash: keyHash,
                        byteCount: totalBytes,
                        expiresAt: expiresAt,
                        idempotencyKey: idempotencyKey
                    )
                    emitMilestonesIfCrossed(
                        uploaded: totalBytes,
                        total: totalBytes,
                        resumed: true,
                        emitted: &emittedMilestones,
                        onProgress: onProgress
                    )
                    onProgress?(.completed(fileURI: ref.fileURI, totalBytes: totalBytes, fromCache: false))
                    return ref

                case .active(let serverOffset):
                    offset = max(0, min(serverOffset, totalBytes))
                    wasResumed = true
                    if let idempotencyKey, let store {
                        try? await store.updateUploadOffset(
                            idempotencyKey: idempotencyKey,
                            sessionURL: sessionURL.absoluteString,
                            uploadedBytes: Int64(offset),
                            fileURI: nil,
                            fileURIExpiresAt: nil
                        )
                    }

                case .cancelled:
                    guard sessionRestarts < 1 else {
                        throw ResumableUploadError.networkFailure("Phiên tải lên đã bị máy chủ đóng.")
                    }
                    sessionRestarts += 1
                    let restarted = try await startUploadSession(
                        totalBytes: totalBytes,
                        mimeType: mimeType,
                        displayName: displayName,
                        apiKey: apiKey
                    )
                    sessionURL = restarted.sessionURL
                    effectiveChunkSize = alignChunkSize(requested: chunkSize, granularity: restarted.granularity)
                    offset = 0
                }
            } catch is CancellationError {
                throw ResumableUploadError.cancelled
            } catch {
                throw ResumableUploadError.networkFailure(error.localizedDescription)
            }
        }

        throw ResumableUploadError.missingFileURI
    }

    // MARK: - Protocol Steps

    private struct StartResult {
        let sessionURL: URL
        let granularity: Int?
    }

    private struct FinalizedFile {
        let fileURI: String
        let fileName: String?
        let expiresAt: Date
    }

    private enum QueryOutcome {
        case active(receivedBytes: Int)
        case finalized(fileURI: String, fileName: String?, expiresAt: Date)
        case cancelled
    }

    private func startUploadSession(
        totalBytes: Int,
        mimeType: String,
        displayName: String,
        apiKey: String
    ) async throws -> StartResult {
        var request = URLRequest(url: uploadEndpoint)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("resumable", forHTTPHeaderField: "X-Goog-Upload-Protocol")
        request.setValue("start", forHTTPHeaderField: "X-Goog-Upload-Command")
        request.setValue("\(totalBytes)", forHTTPHeaderField: "X-Goog-Upload-Header-Content-Length")
        request.setValue(mimeType, forHTTPHeaderField: "X-Goog-Upload-Header-Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.assumesHTTP3Capable = await networkQuality.shouldAssumeHTTP3()
        request.timeoutInterval = chunkStallTimeout

        let meta: [String: Any] = ["file": ["display_name": displayName]]
        request.httpBody = try? JSONSerialization.data(withJSONObject: meta, options: [])

        let (body, http) = try await executeGuardedRequest(request, expectedOffsetForStall: 0, totalBytes: totalBytes)
        try validateNotCaptivePortal(http: http, body: body)

        guard (200...299).contains(http.statusCode) else {
            let text = String(decoding: body.prefix(600), as: UTF8.self)
            throw ResumableUploadError.httpFailure(
                status: http.statusCode,
                body: text,
                retryAfter: http.value(forHTTPHeaderField: "Retry-After")
            )
        }

        guard let urlStr = http.value(forHTTPHeaderField: "X-Goog-Upload-URL"),
              let parsed = URL(string: urlStr) else {
            throw ResumableUploadError.missingUploadURL
        }
        guard Self.isAllowedGoogleHost(parsed) else {
            throw ResumableUploadError.invalidUploadHost(parsed.host ?? "unknown")
        }
        let granularity = http.value(forHTTPHeaderField: "X-Goog-Upload-Chunk-Granularity").flatMap(Int.init)
        return StartResult(sessionURL: parsed, granularity: granularity)
    }

    private func sendChunk(
        chunk: Data,
        offset: Int,
        isFinal: Bool,
        mimeType: String,
        sessionURL: URL,
        apiKey: String
    ) async throws -> FinalizedFile? {
        guard Self.isAllowedGoogleHost(sessionURL) else {
            throw ResumableUploadError.invalidUploadHost(sessionURL.host ?? "unknown")
        }
        var request = URLRequest(url: sessionURL)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("\(offset)", forHTTPHeaderField: "X-Goog-Upload-Offset")
        request.setValue(isFinal ? "upload, finalize" : "upload", forHTTPHeaderField: "X-Goog-Upload-Command")
        request.setValue("\(chunk.count)", forHTTPHeaderField: "Content-Length")
        request.setValue(mimeType, forHTTPHeaderField: "Content-Type")
        request.httpBody = chunk
        request.assumesHTTP3Capable = await networkQuality.shouldAssumeHTTP3()
        request.timeoutInterval = max(chunkStallTimeout + 5.0, 20.0)

        let (body, http) = try await executeGuardedRequest(request, expectedOffsetForStall: offset, totalBytes: offset + chunk.count)
        try validateNotCaptivePortal(http: http, body: body)

        guard (200...299).contains(http.statusCode) else {
            let text = String(decoding: body.prefix(600), as: UTF8.self)
            throw ResumableUploadError.httpFailure(
                status: http.statusCode,
                body: text,
                retryAfter: http.value(forHTTPHeaderField: "Retry-After")
            )
        }

        if isFinal {
            return parseFinalizedFile(from: body)
        }
        return nil
    }

    private func queryUploadOffset(sessionURL: URL, apiKey: String) async throws -> QueryOutcome {
        guard Self.isAllowedGoogleHost(sessionURL) else {
            throw ResumableUploadError.invalidUploadHost(sessionURL.host ?? "unknown")
        }
        var request = URLRequest(url: sessionURL)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("query", forHTTPHeaderField: "X-Goog-Upload-Command")
        request.setValue("0", forHTTPHeaderField: "Content-Length")
        request.assumesHTTP3Capable = await networkQuality.shouldAssumeHTTP3()
        request.timeoutInterval = chunkStallTimeout

        let (body, http) = try await executeGuardedRequest(request, expectedOffsetForStall: 0, totalBytes: 0)
        try validateNotCaptivePortal(http: http, body: body)

        if http.statusCode == 404 || http.statusCode == 410 {
            return .cancelled
        }
        guard (200...299).contains(http.statusCode) else {
            let text = String(decoding: body.prefix(600), as: UTF8.self)
            throw ResumableUploadError.httpFailure(
                status: http.statusCode,
                body: text,
                retryAfter: http.value(forHTTPHeaderField: "Retry-After")
            )
        }

        let status = (http.value(forHTTPHeaderField: "X-Goog-Upload-Status") ?? "").lowercased()
        if status == "cancelled" {
            return .cancelled
        }
        if status == "final", let finalized = parseFinalizedFile(from: body) {
            return .finalized(
                fileURI: finalized.fileURI,
                fileName: finalized.fileName,
                expiresAt: finalized.expiresAt
            )
        }
        let received = http.value(forHTTPHeaderField: "X-Goog-Upload-Size-Received").flatMap(Int.init) ?? 0
        return .active(receivedBytes: max(0, received))
    }

    // MARK: - Guarded Request Execution + 10s Stall Watchdog + Real Cancellation

    private func executeGuardedRequest(
        _ request: URLRequest,
        expectedOffsetForStall: Int,
        totalBytes: Int
    ) async throws -> (Data, HTTPURLResponse) {
        let activity = UploadActivityTimestamp()
        let delegate = UploadTaskGuardDelegate(
            allowedHostSuffix: "googleapis.com",
            onByteAdvance: { _ in activity.touch() },
            onSample: { [networkQuality] sample in
                Task { await networkQuality.recordTransactionSample(sample) }
            }
        )

        let stalledFlag = StalledFlag()
        let taskHolder = UploadTaskHolder()
        let stallLimit = chunkStallTimeout
        let activeSession = sessionBox.current

        let watchdog = Task {
            let pollNs: UInt64 = 250_000_000 // 250ms
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: pollNs)
                guard !Task.isCancelled else { return }
                if activity.elapsed() >= stallLimit {
                    stalledFlag.markStalled()
                    taskHolder.cancel()
                    return
                }
            }
        }
        defer { watchdog.cancel() }

        do {
            let (data, response) = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, URLResponse), Error>) in
                    let dataTask = activeSession.dataTask(with: request) { data, response, error in
                        if let error {
                            continuation.resume(throwing: error)
                            return
                        }
                        guard let response else {
                            continuation.resume(throwing: URLError(.badServerResponse))
                            return
                        }
                        continuation.resume(returning: (data ?? Data(), response))
                    }
                    dataTask.delegate = delegate
                    taskHolder.set(dataTask)
                    if Task.isCancelled {
                        dataTask.cancel()
                        return
                    }
                    dataTask.resume()
                }
            } onCancel: {
                taskHolder.cancel()
            }

            if delegate.blockedRedirect != nil {
                await networkQuality.markCaptivePortalDetected()
                throw ResumableUploadError.captivePortal("Wi-Fi chuyển hướng sang cổng đăng nhập (Captive Portal).")
            }
            guard let http = response as? HTTPURLResponse else {
                throw ResumableUploadError.networkFailure("Không nhận được phản hồi HTTP hợp lệ.")
            }
            return (data, http)
        } catch let uploadErr as ResumableUploadError {
            throw uploadErr
        } catch {
            if delegate.blockedRedirect != nil {
                await networkQuality.markCaptivePortalDetected()
                throw ResumableUploadError.captivePortal("Wi-Fi chuyển hướng sang cổng đăng nhập (Captive Portal).")
            }
            if stalledFlag.isStalled {
                if await networkQuality.shouldAssumeHTTP3() {
                    await networkQuality.recordQUICConnectTimeout()
                }
                throw ResumableUploadError.stalled(offset: expectedOffsetForStall, totalBytes: totalBytes)
            }
            if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                throw ResumableUploadError.cancelled
            }
            if (error as? URLError)?.code == .timedOut, await networkQuality.shouldAssumeHTTP3() {
                await networkQuality.recordQUICConnectTimeout()
            }
            throw ResumableUploadError.networkFailure(error.localizedDescription)
        }
    }

    // MARK: - Helpers

    private func validateNotCaptivePortal(http: HTTPURLResponse, body: Data) throws {
        let ct = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if ct.contains("text/html") {
            Task { await networkQuality.markCaptivePortalDetected() }
            throw ResumableUploadError.captivePortal("Wi-Fi đang chặn kết nối bằng trang đăng nhập (Captive Portal).")
        }
        if !body.isEmpty {
            let prefix = String(decoding: body.prefix(256), as: UTF8.self).lowercased()
            if prefix.contains("<!doctype html") || prefix.contains("<html") {
                Task { await networkQuality.markCaptivePortalDetected() }
                throw ResumableUploadError.captivePortal("Wi-Fi đang chặn kết nối bằng trang HTML (Captive Portal).")
            }
        }
    }

    private func parseFinalizedFile(from body: Data) -> FinalizedFile? {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        let fileObj = (json["file"] as? [String: Any]) ?? json
        guard let uri = (fileObj["uri"] as? String) ?? (fileObj["fileUri"] as? String),
              !uri.isEmpty else {
            return nil
        }
        let name = fileObj["name"] as? String
        let defaultExpiry = Date().addingTimeInterval(Self.defaultFileURITTL)
        var expiry = defaultExpiry
        if let expStr = fileObj["expirationTime"] as? String {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let parsed = iso.date(from: expStr) ?? ISO8601DateFormatter().date(from: expStr) {
                // Keep a 1-hour safety margin before Google's hard expiry.
                expiry = min(defaultExpiry, parsed.addingTimeInterval(-3600))
            }
        }
        return FinalizedFile(fileURI: uri, fileName: name, expiresAt: expiry)
    }

    private func persistAndBuildRef(
        fileURI: String,
        fileName: String?,
        mimeType: String,
        sha256: String,
        keyHash: String,
        byteCount: Int,
        expiresAt: Date,
        idempotencyKey: String?
    ) async -> UploadedFileRef {
        let ref = UploadedFileRef(
            fileURI: fileURI,
            fileName: fileName,
            mimeType: mimeType,
            sha256: sha256,
            keyHash: keyHash,
            byteCount: byteCount,
            expiresAt: expiresAt,
            fromCache: false
        )
        memoryCache["\(sha256)|\(keyHash)"] = ref
        if let store {
            try? await store.upsertFileURI(
                sha256: sha256,
                keyHash: keyHash,
                fileURI: fileURI,
                expiresAt: expiresAt
            )
            if let idempotencyKey {
                try? await store.updateUploadOffset(
                    idempotencyKey: idempotencyKey,
                    sessionURL: nil,
                    uploadedBytes: Int64(byteCount),
                    fileURI: fileURI,
                    fileURIExpiresAt: expiresAt
                )
            }
        }
        return ref
    }

    private func emitMilestonesIfCrossed(
        uploaded: Int,
        total: Int,
        resumed: Bool,
        emitted: inout Set<Int>,
        onProgress: (@Sendable (UploadProgressEvent) -> Void)?
    ) {
        guard total > 0, let onProgress else { return }
        let percent = Int((Double(uploaded) / Double(total) * 100.0).rounded(.down))
        for milestone in [25, 50, 75, 100] {
            if percent >= milestone && !emitted.contains(milestone) {
                emitted.insert(milestone)
                onProgress(.milestone(percent: milestone, uploadedBytes: uploaded, totalBytes: total, resumed: resumed))
            }
        }
    }

    private func alignChunkSize(requested: Int, granularity: Int?) -> Int {
        guard let granularity, granularity > 0 else { return requested }
        if requested < granularity { return granularity }
        let multiple = max(1, requested / granularity)
        return multiple * granularity
    }

    private static func isAllowedGoogleHost(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else {
            return false
        }
        return host == "googleapis.com" || host.hasSuffix(".googleapis.com")
    }

    private static func makeSession(protocolClasses: [AnyClass]) -> URLSession {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 120
        if !protocolClasses.isEmpty {
            config.protocolClasses = protocolClasses + (config.protocolClasses ?? [])
        }
        return URLSession(configuration: config)
    }
}

private final class ManagedUploadSessionBox: @unchecked Sendable {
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

private final class StalledFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func markStalled() {
        lock.withLock { value = true }
    }

    var isStalled: Bool {
        lock.withLock { value }
    }
}

private final class UploadTaskHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?

    func set(_ newTask: URLSessionTask) {
        lock.withLock { task = newTask }
    }

    func cancel() {
        let current = lock.withLock { task }
        current?.cancel()
    }
}

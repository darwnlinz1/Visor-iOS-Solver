// OpenVision - CircuitBreakerEngine.swift
// Orthogonal persisted circuit breakers (Key Breaker + Model Breaker + Stale Resource Guard)
// and 4-Rule Multi-Key Affinity selection (v4.0).
// - Key Breaker: 401/403 (60m), 429 RPM (min(Retry-After, 300s) + RFC 7231 HTTP-date + jitter),
//   429 RPD (until next Pacific Time midnight).
// - Model Breaker: 404 (6h), 2x correlated 503 in 15s opens model-wide breaker for 45s.
// - `.staleResourceScope` classifier ensures key-scoped 403/404 on `file_uri` or `interaction_id`
//   NEVER poisons a healthy API key!

import Foundation
import CryptoKit

public enum HTTPFailureClass: Equatable, Sendable {
    case rateLimitedRPM(retryAfter: TimeInterval?)
    case rateLimitedRPD
    case badKey(String)
    case modelUnavailable(String)
    case staleResourceScope(resourceKind: String, detail: String)
    case serverOverloaded(String)
    case serverError(String)
    case captivePortal(String)
    case unsupportedCapability(String, detail: String)
    case staleSignature(String)
    case fatal(String)
}

public struct CandidateSelection: Equatable, Sendable {
    public let model: String
    public let apiKey: String
    public let keyHash: String
    public let keyNumber: Int
    public let requiresCrossKeyRehydration: Bool
    public let allCandidatesCoolingDown: Bool

    public init(
        model: String,
        apiKey: String,
        keyHash: String,
        keyNumber: Int,
        requiresCrossKeyRehydration: Bool,
        allCandidatesCoolingDown: Bool
    ) {
        self.model = model
        self.apiKey = apiKey
        self.keyHash = keyHash
        self.keyNumber = keyNumber
        self.requiresCrossKeyRehydration = requiresCrossKeyRehydration
        self.allCandidatesCoolingDown = allCandidatesCoolingDown
    }
}

public actor CircuitBreakerEngine {
    public static let shared = CircuitBreakerEngine(store: LocalStoreActor.shared)

    public static let badKeyCooldownSeconds: TimeInterval = 3600           // 60 minutes
    public static let modelNotFoundCooldownSeconds: TimeInterval = 21_600  // 6 hours
    public static let maxRetryAfterCapSeconds: TimeInterval = 300          // 5 minutes cap (fixes N-07)
    public static let defaultRateLimitSeconds: TimeInterval = 30
    public static let single503PairCooldownSeconds: TimeInterval = 20
    public static let modelStormWindowSeconds: TimeInterval = 15
    public static let modelStormThreshold = 2
    public static let modelStormCooldownSeconds: TimeInterval = 45

    private let store: (any LocalStoring)?
    private var hasHydratedFromStore = false

    // Orthogonal breaker maps: openUntil timestamps
    private var keyOpenUntil: [String: Date] = [:]
    private var modelOpenUntil: [String: Date] = [:]
    private var pairOpenUntil: [String: Date] = [:]
    private var failCounts: [String: Int] = [:]

    // Sliding window of 503 timestamps per model for correlated storm detection
    private var recentModel503Timestamps: [String: [Date]] = [:]
    private var roundRobinKeyCursor: Int = 0

    public init(store: (any LocalStoring)? = nil) {
        self.store = store
    }

    // MARK: - Hydration

    public func hydrateIfNeeded() async {
        guard !hasHydratedFromStore else { return }
        hasHydratedFromStore = true
        guard let store else { return }
        do {
            let records = try await store.fetchAllCircuitBreakers()
            let now = Date()
            for rec in records where rec.openUntil > now {
                switch rec.scopeType {
                case "key":
                    keyOpenUntil[rec.scopeID] = rec.openUntil
                case "model":
                    modelOpenUntil[rec.scopeID] = rec.openUntil
                case "pair":
                    pairOpenUntil[rec.scopeID] = rec.openUntil
                default:
                    break
                }
                failCounts["\(rec.scopeType)|\(rec.scopeID)"] = rec.failCount
            }
        } catch {
            AppLog.warning(.gemini, "Failed to hydrate circuit breakers: \(error.localizedDescription)")
        }
    }

    // MARK: - Key Hashing (Never Log Raw Keys)

    public static func keyHash(for apiKey: String) -> String {
        let digest = SHA256.hash(data: Data(apiKey.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Finds the API key matching a previously persisted `originKeyHash` (Rule 2 GET pinning).
    public static func key(matchingHash hash: String, in keys: [String]) -> (key: String, keyNumber: Int)? {
        for (idx, candidate) in keys.enumerated() where keyHash(for: candidate) == hash {
            return (candidate, idx + 1)
        }
        return nil
    }

    // MARK: - RFC 7231 Retry-After & HTTP Classification

    /// Parses RFC 7231 `Retry-After` (numeric delta-seconds OR HTTP-date: IMF-fixdate / RFC 850 / asctime)
    /// and optional Google JSON body `"retry in Xs"`, clamped to `[1, maxCap]` (default 300s, fixes N-07).
    public static func parseRetryAfter(
        header: String?,
        body: String = "",
        now: Date = Date(),
        maxCap: TimeInterval = CircuitBreakerEngine.maxRetryAfterCapSeconds
    ) -> TimeInterval? {
        if let raw = header?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            if let numeric = Double(raw), numeric.isFinite {
                return min(maxCap, max(1.0, numeric))
            }
            if let date = parseHTTPDate(raw) {
                let delta = date.timeIntervalSince(now)
                return min(maxCap, max(1.0, delta))
            }
        }

        // Fallback: check Google error body phrases like "Please retry in 12.4s" or "retryDelay": "15s"
        if !body.isEmpty {
            let patterns = [
                #"retry\s+in\s+([0-9]+(?:\.[0-9]+)?)\s*s"#,
                #"\"retryDelay\"\s*:\s*\"([0-9]+(?:\.[0-9]+)?)s\""#
            ]
            for pattern in patterns {
                if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                   let match = regex.firstMatch(in: body, range: NSRange(body.startIndex..., in: body)),
                   let range = Range(match.range(at: 1), in: body),
                   let seconds = Double(body[range]),
                   seconds.isFinite {
                    return min(maxCap, max(1.0, seconds))
                }
            }
        }
        return nil
    }

    /// Computes next Pacific Time (`America/Los_Angeles`) midnight for Gemini RPD quota resets.
    public static func nextPacificMidnight(after date: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles") ?? TimeZone(secondsFromGMT: -8 * 3600)!
        let startOfToday = calendar.startOfDay(for: date)
        return calendar.date(byAdding: .day, value: 1, to: startOfToday) ?? date.addingTimeInterval(24 * 3600)
    }

    /// Classifies an HTTP failure with `.staleResourceScope` protection so key-scoped 403/404 on
    /// `file_uri` or `interaction_id` NEVER poisons a healthy API key.
    public static func classifyHTTPFailure(
        status: Int,
        body: String,
        contentType: String? = nil,
        retryAfterHeader: String? = nil,
        hasScopedResourceReference: Bool = false,
        now: Date = Date()
    ) -> HTTPFailureClass {
        let lowerBody = body.lowercased()
        let lowerCT = (contentType ?? "").lowercased()
        let summary = "HTTP \(status): \(body.prefix(300))"

        // Captive portal guard on HTML responses
        if lowerCT.contains("text/html") || lowerBody.contains("<html") || lowerBody.contains("<!doctype html") {
            return .captivePortal("Wi-Fi đang chặn kết nối (Captive Portal)")
        }

        switch status {
        case 429:
            let isDailyQuota = lowerBody.contains("per_day")
                || lowerBody.contains("perday")
                || lowerBody.contains("daily")
                || lowerBody.contains("rpd")
                || (lowerBody.contains("quota_exceeded") && lowerBody.contains("day"))
            if isDailyQuota {
                return .rateLimitedRPD
            }
            let retryAfter = parseRetryAfter(header: retryAfterHeader, body: body, now: now)
            return .rateLimitedRPM(retryAfter: retryAfter)

        case 401:
            return .badKey(summary)

        case 403:
            if isScopedResourceError(lowerBody: lowerBody, hasScopedResourceReference: hasScopedResourceReference) {
                let kind = lowerBody.contains("interaction") ? "interaction_id" : "file_uri"
                return .staleResourceScope(resourceKind: kind, detail: summary)
            }
            return .badKey(summary)

        case 404:
            if isScopedResourceError(lowerBody: lowerBody, hasScopedResourceReference: hasScopedResourceReference) {
                let kind = lowerBody.contains("interaction") ? "interaction_id" : "file_uri"
                return .staleResourceScope(resourceKind: kind, detail: summary)
            }
            return .modelUnavailable(summary)

        case 400:
            if lowerBody.contains("api key") || lowerBody.contains("api_key") {
                return .badKey(summary)
            }
            if isScopedResourceError(lowerBody: lowerBody, hasScopedResourceReference: hasScopedResourceReference) {
                let kind = lowerBody.contains("interaction") ? "interaction_id" : "file_uri"
                return .staleResourceScope(resourceKind: kind, detail: summary)
            }
            if lowerBody.contains("background") {
                return .unsupportedCapability("background", detail: summary)
            }
            if lowerBody.contains("mediaresolution") || lowerBody.contains("media_resolution") || lowerBody.contains("media resolution") {
                return .unsupportedCapability("mediaResolution", detail: summary)
            }
            if lowerBody.contains("thinking") {
                return .unsupportedCapability("thinking", detail: summary)
            }
            if lowerBody.contains("code_execution") || lowerBody.contains("codeexecution") {
                return .unsupportedCapability("codeExecution", detail: summary)
            }
            if lowerBody.contains("signature") {
                return .staleSignature(summary)
            }
            return .fatal(summary)

        case 503:
            return .serverOverloaded(summary)

        case 408, 500, 502, 504, 505...599:
            if lowerBody.contains("overloaded") || lowerBody.contains("high demand") || lowerBody.contains("unavailable") {
                return .serverOverloaded(summary)
            }
            return .serverError(summary)

        default:
            return .fatal(summary)
        }
    }

    // MARK: - Recording Outcomes

    public func recordSuccess(model: String, apiKey: String) async {
        await hydrateIfNeeded()
        let kh = Self.keyHash(for: apiKey)
        let pairID = "\(model)|\(kh)"
        pairOpenUntil.removeValue(forKey: pairID)
        recentModel503Timestamps[model] = []
        failCounts.removeValue(forKey: "pair|\(pairID)")
        failCounts.removeValue(forKey: "model|\(model)")
        if let store {
            try? await store.deleteCircuitBreaker(scopeType: "pair", scopeID: pairID)
            try? await store.deleteCircuitBreaker(scopeType: "model", scopeID: model)
        }
    }

    /// Records an HTTP failure into the orthogonal Key/Model breakers.
    /// Returns the applied cooldown duration (0 for `.staleResourceScope` / `.captivePortal`).
    @discardableResult
    public func recordFailure(
        _ failure: HTTPFailureClass,
        model: String,
        apiKey: String,
        now: Date = Date(),
        jitterRange: ClosedRange<TimeInterval> = 0.0...2.0
    ) async -> TimeInterval {
        await hydrateIfNeeded()
        let kh = Self.keyHash(for: apiKey)

        switch failure {
        case .staleResourceScope, .captivePortal, .unsupportedCapability, .staleSignature, .fatal:
            // Rule 4: NEVER poison healthy keys or models for stale resource scope or captive portals!
            return 0

        case .badKey:
            let duration = Self.badKeyCooldownSeconds
            await openBreaker(scopeType: "key", scopeID: kh, until: now.addingTimeInterval(duration))
            return duration

        case .rateLimitedRPM(let retryAfter):
            let base = min(Self.maxRetryAfterCapSeconds, max(1.0, retryAfter ?? Self.defaultRateLimitSeconds))
            let jitter = jitterRange.lowerBound < jitterRange.upperBound
                ? TimeInterval.random(in: jitterRange)
                : jitterRange.lowerBound
            let duration = min(Self.maxRetryAfterCapSeconds, base + jitter)
            let pairID = "\(model)|\(kh)"
            await openBreaker(scopeType: "pair", scopeID: pairID, until: now.addingTimeInterval(duration))
            return duration

        case .rateLimitedRPD:
            let resetDate = Self.nextPacificMidnight(after: now)
            await openBreaker(scopeType: "key", scopeID: kh, until: resetDate)
            return max(60, resetDate.timeIntervalSince(now))

        case .modelUnavailable:
            let duration = Self.modelNotFoundCooldownSeconds
            await openBreaker(scopeType: "model", scopeID: model, until: now.addingTimeInterval(duration))
            return duration

        case .serverOverloaded:
            let pairID = "\(model)|\(kh)"
            await openBreaker(scopeType: "pair", scopeID: pairID, until: now.addingTimeInterval(Self.single503PairCooldownSeconds))

            // Track sliding 15s window for correlated 503 storm on this model.
            let cutoff = now.addingTimeInterval(-Self.modelStormWindowSeconds)
            var stamps = (recentModel503Timestamps[model] ?? []).filter { $0 >= cutoff }
            stamps.append(now)
            recentModel503Timestamps[model] = stamps

            if stamps.count >= Self.modelStormThreshold {
                let duration = Self.modelStormCooldownSeconds
                await openBreaker(scopeType: "model", scopeID: model, until: now.addingTimeInterval(duration))
                AppLog.warning(.gemini, "Correlated 503 storm on \(model) (\(stamps.count)x in \(Int(Self.modelStormWindowSeconds))s) — opening model breaker for \(Int(duration))s")
                return duration
            }
            return Self.single503PairCooldownSeconds

        case .serverError:
            let pairID = "\(model)|\(kh)"
            let duration: TimeInterval = 15
            await openBreaker(scopeType: "pair", scopeID: pairID, until: now.addingTimeInterval(duration))
            return duration
        }
    }

    // MARK: - 4-Rule Multi-Key Affinity Selection

    /// Selects the best `(model, apiKey)` pair honoring the 4-Rule Multi-Key Affinity protocol:
    /// - When `originKeyHash` is set (owning `file_uri` / `interaction_id`) and not key-breaker-open,
    ///   rotates **models on `originKeyHash` FIRST** (0B photo re-upload!).
    /// - When `originKeyHash` is nil (fresh turn), rotates **healthy keys first** on the primary model
    ///   before descending the model chain (maximizing top-model quality across multiple projects).
    /// - When all models on `originKeyHash` are blocked, fails over to the healthiest alternate key
    ///   and sets `requiresCrossKeyRehydration = true`.
    public func selectCandidate(
        keys: [String],
        modelChain: [String],
        originKeyHash: String? = nil,
        now: Date = Date()
    ) async -> CandidateSelection? {
        await hydrateIfNeeded()
        guard !keys.isEmpty, !modelChain.isEmpty else { return nil }

        // Rule 1: Pinned `originKeyHash` model-first rotation when resource affinity exists.
        if let originKeyHash,
           let pinned = Self.key(matchingHash: originKeyHash, in: keys),
           !isKeyOpen(keyHash: originKeyHash, now: now) {
            for model in modelChain {
                if !isBlocked(model: model, keyHash: originKeyHash, now: now) {
                    return CandidateSelection(
                        model: model,
                        apiKey: pinned.key,
                        keyHash: originKeyHash,
                        keyNumber: pinned.keyNumber,
                        requiresCrossKeyRehydration: false,
                        allCandidatesCoolingDown: false
                    )
                }
            }
        }

        // Standard / Rule 3 cross-key search: healthy keys across model priority chain.
        let keyCount = keys.count
        for model in modelChain {
            if isModelOpenSync(model: model, now: now) { continue }
            for offset in 0..<keyCount {
                let idx = (roundRobinKeyCursor + offset) % keyCount
                let candidateKey = keys[idx]
                let kh = Self.keyHash(for: candidateKey)
                if !isBlocked(model: model, keyHash: kh, now: now) {
                    roundRobinKeyCursor = (idx + 1) % keyCount
                    let crossKey = (originKeyHash != nil && originKeyHash != kh)
                    return CandidateSelection(
                        model: model,
                        apiKey: candidateKey,
                        keyHash: kh,
                        keyNumber: idx + 1,
                        requiresCrossKeyRehydration: crossKey,
                        allCandidatesCoolingDown: false
                    )
                }
            }
        }

        // Half-open fallback: pick candidate whose cooldown expires soonest.
        var best: (model: String, key: String, keyHash: String, keyNumber: Int, end: Date)?
        for model in modelChain {
            for (idx, candidateKey) in keys.enumerated() {
                let kh = Self.keyHash(for: candidateKey)
                let end = earliestClearDate(model: model, keyHash: kh)
                if best == nil || end < best!.end {
                    best = (model, candidateKey, kh, idx + 1, end)
                }
            }
        }
        guard let fallback = best else { return nil }
        return CandidateSelection(
            model: fallback.model,
            apiKey: fallback.key,
            keyHash: fallback.keyHash,
            keyNumber: fallback.keyNumber,
            requiresCrossKeyRehydration: (originKeyHash != nil && originKeyHash != fallback.keyHash),
            allCandidatesCoolingDown: true
        )
    }

    public func peekNextCandidate(
        keys: [String],
        modelChain: [String],
        originKeyHash: String? = nil,
        now: Date = Date()
    ) async -> (model: String, keyNumber: Int)? {
        await hydrateIfNeeded()
        guard !keys.isEmpty, !modelChain.isEmpty else { return nil }

        if let originKeyHash,
           let pinned = Self.key(matchingHash: originKeyHash, in: keys),
           !isKeyOpen(keyHash: originKeyHash, now: now) {
            for model in modelChain where !isBlocked(model: model, keyHash: originKeyHash, now: now) {
                return (model, pinned.keyNumber)
            }
        }

        for model in modelChain {
            if isModelOpenSync(model: model, now: now) { continue }
            for offset in 0..<keys.count {
                let idx = (roundRobinKeyCursor + offset) % keys.count
                let kh = Self.keyHash(for: keys[idx])
                if !isBlocked(model: model, keyHash: kh, now: now) {
                    return (model, idx + 1)
                }
            }
        }
        return nil
    }

    public func healthyKeyCount(from keys: [String], now: Date = Date()) async -> Int {
        await hydrateIfNeeded()
        return keys.filter { !isKeyOpen(keyHash: Self.keyHash(for: $0), now: now) }.count
    }

    public func isKeyOpen(apiKey: String, now: Date = Date()) async -> Bool {
        await hydrateIfNeeded()
        return isKeyOpen(keyHash: Self.keyHash(for: apiKey), now: now)
    }

    public func isModelOpen(model: String, now: Date = Date()) async -> Bool {
        await hydrateIfNeeded()
        return isModelOpenSync(model: model, now: now)
    }

    public func resetAll() async {
        keyOpenUntil.removeAll()
        modelOpenUntil.removeAll()
        pairOpenUntil.removeAll()
        failCounts.removeAll()
        recentModel503Timestamps.removeAll()
        roundRobinKeyCursor = 0
        hasHydratedFromStore = true
        if let store {
            try? await store.clearAllCircuitBreakers()
        }
    }

    // MARK: - Private Helpers

    private func openBreaker(scopeType: String, scopeID: String, until: Date) async {
        switch scopeType {
        case "key": keyOpenUntil[scopeID] = until
        case "model": modelOpenUntil[scopeID] = until
        case "pair": pairOpenUntil[scopeID] = until
        default: break
        }
        let mapKey = "\(scopeType)|\(scopeID)"
        let nextCount = (failCounts[mapKey] ?? 0) + 1
        failCounts[mapKey] = nextCount
        if let store {
            let record = CircuitBreakerRecord(
                scopeType: scopeType,
                scopeID: scopeID,
                state: "open",
                failCount: nextCount,
                openUntil: until
            )
            try? await store.upsertCircuitBreaker(record)
        }
    }

    private func isKeyOpen(keyHash: String, now: Date) -> Bool {
        (keyOpenUntil[keyHash] ?? .distantPast) > now
    }

    private func isModelOpenSync(model: String, now: Date) -> Bool {
        (modelOpenUntil[model] ?? .distantPast) > now
    }

    private func isBlocked(model: String, keyHash: String, now: Date) -> Bool {
        if isKeyOpen(keyHash: keyHash, now: now) { return true }
        if isModelOpenSync(model: model, now: now) { return true }
        return (pairOpenUntil["\(model)|\(keyHash)"] ?? .distantPast) > now
    }

    private func earliestClearDate(model: String, keyHash: String) -> Date {
        let dates = [
            keyOpenUntil[keyHash],
            modelOpenUntil[model],
            pairOpenUntil["\(model)|\(keyHash)"]
        ].compactMap { $0 }
        return dates.max() ?? .distantPast
    }

    private static func isScopedResourceError(lowerBody: String, hasScopedResourceReference: Bool) -> Bool {
        if lowerBody.contains("api key") || lowerBody.contains("api_key") || lowerBody.contains("api_key_invalid") {
            return false
        }
        if lowerBody.contains("files/") || lowerBody.contains("file_uri") || lowerBody.contains("file uri") {
            return true
        }
        if lowerBody.contains("interactions/") || lowerBody.contains("interaction_id") || lowerBody.contains("previous_interaction_id") {
            return true
        }
        if hasScopedResourceReference {
            if lowerBody.contains("file") && (lowerBody.contains("permission") || lowerBody.contains("not found") || lowerBody.contains("exist") || lowerBody.contains("expired")) {
                return true
            }
            if lowerBody.contains("interaction") && (lowerBody.contains("permission") || lowerBody.contains("not found") || lowerBody.contains("exist") || lowerBody.contains("expired")) {
                return true
            }
        }
        return false
    }

    private static func parseHTTPDate(_ value: String) -> Date? {
        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss zzz", // RFC 7231 IMF-fixdate
            "EEEE, dd-MMM-yy HH:mm:ss zzz",  // RFC 850
            "EEE MMM d HH:mm:ss yyyy"        // ANSI C asctime()
        ]
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            if let date = formatter.date(from: value) {
                return date
            }
        }
        return nil
    }
}

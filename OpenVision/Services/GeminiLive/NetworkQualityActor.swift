// OpenVision - NetworkQualityActor.swift
// Continuous network telemetry actor (v4.0):
// - NWPathMonitor with 3-5s Wi-Fi<->Cellular handover grace (fixes N-03).
// - Tracks isConstrained, isExpensive, and iOS 26.1+ isUltraConstrained safely.
// - Passive URLSessionTaskTransactionMetrics RTT & upload throughput EWMA.
// - Per-path UDP-443/HTTP3 blocklist (auto-downgrades assumesHTTP3Capable after 2 QUIC timeouts).
// - Lightweight probeConnection(endpoint:apiKey:) for ConnectionHealthCheckService.

import Foundation
import Network

public enum NetworkInterfaceKind: String, Codable, Equatable, Sendable {
    case wifi
    case cellular
    case wiredEthernet
    case other
    case none

    public var displayNameVietnamese: String {
        switch self {
        case .wifi: return "Wi-Fi"
        case .cellular: return "4G/5G"
        case .wiredEthernet: return "Ethernet"
        case .other: return "Mạng khác"
        case .none: return "Không có mạng"
        }
    }
}

public struct NetworkTelemetrySnapshot: Equatable, Sendable {
    public let tier: NetworkTier
    public let isSatisfied: Bool
    public let isHandoverInProgress: Bool
    public let interfaceKind: NetworkInterfaceKind
    public let isConstrained: Bool
    public let isExpensive: Bool
    public let isUltraConstrained: Bool
    public let estimatedRTTMs: Double?
    public let estimatedThroughputKbps: Double?
    public let http3AllowedForCurrentPath: Bool
    public let lastObservedProtocol: String?
    public let captivePortalDetected: Bool
    public let pathSignature: String
    public let updatedAt: Date

    public init(
        tier: NetworkTier,
        isSatisfied: Bool,
        isHandoverInProgress: Bool,
        interfaceKind: NetworkInterfaceKind,
        isConstrained: Bool,
        isExpensive: Bool,
        isUltraConstrained: Bool,
        estimatedRTTMs: Double?,
        estimatedThroughputKbps: Double?,
        http3AllowedForCurrentPath: Bool,
        lastObservedProtocol: String?,
        captivePortalDetected: Bool,
        pathSignature: String,
        updatedAt: Date = Date()
    ) {
        self.tier = tier
        self.isSatisfied = isSatisfied
        self.isHandoverInProgress = isHandoverInProgress
        self.interfaceKind = interfaceKind
        self.isConstrained = isConstrained
        self.isExpensive = isExpensive
        self.isUltraConstrained = isUltraConstrained
        self.estimatedRTTMs = estimatedRTTMs
        self.estimatedThroughputKbps = estimatedThroughputKbps
        self.http3AllowedForCurrentPath = http3AllowedForCurrentPath
        self.lastObservedProtocol = lastObservedProtocol
        self.captivePortalDetected = captivePortalDetected
        self.pathSignature = pathSignature
        self.updatedAt = updatedAt
    }
}

public struct ConnectionProbeResult: Equatable, Sendable {
    public let networkType: String
    public let tier: NetworkTier
    public let rttMs: Int?
    public let httpProtocol: String
    public let captivePortal: Bool
    public let reachable: Bool
    public let detail: String?

    public init(
        networkType: String,
        tier: NetworkTier,
        rttMs: Int?,
        httpProtocol: String,
        captivePortal: Bool,
        reachable: Bool,
        detail: String? = nil
    ) {
        self.networkType = networkType
        self.tier = tier
        self.rttMs = rttMs
        self.httpProtocol = httpProtocol
        self.captivePortal = captivePortal
        self.reachable = reachable
        self.detail = detail
    }
}

/// Sendable snapshot of key passive `URLSessionTaskTransactionMetrics` values extracted synchronously
/// on the URLSession delegate callback before crossing into `NetworkQualityActor`.
public struct TransportTransactionSample: Equatable, Sendable {
    public let networkProtocolName: String?
    public let rttMs: Double?
    public let requestBodyBytesSent: Int64
    public let requestDurationSeconds: Double?

    public init(
        networkProtocolName: String?,
        rttMs: Double?,
        requestBodyBytesSent: Int64,
        requestDurationSeconds: Double?
    ) {
        self.networkProtocolName = networkProtocolName
        self.rttMs = rttMs
        self.requestBodyBytesSent = requestBodyBytesSent
        self.requestDurationSeconds = requestDurationSeconds
    }

    public init?(metrics: URLSessionTaskMetrics) {
        guard let tx = metrics.transactionMetrics.last else { return nil }
        var measuredRTT: Double?
        if let start = tx.connectStartDate, let end = tx.connectEndDate, end >= start {
            measuredRTT = end.timeIntervalSince(start) * 1000.0
        } else if let rStart = tx.requestStartDate, let respStart = tx.responseStartDate, respStart >= rStart {
            measuredRTT = respStart.timeIntervalSince(rStart) * 1000.0
        }
        let duration: Double?
        if let reqStart = tx.requestStartDate, let reqEnd = tx.requestEndDate, reqEnd > reqStart {
            duration = reqEnd.timeIntervalSince(reqStart)
        } else {
            duration = nil
        }
        self.networkProtocolName = tx.networkProtocolName
        self.rttMs = measuredRTT
        self.requestBodyBytesSent = tx.countOfRequestBodyBytesSent
        self.requestDurationSeconds = duration
    }
}

/// Delegate that enforces strict same-host redirect safety (prevents Captive Portal redirect +
/// `x-goog-api-key` leakage) and captures passive `URLSessionTaskMetrics` for EWMA telemetry.
final class SafeTransportMetricsDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let allowedHost: String
    private let onSample: (@Sendable (TransportTransactionSample) -> Void)?
    private let onBlockedRedirect: (@Sendable (URL) -> Void)?
    private let onProgress: (@Sendable (Int64, Int64) -> Void)?

    private let lock = NSLock()
    private var _blockedRedirectURL: URL?
    private var _lastProtocol: String?
    private var _lastRTTMs: Double?

    init(
        allowedHost: String,
        onSample: (@Sendable (TransportTransactionSample) -> Void)? = nil,
        onBlockedRedirect: (@Sendable (URL) -> Void)? = nil,
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) {
        self.allowedHost = allowedHost.lowercased()
        self.onSample = onSample
        self.onBlockedRedirect = onBlockedRedirect
        self.onProgress = onProgress
    }

    var blockedRedirectURL: URL? {
        lock.withLock { _blockedRedirectURL }
    }

    var lastProtocol: String? {
        lock.withLock { _lastProtocol }
    }

    var lastRTTMs: Double? {
        lock.withLock { _lastRTTMs }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let targetURL = request.url,
              let host = targetURL.host?.lowercased(),
              host == allowedHost,
              targetURL.scheme?.lowercased() == "https" else {
            if let badURL = request.url {
                lock.withLock { _blockedRedirectURL = badURL }
                onBlockedRedirect?(badURL)
            }
            AppLog.warning(.gemini, "Blocked cross-host or insecure HTTP redirect (possible captive portal)")
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        guard let sample = TransportTransactionSample(metrics: metrics) else { return }
        lock.withLock {
            _lastProtocol = sample.networkProtocolName
            _lastRTTMs = sample.rttMs
        }
        onSample?(sample)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        onProgress?(totalBytesSent, totalBytesExpectedToSend)
    }
}

private final class NWMonitorBox: @unchecked Sendable {
    let monitor: NWPathMonitor
    let queue: DispatchQueue

    init(label: String) {
        self.monitor = NWPathMonitor()
        self.queue = DispatchQueue(label: label, qos: .utility)
    }

    deinit {
        monitor.cancel()
    }
}

public actor NetworkQualityActor {
    public static let shared = NetworkQualityActor()

    public static let defaultHandoverGraceSeconds: TimeInterval = 4.0
    private static let ewmaAlpha: Double = 0.35
    private static let metricsDecayInterval: TimeInterval = 90.0
    private static let quicTimeoutBlockThreshold = 2

    private let monitorBox: NWMonitorBox?

    private var hasInitialPath = false
    private var isSatisfied = true
    private var interfaceKind: NetworkInterfaceKind = .wifi
    private var isConstrained = false
    private var isExpensive = false
    private var isUltraConstrained = false
    private var pathSignature: String = "initial"
    private var handoverStartedAt: Date?
    private var reachabilityOverride: Bool?

    // EWMA telemetry
    private var ewmaRTTMs: Double?
    private var ewmaThroughputKbps: Double?
    private var lastMetricsAt: Date?
    private var lastObservedProtocol: String?
    private var captivePortalDetected = false

    // Per-path UDP-443 / HTTP/3 blocklist
    private var quicConsecutiveTimeoutsByPath: [String: Int] = [:]
    private var http3BlockedPaths: Set<String> = []

    // Active subscribers & handover grace waiters
    private var streamContinuations: [UUID: AsyncStream<NetworkTelemetrySnapshot>.Continuation] = [:]
    private var satisfactionWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

    public init(startMonitor: Bool = true) {
        if startMonitor {
            let box = NWMonitorBox(label: "com.openvision.network-quality")
            self.monitorBox = box
            box.monitor.pathUpdateHandler = { [weak self] path in
                let satisfied = path.status == .satisfied
                let kind = Self.classifyInterface(path)
                let constrained = path.isConstrained
                let expensive = path.isExpensive
                let ultra: Bool
                if #available(iOS 26.1, *) {
                    ultra = path.isUltraConstrained
                } else {
                    ultra = false
                }
                let ifaceNames = path.availableInterfaces.map(\.name).sorted().joined(separator: ",")
                let signature = "\(kind.rawValue)|\(ifaceNames)|c=\(constrained)|e=\(expensive)|u=\(ultra)"
                Task { [weak self] in
                    await self?.applyPathUpdate(
                        satisfied: satisfied,
                        interfaceKind: kind,
                        isConstrained: constrained,
                        isExpensive: expensive,
                        isUltraConstrained: ultra,
                        signature: signature
                    )
                }
            }
            box.monitor.start(queue: box.queue)
        } else {
            self.monitorBox = nil
        }
    }

    // MARK: - Live Snapshot & Stream

    public nonisolated var networkTierStream: AsyncStream<NetworkTelemetrySnapshot> {
        AsyncStream { continuation in
            let token = UUID()
            Task { [weak self] in
                await self?.registerStreamSubscriber(id: token, continuation: continuation)
            }
            continuation.onTermination = { [weak self] _ in
                Task { [weak self] in
                    await self?.unregisterStreamSubscriber(id: token)
                }
            }
        }
    }

    public func currentSnapshot(now: Date = Date()) -> NetworkTelemetrySnapshot {
        decayStaleMetricsIfNeeded(now: now)
        let effectiveSatisfied = reachabilityOverride ?? (!hasInitialPath || isSatisfied)
        let inHandover = handoverStartedAt.map { now.timeIntervalSince($0) < Self.defaultHandoverGraceSeconds } ?? false
        let tier = computeTier(
            satisfied: effectiveSatisfied,
            interfaceKind: interfaceKind,
            isConstrained: isConstrained,
            isExpensive: isExpensive,
            isUltraConstrained: isUltraConstrained,
            rttMs: ewmaRTTMs,
            throughputKbps: ewmaThroughputKbps,
            captivePortal: captivePortalDetected
        )
        return NetworkTelemetrySnapshot(
            tier: tier,
            isSatisfied: effectiveSatisfied,
            isHandoverInProgress: inHandover,
            interfaceKind: effectiveSatisfied ? interfaceKind : .none,
            isConstrained: isConstrained,
            isExpensive: isExpensive,
            isUltraConstrained: isUltraConstrained,
            estimatedRTTMs: ewmaRTTMs,
            estimatedThroughputKbps: ewmaThroughputKbps,
            http3AllowedForCurrentPath: !http3BlockedPaths.contains(pathSignature),
            lastObservedProtocol: lastObservedProtocol,
            captivePortalDetected: captivePortalDetected,
            pathSignature: pathSignature,
            updatedAt: now
        )
    }

    public func currentTier() -> NetworkTier {
        currentSnapshot().tier
    }

    public func shouldAssumeHTTP3() -> Bool {
        !http3BlockedPaths.contains(pathSignature)
    }

    /// Waits up to `graceSeconds` (3-5s default) for transient Wi-Fi<->Cellular handovers to finish
    /// before declaring the phone offline (fixes N-03).
    public func waitForPathSatisfaction(graceSeconds: TimeInterval = NetworkQualityActor.defaultHandoverGraceSeconds) async -> Bool {
        if let override = reachabilityOverride {
            return override
        }
        if !hasInitialPath || isSatisfied {
            return true
        }
        let clampedGrace = max(0, graceSeconds)
        guard clampedGrace > 0 else { return false }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                if let override = reachabilityOverride {
                    continuation.resume(returning: override)
                    return
                }
                if isSatisfied {
                    continuation.resume(returning: true)
                    return
                }
                satisfactionWaiters[waiterID] = continuation
                Task { [weak self] in
                    let ns = UInt64(clampedGrace * 1_000_000_000)
                    try? await Task.sleep(nanoseconds: ns)
                    await self?.resolveSatisfactionWaiter(id: waiterID, satisfied: false)
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.resolveSatisfactionWaiter(id: waiterID, satisfied: false)
            }
        }
    }

    // MARK: - Passive Telemetry & HTTP/3 Blocklist

    public func recordTransactionSample(_ sample: TransportTransactionSample) {
        let now = Date()
        if let proto = sample.networkProtocolName, !proto.isEmpty {
            lastObservedProtocol = proto
            if proto.lowercased().hasPrefix("h3") {
                quicConsecutiveTimeoutsByPath[pathSignature] = 0
            }
        }

        if let rtt = sample.rttMs, rtt > 0 && rtt < 60_000 {
            if let prev = ewmaRTTMs {
                ewmaRTTMs = Self.ewmaAlpha * rtt + (1.0 - Self.ewmaAlpha) * prev
            } else {
                ewmaRTTMs = rtt
            }
            lastMetricsAt = now
        }

        if let duration = sample.requestDurationSeconds,
           duration > 0,
           sample.requestBodyBytesSent >= 16 * 1024 {
            let kbps = (Double(sample.requestBodyBytesSent) * 8.0 / 1000.0) / duration
            if kbps > 0 && kbps < 500_000 {
                if let prev = ewmaThroughputKbps {
                    ewmaThroughputKbps = Self.ewmaAlpha * kbps + (1.0 - Self.ewmaAlpha) * prev
                } else {
                    ewmaThroughputKbps = kbps
                }
                lastMetricsAt = now
            }
        }
        broadcastSnapshot()
    }

    public func recordTransactionMetrics(_ metrics: URLSessionTaskMetrics) {
        guard let sample = TransportTransactionSample(metrics: metrics) else { return }
        recordTransactionSample(sample)
    }

    public func recordQUICConnectTimeout() {
        let count = (quicConsecutiveTimeoutsByPath[pathSignature] ?? 0) + 1
        quicConsecutiveTimeoutsByPath[pathSignature] = count
        if count >= Self.quicTimeoutBlockThreshold && !http3BlockedPaths.contains(pathSignature) {
            http3BlockedPaths.insert(pathSignature)
            AppLog.warning(.gemini, "UDP-443/HTTP3 blocked on path '\(pathSignature)' after \(count) timeouts — downgrading to HTTP/2")
            broadcastSnapshot()
        }
    }

    public func recordQUICSuccess() {
        quicConsecutiveTimeoutsByPath[pathSignature] = 0
    }

    public func markCaptivePortalDetected() {
        guard !captivePortalDetected else { return }
        captivePortalDetected = true
        AppLog.warning(.gemini, "Captive portal detected on path '\(pathSignature)'")
        broadcastSnapshot()
    }

    public func clearCaptivePortal() {
        guard captivePortalDetected else { return }
        captivePortalDetected = false
        broadcastSnapshot()
    }

    // MARK: - Lightweight Connection Health Probe

    /// Lightweight (~1 KB) live connectivity probe for `ConnectionHealthCheckService`.
    /// Sends the API key strictly in `x-goog-api-key` header (never in the URL) and detects
    /// captive portals via cross-host redirect blocking and Content-Type validation.
    public func probeConnection(
        endpoint: URL = URL(string: "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1")!,
        apiKey: String?,
        protocolClasses: [AnyClass] = []
    ) async -> ConnectionProbeResult {
        let snap = currentSnapshot()
        if !snap.isSatisfied && protocolClasses.isEmpty {
            return ConnectionProbeResult(
                networkType: "Mất mạng",
                tier: .offline,
                rttMs: nil,
                httpProtocol: "none",
                captivePortal: false,
                reachable: false,
                detail: "NWPathMonitor báo không có kết nối"
            )
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4.0
        config.timeoutIntervalForResource = 5.0
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        if !protocolClasses.isEmpty {
            config.protocolClasses = protocolClasses + (config.protocolClasses ?? [])
        }

        let host = endpoint.host ?? "generativelanguage.googleapis.com"
        let delegate = SafeTransportMetricsDelegate(
            allowedHost: host,
            onSample: { [weak self] sample in
                Task { [weak self] in
                    await self?.recordTransactionSample(sample)
                }
            }
        )
        let probeSession = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { probeSession.invalidateAndCancel() }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let apiKey, !apiKey.isEmpty {
            request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        }
        request.assumesHTTP3Capable = shouldAssumeHTTP3()
        request.timeoutInterval = 4.0

        let started = Date()
        do {
            let (_, response) = try await probeSession.data(for: request)
            let elapsedMs = max(1, Int((Date().timeIntervalSince(started) * 1000.0).rounded()))

            if delegate.blockedRedirectURL != nil {
                markCaptivePortalDetected()
                return ConnectionProbeResult(
                    networkType: "\(snap.interfaceKind.displayNameVietnamese) (Captive Portal)",
                    tier: .offline,
                    rttMs: elapsedMs,
                    httpProtocol: Self.prettyProtocol(delegate.lastProtocol),
                    captivePortal: true,
                    reachable: false,
                    detail: "Wi-Fi chuyển hướng sang trang đăng nhập"
                )
            }

            guard let http = response as? HTTPURLResponse else {
                return ConnectionProbeResult(
                    networkType: snap.interfaceKind.displayNameVietnamese,
                    tier: .offline,
                    rttMs: elapsedMs,
                    httpProtocol: "unknown",
                    captivePortal: false,
                    reachable: false,
                    detail: "Không nhận được phản hồi HTTP"
                )
            }

            let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            if http.statusCode == 200 && (contentType.contains("text/html") || (!contentType.contains("json") && !contentType.isEmpty)) {
                markCaptivePortalDetected()
                return ConnectionProbeResult(
                    networkType: "\(snap.interfaceKind.displayNameVietnamese) (Captive Portal)",
                    tier: .offline,
                    rttMs: elapsedMs,
                    httpProtocol: Self.prettyProtocol(delegate.lastProtocol),
                    captivePortal: true,
                    reachable: false,
                    detail: "Phản hồi HTML từ cổng Wi-Fi (Captive Portal)"
                )
            }

            clearCaptivePortal()
            let observedRTT = delegate.lastRTTMs.map { max(1, Int($0.rounded())) } ?? elapsedMs
            if let prev = ewmaRTTMs {
                ewmaRTTMs = Self.ewmaAlpha * Double(observedRTT) + (1.0 - Self.ewmaAlpha) * prev
            } else {
                ewmaRTTMs = Double(observedRTT)
            }
            lastMetricsAt = Date()
            let updatedSnap = currentSnapshot()

            return ConnectionProbeResult(
                networkType: updatedSnap.interfaceKind.displayNameVietnamese,
                tier: updatedSnap.tier,
                rttMs: observedRTT,
                httpProtocol: Self.prettyProtocol(delegate.lastProtocol ?? updatedSnap.lastObservedProtocol),
                captivePortal: false,
                reachable: true,
                detail: "HTTP \(http.statusCode)"
            )
        } catch {
            if delegate.blockedRedirectURL != nil {
                markCaptivePortalDetected()
                return ConnectionProbeResult(
                    networkType: "\(snap.interfaceKind.displayNameVietnamese) (Captive Portal)",
                    tier: .offline,
                    rttMs: nil,
                    httpProtocol: "unknown",
                    captivePortal: true,
                    reachable: false,
                    detail: "Chặn chuyển hướng Captive Portal"
                )
            }
            if (error as? URLError)?.code == .timedOut, shouldAssumeHTTP3() {
                recordQUICConnectTimeout()
            }
            return ConnectionProbeResult(
                networkType: snap.isSatisfied ? snap.interfaceKind.displayNameVietnamese : "Mất mạng",
                tier: .offline,
                rttMs: nil,
                httpProtocol: Self.prettyProtocol(delegate.lastProtocol),
                captivePortal: false,
                reachable: false,
                detail: error.localizedDescription
            )
        }
    }

    // MARK: - Test & Override Hooks

    public func setReachabilityOverride(_ override: Bool?) {
        reachabilityOverride = override
        if override == true {
            resolveAllSatisfactionWaiters(satisfied: true)
        }
        broadcastSnapshot()
    }

    public func simulatePathUpdate(
        satisfied: Bool,
        interfaceKind: NetworkInterfaceKind,
        isConstrained: Bool = false,
        isExpensive: Bool = false,
        isUltraConstrained: Bool = false,
        signature: String? = nil
    ) {
        let sig = signature ?? "\(interfaceKind.rawValue)|c=\(isConstrained)|e=\(isExpensive)|u=\(isUltraConstrained)"
        applyPathUpdate(
            satisfied: satisfied,
            interfaceKind: interfaceKind,
            isConstrained: isConstrained,
            isExpensive: isExpensive,
            isUltraConstrained: isUltraConstrained,
            signature: sig
        )
    }

    public func resetTelemetry() {
        ewmaRTTMs = nil
        ewmaThroughputKbps = nil
        lastMetricsAt = nil
        lastObservedProtocol = nil
        captivePortalDetected = false
        quicConsecutiveTimeoutsByPath.removeAll()
        http3BlockedPaths.removeAll()
        reachabilityOverride = nil
    }

    // MARK: - Private Helpers

    private func applyPathUpdate(
        satisfied: Bool,
        interfaceKind: NetworkInterfaceKind,
        isConstrained: Bool,
        isExpensive: Bool,
        isUltraConstrained: Bool,
        signature: String
    ) {
        let previousSatisfied = self.isSatisfied
        let previousInterface = self.interfaceKind
        let previousSignature = self.pathSignature

        let pathChanged = !hasInitialPath || previousSignature != signature || previousSatisfied != satisfied
        hasInitialPath = true
        self.isSatisfied = satisfied
        self.interfaceKind = interfaceKind
        self.isConstrained = isConstrained
        self.isExpensive = isExpensive
        self.isUltraConstrained = isUltraConstrained
        self.pathSignature = signature

        if previousSignature != signature {
            captivePortalDetected = false
            if previousInterface != interfaceKind && (previousInterface == .wifi || interfaceKind == .wifi) {
                handoverStartedAt = Date()
            }
        }

        if satisfied {
            resolveAllSatisfactionWaiters(satisfied: true)
        } else if previousSatisfied {
            handoverStartedAt = Date()
        }

        if pathChanged {
            AppLog.info(
                .gemini,
                "Network path update: satisfied=\(satisfied), iface=\(interfaceKind.rawValue), constrained=\(isConstrained), expensive=\(isExpensive), ultra=\(isUltraConstrained)"
            )
            broadcastSnapshot()
        }
    }

    private func registerStreamSubscriber(
        id: UUID,
        continuation: AsyncStream<NetworkTelemetrySnapshot>.Continuation
    ) {
        streamContinuations[id] = continuation
        continuation.yield(currentSnapshot())
    }

    private func unregisterStreamSubscriber(id: UUID) {
        streamContinuations.removeValue(forKey: id)
    }

    private func broadcastSnapshot() {
        let snapshot = currentSnapshot()
        for continuation in streamContinuations.values {
            continuation.yield(snapshot)
        }
    }

    private func resolveSatisfactionWaiter(id: UUID, satisfied: Bool) {
        guard let waiter = satisfactionWaiters.removeValue(forKey: id) else { return }
        waiter.resume(returning: satisfied)
    }

    private func resolveAllSatisfactionWaiters(satisfied: Bool) {
        let waiters = satisfactionWaiters.values
        satisfactionWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: satisfied)
        }
    }

    private func decayStaleMetricsIfNeeded(now: Date) {
        guard let lastMetricsAt,
              now.timeIntervalSince(lastMetricsAt) > Self.metricsDecayInterval else {
            return
        }
        ewmaRTTMs = nil
        ewmaThroughputKbps = nil
        self.lastMetricsAt = nil
    }

    private func computeTier(
        satisfied: Bool,
        interfaceKind: NetworkInterfaceKind,
        isConstrained: Bool,
        isExpensive: Bool,
        isUltraConstrained: Bool,
        rttMs: Double?,
        throughputKbps: Double?,
        captivePortal: Bool
    ) -> NetworkTier {
        if !satisfied || captivePortal {
            return .offline
        }
        if isUltraConstrained {
            return .extreme
        }
        if let rtt = rttMs, rtt > 1500 {
            return .extreme
        }
        if let kbps = throughputKbps, kbps < 120 {
            return .extreme
        }
        if isConstrained {
            return .poor
        }
        if let rtt = rttMs, rtt > 600 {
            return .poor
        }
        if let kbps = throughputKbps, kbps < 400 {
            return .poor
        }
        if let rtt = rttMs, rtt > 200 {
            return .fair
        }
        if let kbps = throughputKbps, kbps < 1500 {
            return .fair
        }
        if isExpensive || interfaceKind == .cellular {
            return (rttMs ?? 250) < 200 ? .optimal : .fair
        }
        return .optimal
    }

    private static func classifyInterface(_ path: NWPath) -> NetworkInterfaceKind {
        guard path.status == .satisfied else { return .none }
        if path.usesInterfaceType(.wifi) { return .wifi }
        if path.usesInterfaceType(.cellular) { return .cellular }
        if path.usesInterfaceType(.wiredEthernet) { return .wiredEthernet }
        return .other
    }

    private static func prettyProtocol(_ raw: String?) -> String {
        guard let raw = raw?.lowercased(), !raw.isEmpty else { return "HTTP/2" }
        if raw.hasPrefix("h3") || raw.contains("quic") { return "HTTP/3" }
        if raw == "h2" || raw.contains("http/2") { return "HTTP/2" }
        if raw.contains("1.1") { return "HTTP/1.1" }
        return raw.uppercased()
    }
}

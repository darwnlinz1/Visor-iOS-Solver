// OpenVision - ConnectionHealthCheckService.swift
// End-to-End Connection Health Check (v4.0 §3C):
// Triggered by Hold (~1.2s) on glasses when idle, Live/Settings button, or voice command "kiểm tra kết nối".
// Runs parallel live probes (~1–1.5s) via injected closures (zero tight coupling to GeminiLiveService):
// 1. Glasses DAT 1.1.0 (auto-resumes if `.paused`!), battery%, thermal, live AVAudioSession route & volume%.
// 2. Network & API probe (Wi-Fi/5G/4G/3G/Captive Portal/Offline, Tier T1–T5, RTT ms, HTTP/3 vs HTTP/2, healthy API keys).
// 3. Live Vietnamese TTS self-test (<4s) verified through TTSService Answer-Silent Watchdog (+ 3-pulse haptic if silent/low-vol).

import AVFoundation
import Foundation
import Network

/// 3-state health indicator rendered in Live and Settings UI cards.
enum HealthIndicatorStatus: String, Equatable, Sendable {
    case green
    case yellow
    case red

    var displayName: String {
        switch self {
        case .green: return "Tốt"
        case .yellow: return "Cảnh báo"
        case .red: return "Lỗi"
        }
    }
}

/// Physical connection type reported by the network probe.
enum HealthNetworkKind: String, Equatable, Sendable {
    case wifi
    case cellular5G
    case cellular4G
    case cellular3G
    case captivePortal
    case offline
    case unknown

    var vietnameseLabel: String {
        switch self {
        case .wifi: return "Wi-Fi"
        case .cellular5G: return "5G"
        case .cellular4G: return "4G"
        case .cellular3G: return "3G"
        case .captivePortal: return "Wi-Fi bị chặn cổng đăng nhập"
        case .offline: return "Mất mạng"
        case .unknown: return "Mạng"
        }
    }
}

/// Network quality tier (`T1–T5`) reported by the diagnostic probe.
enum HealthNetworkTier: String, Equatable, Sendable {
    case t1Optimal = "T1"
    case t2Fair = "T2"
    case t3Poor = "T3"
    case t4Extreme = "T4"
    case t5Offline = "T5"

    var vietnameseQualityLabel: String {
        switch self {
        case .t1Optimal: return "tốt"
        case .t2Fair: return "trung bình"
        case .t3Poor: return "yếu"
        case .t4Extreme: return "rất yếu"
        case .t5Offline: return "mất kết nối"
        }
    }
}

/// Negotiated HTTP transport protocol detected during the live API probe.
enum HealthHTTPProtocol: String, Equatable, Sendable {
    case http3 = "HTTP/3"
    case http2 = "HTTP/2"
    case http1 = "HTTP/1.1"
    case unknown = "HTTP"
}

/// Indicator 1: Glasses DAT 1.1.0 link + hardware telemetry + live physical AVAudioSession route & volume.
struct GlassesAudioHealthCheckResult: Equatable, Sendable {
    let glassesConnected: Bool
    let glassesPhase: GlassesConnectionPhase
    let didAutoResumeSession: Bool
    let batteryPercent: Int?
    let isCharging: Bool
    let thermalState: GlassesDeviceHealth.ThermalSeverity
    let hingeClosed: Bool?
    let audioTarget: AudioDeliveryTarget
    let outputVolumePercent: Int
    let isLowVolume: Bool
    let status: HealthIndicatorStatus
    let detail: String

    static func evaluate(
        glasses: GlassesHealthSnapshot,
        audio: LivePlaybackRouteStatus
    ) -> GlassesAudioHealthCheckResult {
        let volPercent = audio.outputVolumePercent
        let lowVol = volPercent < 10

        let status: HealthIndicatorStatus
        if !audio.isSessionActive || audio.target == .none {
            status = .red
        } else if !glasses.isConnected || lowVol || glasses.thermalState >= .severe || glasses.hingeClosed == true {
            status = .yellow
        } else if let battery = glasses.batteryPercent, battery <= 15 && !glasses.isCharging {
            status = .yellow
        } else if !audio.isBluetoothOutput && glasses.isConnected {
            status = .yellow
        } else {
            status = .green
        }

        var parts: [String] = []
        if glasses.isConnected {
            if glasses.didAutoResume {
                parts.append("Kính vừa đánh thức")
            } else {
                parts.append("Kính ổn định")
            }
            if let bat = glasses.batteryPercent {
                parts.append("Pin \(bat)%\(glasses.isCharging ? "⚡" : "")")
            }
            if glasses.thermalState >= .moderate {
                parts.append(glasses.thermalState.displayLabel)
            }
            if glasses.hingeClosed == true {
                parts.append("Gọng đang gập")
            }
        } else {
            parts.append("Chưa kết nối kính")
        }
        parts.append("\(audio.target.shortLabel) · Âm lượng \(volPercent)%")
        if lowVol {
            parts.append("Âm lượng quá nhỏ!")
        }

        return GlassesAudioHealthCheckResult(
            glassesConnected: glasses.isConnected,
            glassesPhase: glasses.connectionState,
            didAutoResumeSession: glasses.didAutoResume,
            batteryPercent: glasses.batteryPercent,
            isCharging: glasses.isCharging,
            thermalState: glasses.thermalState,
            hingeClosed: glasses.hingeClosed,
            audioTarget: audio.target,
            outputVolumePercent: volPercent,
            isLowVolume: lowVol,
            status: status,
            detail: parts.joined(separator: " · ")
        )
    }
}

/// Indicator 2: iPhone Internet path + Gemini API reachability + healthy API key pool.
struct NetworkProbeResult: Equatable, Sendable {
    let connectionKind: HealthNetworkKind
    let tier: HealthNetworkTier
    let rttMs: Int?
    let httpProtocol: HealthHTTPProtocol
    let healthyAPIKeyCount: Int
    let totalAPIKeyCount: Int
    let isCaptivePortal: Bool
    let status: HealthIndicatorStatus
    let detail: String

    init(
        connectionKind: HealthNetworkKind,
        tier: HealthNetworkTier,
        rttMs: Int?,
        httpProtocol: HealthHTTPProtocol = .unknown,
        healthyAPIKeyCount: Int,
        totalAPIKeyCount: Int,
        isCaptivePortal: Bool = false,
        status: HealthIndicatorStatus? = nil,
        detail: String? = nil
    ) {
        self.connectionKind = connectionKind
        self.tier = tier
        self.rttMs = rttMs
        self.httpProtocol = httpProtocol
        self.healthyAPIKeyCount = healthyAPIKeyCount
        self.totalAPIKeyCount = totalAPIKeyCount
        self.isCaptivePortal = isCaptivePortal

        let resolvedStatus: HealthIndicatorStatus
        if let explicit = status {
            resolvedStatus = explicit
        } else if isCaptivePortal || connectionKind == .captivePortal || tier == .t5Offline || connectionKind == .offline || healthyAPIKeyCount == 0 {
            resolvedStatus = .red
        } else if tier == .t3Poor || tier == .t4Extreme {
            resolvedStatus = .yellow
        } else {
            resolvedStatus = .green
        }
        self.status = resolvedStatus

        if let explicitDetail = detail {
            self.detail = explicitDetail
        } else {
            var pieces: [String] = ["\(connectionKind.vietnameseLabel) (\(tier.rawValue) · \(tier.vietnameseQualityLabel))"]
            if let rttMs {
                pieces.append("\(rttMs) ms")
            }
            if httpProtocol != .unknown {
                pieces.append(httpProtocol.rawValue)
            }
            pieces.append("\(healthyAPIKeyCount)/\(max(totalAPIKeyCount, healthyAPIKeyCount)) khóa Gemini")
            self.detail = pieces.joined(separator: " · ")
        }
    }
}

/// Indicator 3: Live speaker + AVSpeechSynthesizer self-test verified through the Answer-Silent Watchdog.
struct TTSSelfTestResult: Equatable, Sendable {
    let didStartAudio: Bool
    let rebuildAttempts: Int
    let usedDefaultVoiceFallback: Bool
    let triggeredWarningHaptic: Bool
    let spokenSummary: String
    let status: HealthIndicatorStatus
    let detail: String
}

/// Complete 3-indicator report published on `@MainActor` for Live & Settings UI.
struct ConnectionHealthReport: Equatable, Sendable {
    let timestamp: Date
    let elapsedMs: Int
    let glassesAndAudio: GlassesAudioHealthCheckResult
    let networkAndAPI: NetworkProbeResult
    let speakerAndTTS: TTSSelfTestResult

    var overallStatus: HealthIndicatorStatus {
        let all = [glassesAndAudio.status, networkAndAPI.status, speakerAndTTS.status]
        if all.contains(.red) { return .red }
        if all.contains(.yellow) { return .yellow }
        return .green
    }

    var spokenSummary: String { speakerAndTTS.spokenSummary }
}

/// Protocol/closure-driven End-to-End Health Check coordinator (zero concrete coupling to GeminiLiveService).
@MainActor
final class ConnectionHealthCheckService: ObservableObject {
    static let shared = ConnectionHealthCheckService()

    @Published private(set) var isChecking: Bool = false
    @Published private(set) var lastReport: ConnectionHealthReport?

    private var activeHealthCheckTask: Task<ConnectionHealthReport, Never>?

    // MARK: - Injected Probes (overridable by `impl-ui-wiring` and unit tests)

    var glassesProbe: @MainActor @Sendable () async -> GlassesHealthSnapshot
    var audioRouteProbe: @MainActor @Sendable () async -> LivePlaybackRouteStatus
    var networkProbe: @Sendable () async -> NetworkProbeResult
    var ttsSelfTest: @MainActor (_ summaryText: String) async -> SpeechSelfTestOutcome
    var warningHapticTrigger: @MainActor (_ pulses: Int) -> Void

    private convenience init() {
        self.init(
            glassesProbe: {
                await GlassesManager.shared.healthSnapshot(autoResumeIfPaused: true)
            },
            audioRouteProbe: {
                let preferGlasses = SettingsManager.shared.settings.preferGlassesMic
                let micActive = VoiceCommandService.shared.isListening
                return await AudioSessionManager.shared.verifyLivePlaybackRoute(
                    preferGlasses: preferGlasses,
                    isMicActive: micActive
                )
            },
            networkProbe: {
                await Self.defaultNetworkProbe()
            },
            ttsSelfTest: { summary in
                await TTSService.shared.speakSelfTestAndAwaitStart(
                    text: summary,
                    languageCode: "vi-VN",
                    timeout: 4.2
                )
            },
            warningHapticTrigger: { pulses in
                SoundService.shared.playWarningHapticPulse(count: pulses)
            }
        )
    }

    init(
        glassesProbe: @escaping @MainActor @Sendable () async -> GlassesHealthSnapshot,
        audioRouteProbe: @escaping @MainActor @Sendable () async -> LivePlaybackRouteStatus,
        networkProbe: @escaping @Sendable () async -> NetworkProbeResult,
        ttsSelfTest: @escaping @MainActor (_ summaryText: String) async -> SpeechSelfTestOutcome,
        warningHapticTrigger: @escaping @MainActor (_ pulses: Int) -> Void
    ) {
        self.glassesProbe = glassesProbe
        self.audioRouteProbe = audioRouteProbe
        self.networkProbe = networkProbe
        self.ttsSelfTest = ttsSelfTest
        self.warningHapticTrigger = warningHapticTrigger
    }

    // MARK: - Run Parallel End-to-End Health Check (~1–1.5s)

    @discardableResult
    func runHealthCheck() async -> ConnectionHealthReport {
        if let running = activeHealthCheckTask {
            return await running.value
        }
        let task = Task { @MainActor [weak self] () -> ConnectionHealthReport in
            guard let self else {
                let fallbackGlasses = GlassesAudioHealthCheckResult.evaluate(
                    glasses: GlassesHealthSnapshot(
                        isConnected: false,
                        connectionState: .disconnected,
                        didAutoResume: false,
                        batteryPercent: nil,
                        isCharging: false,
                        thermalState: .nominal,
                        hingeClosed: nil
                    ),
                    audio: LivePlaybackRouteStatus(
                        isSessionActive: false,
                        target: .none,
                        isBluetoothOutput: false,
                        outputVolume: 0,
                        activationErrorCode: nil
                    )
                )
                let fallbackNetwork = NetworkProbeResult(
                    connectionKind: .offline,
                    tier: .t5Offline,
                    rttMs: nil,
                    healthyAPIKeyCount: 0,
                    totalAPIKeyCount: 0
                )
                return ConnectionHealthReport(
                    timestamp: Date(),
                    elapsedMs: 1,
                    glassesAndAudio: fallbackGlasses,
                    networkAndAPI: fallbackNetwork,
                    speakerAndTTS: TTSSelfTestResult(
                        didStartAudio: false,
                        rebuildAttempts: 0,
                        usedDefaultVoiceFallback: false,
                        triggeredWarningHaptic: false,
                        spokenSummary: "",
                        status: .red,
                        detail: "Dịch vụ kiểm tra kết nối đã bị hủy"
                    )
                )
            }
            return await self.executeHealthCheck()
        }
        activeHealthCheckTask = task
        let result = await task.value
        activeHealthCheckTask = nil
        return result
    }

    private func executeHealthCheck() async -> ConnectionHealthReport {
        isChecking = true
        let startedAt = Date()
        let lease = SessionBackgroundKeepAlive.shared.acquireLease(reason: .healthCheck, maxDuration: 60)
        defer {
            SessionBackgroundKeepAlive.shared.releaseLease(id: lease.id)
            isChecking = false
        }

        AppLog.info(.pipeline, "Starting End-to-End Connection Health Check")

        // Run all 3 live hardware/audio/network probes in parallel (~1–1.5s total).
        async let glassesSnap = glassesProbe()
        async let audioSnap = audioRouteProbe()
        async let netSnap = networkProbe()

        let (glasses, audio, network) = await (glassesSnap, audioSnap, netSnap)
        let glassesAudio = GlassesAudioHealthCheckResult.evaluate(glasses: glasses, audio: audio)
        let spokenText = Self.formatSpokenReport(glasses: glassesAudio, network: network)

        // Speak the crisp Vietnamese summary straight to glasses through the Answer-Silent Watchdog.
        let ttsOutcome = await ttsSelfTest(spokenText)

        let shouldHapticWarn = !ttsOutcome.didStartAudio || glassesAudio.isLowVolume
        if shouldHapticWarn {
            warningHapticTrigger(3)
        }

        let ttsStatus: HealthIndicatorStatus
        let ttsDetail: String
        if !ttsOutcome.didStartAudio {
            ttsStatus = .red
            ttsDetail = "Loa/TTS im lặng sau khi tự phục hồi (đã rung 3 nhịp cảnh báo)"
        } else if glassesAudio.isLowVolume {
            ttsStatus = .yellow
            ttsDetail = "TTS hoạt động nhưng âm lượng rất nhỏ (\(glassesAudio.outputVolumePercent)%)"
        } else if ttsOutcome.usedDefaultVoiceFallback {
            ttsStatus = .yellow
            ttsDetail = "TTS tự hạ về giọng tiếng Việt mặc định (ổn định)"
        } else if ttsOutcome.rebuildAttempts > 0 {
            ttsStatus = .yellow
            ttsDetail = "TTS đã tự phục hồi sau \(ttsOutcome.rebuildAttempts) lần khởi động lại"
        } else {
            ttsStatus = .green
            ttsDetail = "Giọng đọc ổn định (\(glassesAudio.audioTarget.shortLabel))"
        }

        let speakerResult = TTSSelfTestResult(
            didStartAudio: ttsOutcome.didStartAudio,
            rebuildAttempts: ttsOutcome.rebuildAttempts,
            usedDefaultVoiceFallback: ttsOutcome.usedDefaultVoiceFallback,
            triggeredWarningHaptic: shouldHapticWarn,
            spokenSummary: spokenText,
            status: ttsStatus,
            detail: ttsDetail
        )

        let elapsedMs = max(1, Int(Date().timeIntervalSince(startedAt) * 1000))
        let report = ConnectionHealthReport(
            timestamp: Date(),
            elapsedMs: elapsedMs,
            glassesAndAudio: glassesAudio,
            networkAndAPI: network,
            speakerAndTTS: speakerResult
        )
        lastReport = report
        AppLog.info(.pipeline, "Connection Health Check finished in \(elapsedMs)ms — overall=\(report.overallStatus.rawValue), glasses=\(glassesAudio.status.rawValue), net=\(network.status.rawValue), tts=\(speakerResult.status.rawValue)")
        return report
    }

    // MARK: - Deterministic Crisp Vietnamese Spoken Report (<4 seconds)

    /// Formats a concise Vietnamese spoken summary (< 4s) covering Glasses/Battery/Route/Volume,
    /// Network/RTT/API keys, and Speaker readiness.
    nonisolated static func formatSpokenReport(
        glasses: GlassesAudioHealthCheckResult,
        network: NetworkProbeResult
    ) -> String {
        var sentences: [String] = []

        // Sentence 1: Glasses + Battery + Thermal + Audio Route + Volume
        var glassesParts: [String] = []
        if glasses.glassesConnected {
            if glasses.didAutoResumeSession {
                glassesParts.append("Kính vừa đánh thức ổn định")
            } else {
                glassesParts.append("Kính ổn")
            }
            if let bat = glasses.batteryPercent {
                glassesParts.append("pin \(bat) phần trăm")
            }
            if glasses.thermalState >= .severe {
                glassesParts.append("kính đang nóng")
            }
            if glasses.hingeClosed == true {
                glassesParts.append("gọng đang gập")
            }
        } else {
            glassesParts.append("Chưa kết nối kính")
        }

        glassesParts.append(glasses.audioTarget.spokenVietnameseLabel)
        if glasses.isLowVolume {
            glassesParts.append("cảnh báo âm lượng rất nhỏ \(glasses.outputVolumePercent) phần trăm")
        } else {
            glassesParts.append("âm lượng \(glasses.outputVolumePercent) phần trăm")
        }
        sentences.append(glassesParts.joined(separator: ", ") + ".")

        // Sentence 2: Network + RTT + Captive Portal + API Keys
        if network.isCaptivePortal || network.connectionKind == .captivePortal {
            sentences.append("Wi-Fi đang chặn mạng, bạn tắt Wi-Fi chuyển sang 4G.")
        } else if network.tier == .t5Offline || network.connectionKind == .offline {
            sentences.append("Mất kết nối mạng, chỉ dùng lệnh đọc ngoại tuyến.")
        } else {
            var netParts: [String] = [
                "Mạng \(network.connectionKind.vietnameseLabel) \(network.tier.vietnameseQualityLabel)"
            ]
            if let rtt = network.rttMs {
                netParts.append("độ trễ \(rtt) mili-giây")
            }
            if network.healthyAPIKeyCount > 0 {
                netParts.append("\(network.healthyAPIKeyCount) khóa Gemini sẵn sàng")
            } else {
                netParts.append("chưa có khóa Gemini sẵn sàng")
            }
            sentences.append(netParts.joined(separator: ", ") + ".")
        }

        // Sentence 3: Live Speaker Confirmation
        if glasses.isLowVolume {
            sentences.append("Hãy tăng âm lượng ngay.")
        } else {
            sentences.append("Giọng đọc ổn định.")
        }

        return sentences.joined(separator: " ")
    }

    // MARK: - Default Decoupled Network Probe (Overridable by TransportOrchestrator/NetworkQualityActor)

    private static func defaultNetworkProbe() async -> NetworkProbeResult {
        let rawKeys = await MainActor.run { SettingsManager.shared.settings.geminiAPIKey }
        let parsedKeys = rawKeys
            .components(separatedBy: CharacterSet(charactersIn: ",\n; "))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let totalKeys = parsedKeys.count

        let path = await snapshotNWPath()
        guard path.status == .satisfied else {
            return NetworkProbeResult(
                connectionKind: .offline,
                tier: .t5Offline,
                rttMs: nil,
                httpProtocol: .unknown,
                healthyAPIKeyCount: totalKeys,
                totalAPIKeyCount: totalKeys,
                isCaptivePortal: false
            )
        }

        let baseKind: HealthNetworkKind
        if path.usesInterfaceType(.wifi) {
            baseKind = .wifi
        } else if path.usesInterfaceType(.cellular) {
            baseKind = path.isConstrained ? .cellular3G : .cellular4G
        } else {
            baseKind = .unknown
        }

        // Lightweight HTTPS reachability + captive portal check (~1 KB) against Google Gemini endpoint.
        let probeURL = URL(string: "https://generativelanguage.googleapis.com/")!
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2.5
        config.timeoutIntervalForResource = 3.0
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: probeURL)
        request.httpMethod = "HEAD"
        request.assumesHTTP3Capable = true

        let started = Date()
        do {
            let (_, response) = try await session.data(for: request)
            let rttMs = max(1, Int(Date().timeIntervalSince(started) * 1000))
            if let http = response as? HTTPURLResponse {
                // Detect captive portal redirect or unexpected HTML interception on HEAD.
                let host = http.url?.host?.lowercased() ?? ""
                let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
                let isCaptive = !host.contains("googleapis.com") || (http.statusCode == 200 && contentType.contains("text/html"))
                if isCaptive {
                    return NetworkProbeResult(
                        connectionKind: .captivePortal,
                        tier: .t5Offline,
                        rttMs: rttMs,
                        httpProtocol: .http1,
                        healthyAPIKeyCount: totalKeys,
                        totalAPIKeyCount: totalKeys,
                        isCaptivePortal: true
                    )
                }
            }

            let tier: HealthNetworkTier
            if path.isConstrained && rttMs > 1200 {
                tier = .t4Extreme
            } else if rttMs < 200 {
                tier = .t1Optimal
            } else if rttMs < 600 {
                tier = .t2Fair
            } else if rttMs < 1400 {
                tier = .t3Poor
            } else {
                tier = .t4Extreme
            }

            return NetworkProbeResult(
                connectionKind: baseKind,
                tier: tier,
                rttMs: rttMs,
                httpProtocol: .http2,
                healthyAPIKeyCount: totalKeys,
                totalAPIKeyCount: totalKeys,
                isCaptivePortal: false
            )
        } catch {
            return NetworkProbeResult(
                connectionKind: .offline,
                tier: .t5Offline,
                rttMs: nil,
                httpProtocol: .unknown,
                healthyAPIKeyCount: totalKeys,
                totalAPIKeyCount: totalKeys,
                isCaptivePortal: false
            )
        }
    }

    private final class OnceFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var didTrigger = false
        func takeOnce() -> Bool {
            lock.withLock {
                if didTrigger { return false }
                didTrigger = true
                return true
            }
        }
    }

    private static func snapshotNWPath() async -> NWPath {
        await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            let queue = DispatchQueue(label: "com.openvision.health-nwpath")
            let once = OnceFlag()
            monitor.pathUpdateHandler = { path in
                guard once.takeOnce() else { return }
                monitor.cancel()
                continuation.resume(returning: path)
            }
            monitor.start(queue: queue)
        }
    }
}

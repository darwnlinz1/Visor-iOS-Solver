// OpenVision - AudioSessionManager.swift
// 3-State Audio Routing (idleKeepAliveA2DP 0% ducking -> speakingA2DP -> handsFreeDuplexHFP),
// live AVAudioSession route + volume verification (Zero-Silent-Answer Root Cause #1),
// immediate interruption `.began` pause (A-04), and `mediaServicesWereReset` recovery.
// Preserves all Lesson 2 invariants (`configureForGlasses` options + no `setPreferredInput` in route change).

import AVFoundation
import Foundation

private let audioSessionQueue = DispatchQueue(label: "com.openvision.audio-session", qos: .userInitiated)

/// 3-State audio routing state machine (v4.0 A-01):
/// - `idleKeepAliveA2DP`: `.playback` / `.default` / `[.mixWithOthers]` — 0% ducking (Spotify/Apple Music at 100%).
/// - `speakingA2DP`: `.playback` / `.spokenAudio` / `[.mixWithOthers, .duckOthers]` — reverts 400ms after speech ends.
/// - `handsFreeDuplexHFP`: `.playAndRecord` / `.default` / Lesson 2 Bluetooth HFP + A2DP options.
enum AudioRoutingState: String, Equatable, Sendable {
    case inactive
    case idleKeepAliveA2DP
    case speakingA2DP
    case handsFreeDuplexHFP
}

/// Classified active audio output port for delivery verification and Live UI diagnostics.
enum AudioDeliveryTarget: Equatable, Sendable {
    case glassesBluetooth(portName: String, isA2DP: Bool)
    case otherBluetooth(portName: String, isA2DP: Bool)
    case phoneSpeaker
    case phoneEarpiece
    case wiredHeadphones(portName: String)
    case unknown(portName: String)
    case none

    var isGlasses: Bool {
        if case .glassesBluetooth = self { return true }
        return false
    }

    var isBluetooth: Bool {
        switch self {
        case .glassesBluetooth, .otherBluetooth: return true
        default: return false
        }
    }

    var shortLabel: String {
        switch self {
        case .glassesBluetooth(_, let isA2DP): return isA2DP ? "Kính (A2DP)" : "Kính (HFP)"
        case .otherBluetooth(let name, _): return name
        case .phoneSpeaker: return "Loa iPhone"
        case .phoneEarpiece: return "Loa trong"
        case .wiredHeadphones(let name): return name
        case .unknown(let name): return name
        case .none: return "Không có loa"
        }
    }

    var spokenVietnameseLabel: String {
        switch self {
        case .glassesBluetooth(_, let isA2DP): return isA2DP ? "loa kính A2DP" : "loa kính HFP"
        case .otherBluetooth(_, let isA2DP): return isA2DP ? "tai nghe Bluetooth A2DP" : "tai nghe Bluetooth HFP"
        case .phoneSpeaker: return "loa iPhone"
        case .phoneEarpiece: return "loa trong iPhone"
        case .wiredHeadphones: return "tai nghe có dây"
        case .unknown: return "thiết bị âm thanh ngoài"
        case .none: return "chưa có đường ra âm thanh"
        }
    }
}

/// Snapshot of a route verification attempt immediately before speaking.
struct AudioRouteVerification: Equatable, Sendable {
    let target: AudioDeliveryTarget
    let isGlassesOrBluetoothOutput: Bool
    let activationErrorCode: Int?
    let attemptsUsed: Int

    /// True when audio failed specifically because iOS blocked activating audio from background (561015905 / '!pla').
    var wasBlockedInBackground: Bool {
        activationErrorCode == AVAudioSession.ErrorCode.cannotStartPlaying.rawValue
    }
}

/// Live physical route + output volume verification result (Zero-Silent-Answer Root Cause #1).
struct LivePlaybackRouteStatus: Equatable, Sendable {
    let target: AudioDeliveryTarget
    let outputVolume: Float
    let isLowVolume: Bool
    let isSessionActive: Bool
    let activationErrorCode: Int?
    let isBluetoothOutput: Bool
    let routeDescription: String

    var outputVolumePercent: Int {
        Int((min(max(outputVolume, 0), 1) * 100).rounded())
    }
}

/// Pure, unit-testable classifier for AVAudioSession output ports.
enum AudioRouteClassifier {
    struct PortInfo: Equatable, Sendable {
        let portName: String
        let portType: AVAudioSession.Port
    }

    static func isMetaGlassesPortName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.contains("ray-ban")
            || lower.contains("rayban")
            || lower.contains("meta")
            || lower.contains("rb meta")
            || lower.contains("oakley")
    }

    static func classify(outputs: [PortInfo]) -> AudioDeliveryTarget {
        guard !outputs.isEmpty else { return .none }

        // Priority 1: explicitly named Ray-Ban / Meta glasses over Bluetooth
        if let glasses = outputs.first(where: {
            ($0.portType == .bluetoothA2DP || $0.portType == .bluetoothHFP || $0.portType == .bluetoothLE)
                && isMetaGlassesPortName($0.portName)
        }) {
            return .glassesBluetooth(portName: glasses.portName, isA2DP: glasses.portType == .bluetoothA2DP)
        }

        // Priority 2: any Bluetooth output (some glasses firmware reports custom Bluetooth device names)
        if let bt = outputs.first(where: {
            $0.portType == .bluetoothA2DP || $0.portType == .bluetoothHFP || $0.portType == .bluetoothLE
        }) {
            return .otherBluetooth(portName: bt.portName, isA2DP: bt.portType == .bluetoothA2DP)
        }

        let first = outputs[0]
        switch first.portType {
        case .builtInSpeaker:
            return .phoneSpeaker
        case .builtInReceiver:
            return .phoneEarpiece
        case .headphones, .headsetMic, .usbAudio:
            return .wiredHeadphones(portName: first.portName)
        default:
            return .unknown(portName: first.portName)
        }
    }
}

@MainActor
final class AudioSessionManager {
    // MARK: - Singleton

    static let shared = AudioSessionManager()

    // MARK: - Properties

    private nonisolated var audioSession: AVAudioSession { AVAudioSession.sharedInstance() }

    private(set) var currentMode: AudioMode = .inactive
    private(set) var routingState: AudioRoutingState = .inactive
    private(set) var lastActivationErrorCode: Int? = nil

    enum AudioMode {
        case inactive
        case playbackOnly
        case voiceChat
        case videoChat
        case measurement
    }

    /// Invoked (debounced) when Bluetooth / audio hardware connects or disconnects.
    var onRouteChange: (() -> Void)?

    /// Invoked when `mediaserverd` resets — TTSService and VoiceCommandService MUST rebuild audio objects.
    var onMediaServicesReset: (() -> Void)?

    /// Invoked immediately when an OS audio interruption (incoming call, Siri, alarm) BEGINS (`A-04`).
    var onInterruptionBegan: (() -> Void)?

    /// Invoked when an OS audio interruption (call, alarm, Siri) ends.
    var onInterruptionEnded: ((_ shouldResume: Bool) -> Void)?

    private var routeChangeWorkItem: DispatchWorkItem?
    private var idleRevertTask: Task<Void, Never>?
    private var lastInputPortUID: String?

    // MARK: - Initialization

    private init() {
        lastInputPortUID = audioSession.currentRoute.inputs.first?.uid
        setupRouteChangeObserver()
        setupInterruptionObserver()
        setupMediaServicesResetObserver()
    }

    private func setupMediaServicesResetObserver() {
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                AppLog.error(.audio, "AVAudioSession mediaServicesWereReset — invalidating mode and triggering full audio rebuild")
                self.idleRevertTask?.cancel()
                self.idleRevertTask = nil
                self.currentMode = .inactive
                self.routingState = .inactive
                self.lastActivationErrorCode = nil
                SessionBackgroundKeepAlive.shared.recoverAfterAudioReset()
                self.onMediaServicesReset?()
            }
        }
    }

    private func setupInterruptionObserver() {
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                self?.handleAudioInterruption(notification)
            }
        }
    }

    private func handleAudioInterruption(_ notification: Notification) {
        guard let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else {
            return
        }
        switch type {
        case .began:
            // A-04: Pause TTS and voice listening IMMEDIATELY on incoming call / Siri / alarm.
            AppLog.warning(.audio, "Audio session interrupted (.began) — pausing TTS and voice capture immediately")
            idleRevertTask?.cancel()
            idleRevertTask = nil
            currentMode = .inactive
            routingState = .inactive
            if TTSService.shared.isSpeaking && !TTSService.shared.isPaused {
                TTSService.shared.pause()
            }
            VoiceCommandService.shared.pauseForAudioInterruption()
            onInterruptionBegan?()

        case .ended:
            let optionsValue = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
            let shouldResume = options.contains(.shouldResume)
            AppLog.info(.audio, "Audio session interruption ended (shouldResume=\(shouldResume))")
            routeChangeWorkItem?.cancel()
            let workItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.currentMode = .inactive
                self.routingState = .inactive
                SessionBackgroundKeepAlive.shared.recoverAfterAudioReset()
                self.onInterruptionEnded?(shouldResume)
                self.onRouteChange?()
            }
            routeChangeWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: workItem)
        @unknown default:
            break
        }
    }

    private func setupRouteChangeObserver() {
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                self?.handleAudioRouteChange(notification)
            }
        }
    }

    private func handleAudioRouteChange(_ notification: Notification) {
        guard let reasonValue = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else {
            return
        }
        AppLog.debug(.audio, "Route changed: reason=\(reason.rawValue), target=\(currentDeliveryTarget.shortLabel), route: \(currentRouteDescription)")

        switch reason {
        case .newDeviceAvailable, .oldDeviceUnavailable:
            // Lesson 2: IGNORE .categoryChange / .routeConfigurationChange and NEVER call setPreferredInput here.
            routeChangeWorkItem?.cancel()
            let workItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.lastInputPortUID = self.audioSession.currentRoute.inputs.first?.uid
                AppLog.info(.audio, "Debounced route change (reason=\(reason.rawValue)), target=\(self.currentDeliveryTarget.shortLabel), route: \(self.currentRouteDescription)")
                self.onRouteChange?()
            }
            routeChangeWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: workItem)
        case .override, .noSuitableRouteForCategory, .wakeFromSleep:
            // Mark cached mode stale so the next live route verification re-activates hardware.
            if currentMode == .playbackOnly {
                currentMode = .inactive
                routingState = .inactive
            }
        default:
            break
        }
    }

    // MARK: - 3-State A2DP Lifecycle (A-01: 0% Ducking While Idle)

    /// Configures zero-ducking `.playback` / `.default` / `[.mixWithOthers]` before background keepalive starts,
    /// leaving active speech or HFP voice sessions untouched.
    @discardableResult
    func configureIdleKeepAliveA2DPIfNeeded() -> Bool {
        if routingState == .speakingA2DP || routingState == .handsFreeDuplexHFP {
            return true
        }
        do {
            try configureForIdleKeepAliveA2DP()
            currentMode = .playbackOnly
            routingState = .idleKeepAliveA2DP
            lastActivationErrorCode = nil
            return true
        } catch {
            let ns = error as NSError
            lastActivationErrorCode = ns.code
            AppLog.error(.audio, "configureForIdleKeepAliveA2DP failed (code=\(ns.code)): \(ns.localizedDescription)")
            return false
        }
    }

    /// Cancels any pending transition back to idle A2DP when new speech begins.
    func cancelPendingIdleRevert() {
        idleRevertTask?.cancel()
        idleRevertTask = nil
    }

    /// Reverts from `speakingA2DP` (ducking) to `idleKeepAliveA2DP` (0% ducking) or `.inactive`
    /// 400ms after speech ends so Spotify / Apple Music smoothly return to 100% volume.
    func scheduleRevertToIdleA2DP(after delay: TimeInterval = 0.4) {
        idleRevertTask?.cancel()
        let nanos = UInt64(max(0.05, delay) * 1_000_000_000)
        idleRevertTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled, let self else { return }
            self.idleRevertTask = nil

            guard !TTSService.shared.isSpeaking, !VoiceCommandService.shared.isListening else { return }
            guard self.routingState != .handsFreeDuplexHFP else { return }

            if SessionBackgroundKeepAlive.shared.isRunning {
                guard self.routingState != .idleKeepAliveA2DP else { return }
                let errCode: Int? = await withCheckedContinuation { continuation in
                    audioSessionQueue.async { [self] in
                        do {
                            try self.configureForIdleKeepAliveA2DP()
                            continuation.resume(returning: nil)
                        } catch {
                            let ns = error as NSError
                            AppLog.warning(.audio, "Revert to idleKeepAliveA2DP failed (code=\(ns.code)): \(ns.localizedDescription)")
                            continuation.resume(returning: ns.code)
                        }
                    }
                }
                if errCode == nil {
                    self.currentMode = .playbackOnly
                    self.routingState = .idleKeepAliveA2DP
                    AppLog.info(.audio, "Reverted audio to idleKeepAliveA2DP (0% ducking — background music at 100%)")
                }
            } else {
                await self.deactivateSessionAsync()
            }
        }
    }

    // MARK: - Configuration

    func configure(for mode: AudioMode) throws {
        guard mode != currentMode else { return }
        switch mode {
        case .inactive: try deactivate()
        case .playbackOnly: try configureForPlaybackOnly()
        case .voiceChat: try configureVoiceChat()
        case .videoChat: try configureVideoChat()
        case .measurement: try configureMeasurement()
        }
        currentMode = mode
        switch mode {
        case .inactive: routingState = .inactive
        case .playbackOnly: routingState = .speakingA2DP
        case .voiceChat, .videoChat, .measurement: routingState = .handsFreeDuplexHFP
        }
        AppLog.info(.audio, "Configured for \(mode)")
    }

    func deactivate() throws {
        idleRevertTask?.cancel()
        idleRevertTask = nil
        try audioSession.setActive(false, options: .notifyOthersOnDeactivation)
        currentMode = .inactive
        routingState = .inactive
    }

    private func configureVoiceChat() throws {
        try audioSession.setCategory(
            .playAndRecord,
            mode: .voiceChat,
            options: [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP, .mixWithOthers, .duckOthers]
        )
        try audioSession.setActive(true)
    }

    private func configureVideoChat() throws {
        try audioSession.setCategory(
            .playAndRecord,
            mode: .videoChat,
            options: [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP, .mixWithOthers]
        )
        try audioSession.setActive(true)
    }

    private func configureMeasurement() throws {
        try audioSession.setCategory(
            .playAndRecord,
            mode: .measurement,
            options: [.defaultToSpeaker, .allowBluetoothHFP, .duckOthers]
        )
        try audioSession.setActive(true)
    }

    // MARK: - Live Route & Volume Verification (Zero-Silent-Answer Root Cause #1)

    /// Always actively verifies and activates `AVAudioSession` on real hardware (never trusting stale cached state),
    /// returning the live `currentRoute` classification AND live `outputVolume`.
    func verifyLivePlaybackRoute(
        preferGlasses: Bool = true,
        isMicActive: Bool = false
    ) async -> LivePlaybackRouteStatus {
        cancelPendingIdleRevert()
        let errCode = await activateOutputSessionOffMain(
            preferGlasses: preferGlasses,
            isMicActive: isMicActive,
            forceReconfigure: true
        )
        lastActivationErrorCode = errCode

        let target = currentDeliveryTarget
        let volume = audioSession.outputVolume
        return LivePlaybackRouteStatus(
            target: target,
            outputVolume: volume,
            isLowVolume: volume < 0.05,
            isSessionActive: errCode == nil,
            activationErrorCode: errCode,
            isBluetoothOutput: target.isBluetooth,
            routeDescription: currentRouteDescription
        )
    }

    // MARK: - AudioRouteGuardian (Real Output Verification Before Speaking — PLAN.md §14.2 Pillar 2)

    /// Verifies the REAL `AVAudioSession.currentRoute.outputs` right before speech starts (never trusting
    /// cached Swift state alone). Always actively calls `setActive(true)` so iOS cannot silently block
    /// TTS after long network waits or phone-speaker playback.
    func verifyAndPrepareOutputBeforeSpeaking(
        preferGlasses: Bool,
        isMicActive: Bool,
        expectBluetoothGlasses: Bool,
        retryDelaysMs: [UInt64] = [250, 600, 1200],
        onRetryAttempt: ((Int) -> Void)? = nil
    ) async -> AudioRouteVerification {
        cancelPendingIdleRevert()
        var lastErrorCode: Int? = nil
        let totalAttempts = 1 + (expectBluetoothGlasses ? retryDelaysMs.count : 0)

        for attempt in 1...totalAttempts {
            if attempt > 1 {
                onRetryAttempt?(attempt - 1)
                let delayMs = retryDelaysMs[attempt - 2]
                AppLog.warning(.audio, "AudioRouteGuardian retry #\(attempt - 1) in \(delayMs)ms (current output: \(currentDeliveryTarget.shortLabel))")
                try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
            }

            let errCode = await activateOutputSessionOffMain(
                preferGlasses: preferGlasses,
                isMicActive: isMicActive,
                forceReconfigure: attempt > 1
            )
            lastErrorCode = errCode
            lastActivationErrorCode = errCode

            let target = currentDeliveryTarget
            if target.isBluetooth {
                if attempt > 1 {
                    AppLog.info(.audio, "AudioRouteGuardian restored Bluetooth speaker on attempt #\(attempt): \(target.shortLabel)")
                }
                return AudioRouteVerification(
                    target: target,
                    isGlassesOrBluetoothOutput: true,
                    activationErrorCode: errCode,
                    attemptsUsed: attempt
                )
            }

            if !expectBluetoothGlasses {
                return AudioRouteVerification(
                    target: target,
                    isGlassesOrBluetoothOutput: false,
                    activationErrorCode: errCode,
                    attemptsUsed: attempt
                )
            }
        }

        let finalTarget = currentDeliveryTarget
        AppLog.warning(.audio, "AudioRouteGuardian exhausted \(totalAttempts) attempts — output=\(finalTarget.shortLabel), errCode=\(String(describing: lastErrorCode))")
        return AudioRouteVerification(
            target: finalTarget,
            isGlassesOrBluetoothOutput: finalTarget.isBluetooth,
            activationErrorCode: lastErrorCode,
            attemptsUsed: totalAttempts
        )
    }

    private func activateOutputSessionOffMain(
        preferGlasses: Bool,
        isMicActive: Bool,
        forceReconfigure: Bool
    ) async -> Int? {
        if !isMicActive {
            // Speaking A2DP stereo playback mode (actively re-asserting setActive(true) — NEVER trusting stale cache!).
            let alreadySpeakingA2DP = !forceReconfigure && routingState == .speakingA2DP
            let errorCode: Int? = await withCheckedContinuation { continuation in
                audioSessionQueue.async { [self] in
                    do {
                        if alreadySpeakingA2DP {
                            try self.audioSession.setActive(true)
                        } else {
                            try self.configureForPlaybackOnly()
                        }
                        continuation.resume(returning: nil)
                    } catch {
                        let ns = error as NSError
                        AppLog.error(.audio, "configureForPlaybackOnly failed (code=\(ns.code)): \(ns.localizedDescription)")
                        continuation.resume(returning: ns.code)
                    }
                }
            }
            if errorCode == nil {
                currentMode = .playbackOnly
                routingState = .speakingA2DP
            }
            return errorCode
        }

        // Mic is active: preserve `.playAndRecord` Lesson 2 configuration, still ensuring live activation.
        let alreadyOnGlasses = preferGlasses && isBluetoothHFPInputActive && currentDeliveryTarget.isBluetooth
        if !forceReconfigure && routingState == .handsFreeDuplexHFP && (alreadyOnGlasses || !preferGlasses) {
            let errCode: Int? = await withCheckedContinuation { continuation in
                audioSessionQueue.async { [self] in
                    do {
                        try self.audioSession.setActive(true)
                        if !self.isBluetoothHFPActive && self.audioSession.currentRoute.outputs.contains(where: { $0.portType == .builtInReceiver }) {
                            try? self.audioSession.overrideOutputAudioPort(.speaker)
                        }
                        continuation.resume(returning: nil)
                    } catch {
                        continuation.resume(returning: (error as NSError).code)
                    }
                }
            }
            return errCode
        }

        let (_, errCode) = await configurePreferredRouteDetailedAsync(preferGlasses: preferGlasses)
        return errCode
    }

    // MARK: - Async Off-Main Routing

    @discardableResult
    func configurePreferredRouteAsync(preferGlasses: Bool) async -> Bool {
        cancelPendingIdleRevert()
        let (usedGlasses, _) = await configurePreferredRouteDetailedAsync(preferGlasses: preferGlasses)
        return usedGlasses
    }

    private func configurePreferredRouteDetailedAsync(preferGlasses: Bool) async -> (Bool, Int?) {
        let result: (Bool, Int?) = await withCheckedContinuation { continuation in
            audioSessionQueue.async { [self] in
                if preferGlasses {
                    do {
                        if try self.configureForGlasses() {
                            continuation.resume(returning: (true, nil))
                            return
                        }
                    } catch {
                        let ns = error as NSError
                        AppLog.error(.audio, "configureForGlasses threw (code=\(ns.code)): \(ns.localizedDescription)")
                        continuation.resume(returning: (false, ns.code))
                        return
                    }
                }
                do {
                    try self.configureForPhone()
                    continuation.resume(returning: (false, nil))
                } catch {
                    let ns = error as NSError
                    AppLog.error(.audio, "configureForPhone threw (code=\(ns.code)): \(ns.localizedDescription)")
                    continuation.resume(returning: (false, ns.code))
                }
            }
        }
        if result.1 == nil {
            currentMode = .voiceChat
            routingState = .handsFreeDuplexHFP
            lastInputPortUID = audioSession.currentRoute.inputs.first?.uid
        }
        lastActivationErrorCode = result.1
        return result
    }

    func ensurePlaybackRouteAsync(preferGlasses: Bool, isMicActive: Bool = false) async {
        let micRunning = isMicActive || VoiceCommandService.shared.isListening
        let expectGlasses = preferGlasses && (GlassesManager.shared.connectedDevice != nil || isBluetoothAvailable)
        _ = await verifyAndPrepareOutputBeforeSpeaking(
            preferGlasses: preferGlasses,
            isMicActive: micRunning,
            expectBluetoothGlasses: expectGlasses,
            retryDelaysMs: expectGlasses ? [250, 600] : []
        )
    }

    func deactivateSessionAsync() async {
        guard currentMode != .inactive || routingState != .inactive else { return }
        // While background keepalive is holding an active lease, revert to zero-ducking idleKeepAliveA2DP
        // instead of tearing down background execution or keeping music ducked!
        if SessionBackgroundKeepAlive.shared.isRunning {
            if routingState != .idleKeepAliveA2DP {
                _ = configureIdleKeepAliveA2DPIfNeeded()
            }
            AppLog.debug(.audio, "Kept idleKeepAliveA2DP (0% ducking) active while background lease is held")
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            audioSessionQueue.async { [self] in
                try? self.audioSession.setActive(false, options: .notifyOthersOnDeactivation)
                continuation.resume()
            }
        }
        currentMode = .inactive
        routingState = .inactive
        AppLog.info(.audio, "Audio session deactivated (idle — A2DP music restored)")
    }

    /// State 1 (`idleKeepAliveA2DP`): `.playback` / `.default` / `[.mixWithOthers]` — ZERO `.duckOthers`!
    nonisolated func configureForIdleKeepAliveA2DP() throws {
        try audioSession.setCategory(
            .playback,
            mode: .default,
            options: [.mixWithOthers]
        )
        try audioSession.setActive(true)
        AppLog.info(.audio, "Configured for idleKeepAliveA2DP (0% ducking) — route: \(currentRouteDescription)")
    }

    /// State 2 (`speakingA2DP`): Pure playback route (A2DP stereo to glasses/headphones, or iPhone loud speaker)
    /// with `[.mixWithOthers, .duckOthers]` so music ducks cleanly during speech and un-ducks 400ms later.
    nonisolated func configureForPlaybackOnly() throws {
        try audioSession.setCategory(
            .playback,
            mode: .spokenAudio,
            options: [.mixWithOthers, .duckOthers]
        )
        try audioSession.setActive(true)
        AppLog.info(.audio, "Configured for speakingA2DP (A2DP / loud speaker) — route: \(currentRouteDescription)")
    }

    // MARK: - Bluetooth HFP Routing (Lesson 2 Invariants Preserved)

    @discardableResult
    nonisolated func configureForGlasses() throws -> Bool {
        try audioSession.setCategory(
            .playAndRecord,
            mode: .default,
            options: [.mixWithOthers, .allowBluetoothHFP, .allowBluetoothA2DP, .defaultToSpeaker]
        )
        try audioSession.setActive(true, options: .notifyOthersOnDeactivation)

        guard let hfpInput = findBluetoothHFPInput() else {
            AppLog.info(.audio, "No Bluetooth HFP input — glasses not connected as audio input. Inputs: \(availableInputsDescription)")
            return false
        }
        try audioSession.setPreferredInput(hfpInput)
        let uid = hfpInput.uid
        Task { @MainActor [weak self] in
            self?.lastInputPortUID = uid
            self?.currentMode = .voiceChat
            self?.routingState = .handsFreeDuplexHFP
        }
        AppLog.info(.audio, "Configured for glasses (Bluetooth HFP): \(hfpInput.portName) — route: \(currentRouteDescription)")
        return true
    }

    nonisolated var availableInputsDescription: String {
        (audioSession.availableInputs ?? []).map { "\($0.portName)[\($0.portType.rawValue)]" }.joined(separator: ", ")
    }

    nonisolated func configureForPhone() throws {
        try audioSession.setCategory(
            .playAndRecord,
            mode: .default,
            options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP]
        )
        try audioSession.setActive(true)
        try? audioSession.setPreferredInput(nil)
        let uid = audioSession.currentRoute.inputs.first?.uid
        if audioSession.currentRoute.outputs.contains(where: { $0.portType == .builtInReceiver }) {
            try? audioSession.overrideOutputAudioPort(.speaker)
        }
        Task { @MainActor [weak self] in
            self?.lastInputPortUID = uid
            self?.currentMode = .voiceChat
            self?.routingState = .handsFreeDuplexHFP
        }
        AppLog.info(.audio, "Configured for phone (built-in mic + loud speaker) — route: \(currentRouteDescription)")
    }

    private nonisolated func findBluetoothHFPInput() -> AVAudioSessionPortDescription? {
        let available = audioSession.availableInputs ?? []
        if let metaInput = available.first(where: { input in
            AudioRouteClassifier.isMetaGlassesPortName(input.portName)
        }) {
            return metaInput
        }
        return available.first(where: { input in
            input.portType == .bluetoothHFP || input.portType == .bluetoothLE
        })
    }

    // MARK: - Live Route Inspection

    nonisolated var currentDeliveryTarget: AudioDeliveryTarget {
        let ports = audioSession.currentRoute.outputs.map {
            AudioRouteClassifier.PortInfo(portName: $0.portName, portType: $0.portType)
        }
        return AudioRouteClassifier.classify(outputs: ports)
    }

    nonisolated var currentOutputVolume: Float {
        audioSession.outputVolume
    }

    nonisolated var isBluetoothHFPInputActive: Bool {
        let inputs = audioSession.currentRoute.inputs
        return inputs.contains { input in
            input.portType == .bluetoothHFP
                || input.portType == .bluetoothLE
                || AudioRouteClassifier.isMetaGlassesPortName(input.portName)
        }
    }

    nonisolated var isBluetoothHFPActive: Bool {
        if isBluetoothHFPInputActive { return true }
        return currentDeliveryTarget.isBluetooth
    }

    nonisolated var isOtherAudioPlaying: Bool {
        audioSession.isOtherAudioPlaying
    }

    nonisolated var currentRouteDescription: String {
        let inputs = audioSession.currentRoute.inputs.map { $0.portName }.joined(separator: ", ")
        let outputs = audioSession.currentRoute.outputs.map { $0.portName }.joined(separator: ", ")
        return "Input: \(inputs.isEmpty ? "none" : inputs), Output: \(outputs.isEmpty ? "none" : outputs)"
    }

    nonisolated var outputLabel: String {
        currentDeliveryTarget.shortLabel
    }

    nonisolated var inputSampleRate: Double { audioSession.sampleRate }
    nonisolated var outputSampleRate: Double { audioSession.sampleRate }

    nonisolated var isBluetoothAvailable: Bool {
        let inBT = audioSession.availableInputs?.contains { port in
            port.portType == .bluetoothHFP || port.portType == .bluetoothLE
        } ?? false
        return inBT || currentDeliveryTarget.isBluetooth
    }

    nonisolated var isUsingBuiltInMic: Bool {
        audioSession.currentRoute.inputs.contains { $0.portType == .builtInMic }
    }
}

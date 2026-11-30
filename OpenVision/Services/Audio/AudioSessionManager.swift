// OpenVision - AudioSessionManager.swift
// Manages AVAudioSession configuration, AudioRouteGuardian verification before speaking,
// interruption & mediaServicesWereReset recovery, and off-main XPC configuration.
// Preserves all Lesson 2 invariants (`configureForGlasses` options + no `setPreferredInput` in route change).

import AVFoundation
import Foundation

private let audioSessionQueue = DispatchQueue(label: "com.openvision.audio-session", qos: .userInitiated)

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

    /// Invoked when an OS audio interruption (call, alarm, Siri) ends.
    var onInterruptionEnded: ((_ shouldResume: Bool) -> Void)?

    private var routeChangeWorkItem: DispatchWorkItem?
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
                self.currentMode = .inactive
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
            AppLog.warning(.audio, "Audio session interrupted (call / Siri / alarm)")
        case .ended:
            let optionsValue = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
            let shouldResume = options.contains(.shouldResume)
            AppLog.info(.audio, "Audio session interruption ended (shouldResume=\(shouldResume))")
            routeChangeWorkItem?.cancel()
            let workItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.currentMode = .inactive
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
            // Mark cached mode stale so the next verifyAndPrepareOutputBeforeSpeaking re-verifies real hardware.
            if currentMode == .playbackOnly {
                currentMode = .inactive
            }
        default:
            break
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
        AppLog.info(.audio, "Configured for \(mode)")
    }

    func deactivate() throws {
        try audioSession.setActive(false, options: .notifyOthersOnDeactivation)
        currentMode = .inactive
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

    // MARK: - AudioRouteGuardian (Real Output Verification Before Speaking — PLAN.md §14.2 Pillar 2)

    /// Verifies the REAL `AVAudioSession.currentRoute.outputs` right before speech starts (never trusting
    /// cached Swift state alone). When `expectBluetoothGlasses` is true (glasses connected over DAT) and
    /// output drifted to iPhone speaker/earpiece after a camera capture (DAT #256/#358), retries restoring
    /// the Bluetooth audio route across `retryDelaysMs` before returning the final verified state.
    func verifyAndPrepareOutputBeforeSpeaking(
        preferGlasses: Bool,
        isMicActive: Bool,
        expectBluetoothGlasses: Bool,
        retryDelaysMs: [UInt64] = [250, 600, 1200],
        onRetryAttempt: ((Int) -> Void)? = nil
    ) async -> AudioRouteVerification {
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
            // Pure A2DP stereo playback mode (no HFP SCO contention!).
            let alreadyGood = !forceReconfigure
                && currentMode == .playbackOnly
                && currentDeliveryTarget.isBluetooth
            if alreadyGood { return nil }
            let errorCode: Int? = await withCheckedContinuation { continuation in
                audioSessionQueue.async { [self] in
                    do {
                        try self.configureForPlaybackOnly()
                        continuation.resume(returning: nil)
                    } catch {
                        let ns = error as NSError
                        AppLog.error(.audio, "configureForPlaybackOnly failed (code=\(ns.code)): \(ns.localizedDescription)")
                        continuation.resume(returning: ns.code)
                    }
                }
            }
            if errorCode == nil { currentMode = .playbackOnly }
            return errorCode
        }

        // Mic is active: preserve `.playAndRecord` Lesson 2 configuration.
        let alreadyOnGlasses = preferGlasses && isBluetoothHFPInputActive && currentDeliveryTarget.isBluetooth
        if !forceReconfigure && currentMode != .inactive && currentMode != .playbackOnly && (alreadyOnGlasses || !preferGlasses) {
            if !isBluetoothHFPActive && audioSession.currentRoute.outputs.contains(where: { $0.portType == .builtInReceiver }) {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    audioSessionQueue.async { [self] in
                        try? self.audioSession.overrideOutputAudioPort(.speaker)
                        continuation.resume()
                    }
                }
            }
            return nil
        }

        let (_, errCode) = await configurePreferredRouteDetailedAsync(preferGlasses: preferGlasses)
        return errCode
    }

    // MARK: - Async Off-Main Routing

    @discardableResult
    func configurePreferredRouteAsync(preferGlasses: Bool) async -> Bool {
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
        guard currentMode != .inactive else { return }
        // Never tear down the session while background keepalive is actively protecting a session!
        guard !SessionBackgroundKeepAlive.shared.isRunning else {
            AppLog.debug(.audio, "Skipping audio deactivation while background keepalive is active")
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            audioSessionQueue.async { [self] in
                try? self.audioSession.setActive(false, options: .notifyOthersOnDeactivation)
                continuation.resume()
            }
        }
        currentMode = .inactive
        AppLog.info(.audio, "Audio session deactivated (idle — A2DP music restored)")
    }

    /// Pure playback route (A2DP stereo to glasses/headphones, or iPhone loud speaker) with `.duckOthers`.
    nonisolated func configureForPlaybackOnly() throws {
        try audioSession.setCategory(
            .playback,
            mode: .spokenAudio,
            options: [.duckOthers]
        )
        try audioSession.setActive(true)
        AppLog.info(.audio, "Configured for playback-only (A2DP / loud speaker) — route: \(currentRouteDescription)")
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

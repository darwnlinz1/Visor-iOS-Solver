// OpenVision - SessionBackgroundKeepAlive.swift
// Reference-counted BackgroundExecutionLease + zero-ducking idle A2DP keepalive (v4.0 A-01).
//
// Guarantees:
// 1. Always configures `idleKeepAliveA2DP` (`.playback` / `.default` / `[.mixWithOthers]`, 0% `.duckOthers`)
//    BEFORE calling `player?.play()`, so Spotify/Apple Music play at 100% volume whenever the app is idle.
// 2. Reference-counted leases (`acquireLease(reason:)` / `releaseLease(id:)`) keep iOS background execution
//    alive across active turns, resumable uploads, and answer playback without leaking forever.
// 3. Automatic release guards: hinge closed > 3 minutes, idle > 15 minutes, or 90-minute hard safety cap.
// 4. Uses AVAudioPlayer (NEVER a second AVAudioEngine — Lesson 1 intact).

import AVFoundation
import Foundation

/// Reason why background audio execution is currently leased.
enum BackgroundLeaseReason: String, Hashable, Sendable {
    case activeTurn
    case uploadingResumable
    case readingAnswer
    case activeSession
    case healthCheck
    case manualKeepAlive
}

/// Reference-counted lease handle returned by `SessionBackgroundKeepAlive.acquireLease(reason:)`.
struct BackgroundExecutionLease: Identifiable, Hashable, Sendable {
    let id: UUID
    let reason: BackgroundLeaseReason
    let acquiredAt: Date

    init(id: UUID = UUID(), reason: BackgroundLeaseReason, acquiredAt: Date = Date()) {
        self.id = id
        self.reason = reason
        self.acquiredAt = acquiredAt
    }
}

@MainActor
final class SessionBackgroundKeepAlive: ObservableObject {
    static let shared = SessionBackgroundKeepAlive()

    @Published private(set) var isRunning: Bool = false
    @Published private(set) var activeLeases: [BackgroundExecutionLease] = []

    /// Default hard safety ceiling (90 minutes) so a forgotten session cannot hold background audio forever.
    nonisolated static let defaultMaxDuration: TimeInterval = 90 * 60
    /// Auto-release ceiling when the glasses hinge stays closed (3 minutes).
    var hingeClosedAutoReleaseSeconds: TimeInterval = 3 * 60
    /// Auto-release ceiling when no user/pipeline activity occurs (15 minutes).
    var idleAutoReleaseSeconds: TimeInterval = 15 * 60

    /// Injectable audio-category configurator (always configures `idleKeepAliveA2DP` BEFORE `player?.play()`).
    var prepareIdleAudioCategory: @MainActor () -> Bool

    private var player: AVAudioPlayer?
    private var safetyStopTask: Task<Void, Never>?
    private var hingeClosedStopTask: Task<Void, Never>?
    private var idleStopTask: Task<Void, Never>?
    private var isHingeClosed: Bool = false
    private let usesSystemAudioPlayer: Bool

    private convenience init() {
        self.init(
            usesSystemAudioPlayer: true,
            prepareIdleAudioCategory: {
                AudioSessionManager.shared.configureIdleKeepAliveA2DPIfNeeded()
            }
        )
    }

    /// Testable initializer allowing fast deterministic lease lifecycle verification without hardware audio.
    init(
        usesSystemAudioPlayer: Bool,
        prepareIdleAudioCategory: @escaping @MainActor () -> Bool
    ) {
        self.usesSystemAudioPlayer = usesSystemAudioPlayer
        self.prepareIdleAudioCategory = prepareIdleAudioCategory
    }

    // MARK: - Reference-Counted BackgroundExecutionLease API (v4.0)

    /// Acquires a reference-counted background execution lease and ensures zero-ducking keepalive is running.
    @discardableResult
    func acquireLease(
        reason: BackgroundLeaseReason,
        maxDuration: TimeInterval = SessionBackgroundKeepAlive.defaultMaxDuration
    ) -> BackgroundExecutionLease {
        let lease = BackgroundExecutionLease(reason: reason)
        activeLeases.append(lease)
        AppLog.debug(.audio, "BackgroundExecutionLease acquired (reason=\(reason.rawValue), count=\(activeLeases.count))")
        startInternal(maxDuration: maxDuration, checkUserSetting: reason == .manualKeepAlive)
        return lease
    }

    /// Releases a previously acquired lease by ID. Stops keepalive cleanly once the last lease is released.
    func releaseLease(id: UUID) {
        let before = activeLeases.count
        activeLeases.removeAll { $0.id == id }
        guard activeLeases.count != before else { return }
        AppLog.debug(.audio, "BackgroundExecutionLease released (remaining=\(activeLeases.count))")
        if activeLeases.isEmpty {
            stopPlayerAndTimers(reason: "all_leases_released")
        }
    }

    /// Releases all leases (or all leases matching a specific reason).
    func releaseAllLeases(reason: BackgroundLeaseReason? = nil) {
        if let reason {
            activeLeases.removeAll { $0.reason == reason }
        } else {
            activeLeases.removeAll()
        }
        if activeLeases.isEmpty {
            stopPlayerAndTimers(reason: reason.map { "released_\($0.rawValue)" } ?? "released_all")
        }
    }

    /// Updates glasses hinge state so keepalive auto-releases after `hingeClosedAutoReleaseSeconds` (3 min)
    /// when glasses are folded away.
    func notifyGlassesHingeState(isClosed: Bool) {
        isHingeClosed = isClosed
        hingeClosedStopTask?.cancel()
        hingeClosedStopTask = nil

        guard isClosed, isRunning || !activeLeases.isEmpty else { return }
        let timeout = hingeClosedAutoReleaseSeconds
        guard timeout > 0 else { return }

        AppLog.info(.audio, "Glasses hinge closed — scheduling keepalive auto-release in \(Int(timeout))s")
        hingeClosedStopTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled, let self, self.isHingeClosed else { return }
            AppLog.info(.audio, "Glasses hinge remained closed for \(Int(timeout))s — auto-releasing background leases")
            self.activeLeases.removeAll()
            self.stopPlayerAndTimers(reason: "hinge_closed_timeout")
        }
    }

    /// Refreshes the 15-minute idle auto-release timer whenever user or pipeline activity happens.
    func recordActivity() {
        guard isRunning else { return }
        armIdleTimer()
    }

    // MARK: - Legacy Compatible Start / Stop API

    /// Starts (or refreshes) the silent keepalive loop under a `.manualKeepAlive` lease. Safe to call repeatedly.
    func start(maxDuration: TimeInterval = SessionBackgroundKeepAlive.defaultMaxDuration) {
        guard SettingsManager.shared.settings.keepSessionAliveInBackground else {
            stop()
            return
        }
        if !activeLeases.contains(where: { $0.reason == .manualKeepAlive }) {
            activeLeases.append(BackgroundExecutionLease(reason: .manualKeepAlive))
        }
        startInternal(maxDuration: maxDuration, checkUserSetting: true)
    }

    func stop() {
        activeLeases.removeAll()
        stopPlayerAndTimers(reason: "explicit_stop")
    }

    /// Rebuilds and resumes the silent player after `AVAudioSession.mediaServicesWereResetNotification`
    /// or after an audio interruption ends.
    func recoverAfterAudioReset() {
        guard isRunning || !activeLeases.isEmpty else { return }
        player?.stop()
        player = nil
        startInternal(maxDuration: Self.defaultMaxDuration, checkUserSetting: false)
    }

    // MARK: - Internal Playback & Timers

    private func startInternal(maxDuration: TimeInterval, checkUserSetting: Bool) {
        if checkUserSetting && !SettingsManager.shared.settings.keepSessionAliveInBackground {
            stop()
            return
        }

        // A-01: ALWAYS configure zero-ducking audio category BEFORE starting AVAudioPlayer!
        let categoryReady = prepareIdleAudioCategory()
        if !categoryReady {
            AppLog.warning(.audio, "Idle A2DP category preparation reported an error before keepalive start")
        }

        if usesSystemAudioPlayer {
            if player == nil {
                do {
                    let p = try AVAudioPlayer(data: Self.silentWavData)
                    p.numberOfLoops = -1
                    // Tiny non-zero volume keeps iOS media daemon from optimizing away the active audio route
                    // while remaining completely inaudible on both glasses speakers and iPhone speaker.
                    p.volume = 0.0001
                    p.prepareToPlay()
                    player = p
                } catch {
                    AppLog.warning(.audio, "Background keepalive player init failed: \(error.localizedDescription)")
                    return
                }
            }
            if player?.isPlaying != true {
                let started = player?.play() ?? false
                isRunning = started
                AppLog.info(.audio, "Background audio keepalive started=\(started) (leases=\(activeLeases.count), cap=\(Int(maxDuration / 60))m, 0% ducking)")
            } else {
                isRunning = true
            }
        } else {
            isRunning = true
        }

        armSafetyTimer(maxDuration: maxDuration)
        armIdleTimer()
        if isHingeClosed && hingeClosedStopTask == nil {
            notifyGlassesHingeState(isClosed: true)
        }
    }

    private func stopPlayerAndTimers(reason: String) {
        safetyStopTask?.cancel()
        safetyStopTask = nil
        hingeClosedStopTask?.cancel()
        hingeClosedStopTask = nil
        idleStopTask?.cancel()
        idleStopTask = nil

        if let player, player.isPlaying {
            player.stop()
        }
        if isRunning {
            isRunning = false
            AppLog.info(.audio, "Background audio keepalive stopped (reason=\(reason))")
            if usesSystemAudioPlayer {
                AudioSessionManager.shared.scheduleRevertToIdleA2DP(after: 0.15)
            }
        }
    }

    private func armSafetyTimer(maxDuration: TimeInterval) {
        safetyStopTask?.cancel()
        guard maxDuration > 0 else { return }
        safetyStopTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(maxDuration * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            AppLog.info(.audio, "Background audio keepalive hit 90m hard safety limit — stopping cleanly")
            self.activeLeases.removeAll()
            self.stopPlayerAndTimers(reason: "hard_safety_cap")
        }
    }

    private func armIdleTimer() {
        idleStopTask?.cancel()
        let timeout = idleAutoReleaseSeconds
        guard timeout > 0 else { return }
        idleStopTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            // Never cut off an actively running turn or upload on idle timer alone.
            let hasCriticalWork = self.activeLeases.contains {
                $0.reason == .activeTurn || $0.reason == .uploadingResumable || $0.reason == .readingAnswer
            }
            guard !hasCriticalWork else {
                self.armIdleTimer()
                return
            }
            AppLog.info(.audio, "Background audio keepalive idle for \(Int(timeout))s — auto-releasing")
            self.activeLeases.removeAll()
            self.stopPlayerAndTimers(reason: "idle_timeout")
        }
    }

    /// 1 second of 8 kHz mono 16-bit PCM silence wrapped in a standard RIFF/WAVE header (16,044 bytes).
    private static let silentWavData: Data = {
        let sampleRate: UInt32 = 8000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let numSamples: UInt32 = sampleRate // 1.0 second
        let dataSize: UInt32 = numSamples * UInt32(channels) * UInt32(bitsPerSample / 8)
        let chunkSize: UInt32 = 36 + dataSize
        let byteRate: UInt32 = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = channels * (bitsPerSample / 8)

        var data = Data()
        data.reserveCapacity(Int(44 + dataSize))
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        appendLE(chunkSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))          // PCM subchunk size
        appendLE(UInt16(1))           // AudioFormat = PCM
        appendLE(channels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append(contentsOf: "data".utf8)
        appendLE(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }()
}

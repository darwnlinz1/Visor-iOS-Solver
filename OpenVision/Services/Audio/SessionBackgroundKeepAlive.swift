// OpenVision - SessionBackgroundKeepAlive.swift
// Keeps AVAudioSession alive with a negligible silent PCM WAV loop during an Active Session
// (PLAN.md §14.2 Pillar 2). Uses AVAudioPlayer (NEVER a second AVAudioEngine — Lesson 1 intact)
// so iOS never suspends the app after 30s in background and never rejects TTS with error 561015905.

import AVFoundation
import Foundation

@MainActor
final class SessionBackgroundKeepAlive: ObservableObject {
    static let shared = SessionBackgroundKeepAlive()

    @Published private(set) var isRunning: Bool = false

    private var player: AVAudioPlayer?
    private var safetyStopTask: Task<Void, Never>?

    /// Default safety ceiling (90 minutes) so a forgotten session cannot hold background audio forever.
    static let defaultMaxDuration: TimeInterval = 90 * 60

    private init() {}

    /// Starts (or refreshes) the silent keepalive loop. Safe to call repeatedly.
    func start(maxDuration: TimeInterval = SessionBackgroundKeepAlive.defaultMaxDuration) {
        guard SettingsManager.shared.settings.keepSessionAliveInBackground else {
            stop()
            return
        }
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
            AppLog.info(.audio, "Background audio keepalive started=\(started) (safety cap \(Int(maxDuration / 60))m)")
        } else {
            isRunning = true
        }
        armSafetyTimer(maxDuration: maxDuration)
    }

    func stop() {
        safetyStopTask?.cancel()
        safetyStopTask = nil
        if let player, player.isPlaying {
            player.stop()
        }
        if isRunning {
            isRunning = false
            AppLog.info(.audio, "Background audio keepalive stopped")
        }
    }

    /// Rebuilds and resumes the silent player after `AVAudioSession.mediaServicesWereResetNotification`
    /// or after an audio interruption ends.
    func recoverAfterAudioReset() {
        guard isRunning else { return }
        player?.stop()
        player = nil
        start()
    }

    private func armSafetyTimer(maxDuration: TimeInterval) {
        safetyStopTask?.cancel()
        guard maxDuration > 0 else { return }
        safetyStopTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(maxDuration * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            AppLog.info(.audio, "Background audio keepalive hit safety limit — stopping cleanly")
            self.stop()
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

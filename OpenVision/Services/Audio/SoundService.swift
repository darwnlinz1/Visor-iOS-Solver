// OpenVision - SoundService.swift
// Plays UI sound effects exclusively through AVAudioPlayer on the active AVAudioSession (v4.0 A-07):
// - Zero `AudioServicesPlaySystemSound` usage (eliminates phone-in-pocket speaker leaks for `thinking_loop.mp3`).
// - Automatically rebuilds AVAudioPlayer instances on `AVAudioSession.mediaServicesWereResetNotification`.
// - Provides multi-pulse warning haptics for ConnectionHealthCheckService and low-volume alerts.

import AVFoundation
import Foundation
import UIKit

/// Service for playing route-aware UI sound effects and diagnostic warning haptics.
@MainActor
final class SoundService: ObservableObject {
    // MARK: - Singleton

    static let shared = SoundService()

    // MARK: - Players

    /// Plays wake-word chime on the active audio route (glasses when connected).
    private var wakeWordPlayer: AVAudioPlayer?
    /// Plays thinking cue on the active audio route (NO `AudioServicesPlaySystemSound` pocket leak!).
    private var thinkingPlayer: AVAudioPlayer?

    // MARK: - State

    @Published var isPlayingThinkingSound: Bool = false
    private var thinkingTimer: Timer?
    private var hasSetupSounds = false
    private var mediaResetObserver: NSObjectProtocol?
    private var hapticPulseTask: Task<Void, Never>?

    // MARK: - Settings

    private var soundEnabled: Bool {
        SettingsManager.shared.settings.playActivationSound
    }

    // MARK: - Initialization

    private init() {
        mediaResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.rebuildPlayersAfterMediaReset()
            }
        }
    }

    // MARK: - Lazy Setup & Media Reset Recovery (A-07)

    private func ensureSoundsReady() {
        guard !hasSetupSounds else { return }
        hasSetupSounds = true

        let wakeURL = Bundle.main.url(forResource: "wake_activation", withExtension: "mp3")
            ?? Bundle.main.url(forResource: "wake_word_ding", withExtension: "mp3")
        if let wakeURL {
            do {
                let player = try AVAudioPlayer(contentsOf: wakeURL)
                player.prepareToPlay()
                wakeWordPlayer = player
            } catch {
                AppLog.warning(.audio, "Failed to initialize wakeWordPlayer: \(error.localizedDescription)")
            }
        }

        if let thinkingURL = Bundle.main.url(forResource: "thinking_loop", withExtension: "mp3") {
            do {
                let player = try AVAudioPlayer(contentsOf: thinkingURL)
                player.volume = 0.35
                player.prepareToPlay()
                thinkingPlayer = player
            } catch {
                AppLog.warning(.audio, "Failed to initialize thinkingPlayer: \(error.localizedDescription)")
            }
        }
    }

    /// Rebuilds all AVAudioPlayer instances after `mediaserverd` resets.
    func rebuildPlayersAfterMediaReset() {
        let wasThinking = isPlayingThinkingSound
        wakeWordPlayer?.stop()
        wakeWordPlayer = nil
        thinkingPlayer?.stop()
        thinkingPlayer = nil
        hasSetupSounds = false
        AppLog.warning(.audio, "Rebuilding SoundService AVAudioPlayers after mediaServicesWereReset")

        if wasThinking && soundEnabled {
            ensureSoundsReady()
            playThinkingSoundOnce()
        }
    }

    // MARK: - Wake Word Sound

    func playWakeWordSound() {
        guard soundEnabled else { return }
        ensureSoundsReady()

        if let player = wakeWordPlayer {
            player.currentTime = 0
            player.play()
        }
    }

    /// Plays an alert chime for timers/alarms via AVAudioPlayer on the active route (audible in silent mode).
    func playAlert() {
        ensureSoundsReady()
        if let player = wakeWordPlayer {
            player.currentTime = 0
            player.play()
        }
    }

    // MARK: - Thinking Sound (Active Route AVAudioPlayer Only)

    func startThinkingSound() {
        guard soundEnabled else { return }
        guard !isPlayingThinkingSound else { return }

        ensureSoundsReady()
        isPlayingThinkingSound = true

        playThinkingSoundOnce()

        thinkingTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.playThinkingSoundOnce()
            }
        }
    }

    func stopThinkingSound() {
        isPlayingThinkingSound = false
        thinkingTimer?.invalidate()
        thinkingTimer = nil
        thinkingPlayer?.stop()
        thinkingPlayer?.currentTime = 0
    }

    private func playThinkingSoundOnce() {
        guard isPlayingThinkingSound else { return }
        guard let player = thinkingPlayer else { return }
        player.currentTime = 0
        player.play()
    }

    // MARK: - Diagnostic Warning Haptics

    /// Triggers a distinct multi-pulse tactile alert (default 3 pulses) when audio is silent or volume is near 0%.
    func playWarningHapticPulse(count: Int = 3) {
        let pulses = max(1, min(count, 6))
        hapticPulseTask?.cancel()
        hapticPulseTask = Task { @MainActor in
            let generator = UINotificationFeedbackGenerator()
            generator.prepare()
            for index in 0..<pulses {
                guard !Task.isCancelled else { return }
                generator.notificationOccurred(.warning)
                if index + 1 < pulses {
                    try? await Task.sleep(nanoseconds: 220_000_000)
                }
            }
        }
    }
}

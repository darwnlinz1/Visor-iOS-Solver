// OpenVision - TTSService.swift
// Self-healing text-to-speech service using AVSpeechSynthesizer + VietMathSpeech
// (PLAN.md T3.3, T5.1, N4, N5, §14.2 Pillar 2 & 3).
//
// Key v3.0 guarantees:
// 1. Self-healing synthesizer: `synthesizer` is recreated (`rebuildSynthesizer`) whenever the 4.5s
//    `didStart` watchdog detects an iOS AudioQueue `-66680` / `speechd` hang OR when
//    `mediaServicesWereResetNotification` fires, and the stalled utterance is RETRIED (up to 2x).
// 2. Strict Priority Separation: status cues ("đang chụp", "đang gửi ảnh", "Agent đang phân tích")
//    run in a dedicated low-priority lane and NEVER call `stop()` on an active or starting answer.
// 3. Delivery ACK: reports whether audio actually started on Bluetooth glasses vs phone or recovered.

import AVFoundation
import Foundation
import UIKit

/// Outcome of delivering an utterance to the speech engine.
enum SpeechDeliveryResult: Equatable, Sendable {
    case idle
    case deliveredOnGlasses
    case deliveredOnPhone
    case recoveredAfterRebuild(attempts: Int)
    case failedAudioBlocked(errorCode: Int?)
    case failedStalledAfterRetries
}

/// Abstraction over `AVSpeechSynthesizer` so `ReadingEngine` can be tested deterministically.
@MainActor
protocol SpeechSynthesizing: AnyObject {
    var isSpeaking: Bool { get }
    var isPaused: Bool { get }
    var onUtteranceFinished: (() -> Void)? { get set }
    var onWordRange: ((NSRange, String) -> Void)? { get set }
    var onPauseChanged: ((Bool) -> Void)? { get set }

    func speakPiece(_ utterance: ScheduledUtterance)
    func pause()
    func continueSpeaking()
    func stop()
}

/// Low-level driver abstraction around `AVSpeechSynthesizer` so self-healing rebuild & retry logic
/// can be verified deterministically in unit tests without waiting on real audio hardware.
@MainActor
protocol SpeechBackendDriver: AnyObject {
    var delegate: AVSpeechSynthesizerDelegate? { get set }
    func speak(_ utterance: AVSpeechUtterance)
    @discardableResult func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool
    @discardableResult func pauseSpeaking(at boundary: AVSpeechBoundary) -> Bool
    @discardableResult func continueSpeaking() -> Bool
}

@MainActor
private final class SystemSpeechBackendDriver: SpeechBackendDriver {
    private let synthesizer = AVSpeechSynthesizer()

    var delegate: AVSpeechSynthesizerDelegate? {
        get { synthesizer.delegate }
        set { synthesizer.delegate = newValue }
    }

    func speak(_ utterance: AVSpeechUtterance) {
        synthesizer.speak(utterance)
    }

    @discardableResult func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        synthesizer.stopSpeaking(at: boundary)
    }

    @discardableResult func pauseSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        synthesizer.pauseSpeaking(at: boundary)
    }

    @discardableResult func continueSpeaking() -> Bool {
        synthesizer.continueSpeaking()
    }
}

@MainActor
final class TTSService: NSObject, ObservableObject, SpeechSynthesizing {
    // MARK: - Singleton

    static let shared = TTSService()

    // MARK: - Published State

    @Published var isSpeaking: Bool = false
    @Published var isPaused: Bool = false
    @Published private(set) var lastDeliveryResult: SpeechDeliveryResult = .idle
    @Published private(set) var synthesizerRebuildCount: Int = 0

    // MARK: - Callbacks

    var onSpeechStarted: (() -> Void)?
    var onSpeechEnded: (() -> Void)?
    var onUtteranceFinished: (() -> Void)?
    var onWordRange: ((NSRange, String) -> Void)?
    var onPauseChanged: ((Bool) -> Void)?

    /// Optional hook invoked during stall recovery so `AudioSessionManager` can re-verify the glasses route.
    var onNeedAudioRouteRecovery: (() async -> AudioRouteVerification)?

    // MARK: - Self-healing synthesizer driver

    private var driverFactory: @MainActor () -> any SpeechBackendDriver
    private var driver: any SpeechBackendDriver

    /// Watchdog duration before treating `didStart` silence as a stalled `AVSpeechSynthesizer` (`-66680`).
    var startWatchdogSeconds: TimeInterval = 4.5
    /// Maximum automatic rebuild + replay attempts for one stalled utterance before advancing.
    var maxRecoveryRetries: Int = 2

    // MARK: - Queue state

    private struct TrackedItem {
        let id: ObjectIdentifier
        let isPiece: Bool
        let isStatusCue: Bool
        let preDelay: TimeInterval
        let replaySpec: ReplaySpec
        var retryCount: Int
    }

    private struct ReplaySpec {
        let text: String
        let vietnamese: Bool
        let rate: Float
        let preDelay: TimeInterval
        let postDelay: TimeInterval
        let isPiece: Bool
        let isStatusCue: Bool
    }

    var pendingUtterances: Int { activeUtterances.count }

    /// True while a real answer (ReadingEngine or direct `speak`/`beginStreaming`) owns speech output.
    /// Status cues check this synchronously and NEVER call `stop()` while true (fixes P0-8 race).
    var isAnswerLaneActive: Bool {
        streamingActive || !answerUtterances.isEmpty || !pieceUtterances.isEmpty
    }

    private var activeUtterances = Set<ObjectIdentifier>()
    private var answerUtterances = Set<ObjectIdentifier>()
    private var pieceUtterances = Set<ObjectIdentifier>()
    private var statusCueUtterances = Set<ObjectIdentifier>()
    private var queuedItems: [TrackedItem] = []
    private var startedUtterances = Set<ObjectIdentifier>()
    private var startWatchdogs: [ObjectIdentifier: Task<Void, Never>] = [:]

    private var replyIsVietnamese: Bool?
    private var streamingActive = false

    static let bluetoothLeadIn: TimeInterval = 0.3

    // MARK: - Initialization

    private convenience override init() {
        self.init(driverFactory: { SystemSpeechBackendDriver() }, observeSystemNotifications: true)
    }

    /// Testable initializer allowing deterministic fake drivers and fast watchdog timeouts.
    init(
        driverFactory: @escaping @MainActor () -> any SpeechBackendDriver,
        observeSystemNotifications: Bool = false
    ) {
        self.driverFactory = driverFactory
        self.driver = driverFactory()
        super.init()
        self.driver.delegate = self

        if observeSystemNotifications {
            NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { _ in
                MainActor.assumeIsolated {
                    Self.invalidateVoiceCache()
                }
            }
        }
    }

    /// Rebuilds the underlying `AVSpeechSynthesizer` instance after an AudioQueue `-66680` stall
    /// or `AVAudioSession.mediaServicesWereResetNotification`.
    func rebuildSynthesizer(reason: String) {
        AppLog.warning(.tts, "Rebuilding AVSpeechSynthesizer (reason=\(reason), totalRebuilds=\(synthesizerRebuildCount + 1))")
        driver.delegate = nil
        _ = driver.stopSpeaking(at: .immediate)
        driver = driverFactory()
        driver.delegate = self
        synthesizerRebuildCount += 1
    }

    /// Called by `AudioSessionManager.onMediaServicesReset` to recover any in-flight answer seamlessly.
    func handleMediaServicesReset() {
        let headToReplay = queuedItems.first(where: { !$0.isStatusCue })
        cancelAllWatchdogs()
        activeUtterances.removeAll()
        answerUtterances.removeAll()
        pieceUtterances.removeAll()
        statusCueUtterances.removeAll()
        queuedItems.removeAll()
        startedUtterances.removeAll()
        rebuildSynthesizer(reason: "mediaServicesWereReset")

        if let head = headToReplay {
            enqueueReplay(head.replaySpec, retryCount: head.retryCount + 1)
        } else {
            isSpeaking = false
            isPaused = false
        }
    }

    // MARK: - Voice Selection

    nonisolated static func containsVietnamese(_ text: String) -> Bool {
        let vietnamesePattern = "[àáảãạăằắẳẵặâầấẩẫậèéẻẽẹêềếểễệìíỉĩịòóỏõọôồốổỗộơờớởỡợùúủũụưừứửữựỳýỷỹỵđÀÁẢÃẠĂẰẮẲẴẶÂẦẤẨẪẬÈÉẺẼẸÊỀẾỂỄỆÌÍỈĨỊÒÓỎÕỌÔỒỐỔỖỘƠỜỚỞỠỢÙÚỦŨỤƯỪỨỬỮỰỲÝỶỸỴĐ]"
        if text.range(of: vietnamesePattern, options: .regularExpression) != nil {
            return true
        }
        let lower = text.lowercased()
        let words = Set(lower.split(whereSeparator: { !$0.isLetter }).map(String.init))
        let viWords: Set<String> = ["nghiem", "bang", "chia", "nhan", "cong", "tru"]
        let viPhrases = ["phuong trinh", "ket qua", "dap an", "chup anh", "giai giup", "giai bai"]
        return !words.isDisjoint(with: viWords) || viPhrases.contains { lower.contains($0) }
    }

    // MARK: - Spoken Audio Cleaning (Safety net AFTER VietMathSpeech — fixes N4)

    /// `@inline(never)`: Blueprint checklist test 6 verifies this symbol in the Release Mach-O.
    @inline(never)
    static func cleanSpokenAudio(_ text: String) -> String {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }
        // Only strip **bold** / ***bold-italic*** markers; NEVER strip single '*' between operands like "2*3*4" (N4).
        s = s.replacingOccurrences(of: #"\*{2,3}([^*]+)\*{2,3}"#, with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(of: #"`{1,3}([^`]*)`{1,3}"#, with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(of: #"#{1,6}\s*"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"[\$\{\}\\\^_]"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Pure pipeline (T3.3): runs `VietMathSpeech.render` FIRST, passes every `.words` piece
    /// through `cleanSpokenAudio`, and attaches `.pause(ms)` to the preceding piece's `delayAfter`.
    static func spokenPieces(
        for text: String,
        vietnamese: Bool,
        style: MathReadingStyle = .default
    ) -> [(text: String, delayAfter: TimeInterval)] {
        let rendered = VietMathSpeech.render(text, vietnamese: vietnamese, style: style)
        var result: [(text: String, delayAfter: TimeInterval)] = []
        for piece in rendered {
            switch piece {
            case .words(let raw, _):
                let cleaned = cleanSpokenAudio(raw)
                guard !cleaned.isEmpty else { continue }
                result.append((text: cleaned, delayAfter: 0))
            case .pause(let ms):
                guard ms > 0, !result.isEmpty else { continue }
                result[result.count - 1].delayAfter += TimeInterval(ms) / 1000.0
            }
        }
        return result
    }

    nonisolated static func isLanguageNeutral(_ text: String) -> Bool {
        guard !containsVietnamese(text) else { return false }
        let words = text.split(whereSeparator: { !$0.isLetter }).filter { $0.count >= 3 }
        return words.count < 2
    }

    private func voice(vietnamese: Bool) -> AVSpeechSynthesisVoice? {
        let settings = SettingsManager.shared.settings
        if vietnamese {
            if let id = settings.selectedVietnameseVoiceIdentifier,
               let chosen = AVSpeechSynthesisVoice(identifier: id), chosen.language.hasPrefix("vi") { return chosen }
            if let best = Self.bestVoice(for: "vi-VN") { return best }
        }
        if let id = settings.selectedVoiceIdentifier,
           let chosen = AVSpeechSynthesisVoice(identifier: id), !chosen.language.hasPrefix("vi") { return chosen }
        return Self.bestVoice(for: "en-US")
    }

    static func voice(forText text: String, vietnamese: AVSpeechSynthesisVoice? = nil,
                      english: AVSpeechSynthesisVoice? = nil) -> AVSpeechSynthesisVoice? {
        if containsVietnamese(text) {
            if let vietnamese, vietnamese.language.hasPrefix("vi") { return vietnamese }
            if let viVoice = bestVoice(for: "vi-VN") { return viVoice }
        }
        if let english, !english.language.hasPrefix("vi") { return english }
        return bestVoice(for: "en-US")
    }

    static func bestVoice(for language: String) -> AVSpeechSynthesisVoice? {
        if let cached = bestVoiceCache[language] { return cached }
        let upgraded = AVSpeechSynthesisVoice.speechVoices().filter {
            $0.language == language && $0.quality != .default && !$0.voiceTraits.contains(.isNoveltyVoice)
        }
        let voice = upgraded.max { $0.quality.rawValue < $1.quality.rawValue }
            ?? AVSpeechSynthesisVoice(language: language)
        bestVoiceCache[language] = voice
        return voice
    }

    private static var bestVoiceCache: [String: AVSpeechSynthesisVoice] = [:]

    static func invalidateVoiceCache() {
        bestVoiceCache.removeAll()
    }

    static func availableVoices(for languageCode: String = "en") -> [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix(languageCode) }
            .sorted { v1, v2 in
                if v1.quality != v2.quality { return v1.quality.rawValue > v2.quality.rawValue }
                return v1.name < v2.name
            }
    }

    static func qualityDisplayName(_ quality: AVSpeechSynthesisVoiceQuality) -> String {
        switch quality {
        case .default: return "Mặc định"
        case .enhanced: return "Nâng cao (Enhanced)"
        case .premium: return "Cao cấp (Premium)"
        @unknown default: return "Không rõ"
        }
    }

    // MARK: - Speak (Answer / Notice Lane)

    func speak(_ text: String, languageCode: String? = nil) {
        stop()
        let cleaned = Self.cleanSpokenAudio(text)
        guard !cleaned.isEmpty else { return }
        if let languageCode {
            replyIsVietnamese = languageCode.lowercased().hasPrefix("vi")
        } else if !Self.isLanguageNeutral(cleaned) {
            replyIsVietnamese = Self.containsVietnamese(cleaned)
        } else {
            replyIsVietnamese = SolverIntent.speaksVietnamese
        }
        let sentences = TextChunking.sentences(text)
        for sentence in sentences.isEmpty ? [text] : sentences {
            enqueueAnswerText(sentence)
        }
    }

    func beginStreaming(languageCode: String? = nil) {
        stop()
        if let languageCode {
            replyIsVietnamese = languageCode.lowercased().hasPrefix("vi")
        }
        streamingActive = true
        isSpeaking = true
        onSpeechStarted?()
    }

    func speakChunk(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        enqueueAnswerText(trimmed)
    }

    func endStreaming() {
        streamingActive = false
        if pendingUtterances == 0 {
            isSpeaking = false
            onSpeechEnded?()
        }
    }

    // MARK: - Low-Priority Status Cue Lane (NEVER kills an active answer!)

    /// Speaks a short real-time pipeline status cue ("Đang chụp ảnh từ kính", "Đã gửi ảnh xong, Agent đang phân tích", …).
    /// Guaranteed NEVER to interrupt an active or starting answer.
    @discardableResult
    func speakStatusCue(_ text: String, replacePreviousCue: Bool = true) -> Bool {
        // Hard priority gate: status cues NEVER step on an active answer!
        guard !isAnswerLaneActive else {
            AppLog.debug(.tts, "Skipped status cue because answer lane is active: \(text)")
            return false
        }
        let cleaned = Self.cleanSpokenAudio(text)
        guard !cleaned.isEmpty else { return false }

        if replacePreviousCue && !statusCueUtterances.isEmpty {
            stopStatusCuesOnly()
        }

        let vietnamese = Self.containsVietnamese(cleaned) || SolverIntent.speaksVietnamese
        let settings = SettingsManager.shared.settings
        let rate = min(max(settings.clampedSpeechRate + 0.03, 0.48), 0.56)
        let preDelay: TimeInterval = activeUtterances.isEmpty ? Self.bluetoothLeadIn : 0
        let spec = ReplaySpec(
            text: cleaned,
            vietnamese: vietnamese,
            rate: rate,
            preDelay: preDelay,
            postDelay: 0.12,
            isPiece: false,
            isStatusCue: true
        )
        enqueueSpec(spec, retryCount: 0)
        return true
    }

    /// Stops only low-priority status cues (used when a newer status cue replaces an older one,
    /// or right before an answer begins). Never touches answer utterances.
    func stopStatusCuesOnly() {
        guard !statusCueUtterances.isEmpty, !isAnswerLaneActive else { return }
        cancelAllWatchdogs()
        activeUtterances.removeAll()
        statusCueUtterances.removeAll()
        queuedItems.removeAll()
        startedUtterances.removeAll()
        _ = driver.stopSpeaking(at: .immediate)
        isSpeaking = false
        isPaused = false
    }

    /// Queues a short lead-in announcement ("Agent đang phản hồi.") directly ahead of the first
    /// answer piece WITHOUT calling `stop()` on the answer queue.
    func enqueueAnswerLeadIn(_ text: String, languageCode: String) {
        let cleaned = Self.cleanSpokenAudio(text)
        guard !cleaned.isEmpty else { return }
        let vietnamese = languageCode.lowercased().hasPrefix("vi")
        let settings = SettingsManager.shared.settings
        let rate = min(max(settings.clampedSpeechRate + 0.03, 0.48), 0.56)
        let preDelay: TimeInterval = activeUtterances.isEmpty ? Self.bluetoothLeadIn : 0
        let spec = ReplaySpec(
            text: cleaned,
            vietnamese: vietnamese,
            rate: rate,
            preDelay: preDelay,
            postDelay: 0.18,
            isPiece: false,
            isStatusCue: false
        )
        enqueueSpec(spec, retryCount: 0)
    }

    // MARK: - ReadingEngine per-piece playback (T5.1)

    func speakPiece(_ scheduled: ScheduledUtterance) {
        let safeText = Self.cleanSpokenAudio(scheduled.text)
        guard !safeText.isEmpty else {
            onUtteranceFinished?()
            return
        }
        // Preempt any lingering status cue seamlessly when the real answer starts.
        if !statusCueUtterances.isEmpty && !isAnswerLaneActive {
            stopStatusCuesOnly()
        }
        let vietnamese = scheduled.languageCode.lowercased().hasPrefix("vi")
        replyIsVietnamese = vietnamese
        let spec = ReplaySpec(
            text: safeText,
            vietnamese: vietnamese,
            rate: min(max(scheduled.rate, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate),
            preDelay: max(0, scheduled.preDelay),
            postDelay: max(0, scheduled.postDelay),
            isPiece: true,
            isStatusCue: false
        )
        enqueueSpec(spec, retryCount: 0)
    }

    // MARK: - Internal enqueue & watchdog recovery

    private func enqueueAnswerText(_ text: String) {
        let vietnamese: Bool
        if let locked = replyIsVietnamese {
            vietnamese = locked
        } else if !Self.isLanguageNeutral(text) {
            let detected = Self.containsVietnamese(text)
            replyIsVietnamese = detected
            vietnamese = detected
        } else {
            vietnamese = SolverIntent.speaksVietnamese
        }

        let settings = SettingsManager.shared.settings
        let pieces = Self.spokenPieces(for: text, vietnamese: vietnamese, style: settings.mathReadingStyle)
        guard !pieces.isEmpty else { return }

        let baseRate = min(max(settings.clampedSpeechRate, AVSpeechUtteranceMinimumSpeechRate),
                           AVSpeechUtteranceMaximumSpeechRate)

        for piece in pieces {
            let spec = ReplaySpec(
                text: piece.text,
                vietnamese: vietnamese,
                rate: baseRate,
                preDelay: activeUtterances.isEmpty ? Self.bluetoothLeadIn : 0,
                postDelay: max(0, piece.delayAfter),
                isPiece: false,
                isStatusCue: false
            )
            enqueueSpec(spec, retryCount: 0)
        }
    }

    private func enqueueSpec(_ spec: ReplaySpec, retryCount: Int) {
        let utterance = AVSpeechUtterance(string: spec.text)
        utterance.voice = voice(vietnamese: spec.vietnamese)
        utterance.rate = spec.rate
        utterance.pitchMultiplier = 1.0
        utterance.volume = 1.0
        utterance.preUtteranceDelay = spec.preDelay
        utterance.postUtteranceDelay = spec.postDelay

        let id = ObjectIdentifier(utterance)
        let wasIdle = !isSpeaking
        let shouldArmWatchdog = queuedItems.isEmpty

        activeUtterances.insert(id)
        if spec.isStatusCue {
            statusCueUtterances.insert(id)
        } else if spec.isPiece {
            pieceUtterances.insert(id)
        } else {
            answerUtterances.insert(id)
        }

        let item = TrackedItem(
            id: id,
            isPiece: spec.isPiece,
            isStatusCue: spec.isStatusCue,
            preDelay: spec.preDelay,
            replaySpec: spec,
            retryCount: retryCount
        )
        queuedItems.append(item)
        isSpeaking = true
        isPaused = false
        if wasIdle { onSpeechStarted?() }
        if shouldArmWatchdog {
            armStartWatchdog(for: item)
        }
        driver.speak(utterance)
    }

    private func enqueueReplay(_ spec: ReplaySpec, retryCount: Int) {
        enqueueSpec(spec, retryCount: retryCount)
    }

    private func armStartWatchdog(for item: TrackedItem) {
        let waitSeconds = max(0.05, startWatchdogSeconds) + max(0, item.preDelay)
        let id = item.id
        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(waitSeconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            guard self.activeUtterances.contains(id), !self.startedUtterances.contains(id) else { return }
            await self.recoverStalledUtterance(id)
        }
        startWatchdogs[id] = task
    }

    private func cancelWatchdog(for id: ObjectIdentifier) {
        startWatchdogs.removeValue(forKey: id)?.cancel()
    }

    private func cancelAllWatchdogs() {
        for (_, task) in startWatchdogs { task.cancel() }
        startWatchdogs.removeAll()
    }

    private func armNextHeadWatchdog() {
        guard let head = queuedItems.first else { return }
        guard !startedUtterances.contains(head.id), startWatchdogs[head.id] == nil else { return }
        armStartWatchdog(for: head)
    }

    /// Self-healing recovery when `didStart` never fires (iOS AudioQueue `-66680` / wedged `speechd`):
    /// rebuilds `AVSpeechSynthesizer`, re-verifies the audio route, and replays the exact stalled item.
    private func recoverStalledUtterance(_ id: ObjectIdentifier) async {
        cancelWatchdog(for: id)
        guard let stalledIndex = queuedItems.firstIndex(where: { $0.id == id }) else { return }
        let stalled = queuedItems[stalledIndex]

        // Status cues are ephemeral — drop without rebuilding unless it's a real answer.
        if stalled.isStatusCue {
            AppLog.warning(.tts, "Status cue didStart timed out — dropping ephemeral cue")
            removeTracking(for: id)
            if activeUtterances.isEmpty && !streamingActive {
                isSpeaking = false
                isPaused = false
                onSpeechEnded?()
            } else {
                armNextHeadWatchdog()
            }
            return
        }

        if stalled.retryCount < maxRecoveryRetries {
            let nextAttempt = stalled.retryCount + 1
            AppLog.error(.tts, "AVSpeechSynthesizer didStart watchdog fired — rebuilding synthesizer & retrying (\(nextAttempt)/\(maxRecoveryRetries))")

            // Snapshot any queued items behind this one so they are preserved on the fresh synthesizer.
            let remainingSpecs = queuedItems.dropFirst(stalledIndex + 1).map(\.replaySpec)
            cancelAllWatchdogs()
            activeUtterances.removeAll()
            answerUtterances.removeAll()
            pieceUtterances.removeAll()
            statusCueUtterances.removeAll()
            queuedItems.removeAll()
            startedUtterances.removeAll()

            rebuildSynthesizer(reason: "didStart_watchdog_attempt_\(nextAttempt)")

            if let recoverRoute = onNeedAudioRouteRecovery {
                let verification = await recoverRoute()
                if verification.wasBlockedInBackground {
                    lastDeliveryResult = .failedAudioBlocked(errorCode: verification.activationErrorCode)
                }
            }

            enqueueReplay(stalled.replaySpec, retryCount: nextAttempt)
            for tail in remainingSpecs {
                enqueueSpec(tail, retryCount: 0)
            }
            return
        }

        AppLog.error(.tts, "Utterance still stalled after \(maxRecoveryRetries) synthesizer rebuilds — advancing queue")
        lastDeliveryResult = .failedStalledAfterRetries
        let wasPiece = stalled.isPiece
        removeTracking(for: id)
        rebuildSynthesizer(reason: "exhausted_stall_retries")
        if activeUtterances.isEmpty && !streamingActive {
            isSpeaking = false
            isPaused = false
            onSpeechEnded?()
        } else {
            armNextHeadWatchdog()
        }
        if wasPiece {
            onUtteranceFinished?()
        }
    }

    private func removeTracking(for id: ObjectIdentifier) {
        cancelWatchdog(for: id)
        startedUtterances.remove(id)
        queuedItems.removeAll { $0.id == id }
        activeUtterances.remove(id)
        answerUtterances.remove(id)
        pieceUtterances.remove(id)
        statusCueUtterances.remove(id)
    }

    // MARK: - Playback control

    func stop() {
        let wasSpeaking = isSpeaking || !activeUtterances.isEmpty
        cancelAllWatchdogs()
        activeUtterances.removeAll()
        answerUtterances.removeAll()
        pieceUtterances.removeAll()
        statusCueUtterances.removeAll()
        queuedItems.removeAll()
        startedUtterances.removeAll()
        replyIsVietnamese = nil
        streamingActive = false
        _ = driver.stopSpeaking(at: .immediate)
        isSpeaking = false
        isPaused = false
        if wasSpeaking { onSpeechEnded?() }
    }

    func pause() {
        guard isSpeaking, !isPaused else { return }
        if driver.pauseSpeaking(at: .word) {
            isPaused = true
            onPauseChanged?(true)
        }
    }

    func continueSpeaking() {
        guard isPaused else { return }
        if driver.continueSpeaking() {
            isPaused = false
            onPauseChanged?(false)
        }
    }
}

// MARK: - AVSpeechSynthesizerDelegate

extension TTSService: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in
            self.cancelWatchdog(for: id)
            guard self.activeUtterances.contains(id) else { return }
            self.startedUtterances.insert(id)

            let item = self.queuedItems.first(where: { $0.id == id })
            if item?.isStatusCue != true {
                MetricsCollector.shared.markFirstAudio()
                let retries = item?.retryCount ?? 0
                if retries > 0 {
                    self.lastDeliveryResult = .recoveredAfterRebuild(attempts: retries)
                } else if AudioSessionManager.shared.currentDeliveryTarget.isBluetooth {
                    self.lastDeliveryResult = .deliveredOnGlasses
                } else {
                    self.lastDeliveryResult = .deliveredOnPhone
                }
            }

            if !self.isSpeaking {
                self.isSpeaking = true
                self.onSpeechStarted?()
            }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString characterRange: NSRange, utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        let spoken = utterance.speechString
        Task { @MainActor in
            guard self.pieceUtterances.contains(id) else { return }
            self.onWordRange?(characterRange, spoken)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didPause utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.isPaused = true
            self.onPauseChanged?(true)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didContinue utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.isPaused = false
            self.onPauseChanged?(false)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard self.activeUtterances.contains(id) else { return }
            let wasPiece = self.pieceUtterances.contains(id)
            self.removeTracking(for: id)
            if wasPiece {
                self.onUtteranceFinished?()
            }
            if self.activeUtterances.isEmpty && !self.streamingActive {
                self.isSpeaking = false
                self.isPaused = false
                self.onSpeechEnded?()
            } else {
                self.armNextHeadWatchdog()
            }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard self.activeUtterances.contains(id) else { return }
            self.removeTracking(for: id)
            if self.activeUtterances.isEmpty {
                self.streamingActive = false
                self.isSpeaking = false
                self.isPaused = false
                self.onSpeechEnded?()
            } else {
                self.armNextHeadWatchdog()
            }
        }
    }
}

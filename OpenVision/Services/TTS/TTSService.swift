// OpenVision - TTSService.swift
// Self-healing text-to-speech service using AVSpeechSynthesizer + VietMathSpeech (v4.0 A-05, §3D, §3E).
//
// Key v4.0 guarantees:
// 1. Answer-Silent Watchdog (§3D): 1.8s `didStart` watchdog rebuilds `AVSpeechSynthesizer` + re-verifies
//    live `AVAudioSession` and replays; if STILL silent at 3.6s (e.g., hung `Linh Enhanced` in `speechd`),
//    automatically falls back to the built-in default `vi-VN` voice so answers are NEVER silent.
// 2. DeliveryEpoch Guard (A-05): monotonic `deliveryEpoch` guards every `await` in `recoverStalledUtterance`
//    so a stopped or superseded turn can never leak stale audio onto a new turn.
// 3. Dual-Lane `coalesceLatest` Status Cues (§3E): newer progress milestones (`25% -> 50% -> 75% -> Done`)
//    overwrite queued stale cues without backlog, NEVER call `stop()` on an active answer, and can defer
//    high-priority network alerts cleanly until the next segment/step pause.
// 4. Low-volume guard (<5%) surfacing `onLowVolumeWarning` + 400ms idle A2DP un-duck revert.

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

/// Result of a live diagnostic self-test utterance executed through the Answer-Silent Watchdog.
struct SpeechSelfTestOutcome: Equatable, Sendable {
    let didStartAudio: Bool
    let rebuildAttempts: Int
    let usedDefaultVoiceFallback: Bool
    let outputVolume: Float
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
    @Published private(set) var didFallbackToDefaultVoice: Bool = false

    // MARK: - Callbacks

    var onSpeechStarted: (() -> Void)?
    var onSpeechEnded: (() -> Void)?
    var onUtteranceFinished: (() -> Void)?
    var onWordRange: ((NSRange, String) -> Void)?
    var onPauseChanged: ((Bool) -> Void)?

    /// Surfaces when `AVAudioSession.sharedInstance().outputVolume < 0.05` during answer playback.
    var onLowVolumeWarning: ((Float) -> Void)?

    /// Optional hook invoked during stall recovery so `AudioSessionManager` can re-verify the glasses route.
    var onNeedAudioRouteRecovery: (() async -> AudioRouteVerification)?

    /// Injectable live output-volume provider (reads real `AVAudioSession.outputVolume` in production).
    var outputVolumeProvider: () -> Float = {
        AVAudioSession.sharedInstance().outputVolume
    }

    // MARK: - Self-healing synthesizer driver & Answer-Silent Watchdog (§3D)

    private var driverFactory: @MainActor () -> any SpeechBackendDriver
    private var driver: any SpeechBackendDriver
    private let managesLiveAudioSession: Bool

    /// 1.8s Answer-Silent Watchdog before treating `didStart` silence as a stalled synthesizer (`-66680`).
    /// Attempt 1 (+1.8s): rebuild + re-verify live route. Attempt 2 (+3.6s): fallback to built-in default voice.
    var startWatchdogSeconds: TimeInterval = 1.8
    /// Maximum automatic rebuild + replay attempts for one stalled utterance before advancing.
    var maxRecoveryRetries: Int = 2

    /// Monotonic epoch incremented on `stop()`, `handleMediaServicesReset()`, and `stopStatusCuesOnly()` (A-05).
    private(set) var deliveryEpoch: UInt64 = 0
    private var lowVolumeWarnedEpoch: UInt64? = nil

    // MARK: - Queue & Dual-Lane State (§3E)

    private struct TrackedItem {
        let id: ObjectIdentifier
        let epoch: UInt64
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
        let forceDefaultVoice: Bool
        let selfTestToken: UUID?

        func withDefaultVoiceFallback() -> ReplaySpec {
            ReplaySpec(
                text: text,
                vietnamese: vietnamese,
                rate: rate,
                preDelay: preDelay,
                postDelay: postDelay,
                isPiece: isPiece,
                isStatusCue: isStatusCue,
                forceDefaultVoice: true,
                selfTestToken: selfTestToken
            )
        }
    }

    private struct CoalescedStatusCue: Equatable {
        let text: String
        let coalesceKey: String?
    }

    var pendingUtterances: Int { activeUtterances.count }

    /// True while a real answer (ReadingEngine or direct `speak`/`beginStreaming`) owns speech output.
    /// Status cues check this synchronously and NEVER call `stop()` while true (fixes P0-8 race).
    var isAnswerLaneActive: Bool {
        streamingActive || !answerUtterances.isEmpty || !pieceUtterances.isEmpty
    }

    /// Pending coalesced status cue waiting for the current status cue to finish (zero backlog).
    var pendingCoalescedStatusCueText: String? { pendingCoalescedStatusCue?.text }
    /// Count of high-priority deferred status cues waiting for the next segment pause.
    var deferredStatusCueCount: Int { deferredStatusCues.count }

    private var activeUtterances = Set<ObjectIdentifier>()
    private var answerUtterances = Set<ObjectIdentifier>()
    private var pieceUtterances = Set<ObjectIdentifier>()
    private var statusCueUtterances = Set<ObjectIdentifier>()
    private var queuedItems: [TrackedItem] = []
    private var startedUtterances = Set<ObjectIdentifier>()
    private var startWatchdogs: [ObjectIdentifier: Task<Void, Never>] = [:]

    private var pendingCoalescedStatusCue: CoalescedStatusCue?
    private var deferredStatusCues: [CoalescedStatusCue] = []
    private var activeSelfTestWaiters: [UUID: CheckedContinuation<SpeechSelfTestOutcome, Never>] = [:]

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
        self.managesLiveAudioSession = observeSystemNotifications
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
        deliveryEpoch &+= 1
        let answerItems = queuedItems.filter { !$0.isStatusCue }
        let headToReplay = answerItems.first
        let remainingSpecs = Array(answerItems.dropFirst().map(\.replaySpec))
        let replayedTokens = Set(answerItems.compactMap { $0.replaySpec.selfTestToken })
        cancelAllWatchdogs()
        activeUtterances.removeAll()
        answerUtterances.removeAll()
        pieceUtterances.removeAll()
        statusCueUtterances.removeAll()
        queuedItems.removeAll()
        startedUtterances.removeAll()
        pendingCoalescedStatusCue = nil
        rebuildSynthesizer(reason: "mediaServicesWereReset")

        // Resolve any self-test waiters that are not being replayed so they never hang.
        for token in Array(activeSelfTestWaiters.keys) where !replayedTokens.contains(token) {
            resolveSelfTest(
                token: token,
                didStart: false,
                rebuildAttempts: synthesizerRebuildCount,
                usedDefaultVoice: didFallbackToDefaultVoice
            )
        }

        if let head = headToReplay {
            enqueueReplay(head.replaySpec, retryCount: head.retryCount + 1)
            for tail in remainingSpecs {
                enqueueSpec(tail, retryCount: 0)
            }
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

    private func voice(vietnamese: Bool, forceDefaultBuiltIn: Bool = false) -> AVSpeechSynthesisVoice? {
        if forceDefaultBuiltIn {
            // Built-in default voice bypasses hung Linh Enhanced/Premium packages in `speechd` (§3D).
            return AVSpeechSynthesisVoice(language: vietnamese ? "vi-VN" : "en-US")
        }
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
            notifyIdleAudioRevertIfNeeded()
        }
    }

    // MARK: - Live Diagnostic Self-Test (ConnectionHealthCheckService)

    /// Speaks a short diagnostic report directly through the Answer-Silent Watchdog (`1.8s` + `3.6s` fallback)
    /// and resolves as soon as audio genuinely starts or times out.
    func speakSelfTestAndAwaitStart(
        text: String,
        languageCode: String = "vi-VN",
        timeout: TimeInterval = 4.2
    ) async -> SpeechSelfTestOutcome {
        let cleaned = Self.cleanSpokenAudio(text)
        let volume = outputVolumeProvider()
        guard !cleaned.isEmpty else {
            return SpeechSelfTestOutcome(
                didStartAudio: false,
                rebuildAttempts: 0,
                usedDefaultVoiceFallback: false,
                outputVolume: volume
            )
        }

        stop()
        let token = UUID()
        let vietnamese = languageCode.lowercased().hasPrefix("vi")
        let settings = SettingsManager.shared.settings
        let rate = min(max(settings.clampedSpeechRate, 0.45), 0.56)

        return await withCheckedContinuation { continuation in
            activeSelfTestWaiters[token] = continuation
            let spec = ReplaySpec(
                text: cleaned,
                vietnamese: vietnamese,
                rate: rate,
                preDelay: Self.bluetoothLeadIn,
                postDelay: 0.1,
                isPiece: false,
                isStatusCue: false,
                forceDefaultVoice: false,
                selfTestToken: token
            )
            enqueueSpec(spec, retryCount: 0)

            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(max(0.1, timeout) * 1_000_000_000))
                guard let self else { return }
                self.resolveSelfTest(
                    token: token,
                    didStart: false,
                    rebuildAttempts: self.maxRecoveryRetries,
                    usedDefaultVoice: self.didFallbackToDefaultVoice
                )
            }
        }
    }

    private func resolveSelfTest(
        token: UUID,
        didStart: Bool,
        rebuildAttempts: Int,
        usedDefaultVoice: Bool
    ) {
        guard let continuation = activeSelfTestWaiters.removeValue(forKey: token) else { return }
        continuation.resume(returning: SpeechSelfTestOutcome(
            didStartAudio: didStart,
            rebuildAttempts: rebuildAttempts,
            usedDefaultVoiceFallback: usedDefaultVoice,
            outputVolume: outputVolumeProvider()
        ))
    }

    // MARK: - Dual-Lane `coalesceLatest` Status Cue Lane (§3E — NEVER kills an active answer!)

    /// Speaks a short real-time pipeline status cue ("Đang tải ảnh lên 25% -> 50% -> 75% -> Xong").
    /// - Guaranteed NEVER to call `stop()` on an active answer utterance!
    /// - When `coalesceKey` is set and another status cue is currently speaking, newer milestones replace
    ///   the single queued cue (`coalesceLatest`) so backlog never stacks up.
    /// - When `isAnswerLaneActive` is true and `deferUntilSegmentPause` is true, high-priority alerts
    ///   (`reconnecting`, `completed`) queue cleanly for injection at the next segment/step pause.
    @discardableResult
    func speakStatusCue(
        _ text: String,
        coalesceKey: String? = nil,
        replacePreviousCue: Bool = true,
        deferUntilSegmentPause: Bool = false
    ) -> Bool {
        let cleaned = Self.cleanSpokenAudio(text)
        guard !cleaned.isEmpty else { return false }

        // Hard priority gate: status cues NEVER call stop() on an active answer!
        if isAnswerLaneActive {
            if deferUntilSegmentPause {
                enqueueDeferredStatusCue(cleaned, coalesceKey: coalesceKey)
            } else {
                AppLog.debug(.tts, "Skipped status cue because answer lane is active: \(cleaned)")
            }
            return false
        }

        // Dual-Lane `coalesceLatest`: if a status cue is actively speaking and `coalesceKey != nil`,
        // coalesce newer milestones into the single pending slot so only the latest milestone plays next.
        if coalesceKey != nil && !statusCueUtterances.isEmpty {
            let currentlySpeaking = !startedUtterances.isEmpty
            if currentlySpeaking {
                pendingCoalescedStatusCue = CoalescedStatusCue(text: cleaned, coalesceKey: coalesceKey)
                AppLog.debug(.tts, "Coalesced status cue (key=\(coalesceKey ?? "nil")): \(cleaned)")
                return true
            }
            // Previous cue hasn't even started speaking yet — replace cleanly right away.
            stopStatusCuesOnly()
        } else if replacePreviousCue && !statusCueUtterances.isEmpty {
            stopStatusCuesOnly()
        }

        enqueueStatusCueText(cleaned)
        return true
    }

    /// Consumes the next deferred high-priority network/pipeline alert queued during active reading
    /// so `ReadingEngine` can speak it cleanly at a segment/step boundary without interrupting any sentence.
    func consumeNextDeferredStatusCue() -> String? {
        guard !deferredStatusCues.isEmpty else { return nil }
        return deferredStatusCues.removeFirst().text
    }

    private func enqueueDeferredStatusCue(_ text: String, coalesceKey: String?) {
        let cue = CoalescedStatusCue(text: text, coalesceKey: coalesceKey)
        if let key = coalesceKey, let idx = deferredStatusCues.firstIndex(where: { $0.coalesceKey == key }) {
            deferredStatusCues[idx] = cue
        } else {
            deferredStatusCues.append(cue)
            if deferredStatusCues.count > 2 {
                deferredStatusCues.removeFirst(deferredStatusCues.count - 2)
            }
        }
        AppLog.debug(.tts, "Deferred status cue until next segment pause (key=\(coalesceKey ?? "nil")): \(text)")
    }

    private func enqueueStatusCueText(_ cleaned: String) {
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
            isStatusCue: true,
            forceDefaultVoice: false,
            selfTestToken: nil
        )
        enqueueSpec(spec, retryCount: 0)
    }

    /// Stops only low-priority status cues (used when a newer status cue replaces an older one,
    /// or right before an answer begins). Never touches answer utterances.
    func stopStatusCuesOnly() {
        guard !statusCueUtterances.isEmpty, !isAnswerLaneActive else { return }
        deliveryEpoch &+= 1
        cancelAllWatchdogs()
        activeUtterances.removeAll()
        statusCueUtterances.removeAll()
        queuedItems.removeAll()
        startedUtterances.removeAll()
        pendingCoalescedStatusCue = nil
        _ = driver.stopSpeaking(at: .immediate)
        isSpeaking = false
        isPaused = false
    }

    /// Queues a short lead-in announcement ("Agent đang phản hồi.") directly ahead of the first
    /// answer piece WITHOUT calling `stop()` on the answer queue.
    func enqueueAnswerLeadIn(_ text: String, languageCode: String) {
        let cleaned = Self.cleanSpokenAudio(text)
        guard !cleaned.isEmpty else { return }
        pendingCoalescedStatusCue = nil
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
            isStatusCue: false,
            forceDefaultVoice: false,
            selfTestToken: nil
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
        pendingCoalescedStatusCue = nil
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
            isStatusCue: false,
            forceDefaultVoice: false,
            selfTestToken: nil
        )
        enqueueSpec(spec, retryCount: 0)
    }

    // MARK: - Internal enqueue & Answer-Silent Watchdog recovery

    private func enqueueAnswerText(_ text: String) {
        pendingCoalescedStatusCue = nil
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
                isStatusCue: false,
                forceDefaultVoice: false,
                selfTestToken: nil
            )
            enqueueSpec(spec, retryCount: 0)
        }
    }

    private func enqueueSpec(_ spec: ReplaySpec, retryCount: Int) {
        if managesLiveAudioSession {
            AudioSessionManager.shared.cancelPendingIdleRevert()
        }

        // Check real outputVolume < 5% on answer lane so the wearer is warned if glasses volume slid to 0%.
        if !spec.isStatusCue {
            let volume = outputVolumeProvider()
            if volume < 0.05 && lowVolumeWarnedEpoch != deliveryEpoch {
                lowVolumeWarnedEpoch = deliveryEpoch
                AppLog.warning(.tts, "Output volume critically low (\(Int((volume * 100).rounded()))%) — firing onLowVolumeWarning")
                onLowVolumeWarning?(volume)
            }
        }

        let utterance = AVSpeechUtterance(string: spec.text)
        utterance.voice = voice(vietnamese: spec.vietnamese, forceDefaultBuiltIn: spec.forceDefaultVoice)
        utterance.rate = spec.rate
        utterance.pitchMultiplier = 1.0
        utterance.volume = 1.0
        utterance.preUtteranceDelay = spec.preDelay
        utterance.postUtteranceDelay = spec.postDelay

        let id = ObjectIdentifier(utterance)
        let epoch = deliveryEpoch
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
            epoch: epoch,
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
        let expectedEpoch = item.epoch
        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(waitSeconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            guard expectedEpoch == self.deliveryEpoch, !self.isPaused else { return }
            guard self.activeUtterances.contains(id), !self.startedUtterances.contains(id) else { return }
            await self.recoverStalledUtterance(id, expectedEpoch: expectedEpoch)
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

    /// Answer-Silent Watchdog recovery (v4.0 §3D & A-05):
    /// - Guarded by `deliveryEpoch` across EVERY `await` so stopped/new turns are never polluted.
    /// - Attempt 1 (+1.8s): rebuild synthesizer + re-verify live `AVAudioSession` + replay.
    /// - Attempt 2 (+3.6s): rebuild synthesizer + force built-in default `vi-VN`/`en-US` voice
    ///   (escapes hung `Linh Enhanced` in `speechd`).
    private func recoverStalledUtterance(_ id: ObjectIdentifier, expectedEpoch: UInt64) async {
        cancelWatchdog(for: id)
        guard expectedEpoch == deliveryEpoch, !isPaused else { return }
        guard let stalledIndex = queuedItems.firstIndex(where: { $0.id == id }) else { return }
        let stalled = queuedItems[stalledIndex]

        // Status cues are ephemeral — drop without rebuilding unless it's a real answer.
        if stalled.isStatusCue {
            AppLog.warning(.tts, "Status cue didStart timed out — dropping ephemeral cue")
            removeTracking(for: id)
            if let nextCoalesced = pendingCoalescedStatusCue, activeUtterances.isEmpty && !isAnswerLaneActive {
                pendingCoalescedStatusCue = nil
                enqueueStatusCueText(nextCoalesced.text)
            } else if activeUtterances.isEmpty && !streamingActive {
                isSpeaking = false
                isPaused = false
                onSpeechEnded?()
                notifyIdleAudioRevertIfNeeded()
            } else {
                armNextHeadWatchdog()
            }
            return
        }

        if stalled.retryCount < maxRecoveryRetries {
            let nextAttempt = stalled.retryCount + 1
            let shouldUseDefaultVoiceFallback = nextAttempt >= 2
            let reason = shouldUseDefaultVoiceFallback
                ? "answer_silent_watchdog_default_voice_fallback_\(nextAttempt)"
                : "answer_silent_watchdog_attempt_\(nextAttempt)"

            AppLog.error(.tts, "Answer-Silent Watchdog fired — rebuilding synthesizer & retrying (\(nextAttempt)/\(maxRecoveryRetries), defaultVoiceFallback=\(shouldUseDefaultVoiceFallback))")

            let remainingSpecs = queuedItems.dropFirst(stalledIndex + 1).map(\.replaySpec)
            cancelAllWatchdogs()
            activeUtterances.removeAll()
            answerUtterances.removeAll()
            pieceUtterances.removeAll()
            statusCueUtterances.removeAll()
            queuedItems.removeAll()
            startedUtterances.removeAll()

            rebuildSynthesizer(reason: reason)

            if let recoverRoute = onNeedAudioRouteRecovery {
                let verification = await recoverRoute()
                // A-05: Abort immediately if stop() or a new turn incremented deliveryEpoch during await!
                guard expectedEpoch == deliveryEpoch else {
                    AppLog.debug(.tts, "Aborted stalled utterance replay — deliveryEpoch changed during route recovery")
                    return
                }
                if verification.wasBlockedInBackground {
                    lastDeliveryResult = .failedAudioBlocked(errorCode: verification.activationErrorCode)
                }
            } else if managesLiveAudioSession {
                let liveStatus = await AudioSessionManager.shared.verifyLivePlaybackRoute(
                    preferGlasses: SettingsManager.shared.settings.preferGlassesMic,
                    isMicActive: VoiceCommandService.shared.isListening
                )
                guard expectedEpoch == deliveryEpoch else { return }
                if liveStatus.activationErrorCode == AVAudioSession.ErrorCode.cannotStartPlaying.rawValue {
                    lastDeliveryResult = .failedAudioBlocked(errorCode: liveStatus.activationErrorCode)
                }
            }

            guard expectedEpoch == deliveryEpoch else { return }

            let replaySpec = shouldUseDefaultVoiceFallback
                ? stalled.replaySpec.withDefaultVoiceFallback()
                : stalled.replaySpec
            if shouldUseDefaultVoiceFallback {
                didFallbackToDefaultVoice = true
            }
            enqueueReplay(replaySpec, retryCount: nextAttempt)
            for tail in remainingSpecs {
                let tailSpec = shouldUseDefaultVoiceFallback ? tail.withDefaultVoiceFallback() : tail
                enqueueSpec(tailSpec, retryCount: 0)
            }
            return
        }

        AppLog.error(.tts, "Utterance still stalled after \(maxRecoveryRetries) synthesizer rebuilds — advancing queue")
        lastDeliveryResult = .failedStalledAfterRetries
        let wasPiece = stalled.isPiece
        if let token = stalled.replaySpec.selfTestToken {
            resolveSelfTest(
                token: token,
                didStart: false,
                rebuildAttempts: stalled.retryCount,
                usedDefaultVoice: didFallbackToDefaultVoice
            )
        }
        removeTracking(for: id)
        rebuildSynthesizer(reason: "exhausted_stall_retries")
        if activeUtterances.isEmpty && !streamingActive {
            isSpeaking = false
            isPaused = false
            onSpeechEnded?()
            notifyIdleAudioRevertIfNeeded()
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

    private func notifyIdleAudioRevertIfNeeded() {
        guard managesLiveAudioSession else { return }
        AudioSessionManager.shared.scheduleRevertToIdleA2DP(after: 0.4)
    }

    // MARK: - Playback control

    func stop() {
        let wasSpeaking = isSpeaking || !activeUtterances.isEmpty
        deliveryEpoch &+= 1
        cancelAllWatchdogs()
        activeUtterances.removeAll()
        answerUtterances.removeAll()
        pieceUtterances.removeAll()
        statusCueUtterances.removeAll()
        queuedItems.removeAll()
        startedUtterances.removeAll()
        pendingCoalescedStatusCue = nil
        deferredStatusCues.removeAll()
        didFallbackToDefaultVoice = false

        let waiters = activeSelfTestWaiters
        activeSelfTestWaiters.removeAll()
        for (_, cont) in waiters {
            cont.resume(returning: SpeechSelfTestOutcome(
                didStartAudio: false,
                rebuildAttempts: 0,
                usedDefaultVoiceFallback: false,
                outputVolume: outputVolumeProvider()
            ))
        }

        replyIsVietnamese = nil
        streamingActive = false
        _ = driver.stopSpeaking(at: .immediate)
        isSpeaking = false
        isPaused = false
        if wasSpeaking {
            onSpeechEnded?()
            notifyIdleAudioRevertIfNeeded()
        }
    }

    func pause() {
        guard isSpeaking, !isPaused else { return }
        if driver.pauseSpeaking(at: .word) {
            isPaused = true
            onPauseChanged?(true)
        }
    }

    func continueSpeaking() {
        _ = continueSpeakingReturningSuccess()
    }

    /// Attempts `AVSpeechSynthesizer.continueSpeaking()` and reports whether the driver accepted it
    /// (used by `ReadingEngine`'s True Bookmark Resume 600ms watchdog).
    @discardableResult
    func continueSpeakingReturningSuccess() -> Bool {
        guard isPaused else { return false }
        if managesLiveAudioSession {
            AudioSessionManager.shared.cancelPendingIdleRevert()
        }
        if driver.continueSpeaking() {
            isPaused = false
            onPauseChanged?(false)
            return true
        }
        return false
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
            if let token = item?.replaySpec.selfTestToken {
                self.resolveSelfTest(
                    token: token,
                    didStart: true,
                    rebuildAttempts: item?.retryCount ?? 0,
                    usedDefaultVoice: item?.replaySpec.forceDefaultVoice ?? false
                )
            }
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
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard self.activeUtterances.contains(id) else { return }
            self.isPaused = true
            self.onPauseChanged?(true)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didContinue utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard self.activeUtterances.contains(id) else { return }
            self.isPaused = false
            self.onPauseChanged?(false)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard self.activeUtterances.contains(id) else { return }
            let wasPiece = self.pieceUtterances.contains(id)
            let wasStatusCue = self.statusCueUtterances.contains(id)
            self.removeTracking(for: id)
            if wasPiece {
                self.onUtteranceFinished?()
            }
            // Dual-Lane coalesceLatest: when a status cue finishes and a newer coalesced cue is pending,
            // speak ONLY that latest cue next (zero stale milestone backlog).
            if wasStatusCue && self.activeUtterances.isEmpty && !self.isAnswerLaneActive,
               let nextCue = self.pendingCoalescedStatusCue {
                self.pendingCoalescedStatusCue = nil
                self.enqueueStatusCueText(nextCue.text)
                return
            }
            if self.activeUtterances.isEmpty && !self.streamingActive {
                self.isSpeaking = false
                self.isPaused = false
                self.onSpeechEnded?()
                self.notifyIdleAudioRevertIfNeeded()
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
                self.notifyIdleAudioRevertIfNeeded()
            } else {
                self.armNextHeadWatchdog()
            }
        }
    }
}

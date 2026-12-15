// OpenVision - VoiceCommandService.swift
// Wake word detection, iOS 26 SpeechAnalyzer / on-device speech recognition, 6s Hold-PTT offline commands,
// reading voice controls, and media-reset recovery (v4.0 A-03, A-06).
// Preserves Lesson 1 (single shared mic tap) and Lesson 3 (Vietnamese phonetic wake word variants).

import Foundation
import Speech
import AVFoundation
import QuartzCore

// MARK: - Concurrency Trackers

final class RouteChangeTracker: @unchecked Sendable {
    static let shared = RouteChangeTracker()
    private let lock = NSLock()
    private var _lastTime: TimeInterval = 0

    func mark() {
        lock.lock()
        _lastTime = CACurrentMediaTime()
        lock.unlock()
    }

    func isWithinStabilizationWindow(duration: TimeInterval = 1.0) -> Bool {
        lock.lock()
        let elapsed = CACurrentMediaTime() - _lastTime
        lock.unlock()
        return elapsed < duration
    }
}

final class VoiceCaptureTracker: @unchecked Sendable {
    static let shared = VoiceCaptureTracker()
    private let lock = NSLock()
    private var _isCapturing: Bool = false

    func set(_ val: Bool) {
        lock.lock()
        _isCapturing = val
        lock.unlock()
    }

    func get() -> Bool {
        lock.lock()
        let val = _isCapturing
        lock.unlock()
        return val
    }
}

/// Thread-safe swappable sink for the live `SFSpeechAudioBufferRecognitionRequest` so
/// `softResetRecognitionTask()` can clear the transcript buffer WITHOUT tearing down the
/// `AVAudioEngine` tap or creating a 1-second stabilization blind spot (`A-06`).
private final class ActiveRecognitionSink: @unchecked Sendable {
    private let lock = NSLock()
    private var currentRequest: SFSpeechAudioBufferRecognitionRequest?

    func replace(with request: SFSpeechAudioBufferRecognitionRequest?) -> SFSpeechAudioBufferRecognitionRequest? {
        lock.lock()
        let previous = currentRequest
        currentRequest = request
        lock.unlock()
        return previous
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let req = currentRequest
        lock.unlock()
        req?.append(buffer)
    }
}

@MainActor
final class VoiceCommandService: ObservableObject {
    // MARK: - Singleton

    static let shared = VoiceCommandService()

    // MARK: - Published State

    @Published var state: ListeningState = .idle
    @Published var isListening: Bool = false
    @Published var currentTranscription: String = ""
    @Published var authorizationStatus: SFSpeechRecognizerAuthorizationStatus = .notDetermined
    @Published private(set) var isOnDeviceRecognition: Bool = false
    @Published private(set) var isPTTActive: Bool = false
    @Published private(set) var offlineSpeechWarning: String?

    enum ListeningState: Equatable {
        case idle
        case listening
        case conversationMode
        case processing
    }

    // MARK: - Configuration

    var wakeWord: String { SettingsManager.shared.settings.wakeWord }
    var isWakeWordEnabled: Bool { SettingsManager.shared.settings.wakeWordEnabled }
    var playActivationSound: Bool { SettingsManager.shared.settings.playActivationSound }

    // MARK: - Callbacks

    var onWakeWordDetected: (() -> Void)?
    var onStopCommand: (() -> Void)?
    var onCommandCaptured: ((String) -> Void)?
    var onReadingCommand: ((ReadingCommand) -> Void)?
    var onHealthCheckCommand: (() -> Void)?
    var onInterruption: (() -> Void)?
    var onConversationTimeout: (() -> Void)?

    // MARK: - Barge-in & Playback Control Hooks

    var isBargeInPaused: Bool = false
    var shouldAllowInterrupt: (() -> Bool)?
    var isPausedOrWaitingForNext: (() -> Bool)?
    var shouldSuppressConversationTimeout: (() -> Bool)?

    // MARK: - Speech Recognition (Legacy SFSpeechRecognizer + iOS 26 OnDeviceSpeechEngine)

    private var loggedOnDeviceLocales: Set<String> = []
    private var cachedRecognizer: (identifier: String, recognizer: SFSpeechRecognizer?)?
    private let activeRequestSink = ActiveRecognitionSink()
    let onDeviceSpeechEngine = OnDeviceSpeechEngine()

    private var speechRecognizer: SFSpeechRecognizer? {
        let identifier = Self.recognitionLocaleIdentifier(SettingsManager.shared.settings.recognitionLanguage)
        if let cached = cachedRecognizer, cached.identifier == identifier { return cached.recognizer }
        let recognizer = SFSpeechRecognizer(locale: Locale(identifier: identifier)) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
        cachedRecognizer = (identifier, recognizer)
        let supportsOnDevice = recognizer?.supportsOnDeviceRecognition ?? false
        isOnDeviceRecognition = supportsOnDevice || onDeviceSpeechEngine.isStrictlyOnDevice
        if loggedOnDeviceLocales.insert(identifier).inserted {
            AppLog.info(.voice, "Speech recognizer locale: \(identifier) (on-device: \(supportsOnDevice ? "yes" : "server"))")
            if !supportsOnDevice {
                offlineSpeechWarning = "Chưa tải gói giọng nói offline (\(identifier)). Mở Cài đặt iPhone → Đọc chính tả để tải Tiếng Việt."
            } else {
                offlineSpeechWarning = nil
            }
        }
        return recognizer
    }

    static func recognitionLocaleIdentifier(_ setting: String) -> String {
        switch setting {
        case "vi-VN", "en-US": return setting
        default: return Locale.current.identifier.replacingOccurrences(of: "_", with: "-")
        }
    }

    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var recognitionGeneration = 0
    private var pttTimeoutTask: Task<Void, Never>?
    private var pttCompletion: (() -> Void)?
    private var tapInstalled = false

    // MARK: - Audio Engine

    private var audioEngine: AVAudioEngine?
    private var lastRecognizerRestart = Date.distantPast
    private var wakeWordRestartScheduled = false
    private var consecutiveRestartFailures = 0
    private let minRestartInterval: TimeInterval = 0.6

    var isRecognitionHealthy: Bool {
        isListening && (recognitionTask != nil || onDeviceSpeechEngine.isRunning) && (audioEngine?.isRunning ?? false)
    }

    // MARK: - Timers & VAD

    private var silenceTimer: Timer?
    private var commandTimeoutTimer: Timer?
    private var conversationTimeoutTimer: Timer?
    private var wakeWordCooldownActive: Bool = false

    private let speechDetector = SpeechActivityDetector()
    private var vadCommitPending = false
    private var hasSpokenThisTurn: Bool = false

    // MARK: - Route Stabilization

    nonisolated func markRouteChange() {
        RouteChangeTracker.shared.mark()
    }

    nonisolated func isInStabilizationWindow() -> Bool {
        RouteChangeTracker.shared.isWithinStabilizationWindow()
    }

    nonisolated static func isSilentOrZeroBuffer(_ buffer: AVAudioPCMBuffer) -> Bool {
        if let channels = buffer.floatChannelData {
            let frames = Int(buffer.frameLength)
            let channelCount = Int(buffer.format.channelCount)
            for ch in 0..<channelCount {
                let data = channels[ch]
                for i in 0..<frames {
                    if abs(data[i]) > 0.001 { return false }
                }
            }
            return true
        } else if let channels = buffer.int16ChannelData {
            let frames = Int(buffer.frameLength)
            let channelCount = Int(buffer.format.channelCount)
            for ch in 0..<channelCount {
                let data = channels[ch]
                for i in 0..<frames {
                    if abs(data[i]) > 32 { return false }
                }
            }
            return true
        }
        return false
    }

    // MARK: - Wake Word Variations & Stripping (A-06 tightened; all 4 Lesson 3 variants preserved)

    static let wakeWordVariations: [String] = [
        // English
        "ok vision", "okay vision", "o.k. vision", "o k vision",
        "hey vision", "hi vision",
        // Vietnamese phonetic transcriptions (Lesson 3 required invariants)
        "ô kê vi dơn", "ô kê vi giừn", "ô kê vision",
        "ok vi dơn", "ok vi giừn",
        "vi dơn", "vi giừn",
        "oke vision", "oke vi dơn", "oke vi giừn"
    ]

    /// Short 2-syllable phonetic variants require strict word-boundary matching to eliminate false positives.
    private static let boundaryOnlyVariants: Set<String> = [
        "vi dơn", "vi giừn"
    ]

    private nonisolated static func normalizeForWakeWordMatching(_ text: String) -> String {
        let stripped = text.lowercased().replacingOccurrences(
            of: #"[,\.\!\?;:–—\-]+"#,
            with: " ",
            options: .regularExpression
        )
        return stripped
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func matchesVariant(_ variant: String, in normalized: String, rawLower: String) -> Bool {
        if boundaryOnlyVariants.contains(variant) {
            let padded = " " + normalized + " "
            return padded.contains(" " + variant + " ")
        }
        return rawLower.contains(variant) || normalized.contains(variant)
    }

    static func stripWakeWord(from text: String, defaultWakeWord: String) -> String {
        var variations = wakeWordVariations
        let def = defaultWakeWord.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !def.isEmpty && !variations.contains(def) { variations.append(def) }
        variations.sort { $0.count > $1.count }

        let trimChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",.!?;:-"))
        for v in variations {
            if let r = text.range(of: v, options: .caseInsensitive) {
                if text.distance(from: text.startIndex, to: r.lowerBound) <= 15 {
                    return String(text[r.upperBound...]).trimmingCharacters(in: trimChars)
                }
            }
        }
        let words = text.split(whereSeparator: { $0.isWhitespace })
        if !words.isEmpty {
            let maxPrefixWords = min(words.count, 5)
            for count in stride(from: maxPrefixWords, through: 1, by: -1) {
                let prefix = normalizeForWakeWordMatching(words.prefix(count).joined(separator: " "))
                if variations.contains(where: { prefix.hasSuffix($0) }) {
                    return words.dropFirst(count).joined(separator: " ").trimmingCharacters(in: trimChars)
                }
            }
        }
        return text.trimmingCharacters(in: .whitespaces)
    }

    /// Matches stop intent strictly on `command` (text AFTER the wake word — fixes A-06 echo false stops).
    nonisolated static func isStopPhrase(_ command: String) -> Bool {
        let lower = normalizeForWakeWordMatching(command)
        guard !lower.isEmpty else { return false }
        if lower.contains("video") || lower.contains("stream") { return false }
        let words = lower.split(separator: " ")
        guard words.count <= 4 else { return false }
        let stopPhrases: Set<String> = [
            "stop", "be quiet", "shut up", "silence", "quiet", "enough", "cancel",
            "dừng lại", "dung lai", "thôi", "thoi", "dừng", "dung", "dừng đi", "dung di", "thôi đi", "thoi di"
        ]
        if stopPhrases.contains(lower) { return true }
        return stopPhrases.contains { phrase in
            (" " + lower + " ").contains(" " + phrase + " ")
        }
    }

    nonisolated static func isHealthCheckPhrase(_ command: String) -> Bool {
        let lower = normalizeForWakeWordMatching(command)
        guard !lower.isEmpty else { return false }
        let triggers = [
            "kiểm tra kết nối", "kiem tra ket noi",
            "kiểm tra mạng", "kiem tra mang",
            "kiểm tra kính", "kiem tra kinh",
            "check connection", "health check", "connection check"
        ]
        return triggers.contains { lower.contains($0) }
    }

    // MARK: - Initialization

    private init() {
        authorizationStatus = SFSpeechRecognizer.authorizationStatus()
        setupSpeechDetector()
        setupOnDeviceSpeechEngine()
    }

    func syncAuthorizationStatus() {
        authorizationStatus = SFSpeechRecognizer.authorizationStatus()
    }

    private func setupSpeechDetector() {
        speechDetector.onSpeechStart = { [weak self] in
            guard let self else { return }
            self.vadCommitPending = false
            self.silenceTimer?.invalidate()
            self.silenceTimer = nil
        }
        speechDetector.onSpeechEnd = { [weak self] in
            self?.handleSpeechEnded()
        }
        Task { await speechDetector.start() }
    }

    private func setupOnDeviceSpeechEngine() {
        onDeviceSpeechEngine.onOfflineCapabilityWarning = { [weak self] warning in
            self?.offlineSpeechWarning = warning
        }
        onDeviceSpeechEngine.onTranscript = { [weak self] event in
            self?.handleOnDevicePTTTranscript(event)
        }
    }

    private func handleSpeechEnded() {
        guard !isBargeInPaused else { return }
        guard state == .listening || state == .conversationMode else { return }
        guard hasSpokenThisTurn, !currentTranscription.isEmpty else { return }

        AppLog.debug(.voice, "VAD end-of-speech -> committing in \(Constants.Voice.vadCommitGrace)s: '\(currentTranscription)'", sensitive: true)
        MetricsCollector.shared.markSpeechEnd()
        vadCommitPending = true
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(
            withTimeInterval: Constants.Voice.vadCommitGrace, repeats: false
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.vadCommitPending else { return }
                self.vadCommitPending = false
                self.handleSilenceTimeout()
            }
        }
    }

    // MARK: - Authorization

    func requestAuthorization() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                Task { @MainActor in
                    self.authorizationStatus = status
                    continuation.resume(returning: status == .authorized)
                }
            }
        }
    }

    /// Immediately pauses active voice recognition when iOS audio interruption (`.began` call / Siri) arrives (`A-04`).
    func pauseForAudioInterruption() {
        guard isListening || isPTTActive else { return }
        AppLog.warning(.voice, "Pausing VoiceCommandService due to audio interruption (.began)")
        stopPTTWindow()
        stopListening()
        onInterruption?()
    }

    /// Rebuilds the dead AVAudioEngine cleanly if `mediaserverd` resets while listening.
    func handleMediaServicesReset() {
        let wasListening = isListening
        let previousState = state
        stopPTTWindow()
        stopListening()
        guard wasListening else { return }
        AppLog.warning(.voice, "Rebuilding VoiceCommandService after mediaServicesWereReset (previousState=\(previousState))")
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let self else { return }
            do {
                try self.startListening()
                if previousState == .conversationMode {
                    self.enterConversationMode()
                } else if previousState == .processing {
                    self.enterProcessingState()
                }
            } catch {
                AppLog.error(.voice, "Failed to restart VoiceCommandService after mediaServicesWereReset: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - 6-Second Offline Hold-PTT Window (v4.0 §3C / A-03)

    /// Opens a brief offline push-to-talk command window (default 6s) using iOS 26 `SpeechAnalyzer`
    /// (`OnDeviceSpeechEngine`) or on-device `SFSpeechRecognizer`, then automatically closes and invokes `onFinished`.
    func startPTTWindow(seconds: TimeInterval = 6.0, onFinished: (() -> Void)? = nil) {
        stopPTTWindow()
        pttCompletion = onFinished
        isPTTActive = true
        currentTranscription = ""

        Task { @MainActor [weak self] in
            guard let self else { return }
            let locale = Self.recognitionLocaleIdentifier(SettingsManager.shared.settings.recognitionLanguage)
            let phrases = Self.commandContextualStrings(wakeWord: self.wakeWord)

            if !self.isListening {
                do {
                    try self.startListening()
                } catch {
                    AppLog.warning(.voice, "PTT window could not start audio engine: \(error.localizedDescription)")
                    self.stopPTTWindow()
                    return
                }
            }

            let startedEngine = await self.onDeviceSpeechEngine.start(
                localeIdentifier: locale,
                contextualPhrases: phrases
            )
            self.isOnDeviceRecognition = self.onDeviceSpeechEngine.isStrictlyOnDevice || (self.speechRecognizer?.supportsOnDeviceRecognition ?? false)
            AppLog.info(.voice, "PTT offline command window active (\(Int(seconds))s, engine=\(self.onDeviceSpeechEngine.activeEngineName), started=\(startedEngine))")

            self.pttTimeoutTask?.cancel()
            self.pttTimeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(max(1.0, seconds) * 1_000_000_000))
                guard !Task.isCancelled, let self, self.isPTTActive else { return }
                let captured = self.currentTranscription.trimmingCharacters(in: .whitespacesAndNewlines)
                self.stopPTTWindow()
                if !captured.isEmpty {
                    self.dispatchPTTTranscript(captured, isFinal: true)
                }
            }
        }
    }

    func stopPTTWindow() {
        pttTimeoutTask?.cancel()
        pttTimeoutTask = nil
        let wasActive = isPTTActive
        isPTTActive = false
        let completion = pttCompletion
        pttCompletion = nil

        if onDeviceSpeechEngine.isRunning {
            Task { @MainActor [weak self] in
                await self?.onDeviceSpeechEngine.stop()
            }
        }
        if wasActive {
            completion?()
        }
    }

    private func handleOnDevicePTTTranscript(_ event: OnDeviceTranscriptEvent) {
        guard isPTTActive else { return }
        let cleaned = Self.stripWakeWord(from: event.text, defaultWakeWord: wakeWord)
        currentTranscription = cleaned
        guard !cleaned.isEmpty else { return }

        if dispatchPTTTranscript(cleaned, isFinal: event.isFinal) {
            stopPTTWindow()
        }
    }

    @discardableResult
    private func dispatchPTTTranscript(_ text: String, isFinal: Bool) -> Bool {
        if Self.isHealthCheckPhrase(text) {
            AppLog.info(.voice, "PTT recognized health check command")
            onHealthCheckCommand?()
            return true
        }
        if let readingCmd = ReadingCommand.parse(text) {
            AppLog.info(.voice, "PTT recognized offline reading command: \(readingCmd)")
            onReadingCommand?(readingCmd)
            return true
        }
        if Self.isStopPhrase(text) {
            AppLog.info(.voice, "PTT recognized stop command")
            onStopCommand?()
            return true
        }
        if isFinal {
            AppLog.info(.voice, "PTT captured free-form command (\(text.count) chars)")
            onCommandCaptured?(text)
            return true
        }
        return false
    }

    // MARK: - Start / Stop

    func startListening() throws {
        guard authorizationStatus == .authorized else {
            throw VoiceCommandError.notAuthorized
        }
        guard !isListening else { return }

        audioEngine = AVAudioEngine()
        guard let audioEngine else {
            throw VoiceCommandError.audioEngineUnavailable
        }

        if SessionRecorder.shared.isRecording {
            SessionRecorder.shared.switchToSharedMic()
        }

        state = isWakeWordEnabled ? .idle : .listening

        let request = SFSpeechAudioBufferRecognitionRequest()
        configureRecognitionRequest(request)
        recognitionRequest = request
        _ = activeRequestSink.replace(with: request)

        let inputNode = audioEngine.inputNode
        inputNode.removeTap(onBus: 0)
        let recordingFormat = inputNode.outputFormat(forBus: 0)

        guard recordingFormat.sampleRate > 0, recordingFormat.channelCount > 0 else {
            AppLog.warning(.voice, "Input unavailable (format \(recordingFormat.sampleRate)Hz/\(recordingFormat.channelCount)ch) — skipping listen")
            _ = activeRequestSink.replace(with: nil)
            self.recognitionRequest = nil
            self.audioEngine = nil
            throw VoiceCommandError.audioEngineUnavailable
        }

        markRouteChange()
        let detector = speechDetector
        let sink = activeRequestSink
        let offlineEngine = onDeviceSpeechEngine
        if let reason = OVCatchException({
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { [weak self] buffer, _ in
                if let self, self.isInStabilizationWindow() && Self.isSilentOrZeroBuffer(buffer) {
                    return
                }
                if offlineEngine.isRunning {
                    offlineEngine.appendAudioBuffer(buffer)
                } else {
                    sink.append(buffer)
                }
                detector.feed(buffer)
                SessionRecorder.shared.appendMicAudio(buffer)
            }
        }) {
            AppLog.error(.voice, "installTap failed: \(reason)")
            _ = activeRequestSink.replace(with: nil)
            self.recognitionRequest = nil
            self.audioEngine = nil
            throw VoiceCommandError.audioEngineUnavailable
        }
        tapInstalled = true

        audioEngine.prepare()
        do {
            try audioEngine.start()
            if SessionRecorder.shared.isRecording {
                SessionRecorder.shared.switchToSharedMic()
            }
        } catch {
            AppLog.error(.voice, "Failed to start audio engine: \(error.localizedDescription)")
            audioEngine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
            _ = activeRequestSink.replace(with: nil)
            self.recognitionRequest = nil
            self.audioEngine = nil
            throw VoiceCommandError.audioEngineUnavailable
        }

        startRecognitionTask(for: request)

        isListening = true
        consecutiveRestartFailures = 0
        VoiceCaptureTracker.shared.set(true)
        AppLog.info(.voice, "Started listening - audio engine running (state=\(state), onDevice=\(isOnDeviceRecognition))")
    }

    private func startRecognitionTask(for request: SFSpeechAudioBufferRecognitionRequest) {
        recognitionGeneration += 1
        let generation = recognitionGeneration
        recognitionTask = speechRecognizer?.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self, generation == self.recognitionGeneration else { return }
                self.handleRecognitionResult(result: result, error: error)
                self.restartIfRecognizerEnded(result: result, error: error)
            }
        }
    }

    private static func commandContextualStrings(wakeWord: String) -> [String] {
        var phrases = [
            "Ok Vision", "Okay Vision", "Hey Vision", "Vision",
            "ô kê vi dơn", "ô kê vi giừn", "ô kê vision",
            "ok vi dơn", "ok vi giừn",
            "vi dơn", "vi giừn",
            "oke vision", "oke vi dơn", "oke vi giừn",
            "tạm dừng", "tiếp tục", "tiếp", "đọc lại", "dòng tiếp", "dòng trước",
            "bước tiếp", "bước trước", "đọc lại bước", "đọc bảng biến thiên", "đánh vần vế phải",
            "kiểm tra kết nối", "câu tiếp", "câu trước", "chậm lại", "nhanh lên", "dừng lại", "thôi", "dừng",
            "chụp ảnh", "giải bài này", "giải tiếp", "tính cái này", "bài toán"
        ]
        let trimmedWake = wakeWord.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedWake.isEmpty { phrases.insert(trimmedWake, at: 0) }
        return phrases
    }

    private func configureRecognitionRequest(_ request: SFSpeechAudioBufferRecognitionRequest) {
        request.shouldReportPartialResults = true
        let supportsOnDevice = speechRecognizer?.supportsOnDeviceRecognition ?? false
        isOnDeviceRecognition = supportsOnDevice || onDeviceSpeechEngine.isStrictlyOnDevice
        if supportsOnDevice {
            request.requiresOnDeviceRecognition = true
        }
        request.taskHint = (state == .listening || state == .conversationMode) ? .dictation : .search
        request.contextualStrings = Self.commandContextualStrings(wakeWord: wakeWord)
    }

    func refreshSettings(isSessionActive: Bool) {
        if !isWakeWordEnabled && !isSessionActive && state == .idle {
            if isListening { stopListening() }
            return
        }
        if isWakeWordEnabled && !isListening && authorizationStatus == .authorized {
            try? startListening()
            return
        }
        guard isListening else { return }
        if !isWakeWordEnabled && state == .idle {
            state = .listening
        }
        softResetRecognitionTask()
    }

    /// Resets the recognition transcript buffer between reading segments WITHOUT tearing down the mic tap
    /// or creating a 1-second stabilization blind spot (`A-06`).
    func resetBufferForNewSegment() {
        guard isListening, state == .processing, !isPTTActive else { return }
        guard Date().timeIntervalSince(lastRecognizerRestart) >= minRestartInterval else { return }
        lastRecognizerRestart = Date()
        softResetRecognitionTask()
    }

    private func needsAlwaysOnRecognizer() -> Bool {
        if state == .idle && isWakeWordEnabled { return true }
        if state == .conversationMode { return true }
        if state == .processing && ((shouldAllowInterrupt?() == true) || (isPausedOrWaitingForNext?() == true)) {
            return true
        }
        return false
    }

    private func restartIfRecognizerEnded(result: SFSpeechRecognitionResult?, error: Error?) {
        let ended = (error != nil) || (result?.isFinal ?? false)
        guard ended, isListening, !isPTTActive, needsAlwaysOnRecognizer() else { return }
        if let error {
            AppLog.debug(.voice, "Recognizer ended (\(error.localizedDescription)) — scheduling relaunch")
        }
        scheduleWakeWordRestart()
    }

    private func scheduleWakeWordRestart(delayOverride: TimeInterval? = nil) {
        guard !wakeWordRestartScheduled else { return }
        wakeWordRestartScheduled = true
        let delay = delayOverride ?? max(0, minRestartInterval - Date().timeIntervalSince(lastRecognizerRestart))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.wakeWordRestartScheduled = false
            guard self.isListening, !self.isPTTActive, self.needsAlwaysOnRecognizer() else { return }
            self.lastRecognizerRestart = Date()
            self.softResetRecognitionTask()
        }
    }

    private func handleRestartFailure(_ reason: String) {
        consecutiveRestartFailures += 1
        AppLog.warning(.voice, "Recognition restart failure #\(consecutiveRestartFailures): \(reason)")
        if consecutiveRestartFailures <= 5 && isListening && needsAlwaysOnRecognizer() {
            let delay = min(3.0, 0.8 * Double(consecutiveRestartFailures))
            scheduleWakeWordRestart(delayOverride: delay)
        } else {
            AppLog.error(.voice, "Too many recognition restart failures — resetting listening state")
            stopListening()
        }
    }

    func stopListening() {
        pttTimeoutTask?.cancel()
        pttTimeoutTask = nil
        isPTTActive = false
        pttCompletion = nil

        recognitionGeneration += 1
        recognitionTask?.cancel()
        recognitionTask = nil
        let previous = activeRequestSink.replace(with: nil)
        previous?.endAudio()
        recognitionRequest?.endAudio()
        recognitionRequest = nil

        if onDeviceSpeechEngine.isRunning {
            Task { @MainActor [weak self] in
                await self?.onDeviceSpeechEngine.stop()
            }
        }

        audioEngine?.inputNode.removeTap(onBus: 0)
        tapInstalled = false
        audioEngine?.stop()
        audioEngine = nil

        speechDetector.reset()
        vadCommitPending = false

        silenceTimer?.invalidate(); silenceTimer = nil
        commandTimeoutTimer?.invalidate(); commandTimeoutTimer = nil
        conversationTimeoutTimer?.invalidate(); conversationTimeoutTimer = nil

        isListening = false
        VoiceCaptureTracker.shared.set(false)
        state = .idle
        currentTranscription = ""
        hasSpokenThisTurn = false
        AppLog.info(.voice, "Stopped listening")
    }

    func enterConversationMode() {
        // T8.2: update state BEFORE reset so taskHint switches to `.dictation`.
        state = .conversationMode
        hasSpokenThisTurn = false
        currentTranscription = ""
        softResetRecognitionTask()
        startConversationTimeout()
        AppLog.info(.voice, "Entered conversation mode")
    }

    func enterProcessingState() {
        guard isListening else { return }
        state = .processing
        conversationTimeoutTimer?.invalidate()
        conversationTimeoutTimer = nil
        silenceTimer?.invalidate()
        silenceTimer = nil
        currentTranscription = ""
        hasSpokenThisTurn = false
    }

    /// Fast, zero-blind-spot recognition reset (`A-06`): keeps the live `AVAudioEngine` tap intact
    /// whenever the engine is running, falling back to full engine recovery only if it actually stopped.
    private func softResetRecognitionTask() {
        guard isListening else { return }

        guard let audioEngine else {
            handleRestartFailure("audioEngine is nil")
            return
        }

        if !audioEngine.isRunning || !tapInstalled {
            restartRecognitionEngineAndTap()
            return
        }

        recognitionGeneration += 1
        recognitionTask?.cancel()
        recognitionTask = nil

        let newRequest = SFSpeechAudioBufferRecognitionRequest()
        configureRecognitionRequest(newRequest)
        let oldRequest = activeRequestSink.replace(with: newRequest)
        oldRequest?.endAudio()
        recognitionRequest = newRequest

        consecutiveRestartFailures = 0
        startRecognitionTask(for: newRequest)
        AppLog.debug(.voice, "Soft-reset recognition task in place (zero tap reinstall blind spot)")
        MetricsCollector.shared.count("recognition_restart")
    }

    private func restartRecognitionEngineAndTap() {
        guard isListening else { return }

        recognitionGeneration += 1
        recognitionTask?.cancel()
        recognitionTask = nil
        let oldRequest = activeRequestSink.replace(with: nil)
        oldRequest?.endAudio()
        recognitionRequest = nil

        audioEngine?.inputNode.removeTap(onBus: 0)
        tapInstalled = false

        guard let audioEngine else {
            handleRestartFailure("audioEngine is nil")
            return
        }

        if !audioEngine.isRunning {
            audioEngine.prepare()
            do {
                try audioEngine.start()
                AppLog.info(.voice, "Engine had stopped (route change) — restarted in place")
            } catch {
                AppLog.error(.voice, "Engine restart failed: \(error.localizedDescription)")
                handleRestartFailure("audioEngine.start threw: \(error.localizedDescription)")
                return
            }
        }

        let inputNode = audioEngine.inputNode
        inputNode.removeTap(onBus: 0)
        let recordingFormat = inputNode.outputFormat(forBus: 0)

        guard recordingFormat.sampleRate > 0, recordingFormat.channelCount > 0 else {
            handleRestartFailure("input format unavailable (\(recordingFormat.sampleRate)Hz/\(recordingFormat.channelCount)ch)")
            return
        }

        let newRequest = SFSpeechAudioBufferRecognitionRequest()
        configureRecognitionRequest(newRequest)
        recognitionRequest = newRequest
        _ = activeRequestSink.replace(with: newRequest)

        markRouteChange()
        speechDetector.reset()
        let detector = speechDetector
        let sink = activeRequestSink
        let offlineEngine = onDeviceSpeechEngine
        if let reason = OVCatchException({
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { [weak self] buffer, _ in
                if let self, self.isInStabilizationWindow() && Self.isSilentOrZeroBuffer(buffer) {
                    return
                }
                if offlineEngine.isRunning {
                    offlineEngine.appendAudioBuffer(buffer)
                } else {
                    sink.append(buffer)
                }
                detector.feed(buffer)
                SessionRecorder.shared.appendMicAudio(buffer)
            }
        }) {
            AppLog.error(.voice, "installTap (reinstall) failed: \(reason)")
            _ = activeRequestSink.replace(with: nil)
            self.recognitionRequest = nil
            handleRestartFailure("installTap exception: \(reason)")
            return
        }
        tapInstalled = true

        consecutiveRestartFailures = 0
        startRecognitionTask(for: newRequest)

        AppLog.debug(.voice, "Restarted audio engine and recognition tap")
        MetricsCollector.shared.count("recognition_restart")
    }

    func exitConversationMode() {
        state = isWakeWordEnabled ? .idle : .listening
        vadCommitPending = false
        silenceTimer?.invalidate(); silenceTimer = nil
        conversationTimeoutTimer?.invalidate(); conversationTimeoutTimer = nil
        hasSpokenThisTurn = false
        softResetRecognitionTask()
        AppLog.info(.voice, "Exited conversation mode")
    }

    private func startConversationTimeout() {
        conversationTimeoutTimer?.invalidate()
        if shouldSuppressConversationTimeout?() == true { return }
        let configured = SettingsManager.shared.settings.conversationTimeout
        let timeout = configured > 0 ? configured : Constants.Voice.conversationTimeout
        conversationTimeoutTimer = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.handleConversationTimeout()
            }
        }
    }

    private func handleConversationTimeout() {
        guard state == .conversationMode else { return }
        if shouldSuppressConversationTimeout?() == true {
            AppLog.debug(.voice, "Conversation timeout suppressed while reading or processing is active")
            return
        }

        if hasSpokenThisTurn {
            AppLog.debug(.voice, "User is speaking, extending conversation")
        } else {
            AppLog.info(.voice, "Conversation timeout — no speech detected")
            exitConversationMode()
            onConversationTimeout?()
        }
    }

    // MARK: - Recognition Handling

    private func handleRecognitionResult(result: SFSpeechRecognitionResult?, error: Error?) {
        guard isListening, !isPTTActive else { return }

        guard let result else {
            if let error {
                let errorMsg = error.localizedDescription
                if !errorMsg.contains("No speech detected") && !errorMsg.contains("canceled") {
                    AppLog.warning(.voice, "Recognition error: \(errorMsg)")
                }
            }
            return
        }

        let transcription = result.bestTranscription.formattedString
        AppLog.debug(.voice, "heard(\(state)): \"\(transcription)\"", sensitive: true)

        switch state {
        case .idle:
            currentTranscription = transcription
            if detectWakeWord(in: transcription) {
                handleWakeWordDetected()
            }

        case .listening, .conversationMode:
            if isBargeInPaused { return }

            let command = Self.stripWakeWord(from: transcription, defaultWakeWord: wakeWord)
            currentTranscription = command

            if Self.isHealthCheckPhrase(command) {
                AppLog.info(.voice, "Recognized health check voice command")
                currentTranscription = ""
                hasSpokenThisTurn = false
                silenceTimer?.invalidate(); silenceTimer = nil
                softResetRecognitionTask()
                onHealthCheckCommand?()
                return
            }

            if command.count > 3 {
                hasSpokenThisTurn = true
                conversationTimeoutTimer?.invalidate()
            }

            resetSilenceTimer()

            if result.isFinal && !command.isEmpty {
                handleCommandComplete(command)
            }

        case .processing:
            // Paused or dictation waitingForNext: app is silent, bare reading commands work WITHOUT wake word.
            if isPausedOrWaitingForNext?() == true {
                let candidate = Self.stripWakeWord(from: transcription, defaultWakeWord: wakeWord)
                if Self.isHealthCheckPhrase(candidate) {
                    AppLog.info(.voice, "Bare health check command while silent")
                    currentTranscription = ""
                    onHealthCheckCommand?()
                    softResetRecognitionTask()
                    return
                }
                if let readingCmd = ReadingCommand.parse(candidate) {
                    AppLog.info(.voice, "Bare reading command while silent: \(readingCmd)")
                    currentTranscription = ""
                    onReadingCommand?(readingCmd)
                    softResetRecognitionTask()
                    return
                }
            }

            let allowInterrupt = shouldAllowInterrupt?() ?? false
            if allowInterrupt && detectWakeWord(in: transcription, bypassCooldown: true) {
                let command = extractCommandAfterWakeWord(transcription, allowAnywhere: true)
                guard !command.isEmpty else { return }

                if Self.isHealthCheckPhrase(command) {
                    AppLog.info(.voice, "Wake-word health check command")
                    currentTranscription = ""
                    hasSpokenThisTurn = false
                    silenceTimer?.invalidate(); silenceTimer = nil
                    onHealthCheckCommand?()
                    softResetRecognitionTask()
                    return
                }

                if let readingCmd = ReadingCommand.parse(command) {
                    AppLog.info(.voice, "Wake-word reading command: \(readingCmd)")
                    currentTranscription = ""
                    hasSpokenThisTurn = false
                    silenceTimer?.invalidate(); silenceTimer = nil
                    onReadingCommand?(readingCmd)
                    softResetRecognitionTask()
                    return
                }

                // A-06: Match stop phrases ONLY on `command` (text AFTER wake word, never echoed TTS before it!).
                if Self.isStopPhrase(command) {
                    AppLog.info(.voice, "Stop phrase during TTS — halting")
                    onStopCommand?()
                    currentTranscription = ""
                    hasSpokenThisTurn = false
                    silenceTimer?.invalidate(); silenceTimer = nil
                    state = isWakeWordEnabled ? .idle : .listening
                    softResetRecognitionTask()
                    return
                }

                // N9: genuine new question mid-reading — preserve verbatim and stop both TTS & Gemini.
                AppLog.info(.voice, "Wake word + new question during TTS — interrupting")
                AppLog.debug(.voice, "Interrupt question: '\(command)'", sensitive: true)
                state = .listening
                isBargeInPaused = false
                currentTranscription = command
                hasSpokenThisTurn = true
                onWakeWordDetected?()
                resetSilenceTimer()

                if result.isFinal {
                    handleCommandComplete(command)
                }
                return
            }
        }
    }

    private func detectWakeWord(in text: String, bypassCooldown: Bool = false) -> Bool {
        guard bypassCooldown || !wakeWordCooldownActive else { return false }

        let lowercased = text.lowercased()
        let normalized = Self.normalizeForWakeWordMatching(text)
        var variations = Self.wakeWordVariations
        let wakeWordLower = wakeWord.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let wakeWordNorm = Self.normalizeForWakeWordMatching(wakeWord)
        if !wakeWordLower.isEmpty && !variations.contains(wakeWordLower) {
            variations.insert(wakeWordLower, at: 0)
        }
        if !wakeWordNorm.isEmpty && !variations.contains(wakeWordNorm) {
            variations.insert(wakeWordNorm, at: 0)
        }

        let detected = variations.contains { Self.matchesVariant($0, in: normalized, rawLower: lowercased) }
        if detected {
            AppLog.debug(.voice, "Detected wake word in: '\(text)'", sensitive: true)
        }
        return detected
    }

    private func extractCommandAfterWakeWord(_ text: String, allowAnywhere: Bool = false) -> String {
        guard allowAnywhere else {
            return Self.stripWakeWord(from: text, defaultWakeWord: wakeWord)
        }
        var variations = Self.wakeWordVariations
        let def = wakeWord.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !def.isEmpty && !variations.contains(def) { variations.append(def) }
        variations.sort { $0.count > $1.count }

        var bestUpper: String.Index?
        for v in variations {
            if let r = text.range(of: v, options: [.caseInsensitive, .backwards]) {
                if bestUpper == nil || r.upperBound > bestUpper! {
                    bestUpper = r.upperBound
                }
            }
        }
        if let bestUpper {
            let trimChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",.!?;:-"))
            return String(text[bestUpper...]).trimmingCharacters(in: trimChars)
        }
        return Self.stripWakeWord(from: text, defaultWakeWord: wakeWord)
    }

    private func handleWakeWordDetected() {
        AppLog.info(.voice, "Wake word detected")
        MetricsCollector.shared.count("wake_word_detected")

        wakeWordCooldownActive = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Constants.Voice.wakeWordCooldown) { [weak self] in
            self?.wakeWordCooldownActive = false
        }

        state = .listening
        currentTranscription = ""
        startCommandTimeout()
        onWakeWordDetected?()
    }

    private func handleCommandComplete(_ text: String) {
        guard !isBargeInPaused else {
            AppLog.debug(.voice, "Ignoring handleCommandComplete because barge-in is paused (TTS active)")
            return
        }

        let command = Self.stripWakeWord(from: text, defaultWakeWord: wakeWord)
        guard !command.isEmpty else { return }

        AppLog.info(.voice, "Command captured (\(command.count) chars)")
        AppLog.debug(.voice, "Command text: \(command)", sensitive: true)
        MetricsCollector.shared.count("command_captured")

        state = .processing
        silenceTimer?.invalidate()
        commandTimeoutTimer?.invalidate()
        vadCommitPending = false
        currentTranscription = ""

        softResetRecognitionTask()
        onCommandCaptured?(command)
    }

    // MARK: - Timers

    private func resetSilenceTimer() {
        guard !speechDetector.isAvailable else { return }
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: Constants.Voice.silenceTimeout, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.handleSilenceTimeout()
            }
        }
    }

    private func handleSilenceTimeout() {
        guard !isBargeInPaused else { return }
        guard state == .listening || state == .conversationMode else { return }

        MetricsCollector.shared.markSpeechEnd()

        if !currentTranscription.isEmpty {
            handleCommandComplete(currentTranscription)
        } else if state == .conversationMode {
            exitConversationMode()
        }
    }

    private func startCommandTimeout() {
        commandTimeoutTimer?.invalidate()
        commandTimeoutTimer = Timer.scheduledTimer(withTimeInterval: Constants.Voice.commandTimeout, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.handleCommandTimeout()
            }
        }
    }

    private func handleCommandTimeout() {
        guard state == .listening else { return }
        AppLog.info(.voice, "Command timeout")

        if !currentTranscription.isEmpty {
            handleCommandComplete(currentTranscription)
        } else {
            state = .idle
            currentTranscription = ""
        }
    }
}

// MARK: - Errors

enum VoiceCommandError: LocalizedError {
    case notAuthorized
    case audioEngineUnavailable
    case requestCreationFailed

    var errorDescription: String? {
        switch self {
        case .notAuthorized: return "Chưa được cấp quyền nhận dạng giọng nói"
        case .audioEngineUnavailable: return "Micro đang bận hoặc không khả dụng"
        case .requestCreationFailed: return "Không tạo được yêu cầu nhận dạng giọng nói"
        }
    }
}

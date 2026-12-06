// OpenVision - ReadingEngine.swift
// @MainActor ObservableObject connecting pure `ReadingMachine` + `VietMathSpeech` to `TTSService`
// (v4.0 §3C True Bookmark Pause/Resume with 600ms A2DP Resume Watchdog, Essay AST Zoom commands,
// Dual-Lane deferred alert injection at segment boundaries, and localized repeat lead-in).

import Foundation
import Combine

struct SpokenPieceLog: Identifiable, Equatable {
    let id = UUID()
    let segmentID: Int
    let text: String
    let isMath: Bool
    let rate: Float
}

@MainActor
final class ReadingEngine: ObservableObject {
    static let shared = ReadingEngine()

    // MARK: - Published UI state

    @Published private(set) var state: ReadingState = .idle
    @Published private(set) var plan: ReadingPlan?
    @Published private(set) var currentSegmentIndex: Int = 0
    @Published private(set) var currentPieceIndex: Int = 0
    @Published private(set) var bookmark: ReadingBookmark?
    @Published private(set) var currentPieceText: String = ""
    @Published private(set) var currentWordRange: NSRange?
    @Published private(set) var liveRateMultiplier: Float = 1.0
    @Published private(set) var lastWarnings: [String] = []
    @Published private(set) var spokenLog: [SpokenPieceLog] = []

    // MARK: - Callbacks

    var onSegmentStarted: ((Int) -> Void)?
    var onWaitingForNext: (() -> Void)?
    var onReadingFinished: (() -> Void)?
    var onWillStartSpeaking: (() -> Void)?
    var onHealthCheckRequested: (() -> Void)?
    var onCaptureNextPageRequested: (() -> Void)?

    /// Optional injectable route-recovery hook invoked by the 600ms True Bookmark Resume watchdog.
    /// Defaults to `AudioSessionManager.shared.verifyLivePlaybackRoute(...)` when nil.
    var onNeedAudioRouteRecoveryForResume: (() async -> Void)?

    /// Watchdog window (default 600ms) waiting for `AVSpeechSynthesizer.continueSpeaking()` to actually resume
    /// after a pause before re-activating A2DP and re-speaking the bookmarked piece cleanly (§3C).
    var resumeWatchdogSeconds: TimeInterval = 0.60

    // MARK: - Dependencies

    private let synthesizer: SpeechSynthesizing
    private var machine = ReadingMachine()
    private var autoContinueTask: Task<Void, Never>?
    private var resumeWatchdogTask: Task<Void, Never>?
    private var resumeEpoch: UInt64 = 0
    private var awaitingResumeConfirmation = false
    private var currentCharOffset: Int = 0
    private var pendingLeadIn: (text: String, languageCode: String)?

    init(synthesizer: SpeechSynthesizing? = nil) {
        self.synthesizer = synthesizer ?? TTSService.shared
        wireSynthesizer()
    }

    private func wireSynthesizer() {
        synthesizer.onUtteranceFinished = { [weak self] in
            self?.confirmResumeSucceeded()
            self?.handleUtteranceFinished()
        }
        synthesizer.onWordRange = { [weak self] range, text in
            guard let self, self.state == .reading else { return }
            self.confirmResumeSucceeded()
            self.currentPieceText = text
            self.currentWordRange = range
            self.currentCharOffset = range.location
            self.machine.updateBookmarkCharOffset(range.location)
            self.bookmark = self.machine.bookmark
        }
        synthesizer.onPauseChanged = { [weak self] paused in
            guard let self else { return }
            if !paused {
                self.confirmResumeSucceeded()
            }
            self.machine.syncExternalPause(paused)
            self.state = self.machine.state
        }
    }

    // MARK: - Computed helpers

    var isActive: Bool { state.isActive }
    var currentSegment: ReadingSegment? { machine.currentSegment }

    /// Active interaction mode consumed by `ModeAwareGlassesRouter` (§3C).
    var interactionContext: ReadingInteractionContext {
        ReadingInteractionContext.from(readingState: state, answerType: plan?.answerType)
    }

    var progressLabel: String? {
        guard let plan, !plan.segments.isEmpty else { return nil }
        let current = min(currentSegmentIndex + 1, plan.segments.count)
        return "\(current)/\(plan.segments.count)"
    }

    var rateBadgeText: String {
        let rounded = (liveRateMultiplier * 100).rounded() / 100
        if abs(rounded - rounded.rounded()) < 0.005 {
            return "\(Int(rounded.rounded()))×"
        }
        let formatted = String(format: "%.2f", rounded)
            .replacingOccurrences(of: #"0+$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: ".", with: ",")
        return "\(formatted)×"
    }

    /// Returns a repeat lead-in announcement strictly matching `plan.languageCode`.
    nonisolated static func localizedRepeatLeadIn(for languageCode: String) -> String {
        languageCode.lowercased().hasPrefix("vi") ? "Đọc lại đáp án." : "Repeating the answer."
    }

    // MARK: - Configuration from Settings

    static func config(from settings: AppSettings) -> ReadingConfig {
        ReadingConfig(
            speechRate: settings.clampedSpeechRate,
            mcqRate: settings.clampedMcqRate,
            essayRate: settings.clampedEssayRate,
            pauseBetweenAnswers: settings.clampedPauseBetweenAnswers,
            pauseBetweenLines: settings.clampedPauseBetweenLines,
            readLineNumbers: settings.readLineNumbers,
            mathRateFactor: settings.clampedMathRateFactor,
            pauseAfterFormula: settings.clampedPauseAfterFormula,
            dictationMode: settings.dictationMode,
            dictationAutoContinue: settings.clampedDictationAutoContinue,
            repeatFormulaInDictation: settings.repeatFormulaInDictation,
            mathStyle: settings.mathReadingStyle,
            bluetoothLeadIn: TTSService.bluetoothLeadIn
        )
    }

    func refreshConfigFromSettings() {
        let settings = SettingsManager.shared.settings
        machine.updateConfig(Self.config(from: settings))
        if !settings.dictationMode && state == .waitingForNext {
            resume()
        }
    }

    // MARK: - Plan lifecycle

    func start(plan: ReadingPlan, startingAt index: Int = 0, leadIn: String? = nil) {
        cancelResumeWatchdog()
        spokenLog.removeAll()
        currentPieceText = ""
        currentWordRange = nil
        currentCharOffset = 0
        pendingLeadIn = leadIn.map { ($0, plan.languageCode) }
        let cfg = Self.config(from: SettingsManager.shared.settings)
        AppLog.info(.reading, "Start plan type=\(plan.answerType.rawValue) lang=\(plan.languageCode) segments=\(plan.segments.count) complete=\(plan.isComplete) startAt=\(index)")
        if !plan.segments.isEmpty {
            onWillStartSpeaking?()
        }
        let effects = machine.start(plan: plan, config: cfg, startingAt: index)
        syncAndRun(effects)
    }

    func append(_ segments: [ReadingSegment], answerType: AnswerType? = nil) {
        if !segments.isEmpty && !state.isActive {
            onWillStartSpeaking?()
        }
        let effects = machine.append(segments, answerType: answerType)
        syncAndRun(effects)
    }

    func finishAppending(answerType: AnswerType? = nil) {
        let effects = machine.finishAppending(answerType: answerType)
        syncAndRun(effects)
    }

    /// Replays a stored History answer offline using current math & speed settings (T5.5).
    func replay(record: ReadingRecord, startingAt index: Int = 0) {
        let plan = ReadingPlan(record: record)
        Task { @MainActor in
            await AudioSessionManager.shared.ensurePlaybackRouteAsync(
                preferGlasses: SettingsManager.shared.settings.preferGlassesMic
            )
            self.start(plan: plan, startingAt: index)
        }
    }

    // MARK: - Controls & True Bookmark Pause/Resume (§3C)

    func pause() {
        cancelResumeWatchdog()
        AppLog.info(.reading, "Pause at bookmark (segment=\(currentSegmentIndex), piece=\(currentPieceIndex), charOffset=\(currentCharOffset))")
        syncAndRun(machine.pauseAtBookmark(charOffset: currentCharOffset))
    }

    func resume() {
        let wasPaused = (state == .paused)
        AppLog.info(.reading, "Resume (fromPaused=\(wasPaused), bookmark=\(String(describing: machine.bookmark)))")
        machine.updateConfig(Self.config(from: SettingsManager.shared.settings))
        onWillStartSpeaking?()

        if wasPaused {
            resumeEpoch &+= 1
            let epoch = resumeEpoch
            awaitingResumeConfirmation = true
            let effects = machine.resumeFromBookmark(forceRestartPiece: false)
            syncAndRun(effects, resumeAttemptEpoch: epoch)
        } else {
            cancelResumeWatchdog()
            syncAndRun(machine.resume())
        }
    }

    func togglePauseResume() {
        switch state {
        case .reading: pause()
        case .paused, .waitingForNext, .finished: resume()
        case .idle:
            if plan != nil { repeatLastAnswerFromBeginning() }
        }
    }

    func next() {
        cancelResumeWatchdog()
        AppLog.info(.reading, "Next segment")
        onWillStartSpeaking?()
        syncAndRun(machine.next())
    }

    func previous() {
        cancelResumeWatchdog()
        AppLog.info(.reading, "Previous segment")
        onWillStartSpeaking?()
        syncAndRun(machine.previous())
    }

    func repeatCurrent() {
        cancelResumeWatchdog()
        AppLog.info(.reading, "Repeat current segment")
        machine.updateConfig(Self.config(from: SettingsManager.shared.settings))
        onWillStartSpeaking?()
        syncAndRun(machine.repeatCurrent())
    }

    /// Replays the current segment at 0.70x with explicit bracket math speech (consecutive double-tap §3C).
    func repeatSlowExplicit(rateMultiplier: Float = 0.70) {
        cancelResumeWatchdog()
        AppLog.info(.reading, "Repeat current segment slow + explicit brackets (\(rateMultiplier)x)")
        machine.updateConfig(Self.config(from: SettingsManager.shared.settings))
        onWillStartSpeaking?()
        syncAndRun(machine.repeatSlowExplicit(rateMultiplier: rateMultiplier))
    }

    /// Repeats the active plan from the beginning with a lead-in strictly matching `plan.languageCode`.
    func repeatLastAnswerFromBeginning() {
        guard let plan else { return }
        let leadIn = Self.localizedRepeatLeadIn(for: plan.languageCode)
        restartFromBeginning(leadIn: leadIn)
    }

    func restartFromBeginning(leadIn: String? = nil) {
        cancelResumeWatchdog()
        AppLog.info(.reading, "Restart from beginning")
        if let leadIn, let lang = plan?.languageCode {
            pendingLeadIn = (leadIn, lang)
        } else {
            pendingLeadIn = nil
        }
        machine.updateConfig(Self.config(from: SettingsManager.shared.settings))
        onWillStartSpeaking?()
        syncAndRun(machine.restartFromBeginning())
    }

    func jump(to index: Int) {
        cancelResumeWatchdog()
        AppLog.info(.reading, "Jump to segment index \(index)")
        onWillStartSpeaking?()
        syncAndRun(machine.jump(to: index))
    }

    func jump(toNumber number: Int, scope: ReadingCommand.JumpScope = .any) {
        cancelResumeWatchdog()
        AppLog.info(.reading, "Jump to item #\(number) (\(scope))")
        onWillStartSpeaking?()
        syncAndRun(machine.jump(toNumber: number, scope: scope))
    }

    func stop() {
        cancelResumeWatchdog()
        AppLog.info(.reading, "Stop reading (plan preserved)")
        pendingLeadIn = nil
        syncAndRun(machine.stop())
    }

    func setRateMultiplier(_ multiplier: Float) {
        cancelResumeWatchdog()
        AppLog.info(.reading, "Set rate multiplier \(multiplier)x")
        syncAndRun(machine.setRateMultiplier(multiplier))
    }

    func cycleRate() {
        let presets = ReadingMachine.ratePresets
        if let idx = presets.firstIndex(where: { abs($0 - liveRateMultiplier) < 0.01 }) {
            setRateMultiplier(presets[(idx + 1) % presets.count])
        } else {
            setRateMultiplier(1.0)
        }
    }

    func stepRate(faster: Bool) {
        cancelResumeWatchdog()
        syncAndRun(machine.stepRate(faster: faster))
    }

    func toggleDictationMode() {
        SettingsManager.shared.settings.dictationMode.toggle()
        refreshConfigFromSettings()
    }

    // MARK: - Essay Math Structural & AST Zoom Controls (v4.0)

    func readSummary() {
        cancelResumeWatchdog()
        onWillStartSpeaking?()
        syncAndRun(machine.readSummary())
    }

    func readVariationTable() {
        cancelResumeWatchdog()
        onWillStartSpeaking?()
        syncAndRun(machine.readVariationTable())
    }

    func readLHS() {
        cancelResumeWatchdog()
        onWillStartSpeaking?()
        syncAndRun(machine.readLHS())
    }

    func readRHS() {
        cancelResumeWatchdog()
        onWillStartSpeaking?()
        syncAndRun(machine.readRHS())
    }

    func readNumerator() {
        cancelResumeWatchdog()
        onWillStartSpeaking?()
        syncAndRun(machine.readNumerator())
    }

    func readDenominator() {
        cancelResumeWatchdog()
        onWillStartSpeaking?()
        syncAndRun(machine.readDenominator())
    }

    func spellCurrentExpression(rhsOnly: Bool = false) {
        cancelResumeWatchdog()
        onWillStartSpeaking?()
        syncAndRun(machine.spellCurrentExpression(rhsOnly: rhsOnly))
    }

    func jumpToFinal() {
        cancelResumeWatchdog()
        onWillStartSpeaking?()
        syncAndRun(machine.jumpToFinal())
    }

    func apply(_ command: ReadingCommand) {
        switch command {
        case .pause: pause()
        case .resume: resume()
        case .next: next()
        case .previous: previous()
        case .jump(let n, let scope): jump(toNumber: n, scope: scope)
        case .repeatCurrent: repeatCurrent()
        case .restart: restartFromBeginning()
        case .slower: stepRate(faster: false)
        case .faster: stepRate(faster: true)
        case .stop: stop()
        case .summary: readSummary()
        case .readVariationTable: readVariationTable()
        case .readLHS: readLHS()
        case .readRHS: readRHS()
        case .readNumerator: readNumerator()
        case .readDenominator: readDenominator()
        case .spellCurrentExpression(let rhsOnly): spellCurrentExpression(rhsOnly: rhsOnly)
        case .readExplicitBrackets: repeatSlowExplicit()
        case .jumpToFinal: jumpToFinal()
        case .healthCheck: onHealthCheckRequested?()
        case .captureNextPage: onCaptureNextPageRequested?()
        }
    }

    // MARK: - True Bookmark 600ms Resume Watchdog (§3C)

    private func armResumeWatchdog(expectedEpoch: UInt64) {
        resumeWatchdogTask?.cancel()
        let waitNanos = UInt64(max(0.05, resumeWatchdogSeconds) * 1_000_000_000)
        resumeWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: waitNanos)
            guard !Task.isCancelled, let self else { return }
            guard self.awaitingResumeConfirmation, self.resumeEpoch == expectedEpoch, self.state == .reading else { return }
            await self.recoverStalledResumeFromBookmark(expectedEpoch: expectedEpoch)
        }
    }

    private func confirmResumeSucceeded() {
        guard awaitingResumeConfirmation else { return }
        awaitingResumeConfirmation = false
        resumeWatchdogTask?.cancel()
        resumeWatchdogTask = nil
    }

    private func cancelResumeWatchdog() {
        resumeEpoch &+= 1
        awaitingResumeConfirmation = false
        resumeWatchdogTask?.cancel()
        resumeWatchdogTask = nil
    }

    private func recoverStalledResumeFromBookmark(expectedEpoch: UInt64) async {
        guard awaitingResumeConfirmation, resumeEpoch == expectedEpoch, state == .reading else { return }
        awaitingResumeConfirmation = false
        resumeWatchdogTask = nil

        AppLog.warning(.reading, "True Bookmark Resume watchdog fired — re-activating live A2DP route & continuing from bookmarked piece (\(String(describing: machine.bookmark)))")
        if let customRecover = onNeedAudioRouteRecoveryForResume {
            await customRecover()
        } else {
            _ = await AudioSessionManager.shared.verifyLivePlaybackRoute(
                preferGlasses: SettingsManager.shared.settings.preferGlassesMic,
                isMicActive: VoiceCommandService.shared.isListening
            )
        }

        guard resumeEpoch == expectedEpoch, state == .reading else { return }
        let recoveryEffects = machine.resumeFromBookmark(forceRestartPiece: true)
        syncAndRun(recoveryEffects)
    }

    // MARK: - Effect execution

    private func handleUtteranceFinished() {
        guard state == .reading else { return }
        currentWordRange = nil
        currentCharOffset = 0
        syncAndRun(machine.utteranceFinished())
    }

    private func syncAndRun(_ effects: [ReadingEffect], resumeAttemptEpoch: UInt64? = nil) {
        let previousState = state
        state = machine.state
        plan = machine.plan
        currentSegmentIndex = machine.currentSegmentIndex
        currentPieceIndex = machine.currentPieceIndex
        bookmark = machine.bookmark
        liveRateMultiplier = machine.liveRateMultiplier
        lastWarnings = machine.lastWarnings

        if previousState != .waitingForNext && state == .waitingForNext {
            onWaitingForNext?()
        }

        for effect in effects {
            switch effect {
            case .speak(let utterance):
                // Safe non-preempting lead-in on the answer lane (never calls stop() on the answer).
                if let leadIn = pendingLeadIn {
                    pendingLeadIn = nil
                    (synthesizer as? TTSService)?.enqueueAnswerLeadIn(leadIn.text, languageCode: leadIn.languageCode)
                }
                currentPieceText = utterance.text
                currentWordRange = nil
                currentCharOffset = 0
                spokenLog.append(SpokenPieceLog(
                    segmentID: utterance.segmentID,
                    text: utterance.text,
                    isMath: utterance.isMath,
                    rate: utterance.rate
                ))
                MetricsCollector.shared.markTTSRequested()
                synthesizer.speakPiece(utterance)

            case .stopSpeech:
                currentWordRange = nil
                synthesizer.stop()

            case .pauseSpeech:
                synthesizer.pause()

            case .resumeSpeech:
                if let tts = synthesizer as? TTSService {
                    let resumed = tts.continueSpeakingReturningSuccess()
                    if let epoch = resumeAttemptEpoch {
                        if !resumed {
                            // Synthesizer already dropped the paused utterance (long Bluetooth A2DP pause):
                            // recover immediately from the saved bookmark without even waiting 600ms!
                            Task { @MainActor [weak self] in
                                await self?.recoverStalledResumeFromBookmark(expectedEpoch: epoch)
                            }
                        } else {
                            armResumeWatchdog(expectedEpoch: epoch)
                        }
                    }
                } else {
                    synthesizer.continueSpeaking()
                    if let epoch = resumeAttemptEpoch {
                        armResumeWatchdog(expectedEpoch: epoch)
                    }
                }

            case .startAutoContinueTimer(let seconds):
                autoContinueTask?.cancel()
                autoContinueTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                    guard !Task.isCancelled, let self, self.state == .waitingForNext else { return }
                    self.resume()
                }

            case .cancelAutoContinueTimer:
                autoContinueTask?.cancel()
                autoContinueTask = nil

            case .segmentChanged(let index):
                // Dual-Lane §3E: inject any high-priority deferred network alert cleanly at segment pause
                // without ever calling stop() on an active sentence.
                if pendingLeadIn == nil,
                   let deferredAlert = (synthesizer as? TTSService)?.consumeNextDeferredStatusCue(),
                   let lang = plan?.languageCode {
                    pendingLeadIn = (deferredAlert, lang)
                }
                onSegmentStarted?(index)

            case .didFinish:
                cancelResumeWatchdog()
                currentWordRange = nil
                onReadingFinished?()
            }
        }
    }
}

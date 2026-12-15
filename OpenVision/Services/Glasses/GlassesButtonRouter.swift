// OpenVision - GlassesButtonRouter.swift
// Pure button gesture classification, hardware contact-bounce deduplication, and
// Mode-Aware Active-Reading action routing (v4.0 §3C) for Ray-Ban Meta Capture/Action/Touchpad inputs.

import Foundation

enum GlassesButtonPress: String, Equatable, Sendable {
    case shortPress
    case hold
    case doublePress
}

/// Optional capacitive temple touchpad swipe direction (`MWDATInputs` `.nav`).
enum GlassesSwipeDirection: String, Equatable, Sendable {
    case forward
    case backward
}

/// Active reading interaction mode driving context-sensitive glasses controls (§3C).
enum ReadingInteractionContext: String, Equatable, Sendable {
    case idle
    case readingMCQ
    case readingEssay
    case waitingForDictationNext

    /// Derives the interaction context from current `ReadingState` and `AnswerType`.
    static func from(readingState: ReadingState, answerType: AnswerType?) -> ReadingInteractionContext {
        switch readingState {
        case .waitingForNext:
            return .waitingForDictationNext
        case .reading, .paused:
            return answerType == .mcq ? .readingMCQ : .readingEssay
        case .idle, .finished:
            return .idle
        }
    }
}

/// High-level action resolved by `ModeAwareGlassesRouter` across idle and active-reading states.
enum ResolvedGlassesAction: Equatable, Sendable {
    case captureAndSolve
    case captureAndListen
    case captureOnly
    case forceReplayLastAnswer
    case runConnectionHealthCheck
    case togglePauseResume
    case dictationNext
    case replayCurrent
    case replaySlowExplicit
    case startVoiceCommandPTT(seconds: TimeInterval)
    case nextStep
    case previousStep
    case none
}

enum GlassesWorkflowPolicy {
    static func action(for press: GlassesButtonPress, settings: AppSettings) -> GlassesButtonAction {
        if settings.useCustomButtonMapping {
            switch press {
            case .shortPress: return settings.shortPressAction
            case .hold: return settings.holdAction
            case .doublePress: return settings.doublePressAction
            }
        }
        switch press {
        case .shortPress: return settings.usageMode.defaultShortPressAction
        case .hold: return settings.usageMode.defaultHoldAction
        case .doublePress: return settings.usageMode.defaultDoublePressAction
        }
    }
}

/// Mode-Aware glasses button & swipe router (§3C):
/// - Idle: Single = captureAndSolve (Study) / captureAndListen (General), Double = forceReplayLastAnswer, Hold = runConnectionHealthCheck.
/// - Reading MCQ: Single = togglePauseResume, Double = replayCurrent, Hold = 6s offline PTT.
/// - Reading Essay: Single = togglePauseResume (or dictationNext when waiting), Double = replayCurrent (consecutive double -> replaySlowExplicit 0.70x), Hold = 6s offline PTT.
/// - Touchpad Swipe (when active): forward = nextStep, backward = previousStep.
struct ModeAwareGlassesRouter: Sendable {
    static let defaultPTTSeconds: TimeInterval = 6.0
    static let defaultConsecutiveDoubleTapWindow: TimeInterval = 4.5

    let pttSeconds: TimeInterval
    let consecutiveDoubleTapWindow: TimeInterval
    private var lastEssayDoublePressAt: Date?

    init(
        pttSeconds: TimeInterval = ModeAwareGlassesRouter.defaultPTTSeconds,
        consecutiveDoubleTapWindow: TimeInterval = ModeAwareGlassesRouter.defaultConsecutiveDoubleTapWindow
    ) {
        self.pttSeconds = max(1.0, pttSeconds)
        self.consecutiveDoubleTapWindow = max(0.5, consecutiveDoubleTapWindow)
    }

    mutating func resetDoubleTapChain() {
        lastEssayDoublePressAt = nil
    }

    mutating func route(
        press: GlassesButtonPress,
        context: ReadingInteractionContext,
        settings: AppSettings,
        now: Date = Date()
    ) -> ResolvedGlassesAction {
        switch context {
        case .idle:
            lastEssayDoublePressAt = nil
            return routeIdle(press: press, settings: settings)

        case .readingMCQ:
            lastEssayDoublePressAt = nil
            switch press {
            case .shortPress:
                return .togglePauseResume
            case .doublePress:
                return .replayCurrent
            case .hold:
                return .startVoiceCommandPTT(seconds: pttSeconds)
            }

        case .readingEssay:
            switch press {
            case .shortPress:
                lastEssayDoublePressAt = nil
                return .togglePauseResume
            case .doublePress:
                return resolveEssayDoublePress(now: now)
            case .hold:
                lastEssayDoublePressAt = nil
                return .startVoiceCommandPTT(seconds: pttSeconds)
            }

        case .waitingForDictationNext:
            switch press {
            case .shortPress:
                lastEssayDoublePressAt = nil
                return .dictationNext
            case .doublePress:
                return resolveEssayDoublePress(now: now)
            case .hold:
                lastEssayDoublePressAt = nil
                return .startVoiceCommandPTT(seconds: pttSeconds)
            }
        }
    }

    func routeSwipe(
        _ direction: GlassesSwipeDirection,
        context: ReadingInteractionContext
    ) -> ResolvedGlassesAction {
        switch context {
        case .idle:
            return .none
        case .readingMCQ, .readingEssay, .waitingForDictationNext:
            switch direction {
            case .forward: return .nextStep
            case .backward: return .previousStep
            }
        }
    }

    private mutating func resolveEssayDoublePress(now: Date) -> ResolvedGlassesAction {
        if let previous = lastEssayDoublePressAt,
           now.timeIntervalSince(previous) >= 0,
           now.timeIntervalSince(previous) <= consecutiveDoubleTapWindow {
            lastEssayDoublePressAt = nil
            return .replaySlowExplicit
        }
        lastEssayDoublePressAt = now
        return .replayCurrent
    }

    private func routeIdle(press: GlassesButtonPress, settings: AppSettings) -> ResolvedGlassesAction {
        if settings.useCustomButtonMapping {
            let mapped = GlassesWorkflowPolicy.action(for: press, settings: settings)
            return Self.mapLegacyAction(mapped)
        }
        switch press {
        case .shortPress:
            return settings.usageMode == .general ? .captureAndListen : .captureAndSolve
        case .doublePress:
            return .forceReplayLastAnswer
        case .hold:
            return .runConnectionHealthCheck
        }
    }

    private static func mapLegacyAction(_ action: GlassesButtonAction) -> ResolvedGlassesAction {
        switch action {
        case .captureAndSolve: return .captureAndSolve
        case .captureAndListen: return .captureAndListen
        case .repeatAnswer: return .forceReplayLastAnswer
        case .capture: return .captureOnly
        case .none: return .none
        }
    }
}

/// Hardware input deduplicator with configurable contact-bounce window.
/// `GlassesManager` uses `hardwareDefault()` (150ms contact-bounce window); default `init(debounceWindowMs: 0)`
/// preserves exact-timestamp deduplication for legacy callers.
struct GlassesInputDeduplicator: Sendable {
    static let defaultContactBounceWindowMs: Int64 = 150

    let debounceWindowMs: Int64
    private var lastTimestamps: [String: Int64] = [:]

    init(debounceWindowMs: Int64 = 0) {
        self.debounceWindowMs = max(0, debounceWindowMs)
    }

    static func hardwareDefault() -> GlassesInputDeduplicator {
        GlassesInputDeduplicator(debounceWindowMs: defaultContactBounceWindowMs)
    }

    mutating func shouldAccept(channel: String, timestampMs: Int64) -> Bool {
        guard timestampMs > 0 else { return true }
        if let previous = lastTimestamps[channel] {
            if previous == timestampMs {
                return false
            }
            if debounceWindowMs > 0 {
                let delta = timestampMs - previous
                if delta >= 0 && delta < debounceWindowMs {
                    return false
                }
            }
        }
        lastTimestamps[channel] = timestampMs
        return true
    }

    mutating func reset() {
        lastTimestamps.removeAll()
    }
}

@MainActor
final class ActionButtonPressDetector {
    let doublePressWindow: TimeInterval
    var onPressClassified: ((GlassesButtonPress) -> Void)?

    private var pendingSingleTask: Task<Void, Never>?
    private var lastPressAt: Date?

    init(doublePressWindow: TimeInterval = 0.38) {
        self.doublePressWindow = doublePressWindow
    }

    func registerPress(at now: Date = Date()) {
        if let previous = lastPressAt, now.timeIntervalSince(previous) <= doublePressWindow {
            pendingSingleTask?.cancel()
            pendingSingleTask = nil
            lastPressAt = nil
            onPressClassified?(.doublePress)
            return
        }

        lastPressAt = now
        pendingSingleTask?.cancel()
        let waitNanos = UInt64(max(0.05, doublePressWindow) * 1_000_000_000)
        pendingSingleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: waitNanos)
            guard !Task.isCancelled, let self else { return }
            self.pendingSingleTask = nil
            self.lastPressAt = nil
            self.onPressClassified?(.shortPress)
        }
    }

    func reset() {
        pendingSingleTask?.cancel()
        pendingSingleTask = nil
        lastPressAt = nil
    }
}

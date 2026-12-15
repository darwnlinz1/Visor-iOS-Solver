// OpenVision - AppSettings.swift
// Settings data model with forward-compatible Codable persistence (PLAN.md §4.6, N18, v4.0).
// Every enum-like preference either decodes unknown strings safely or is stored as a raw String,
// and every field uses `decodeIfPresent` so older or future settings.json files never wipe saved settings.

import Foundation

/// What a press of the glasses' capture / action button does (Meta DAT Inputs, experimental).
enum GlassesButtonAction: String, CaseIterable, Identifiable, Sendable {
    /// Take a photo and solve it right away with the short Study prompt — no need to speak.
    case captureAndSolve
    /// Take a photo and immediately open the mic so the wearer can speak any free-form command.
    case captureAndListen
    /// Read the last answer again from the beginning.
    case repeatAnswer
    /// Take a photo silently and cache it for the next question.
    case capture
    /// Do nothing.
    case none

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .captureAndSolve: return "Chụp và gửi prompt giải bài"
        case .captureAndListen: return "Chụp ảnh & mở mic nghe lệnh"
        case .repeatAnswer: return "Đọc lại câu trả lời cũ"
        case .capture: return "Chỉ chụp ảnh (chờ hỏi sau)"
        case .none: return "Không làm gì"
        }
    }
}

extension GlassesButtonAction: Codable {
    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = GlassesButtonAction(rawValue: raw) ?? .capture
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// App settings persisted to Documents/settings.json (API keys live in Keychain; see SettingsSecrets).
struct AppSettings: Codable, Equatable {
    // MARK: - Gemini

    /// Google Gemini API key(s) — several may be entered, comma-separated (GeminiLiveService.parseKeys).
    var geminiAPIKey: String = ""

    /// Optional custom Gemini model fallback chain (v4.0).
    /// Empty means use Dec 2026 defaults (`gemini-4-hydrogen -> gemini-3.8-flash -> gemini-3.5-flash-lite -> gemini-3.1-flash-lite`).
    var customModelChain: [String] = []

    /// Request structured `EssayWireV3` tagged output for Vietnamese THPT & University essay math (v4.0).
    var preferEssayWireV3: Bool = true

    // MARK: - Voice input & Bluetooth stability

    /// Wake word phrase (default: "Ok Vision")
    var wakeWord: String = "Ok Vision"

    /// Whether wake word detection is enabled.
    /// In Button-First mode, turning this off (or keeping `buttonFirstA2DPMode = true` in Study mode)
    /// frees 33–50% of Bluetooth Classic airtime and keeps glasses playback in crystal-clear A2DP stereo.
    var wakeWordEnabled: Bool = true

    /// When true in Study mode without an active voice conversation, keep the glasses microphone (HFP SCO)
    /// idle so Bluetooth Classic photo transfers are faster, cooler, and never clash with HFP audio (DAT #260).
    var buttonFirstA2DPMode: Bool = true

    /// Play activation chime on wake word detection
    var playActivationSound: Bool = true

    /// Master switch for spoken live pipeline status cues ("đang chụp", "đang gửi ảnh", "AI đang phân tích"…).
    var spokenStatusUpdates: Bool = true

    /// Spoken status cue verbosity: "full" | "essential" | "off" (stored as String, N18; default `.full` per v4.0 §3E).
    var statusCueMode: String = StatusCueMode.full.rawValue

    /// Interval (seconds) between periodic "AI vẫn đang giải…" cues while waiting on Gemini (0 = off).
    var thinkingHeartbeatSeconds: Double = 10.0

    /// Conversation timeout in seconds (auto-end after silence)
    var conversationTimeout: TimeInterval = 30

    /// Listening language: "auto" (iPhone locale), "vi-VN", or "en-US".
    var recognitionLanguage: String = "auto"

    /// Prefer the glasses' Bluetooth microphone when they are connected.
    var preferGlassesMic: Bool = true

    /// Avoid holding the glasses' Bluetooth HFP mic channel open while idle if another app is playing music.
    var pauseWakeWordDuringMusic: Bool = true

    // MARK: - Connection & Audio Delivery Stability (v3.0 / v4.0)

    /// Keep a lightweight zero-ducking silent audio keepalive lease during active sessions/turns so iOS
    /// never suspends the app after 30s in background or blocks TTS with AVAudioSession error 561015905 ('!pla').
    var keepSessionAliveInBackground: Bool = true

    /// When glasses are paired/connected, never silently leak spoken answers out of the iPhone speaker
    /// if Bluetooth audio temporarily drops: retry restoring the glasses route, otherwise buffer the
    /// answer for immediate auto-replay when the glasses speaker comes back (or on double-press).
    var glassesOnlyPlayback: Bool = true

    /// Use DAT 1.1.0 `DeviceSession.pause()` when idle without button link (toggle in Debug settings).
    var pauseDeviceSessionWhenIdle: Bool = false

    /// Strip older turn images from Gemini `conversationHistory` when a new photo arrives so every
    /// request stays fast and lean.
    var perPhotoCleanContext: Bool = true

    /// Legacy upload profile preference preserved for backward compatibility (v4.0 uploads 100% lossless binary).
    var photoUploadProfile: String = PhotoUploadProfile.fastDocument.rawValue

    /// Optional lossless 16x16 MCU desk-margin crop (OFF by default — 100% bit-for-bit original pixels!).
    var allowLosslessMarginCrop: Bool = false

    // MARK: - Operating Mode & Glasses (Meta DAT 1.1.0)

    var usageMode: UsageMode = .study
    var studySolvePrompt: String = ""
    var useCustomButtonMapping: Bool = false

    var captureButtonEnabled: Bool = true
    var shortPressAction: GlassesButtonAction = .captureAndSolve
    var holdAction: GlassesButtonAction = .captureAndListen
    var doublePressAction: GlassesButtonAction = .repeatAnswer
    var captureButtonIncludeTouchpad: Bool = false

    /// Default false: fast stream still (~1–2s, cool, reliable for 60+ turns).
    /// Turn on only when ultra-tiny text requires 12 MP (~30–55s over Bluetooth Classic).
    var fullResolutionPhotos: Bool = false

    // MARK: - Voice output (Apple system voices, one per language)

    var selectedVoiceIdentifier: String? = nil
    var selectedVietnameseVoiceIdentifier: String? = nil
    var speechRate: Float = 0.5

    // MARK: - Reading engine v2/v4 (PLAN.md §4.6)

    var mcqRate: Float = 0.5
    var essayRate: Float = 0.42
    var pauseBetweenAnswers: Double = 0.5
    var pauseBetweenLines: Double = 1.2
    var readLineNumbers: Bool = true
    var mathRateFactor: Double = 0.85
    var pauseAfterFormula: Double = 0.3
    var dictationMode: Bool = false
    var dictationAutoContinue: Double = 0
    var repeatFormulaInDictation: Bool = false

    // MARK: - Vietnamese math speech (ClearSpeak-VN v2.5 THPT + University)

    var mathEducationLevel: MathEducationLevel = .auto
    var mathVerbosity: String = "natural"
    var symbolicFractionWord: String = "tren"
    var negativeWord: String = "am"
    var letterStyle: String = "vietnameseNames"
    var pronunciationOverrides: [String: String] = [:]

    // MARK: - AI Customization

    var userPrompt: String = ""
    var memories: [String: String] = [:]

    // MARK: - Display & Debug

    /// Legacy key kept for backward-compatible decoding of older settings.json files.
    var showTranscripts: Bool = true
    var hideTextSpeakOnly: Bool = false
    var debugOverlay: Bool = false
    var verboseLogging: Bool = false

    // MARK: - CodingKeys & Initializers (Backward-Compatible Codable)

    enum CodingKeys: String, CodingKey {
        case geminiAPIKey, customModelChain, preferEssayWireV3
        case wakeWord, wakeWordEnabled, buttonFirstA2DPMode, playActivationSound
        case spokenStatusUpdates, statusCueMode, thinkingHeartbeatSeconds
        case conversationTimeout, recognitionLanguage, preferGlassesMic, pauseWakeWordDuringMusic
        case keepSessionAliveInBackground, glassesOnlyPlayback, pauseDeviceSessionWhenIdle
        case perPhotoCleanContext, photoUploadProfile, allowLosslessMarginCrop
        case usageMode, studySolvePrompt, useCustomButtonMapping
        case captureButtonEnabled, shortPressAction, holdAction, doublePressAction
        case captureButtonIncludeTouchpad, fullResolutionPhotos
        case selectedVoiceIdentifier, selectedVietnameseVoiceIdentifier, speechRate
        case mcqRate, essayRate, pauseBetweenAnswers, pauseBetweenLines
        case readLineNumbers, mathRateFactor, pauseAfterFormula
        case dictationMode, dictationAutoContinue, repeatFormulaInDictation
        case mathEducationLevel, mathVerbosity, symbolicFractionWord, negativeWord, letterStyle, pronunciationOverrides
        case userPrompt, memories
        case showTranscripts, hideTextSpeakOnly, debugOverlay, verboseLogging
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()

        geminiAPIKey = (try? c.decodeIfPresent(String.self, forKey: .geminiAPIKey)) ?? d.geminiAPIKey
        customModelChain = (try? c.decodeIfPresent([String].self, forKey: .customModelChain)) ?? d.customModelChain
        preferEssayWireV3 = (try? c.decodeIfPresent(Bool.self, forKey: .preferEssayWireV3)) ?? d.preferEssayWireV3

        wakeWord = (try? c.decodeIfPresent(String.self, forKey: .wakeWord)) ?? d.wakeWord
        wakeWordEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .wakeWordEnabled)) ?? d.wakeWordEnabled
        buttonFirstA2DPMode = (try? c.decodeIfPresent(Bool.self, forKey: .buttonFirstA2DPMode)) ?? d.buttonFirstA2DPMode
        playActivationSound = (try? c.decodeIfPresent(Bool.self, forKey: .playActivationSound)) ?? d.playActivationSound
        spokenStatusUpdates = (try? c.decodeIfPresent(Bool.self, forKey: .spokenStatusUpdates)) ?? d.spokenStatusUpdates
        statusCueMode = (try? c.decodeIfPresent(String.self, forKey: .statusCueMode)) ?? d.statusCueMode
        thinkingHeartbeatSeconds = (try? c.decodeIfPresent(Double.self, forKey: .thinkingHeartbeatSeconds)) ?? d.thinkingHeartbeatSeconds
        conversationTimeout = (try? c.decodeIfPresent(TimeInterval.self, forKey: .conversationTimeout)) ?? d.conversationTimeout
        recognitionLanguage = (try? c.decodeIfPresent(String.self, forKey: .recognitionLanguage)) ?? d.recognitionLanguage
        preferGlassesMic = (try? c.decodeIfPresent(Bool.self, forKey: .preferGlassesMic)) ?? d.preferGlassesMic
        pauseWakeWordDuringMusic = (try? c.decodeIfPresent(Bool.self, forKey: .pauseWakeWordDuringMusic)) ?? d.pauseWakeWordDuringMusic

        keepSessionAliveInBackground = (try? c.decodeIfPresent(Bool.self, forKey: .keepSessionAliveInBackground)) ?? d.keepSessionAliveInBackground
        glassesOnlyPlayback = (try? c.decodeIfPresent(Bool.self, forKey: .glassesOnlyPlayback)) ?? d.glassesOnlyPlayback
        pauseDeviceSessionWhenIdle = (try? c.decodeIfPresent(Bool.self, forKey: .pauseDeviceSessionWhenIdle)) ?? d.pauseDeviceSessionWhenIdle
        perPhotoCleanContext = (try? c.decodeIfPresent(Bool.self, forKey: .perPhotoCleanContext)) ?? d.perPhotoCleanContext
        photoUploadProfile = (try? c.decodeIfPresent(String.self, forKey: .photoUploadProfile)) ?? d.photoUploadProfile
        allowLosslessMarginCrop = (try? c.decodeIfPresent(Bool.self, forKey: .allowLosslessMarginCrop)) ?? d.allowLosslessMarginCrop

        usageMode = (try? c.decodeIfPresent(UsageMode.self, forKey: .usageMode)) ?? d.usageMode
        studySolvePrompt = (try? c.decodeIfPresent(String.self, forKey: .studySolvePrompt)) ?? d.studySolvePrompt
        useCustomButtonMapping = (try? c.decodeIfPresent(Bool.self, forKey: .useCustomButtonMapping)) ?? d.useCustomButtonMapping
        captureButtonEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .captureButtonEnabled)) ?? d.captureButtonEnabled
        shortPressAction = (try? c.decodeIfPresent(GlassesButtonAction.self, forKey: .shortPressAction)) ?? d.shortPressAction
        holdAction = (try? c.decodeIfPresent(GlassesButtonAction.self, forKey: .holdAction)) ?? d.holdAction
        doublePressAction = (try? c.decodeIfPresent(GlassesButtonAction.self, forKey: .doublePressAction)) ?? d.doublePressAction
        captureButtonIncludeTouchpad = (try? c.decodeIfPresent(Bool.self, forKey: .captureButtonIncludeTouchpad)) ?? d.captureButtonIncludeTouchpad
        fullResolutionPhotos = (try? c.decodeIfPresent(Bool.self, forKey: .fullResolutionPhotos)) ?? d.fullResolutionPhotos

        selectedVoiceIdentifier = try? c.decodeIfPresent(String.self, forKey: .selectedVoiceIdentifier)
        selectedVietnameseVoiceIdentifier = try? c.decodeIfPresent(String.self, forKey: .selectedVietnameseVoiceIdentifier)
        speechRate = (try? c.decodeIfPresent(Float.self, forKey: .speechRate)) ?? d.speechRate

        mcqRate = (try? c.decodeIfPresent(Float.self, forKey: .mcqRate)) ?? d.mcqRate
        essayRate = (try? c.decodeIfPresent(Float.self, forKey: .essayRate)) ?? d.essayRate
        pauseBetweenAnswers = (try? c.decodeIfPresent(Double.self, forKey: .pauseBetweenAnswers)) ?? d.pauseBetweenAnswers
        pauseBetweenLines = (try? c.decodeIfPresent(Double.self, forKey: .pauseBetweenLines)) ?? d.pauseBetweenLines
        readLineNumbers = (try? c.decodeIfPresent(Bool.self, forKey: .readLineNumbers)) ?? d.readLineNumbers
        mathRateFactor = (try? c.decodeIfPresent(Double.self, forKey: .mathRateFactor)) ?? d.mathRateFactor
        pauseAfterFormula = (try? c.decodeIfPresent(Double.self, forKey: .pauseAfterFormula)) ?? d.pauseAfterFormula
        dictationMode = (try? c.decodeIfPresent(Bool.self, forKey: .dictationMode)) ?? d.dictationMode
        dictationAutoContinue = (try? c.decodeIfPresent(Double.self, forKey: .dictationAutoContinue)) ?? d.dictationAutoContinue
        repeatFormulaInDictation = (try? c.decodeIfPresent(Bool.self, forKey: .repeatFormulaInDictation)) ?? d.repeatFormulaInDictation

        if let rawLevel = try? c.decodeIfPresent(String.self, forKey: .mathEducationLevel) {
            mathEducationLevel = MathEducationLevel.from(raw: rawLevel)
        } else {
            mathEducationLevel = d.mathEducationLevel
        }
        mathVerbosity = (try? c.decodeIfPresent(String.self, forKey: .mathVerbosity)) ?? d.mathVerbosity
        symbolicFractionWord = (try? c.decodeIfPresent(String.self, forKey: .symbolicFractionWord)) ?? d.symbolicFractionWord
        negativeWord = (try? c.decodeIfPresent(String.self, forKey: .negativeWord)) ?? d.negativeWord
        letterStyle = (try? c.decodeIfPresent(String.self, forKey: .letterStyle)) ?? d.letterStyle
        pronunciationOverrides = (try? c.decodeIfPresent([String: String].self, forKey: .pronunciationOverrides)) ?? d.pronunciationOverrides

        userPrompt = (try? c.decodeIfPresent(String.self, forKey: .userPrompt)) ?? d.userPrompt
        memories = (try? c.decodeIfPresent([String: String].self, forKey: .memories)) ?? d.memories

        showTranscripts = (try? c.decodeIfPresent(Bool.self, forKey: .showTranscripts)) ?? d.showTranscripts
        hideTextSpeakOnly = (try? c.decodeIfPresent(Bool.self, forKey: .hideTextSpeakOnly)) ?? d.hideTextSpeakOnly
        debugOverlay = (try? c.decodeIfPresent(Bool.self, forKey: .debugOverlay)) ?? d.debugOverlay
        verboseLogging = (try? c.decodeIfPresent(Bool.self, forKey: .verboseLogging)) ?? d.verboseLogging
    }

    // MARK: - Computed Properties

    var isGeminiConfigured: Bool {
        !GeminiLiveService.parseKeys(geminiAPIKey).isEmpty
    }

    var backendDisplayName: String { "Gemini" }

    var resolvedStatusCueMode: StatusCueMode {
        StatusCueMode.from(raw: statusCueMode, legacyEnabled: spokenStatusUpdates)
    }

    var resolvedUploadProfile: PhotoUploadProfile {
        PhotoUploadProfile.from(raw: photoUploadProfile)
    }

    var effectiveModelChain: [String] {
        let cleaned = customModelChain
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return cleaned.isEmpty ? GeminiLiveService.defaultModelChain : cleaned
    }

    var clampedSpeechRate: Float { min(max(speechRate, 0.35), 0.6) }
    var clampedMcqRate: Float { min(max(mcqRate, 0.35), 0.6) }
    var clampedEssayRate: Float { min(max(essayRate, 0.25), 0.6) }
    var clampedPauseBetweenAnswers: Double { min(max(pauseBetweenAnswers, 0), 2.0) }
    var clampedPauseBetweenLines: Double { min(max(pauseBetweenLines, 0), 5.0) }
    var clampedMathRateFactor: Double { min(max(mathRateFactor, 0.6), 1.0) }
    var clampedPauseAfterFormula: Double { min(max(pauseAfterFormula, 0), 1.5) }
    var clampedDictationAutoContinue: Double { min(max(dictationAutoContinue, 0), 30.0) }
    var clampedThinkingHeartbeatSeconds: Double { min(max(thinkingHeartbeatSeconds, 0), 45.0) }

    var mathReadingStyle: MathReadingStyle {
        MathReadingStyle(
            mathVerbosity: mathVerbosity,
            symbolicFractionWord: symbolicFractionWord,
            negativeWord: negativeWord,
            letterStyle: letterStyle,
            pronunciationOverrides: pronunciationOverrides,
            mathLevel: mathEducationLevel.rawValue
        )
    }
}

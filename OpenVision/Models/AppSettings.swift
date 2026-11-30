// OpenVision - AppSettings.swift
// Settings data model with forward-compatible Codable persistence (PLAN.md §4.6, N18, v3.0).
// Every enum-like preference either decodes unknown strings safely or is stored as a raw String,
// so a damaged or future settings.json can never wipe saved settings.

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

    // MARK: - Voice input & Bluetooth stability

    /// Wake word phrase (default: "Ok Vision")
    var wakeWord: String = "Ok Vision"

    /// Whether wake word detection is enabled.
    /// In v3 Button-First mode, turning this off (or keeping `buttonFirstA2DPMode = true` in Study mode)
    /// frees 33–50% of Bluetooth Classic airtime and keeps glasses playback in crystal-clear A2DP stereo.
    var wakeWordEnabled: Bool = true

    /// When true in Study mode without an active voice conversation, keep the glasses microphone (HFP SCO)
    /// idle so Bluetooth Classic photo transfers are faster, cooler, and never clash with HFP audio (DAT #260).
    var buttonFirstA2DPMode: Bool = true

    /// Play activation chime on wake word detection
    var playActivationSound: Bool = true

    /// Master switch for spoken live pipeline status cues ("đang chụp", "đang gửi ảnh", "Agent đang phân tích"…).
    var spokenStatusUpdates: Bool = true

    /// Spoken status cue verbosity: "full" | "essential" | "off" (stored as String, N18).
    var statusCueMode: String = StatusCueMode.full.rawValue

    /// Interval (seconds) between periodic "Agent vẫn đang phân tích…" cues while waiting on Gemini (0 = off).
    var thinkingHeartbeatSeconds: Double = 12.0

    /// Conversation timeout in seconds (auto-end after silence)
    var conversationTimeout: TimeInterval = 30

    /// Listening language: "auto" (iPhone locale), "vi-VN", or "en-US".
    var recognitionLanguage: String = "auto"

    /// Prefer the glasses' Bluetooth microphone when they are connected.
    var preferGlassesMic: Bool = true

    /// Avoid holding the glasses' Bluetooth HFP mic channel open while idle if another app is playing music.
    var pauseWakeWordDuringMusic: Bool = true

    // MARK: - Connection & Audio Delivery Stability (v3.0)

    /// Keep a lightweight silent zero-PCM audio keepalive during active sessions so iOS never suspends
    /// the app after 30s in background or blocks TTS with AVAudioSession error 561015905 ('!pla').
    var keepSessionAliveInBackground: Bool = true

    /// When glasses are paired/connected, never silently leak spoken answers out of the iPhone speaker
    /// if Bluetooth audio temporarily drops: retry restoring the glasses route, otherwise buffer the
    /// answer for immediate replay when the glasses speaker comes back (or on double-press).
    var glassesOnlyPlayback: Bool = true

    /// Use DAT 1.1.0 `DeviceSession.pause()` when idle without button link (toggle in Debug settings).
    var pauseDeviceSessionWhenIdle: Bool = false

    /// Strip older turn images from Gemini `conversationHistory` when a new photo arrives so every
    /// request carries at most 1 photo (~300 KB instead of 4 photos / 3–6 MB).
    var perPhotoCleanContext: Bool = true

    /// Upload image compression profile: "fastDocument" (2048px q0.78) or "ultraDetail" (3072px q0.85).
    var photoUploadProfile: String = PhotoUploadProfile.fastDocument.rawValue

    // MARK: - Operating Mode & Glasses (Meta DAT 1.1.0)

    var usageMode: UsageMode = .study
    var studySolvePrompt: String = ""
    var useCustomButtonMapping: Bool = false

    var captureButtonEnabled: Bool = true
    var shortPressAction: GlassesButtonAction = .captureAndSolve
    var holdAction: GlassesButtonAction = .captureAndListen
    var doublePressAction: GlassesButtonAction = .repeatAnswer
    var captureButtonIncludeTouchpad: Bool = false

    /// Default false in v3.0 (PLAN.md T7.4 / §14.2): fast stream still (~1–2s, cool, reliable for 60+ turns).
    /// Turn on only when ultra-tiny text requires 12 MP (~30–55s over Bluetooth Classic).
    var fullResolutionPhotos: Bool = false

    // MARK: - Voice output (Apple system voices, one per language)

    var selectedVoiceIdentifier: String? = nil
    var selectedVietnameseVoiceIdentifier: String? = nil
    var speechRate: Float = 0.5

    // MARK: - Reading engine v2 (PLAN.md §4.6)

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

    // MARK: - Vietnamese math speech (stored as Strings for forward-compatible decoding, N18)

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
            pronunciationOverrides: pronunciationOverrides
        )
    }
}

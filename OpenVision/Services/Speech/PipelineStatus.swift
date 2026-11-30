// OpenVision - PipelineStatus.swift
// Pure Foundation state model and announcement policy for live turn progress (PLAN.md §14.2 Pillar 3).
// Drives BOTH the iPhone 5-step LiveActivityCard AND concise, non-intrusive spoken status cues on the
// glasses speaker so the wearer always knows where a turn is (capturing, sending, thinking, retrying,
// responding, recovering audio route, or exact failure cause).

import Foundation

/// How much real-time spoken pipeline status is announced over the glasses speaker.
enum StatusCueMode: String, CaseIterable, Identifiable, Sendable {
    /// Announce every milestone + periodic waiting heartbeat so the wearer always knows exact progress.
    case full
    /// Announce only key milestones (captured/sending, retries, audio route recovery, and errors).
    case essential
    /// Visual live progress card on iPhone only; stay silent until the answer itself starts.
    case off

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .full: return "Đầy đủ mọi bước (khuyên dùng)"
        case .essential: return "Các mốc chính & lỗi"
        case .off: return "Tắt thông báo giọng nói"
        }
    }

    var subtitle: String {
        switch self {
        case .full:
            return "Đọc rõ từng bước: đang chụp, đang gửi ảnh, Agent đang phân tích (+ nhắc chờ), đổi key, Agent đang phản hồi."
        case .essential:
            return "Chỉ báo đã chụp/đang gửi, đổi key, đang nối lại loa kính và khi có lỗi."
        case .off:
            return "Chỉ hiện tiến trình trên màn hình iPhone, kính chỉ đọc lời giải."
        }
    }

    static func from(raw: String, legacyEnabled: Bool) -> StatusCueMode {
        guard legacyEnabled else { return .off }
        return StatusCueMode(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) ?? .full
    }
}

/// The 5 ordered milestones displayed in the Live screen stepper bar.
enum PipelinePhase: Int, CaseIterable, Equatable, Sendable {
    case capture = 1
    case upload = 2
    case thinking = 3
    case responding = 4
    case speaking = 5

    var shortLabel: String {
        switch self {
        case .capture: return "Chụp"
        case .upload: return "Gửi ảnh"
        case .thinking: return "Phân tích"
        case .responding: return "Phản hồi"
        case .speaking: return "Đọc kính"
        }
    }
}

/// Concrete real-time stage of a turn or glasses link event.
enum TurnStage: Equatable, Sendable {
    case idle
    case connectingGlasses
    case reconnectingGlasses(attempt: Int)
    case capturingPhoto(highResolution: Bool)
    case transferringPhoto(percent: Int, receivedKB: Int, totalKB: Int)
    case optimizingPhoto
    case uploadingPhoto(percent: Int, kilobytes: Int)
    case agentThinking(model: String, keyLabel: String, hasPhoto: Bool, waitPulse: Int)
    case retrying(code: String, screenReason: String, spokenReason: String)
    case agentResponding(model: String)
    case speakingAnswer(currentSegment: Int, totalSegments: Int, isRepeat: Bool)
    case waitingForDictationNext(currentSegment: Int, totalSegments: Int)
    case pausedReading(currentSegment: Int, totalSegments: Int)
    case recoveringAudioRoute(attempt: Int)
    case deliveryPendingGlasses
    case listeningFollowUp
    case notice(title: String, detail: String?, spoken: String?)
    case failed(title: String, detail: String, spoken: String)
}

/// Visual + spoken rendering of a `TurnStage`.
struct PipelineStatusPresentation: Equatable, Sendable {
    enum Severity: Equatable, Sendable {
        case neutral
        case active
        case warning
        case success
        case error
    }

    let phase: PipelinePhase?
    let title: String
    let detail: String?
    let progress: Double?
    let spokenCue: String?
    let isEssentialCue: Bool
    let severity: Severity
}

/// Pure, deterministic formatter & deduplication policy for spoken and visual progress cues.
enum PipelineStatusPolicy {
    /// Converts a `TurnStage` into both its iPhone LiveActivity presentation and optional spoken cue.
    static func present(
        _ stage: TurnStage,
        cueMode: StatusCueMode,
        vietnamese: Bool
    ) -> PipelineStatusPresentation {
        let raw = buildPresentation(stage, vietnamese: vietnamese)
        let allowedCue: String?
        switch cueMode {
        case .off:
            allowedCue = nil
        case .essential:
            allowedCue = raw.isEssentialCue ? raw.spokenCue : nil
        case .full:
            allowedCue = raw.spokenCue
        }
        return PipelineStatusPresentation(
            phase: raw.phase,
            title: raw.title,
            detail: raw.detail,
            progress: raw.progress,
            spokenCue: allowedCue,
            isEssentialCue: raw.isEssentialCue,
            severity: raw.severity
        )
    }

    /// Returns whether a spoken cue should be emitted given throttle/dedup state.
    /// Essential cues (retries, route recovery, capture start, upload complete) bypass the soft throttle
    /// unless the exact same cue was just spoken within `duplicateSuppressionSeconds`.
    static func shouldSpeak(
        cue: String?,
        isEssential: Bool,
        isAnswerActive: Bool,
        lastCueText: String?,
        secondsSinceLastCue: TimeInterval,
        minSpacingSeconds: TimeInterval = 1.4,
        duplicateSuppressionSeconds: TimeInterval = 4.0
    ) -> Bool {
        guard !isAnswerActive else { return false }
        guard let trimmed = cue?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return false
        }
        if lastCueText == trimmed && secondsSinceLastCue < duplicateSuppressionSeconds {
            return false
        }
        if !isEssential && secondsSinceLastCue < minSpacingSeconds {
            return false
        }
        return true
    }

    private static func buildPresentation(_ stage: TurnStage, vietnamese vi: Bool) -> PipelineStatusPresentation {
        switch stage {
        case .idle:
            return PipelineStatusPresentation(
                phase: nil, title: vi ? "Sẵn sàng" : "Ready", detail: nil,
                progress: nil, spokenCue: nil, isEssentialCue: false, severity: .neutral
            )

        case .connectingGlasses:
            return PipelineStatusPresentation(
                phase: .capture,
                title: vi ? "Đang mở kết nối kính…" : "Connecting to glasses…",
                detail: nil,
                progress: nil,
                spokenCue: vi ? "Đang kết nối kính." : "Connecting to glasses.",
                isEssentialCue: false,
                severity: .active
            )

        case .reconnectingGlasses(let attempt):
            return PipelineStatusPresentation(
                phase: .capture,
                title: vi ? "Đang kết nối lại kính (lần \(attempt))…" : "Reconnecting glasses (#\(attempt))…",
                detail: vi ? "Tự động khôi phục liên kết Bluetooth" : "Restoring Bluetooth link",
                progress: nil,
                spokenCue: attempt == 1 ? (vi ? "Đang kết nối lại kính." : "Reconnecting to glasses.") : nil,
                isEssentialCue: true,
                severity: .warning
            )

        case .capturingPhoto(let highRes):
            let title = vi
                ? (highRes ? "Đang chụp ảnh 12 MP từ kính…" : "Đang chụp ảnh nhanh từ kính…")
                : (highRes ? "Capturing 12 MP photo…" : "Capturing fast photo…")
            let detail = vi
                ? (highRes ? "Chế độ siêu nét (~30–50 giây qua Bluetooth)" : "Chế độ ổn định (~1–2 giây)")
                : (highRes ? "High-res Bluetooth transfer" : "Fast stream capture (~1–2s)")
            let cue = vi
                ? (highRes ? "Đang chụp ảnh độ nét cao." : "Đang chụp ảnh từ kính.")
                : (highRes ? "Capturing high-resolution photo." : "Capturing photo from glasses.")
            return PipelineStatusPresentation(
                phase: .capture, title: title, detail: detail, progress: nil,
                spokenCue: cue, isEssentialCue: true, severity: .active
            )

        case .transferringPhoto(let percent, let receivedKB, let totalKB):
            let clamped = min(100, max(0, percent))
            let detail = totalKB > 0 ? "\(receivedKB) / \(totalKB) KB" : "\(receivedKB) KB"
            let cue: String? = (clamped >= 45 && clamped < 95)
                ? (vi ? "Đang tải ảnh từ kính 50 phần trăm." : "Photo transfer 50 percent.")
                : nil
            return PipelineStatusPresentation(
                phase: .capture,
                title: vi ? "Đang nhận ảnh từ kính (\(clamped)%)" : "Receiving photo (\(clamped)%)",
                detail: detail,
                progress: totalKB > 0 ? Double(clamped) / 100.0 : nil,
                spokenCue: cue,
                isEssentialCue: false,
                severity: .active
            )

        case .optimizingPhoto:
            return PipelineStatusPresentation(
                phase: .upload,
                title: vi ? "Đang nén & tối ưu ảnh…" : "Optimizing photo…",
                detail: vi ? "Chuẩn bị gửi nhanh lên Agent" : "Preparing lean upload payload",
                progress: 0.1,
                spokenCue: nil,
                isEssentialCue: false,
                severity: .active
            )

        case .uploadingPhoto(let percent, let kilobytes):
            let clamped = min(100, max(0, percent))
            let cue: String?
            if clamped <= 15 {
                cue = vi ? "Đã chụp xong, đang gửi ảnh lên AI." : "Photo ready, uploading to AI."
            } else if clamped >= 45 && clamped < 95 {
                cue = vi ? "Đang gửi ảnh 50 phần trăm." : "Upload 50 percent."
            } else {
                cue = nil
            }
            return PipelineStatusPresentation(
                phase: .upload,
                title: vi ? "Đang gửi ảnh lên AI (\(clamped)%)" : "Uploading photo (\(clamped)%)",
                detail: "\(max(1, kilobytes)) KB",
                progress: Double(clamped) / 100.0,
                spokenCue: cue,
                isEssentialCue: clamped <= 15,
                severity: .active
            )

        case .agentThinking(let model, let keyLabel, let hasPhoto, let waitPulse):
            let title: String
            let cue: String
            if waitPulse == 0 {
                title = vi ? "Agent đang phân tích đề bài…" : "Agent is analyzing…"
                cue = vi
                    ? (hasPhoto ? "Đã gửi ảnh xong, Agent đang phân tích." : "Agent đang phân tích.")
                    : (hasPhoto ? "Photo sent, agent is analyzing." : "Agent is analyzing.")
            } else {
                title = vi ? "Agent vẫn đang giải bài…" : "Agent is still working…"
                cue = vi ? "Agent vẫn đang giải, bạn đợi chút." : "Agent is still thinking, please wait."
            }
            return PipelineStatusPresentation(
                phase: .thinking,
                title: title,
                detail: "\(model) · \(keyLabel)",
                progress: nil,
                spokenCue: cue,
                isEssentialCue: waitPulse == 0,
                severity: .active
            )

        case .retrying(let code, let screenReason, let spokenReason):
            return PipelineStatusPresentation(
                phase: .thinking,
                title: vi ? "Đang tự động chuyển hướng (\(code))…" : "Retrying automatically (\(code))…",
                detail: screenReason,
                progress: nil,
                spokenCue: spokenReason,
                isEssentialCue: true,
                severity: .warning
            )

        case .agentResponding(let model):
            return PipelineStatusPresentation(
                phase: .responding,
                title: vi ? "Agent đang phản hồi…" : "Agent is responding…",
                detail: model,
                progress: nil,
                spokenCue: vi ? "Agent đang phản hồi." : "Agent is responding.",
                isEssentialCue: false,
                severity: .success
            )

        case .speakingAnswer(let current, let total, let isRepeat):
            let progress = total > 0 ? min(1.0, Double(max(1, current)) / Double(total)) : nil
            let label = total > 0 ? (vi ? "Mục \(current)/\(total)" : "Item \(current)/\(total)") : nil
            let title = isRepeat
                ? (vi ? "Đang đọc lại câu trả lời" : "Repeating answer")
                : (vi ? "Agent đang đọc đáp án qua kính" : "Reading answer on glasses")
            return PipelineStatusPresentation(
                phase: .speaking,
                title: title,
                detail: label,
                progress: progress,
                spokenCue: nil,
                isEssentialCue: false,
                severity: .success
            )

        case .waitingForDictationNext(let current, let total):
            return PipelineStatusPresentation(
                phase: .speaking,
                title: vi ? "Đang chờ lệnh \"tiếp\"" : "Waiting for \"next\"",
                detail: total > 0 ? (vi ? "Mục \(current)/\(total)" : "Item \(current)/\(total)") : nil,
                progress: total > 0 ? Double(current) / Double(total) : nil,
                spokenCue: nil,
                isEssentialCue: false,
                severity: .active
            )

        case .pausedReading(let current, let total):
            return PipelineStatusPresentation(
                phase: .speaking,
                title: vi ? "Đã tạm dừng đọc" : "Reading paused",
                detail: total > 0 ? (vi ? "Mục \(current)/\(total)" : "Item \(current)/\(total)") : nil,
                progress: total > 0 ? Double(current) / Double(total) : nil,
                spokenCue: nil,
                isEssentialCue: false,
                severity: .neutral
            )

        case .recoveringAudioRoute(let attempt):
            return PipelineStatusPresentation(
                phase: .speaking,
                title: vi ? "Đang khôi phục loa kính (lần \(attempt))…" : "Restoring glasses speaker (#\(attempt))…",
                detail: vi ? "Kiểm tra tuyến Bluetooth A2DP / HFP" : "Checking Bluetooth audio route",
                progress: nil,
                spokenCue: nil, // Route is currently being restored; speak only once verified.
                isEssentialCue: false,
                severity: .warning
            )

        case .deliveryPendingGlasses:
            return PipelineStatusPresentation(
                phase: .speaking,
                title: vi ? "Đã có đáp án — chờ loa kính nối lại" : "Answer ready — waiting for glasses speaker",
                detail: vi ? "Không phát ra loa iPhone. Nối lại kính hoặc bấm đúp để nghe." : "Buffered until glasses audio returns.",
                progress: 1.0,
                spokenCue: nil,
                isEssentialCue: false,
                severity: .warning
            )

        case .listeningFollowUp:
            return PipelineStatusPresentation(
                phase: nil,
                title: vi ? "Đang nghe câu hỏi tiếp theo…" : "Listening for follow-up…",
                detail: vi ? "Hãy nói câu hỏi của bạn" : "Speak your question",
                progress: nil,
                spokenCue: nil,
                isEssentialCue: false,
                severity: .active
            )

        case .notice(let title, let detail, let spoken):
            return PipelineStatusPresentation(
                phase: nil,
                title: title,
                detail: detail,
                progress: nil,
                spokenCue: spoken,
                isEssentialCue: false,
                severity: .neutral
            )

        case .failed(let title, let detail, let spoken):
            return PipelineStatusPresentation(
                phase: nil,
                title: title,
                detail: detail,
                progress: nil,
                spokenCue: spoken,
                isEssentialCue: true,
                severity: .error
            )
        }
    }
}

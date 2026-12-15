// OpenVision - PipelineStatus.swift
// Pure Foundation state model and announcement policy for live turn progress (PLAN.md §14.2, v4.0 §3E).
// Drives BOTH the iPhone 5-step LiveActivityCard AND Continuous Spoken Pipeline Telemetry over the
// glasses speaker with `coalesceKey` deduplication so newer milestones replace stale queued ones
// without ever preempting an active answer.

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
            return "Đọc rõ từng bước: đang chụp, đã nhận ảnh, tải lên 25-50-75%, AI phân tích/kiểm chứng, phản hồi, lỗi/tự nối."
        case .essential:
            return "Chỉ báo đã chụp/tải xong, đổi khóa/model, chuyển vùng mạng, nối lại loa kính và khi có lỗi."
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
    // Legacy v3.0 stages (kept 100% intact for backward compatibility)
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

    // v4.0 Continuous Spoken Pipeline Telemetry stages (§3E)
    case transferringHighResPhoto(percent: Int, receivedKB: Int, totalKB: Int)
    case photoReceived(pageIndex: Int, totalPages: Int)
    case photoQualityWarning(reason: String, spoken: String)
    case uploadingProgress(percent: Int, kilobytes: Int)
    case uploadInterruptedResuming(percent: Int)
    case uploadCompleted(kilobytes: Int)
    case analyzingProblem(model: String, keyLabel: String, hasPhoto: Bool)
    case verifyingMath(model: String)
    case thinkingHeartbeat(model: String, elapsedSeconds: Int)
    case aiResponding(model: String)
    case responseProgress(percent: Int?, stepLabel: String?)
    case responseCompleted
    case networkHandover
    case retryingAttempt(attempt: Int, reason: String)
    case switchingKey(keyIndex: Int, totalKeys: Int)
    case switchingModel(model: String)
    case captivePortalBlocked
    case queuedOffline
    case terminalError(title: String, detail: String, spoken: String?)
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
    /// Lane coalescing key for Dual-Lane `TTSService.speakStatusCue(_:coalesceKey:)`:
    /// newer cues with the same key replace queued stale milestones instead of playing a backlog.
    let coalesceKey: String?

    init(
        phase: PipelinePhase?,
        title: String,
        detail: String?,
        progress: Double?,
        spokenCue: String?,
        isEssentialCue: Bool,
        severity: Severity,
        coalesceKey: String? = nil
    ) {
        self.phase = phase
        self.title = title
        self.detail = detail
        self.progress = progress
        self.spokenCue = spokenCue
        self.isEssentialCue = isEssentialCue
        self.severity = severity
        self.coalesceKey = coalesceKey
    }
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
            severity: raw.severity,
            coalesceKey: raw.coalesceKey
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
                progress: nil, spokenCue: nil, isEssentialCue: false, severity: .neutral, coalesceKey: nil
            )

        case .connectingGlasses:
            return PipelineStatusPresentation(
                phase: .capture,
                title: vi ? "Đang mở kết nối kính…" : "Connecting to glasses…",
                detail: nil,
                progress: nil,
                spokenCue: vi ? "Đang kết nối kính." : "Connecting to glasses.",
                isEssentialCue: false,
                severity: .active,
                coalesceKey: "glasses_link"
            )

        case .reconnectingGlasses(let attempt):
            return PipelineStatusPresentation(
                phase: .capture,
                title: vi ? "Đang kết nối lại kính (lần \(attempt))…" : "Reconnecting glasses (#\(attempt))…",
                detail: vi ? "Tự động khôi phục liên kết Bluetooth" : "Restoring Bluetooth link",
                progress: nil,
                spokenCue: attempt == 1 ? (vi ? "Đang kết nối lại kính." : "Reconnecting to glasses.") : nil,
                isEssentialCue: true,
                severity: .warning,
                coalesceKey: "glasses_link"
            )

        case .capturingPhoto(let highRes):
            let title = vi
                ? (highRes ? "Đang chụp ảnh 12 MP từ kính…" : "Đang chụp ảnh nhanh từ kính…")
                : (highRes ? "Capturing 12 MP photo…" : "Capturing fast photo…")
            let detail = vi
                ? (highRes ? "Chế độ siêu nét nguyên gốc" : "Chế độ ổn định (~1–2 giây)")
                : (highRes ? "Full-resolution capture" : "Fast stream capture (~1–2s)")
            let cue = vi
                ? (highRes ? "Đang chụp ảnh độ nét cao." : "Đang chụp ảnh từ kính.")
                : (highRes ? "Capturing high-resolution photo." : "Capturing photo from glasses.")
            return PipelineStatusPresentation(
                phase: .capture, title: title, detail: detail, progress: nil,
                spokenCue: cue, isEssentialCue: true, severity: .active, coalesceKey: "capture"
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
                severity: .active,
                coalesceKey: "transfer_photo"
            )

        case .transferringHighResPhoto(let percent, let receivedKB, let totalKB):
            let clamped = min(100, max(0, percent))
            let detail = totalKB > 0 ? "\(receivedKB) / \(totalKB) KB" : "\(receivedKB) KB"
            let cue: String?
            if clamped <= 20 {
                cue = vi ? "Đang truyền ảnh nét cao từ kính." : "Transferring high-resolution photo from glasses."
            } else if clamped >= 45 && clamped < 85 {
                cue = vi ? "Đang truyền ảnh nét cao 50 phần trăm." : "High-resolution photo transfer 50 percent."
            } else {
                cue = nil
            }
            return PipelineStatusPresentation(
                phase: .capture,
                title: vi ? "Đang truyền ảnh nét cao từ kính (\(clamped)%)" : "Transferring high-res photo (\(clamped)%)",
                detail: detail,
                progress: totalKB > 0 ? Double(clamped) / 100.0 : nil,
                spokenCue: cue,
                isEssentialCue: clamped <= 20,
                severity: .active,
                coalesceKey: "transfer_photo"
            )

        case .photoReceived(let pageIndex, let totalPages):
            let isMulti = totalPages > 1 || pageIndex > 1
            let title = vi
                ? (isMulti ? "Đã nhận ảnh trang \(pageIndex)" : "Đã nhận được ảnh")
                : (isMulti ? "Received page \(pageIndex)" : "Photo received")
            let cue = vi
                ? (isMulti ? "Đã nhận trang \(pageIndex)." : "Đã nhận được ảnh.")
                : (isMulti ? "Received page \(pageIndex)." : "Photo received.")
            return PipelineStatusPresentation(
                phase: .capture,
                title: title,
                detail: isMulti ? (vi ? "Trang \(pageIndex)/\(max(pageIndex, totalPages))" : "Page \(pageIndex)/\(max(pageIndex, totalPages))") : nil,
                progress: 1.0,
                spokenCue: cue,
                isEssentialCue: true,
                severity: .success,
                coalesceKey: "capture"
            )

        case .photoQualityWarning(let reason, let spoken):
            return PipelineStatusPresentation(
                phase: .capture,
                title: vi ? "Cảnh báo chất lượng ảnh" : "Photo quality warning",
                detail: reason,
                progress: nil,
                spokenCue: spoken,
                isEssentialCue: true,
                severity: .warning,
                coalesceKey: "photo_quality"
            )

        case .optimizingPhoto:
            return PipelineStatusPresentation(
                phase: .upload,
                title: vi ? "Đang chuẩn bị ảnh nguyên gốc…" : "Preparing lossless photo…",
                detail: vi ? "Giữ 100% nét gốc, bỏ EXIF thừa" : "Zero-quality-loss EXIF strip",
                progress: 0.1,
                spokenCue: nil,
                isEssentialCue: false,
                severity: .active,
                coalesceKey: "upload_progress"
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
                severity: .active,
                coalesceKey: "upload_progress"
            )

        case .uploadingProgress(let percent, let kilobytes):
            let clamped = min(100, max(0, percent))
            let cue: String?
            let essential: Bool
            if clamped < 20 {
                cue = vi ? "Đang tải ảnh lên AI." : "Uploading photo to AI."
                essential = true
            } else if clamped < 45 {
                cue = vi ? "Đã tải được 25 phần trăm." : "Uploaded 25 percent."
                essential = false
            } else if clamped < 70 {
                cue = vi ? "Đã tải được 50 phần trăm." : "Uploaded 50 percent."
                essential = false
            } else if clamped < 95 {
                cue = vi ? "Đã tải được 75 phần trăm." : "Uploaded 75 percent."
                essential = false
            } else {
                cue = vi ? "Đã tải ảnh xong, đang gửi cho AI." : "Upload complete, sending to AI."
                essential = true
            }
            return PipelineStatusPresentation(
                phase: .upload,
                title: vi ? "Đang tải ảnh lên AI (\(clamped)%)" : "Uploading photo (\(clamped)%)",
                detail: "\(max(1, kilobytes)) KB",
                progress: Double(clamped) / 100.0,
                spokenCue: cue,
                isEssentialCue: essential,
                severity: .active,
                coalesceKey: "upload_progress"
            )

        case .uploadInterruptedResuming(let percent):
            let clamped = min(99, max(0, percent))
            return PipelineStatusPresentation(
                phase: .upload,
                title: vi ? "Mạng yếu — nối tiếp từ \(clamped)%" : "Weak signal — resuming from \(clamped)%",
                detail: vi ? "Giữ nguyên phần ảnh đã tải" : "Preserving uploaded binary chunks",
                progress: Double(clamped) / 100.0,
                spokenCue: vi
                    ? "Mạng yếu lúc tải lên, đã giữ \(clamped) phần trăm, đang nối tiếp."
                    : "Weak upload signal, kept \(clamped) percent, resuming.",
                isEssentialCue: true,
                severity: .warning,
                coalesceKey: "upload_progress"
            )

        case .uploadCompleted(let kilobytes):
            return PipelineStatusPresentation(
                phase: .upload,
                title: vi ? "Đã tải ảnh xong" : "Photo uploaded",
                detail: "\(max(1, kilobytes)) KB",
                progress: 1.0,
                spokenCue: vi ? "Đã tải ảnh xong, đang gửi cho AI." : "Photo uploaded, sending to AI.",
                isEssentialCue: true,
                severity: .success,
                coalesceKey: "upload_progress"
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
                severity: .active,
                coalesceKey: "thinking"
            )

        case .analyzingProblem(let model, let keyLabel, let hasPhoto):
            return PipelineStatusPresentation(
                phase: .thinking,
                title: vi ? "AI đang phân tích bài toán…" : "AI is analyzing the problem…",
                detail: "\(model) · \(keyLabel)",
                progress: nil,
                spokenCue: vi
                    ? (hasPhoto ? "AI đang phân tích bài toán." : "AI đang phân tích câu hỏi.")
                    : (hasPhoto ? "AI is analyzing the problem." : "AI is analyzing your question."),
                isEssentialCue: true,
                severity: .active,
                coalesceKey: "thinking"
            )

        case .verifyingMath(let model):
            return PipelineStatusPresentation(
                phase: .thinking,
                title: vi ? "AI đang kiểm chứng phép tính…" : "AI is verifying calculations…",
                detail: model,
                progress: nil,
                spokenCue: vi ? "AI đang kiểm chứng lại phép tính." : "AI is verifying the math.",
                isEssentialCue: false,
                severity: .active,
                coalesceKey: "thinking"
            )

        case .thinkingHeartbeat(let model, let elapsedSeconds):
            return PipelineStatusPresentation(
                phase: .thinking,
                title: vi ? "AI vẫn đang giải bài (\(elapsedSeconds)s)…" : "AI is still solving (\(elapsedSeconds)s)…",
                detail: model,
                progress: nil,
                spokenCue: vi ? "AI vẫn đang giải, bạn chờ chút nhé." : "AI is still working, please wait.",
                isEssentialCue: false,
                severity: .active,
                coalesceKey: "thinking"
            )

        case .retrying(let code, let screenReason, let spokenReason):
            return PipelineStatusPresentation(
                phase: .thinking,
                title: vi ? "Đang tự động chuyển hướng (\(code))…" : "Retrying automatically (\(code))…",
                detail: screenReason,
                progress: nil,
                spokenCue: spokenReason,
                isEssentialCue: true,
                severity: .warning,
                coalesceKey: "retry"
            )

        case .networkHandover:
            return PipelineStatusPresentation(
                phase: .thinking,
                title: vi ? "Mạng đang chuyển vùng…" : "Network handover…",
                detail: vi ? "Đang giữ phiên kết nối ổn định" : "Holding connection across Wi-Fi/cellular switch",
                progress: nil,
                spokenCue: vi ? "Mạng đang chuyển vùng, đang giữ kết nối." : "Network switching, holding connection.",
                isEssentialCue: true,
                severity: .warning,
                coalesceKey: "network"
            )

        case .retryingAttempt(let attempt, let reason):
            return PipelineStatusPresentation(
                phase: .thinking,
                title: vi ? "AI đang bận — thử lại lần \(attempt)…" : "AI busy — retry attempt \(attempt)…",
                detail: reason,
                progress: nil,
                spokenCue: vi ? "AI đang bận, đang thử lại lần \(attempt)." : "AI is busy, retrying attempt \(attempt).",
                isEssentialCue: true,
                severity: .warning,
                coalesceKey: "retry"
            )

        case .switchingKey(let keyIndex, let totalKeys):
            return PipelineStatusPresentation(
                phase: .thinking,
                title: vi ? "Chuyển khóa dự phòng (\(keyIndex)/\(max(1, totalKeys)))…" : "Switching backup key (\(keyIndex)/\(max(1, totalKeys)))…",
                detail: vi ? "Tự động xoay vòng API key" : "Rotating API key",
                progress: nil,
                spokenCue: vi ? "Đang chuyển sang khóa dự phòng." : "Switching to backup API key.",
                isEssentialCue: true,
                severity: .warning,
                coalesceKey: "retry"
            )

        case .switchingModel(let model):
            return PipelineStatusPresentation(
                phase: .thinking,
                title: vi ? "Chuyển model dự phòng…" : "Switching fallback model…",
                detail: model,
                progress: nil,
                spokenCue: vi ? "Đang chuyển sang model dự phòng." : "Switching to fallback model.",
                isEssentialCue: true,
                severity: .warning,
                coalesceKey: "retry"
            )

        case .captivePortalBlocked:
            return PipelineStatusPresentation(
                phase: .upload,
                title: vi ? "Wi-Fi bị chặn Captive Portal" : "Wi-Fi blocked by captive portal",
                detail: vi ? "Tắt Wi-Fi và chuyển sang 4G/5G" : "Turn off Wi-Fi and switch to cellular",
                progress: nil,
                spokenCue: vi
                    ? "Wi-Fi đang chặn mạng, bạn tắt Wi-Fi chuyển sang 4G."
                    : "Wi-Fi is blocking internet access, please switch to cellular.",
                isEssentialCue: true,
                severity: .error,
                coalesceKey: "network"
            )

        case .queuedOffline:
            return PipelineStatusPresentation(
                phase: .upload,
                title: vi ? "Đã lưu ngoại tuyến — chờ có sóng" : "Saved offline — waiting for signal",
                detail: vi ? "Sẽ tự gửi lại ngay khi có mạng" : "Will resume automatically when online",
                progress: nil,
                spokenCue: vi
                    ? "Mất kết nối mạng, bài đã được lưu và sẽ tự gửi khi có sóng."
                    : "No internet connection, saved and will send automatically when back online.",
                isEssentialCue: true,
                severity: .warning,
                coalesceKey: "network"
            )

        case .agentResponding(let model):
            return PipelineStatusPresentation(
                phase: .responding,
                title: vi ? "Agent đang phản hồi…" : "Agent is responding…",
                detail: model,
                progress: nil,
                spokenCue: vi ? "Agent đang phản hồi." : "Agent is responding.",
                isEssentialCue: false,
                severity: .success,
                coalesceKey: "responding"
            )

        case .aiResponding(let model):
            return PipelineStatusPresentation(
                phase: .responding,
                title: vi ? "AI đang phản hồi…" : "AI is responding…",
                detail: model,
                progress: nil,
                spokenCue: vi ? "AI đang phản hồi." : "AI is responding.",
                isEssentialCue: false,
                severity: .success,
                coalesceKey: "responding"
            )

        case .responseProgress(let percent, let stepLabel):
            let clamped = percent.map { min(100, max(0, $0)) }
            let cue: String?
            if let step = stepLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !step.isEmpty {
                cue = vi ? "Đã nhận xong \(step), đang nhận tiếp." : "Received \(step), receiving more."
            } else if let clamped {
                cue = vi ? "Phản hồi được \(clamped) phần trăm." : "Response \(clamped) percent received."
            } else {
                cue = nil
            }
            let title: String
            if let clamped {
                title = vi ? "Đang nhận lời giải (\(clamped)%)" : "Receiving solution (\(clamped)%)"
            } else if let stepLabel, !stepLabel.isEmpty {
                title = vi ? "Đã nhận \(stepLabel)…" : "Received \(stepLabel)…"
            } else {
                title = vi ? "Đang nhận lời giải…" : "Receiving solution…"
            }
            return PipelineStatusPresentation(
                phase: .responding,
                title: title,
                detail: stepLabel,
                progress: clamped.map { Double($0) / 100.0 },
                spokenCue: cue,
                isEssentialCue: false,
                severity: .active,
                coalesceKey: "response_progress"
            )

        case .responseCompleted:
            return PipelineStatusPresentation(
                phase: .responding,
                title: vi ? "Đã nhận xong toàn bộ lời giải" : "Full solution received",
                detail: nil,
                progress: 1.0,
                spokenCue: vi ? "Đã nhận xong toàn bộ lời giải." : "Full solution received.",
                isEssentialCue: false,
                severity: .success,
                coalesceKey: "response_progress"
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
                severity: .success,
                coalesceKey: nil
            )

        case .waitingForDictationNext(let current, let total):
            return PipelineStatusPresentation(
                phase: .speaking,
                title: vi ? "Đang chờ lệnh \"tiếp\"" : "Waiting for \"next\"",
                detail: total > 0 ? (vi ? "Mục \(current)/\(total)" : "Item \(current)/\(total)") : nil,
                progress: total > 0 ? Double(current) / Double(total) : nil,
                spokenCue: nil,
                isEssentialCue: false,
                severity: .active,
                coalesceKey: nil
            )

        case .pausedReading(let current, let total):
            return PipelineStatusPresentation(
                phase: .speaking,
                title: vi ? "Đã tạm dừng đọc" : "Reading paused",
                detail: total > 0 ? (vi ? "Mục \(current)/\(total)" : "Item \(current)/\(total)") : nil,
                progress: total > 0 ? Double(current) / Double(total) : nil,
                spokenCue: nil,
                isEssentialCue: false,
                severity: .neutral,
                coalesceKey: nil
            )

        case .recoveringAudioRoute(let attempt):
            return PipelineStatusPresentation(
                phase: .speaking,
                title: vi ? "Đang khôi phục loa kính (lần \(attempt))…" : "Restoring glasses speaker (#\(attempt))…",
                detail: vi ? "Kiểm tra tuyến Bluetooth A2DP / HFP" : "Checking Bluetooth audio route",
                progress: nil,
                spokenCue: nil, // Route is currently being restored; speak only once verified.
                isEssentialCue: false,
                severity: .warning,
                coalesceKey: "audio_route"
            )

        case .deliveryPendingGlasses:
            return PipelineStatusPresentation(
                phase: .speaking,
                title: vi ? "Đã có đáp án — chờ loa kính nối lại" : "Answer ready — waiting for glasses speaker",
                detail: vi ? "Không phát ra loa iPhone. Nối lại kính hoặc bấm đúp để nghe." : "Buffered until glasses audio returns.",
                progress: 1.0,
                spokenCue: nil,
                isEssentialCue: false,
                severity: .warning,
                coalesceKey: "audio_route"
            )

        case .listeningFollowUp:
            return PipelineStatusPresentation(
                phase: nil,
                title: vi ? "Đang nghe câu hỏi tiếp theo…" : "Listening for follow-up…",
                detail: vi ? "Hãy nói câu hỏi của bạn" : "Speak your question",
                progress: nil,
                spokenCue: nil,
                isEssentialCue: false,
                severity: .active,
                coalesceKey: nil
            )

        case .notice(let title, let detail, let spoken):
            return PipelineStatusPresentation(
                phase: nil,
                title: title,
                detail: detail,
                progress: nil,
                spokenCue: spoken,
                isEssentialCue: false,
                severity: .neutral,
                coalesceKey: "notice"
            )

        case .failed(let title, let detail, let spoken):
            return PipelineStatusPresentation(
                phase: nil,
                title: title,
                detail: detail,
                progress: nil,
                spokenCue: spoken,
                isEssentialCue: true,
                severity: .error,
                coalesceKey: "error"
            )

        case .terminalError(let title, let detail, let spoken):
            let fallbackSpoken = vi
                ? "Phản hồi lỗi, không thể kết nối AI. Bạn nhấn giữ nút kính để kiểm tra kết nối hoặc bấm lại để thử."
                : "Connection failed. Hold the glasses button to run a health check or press again to retry."
            return PipelineStatusPresentation(
                phase: nil,
                title: title,
                detail: detail,
                progress: nil,
                spokenCue: spoken ?? fallbackSpoken,
                isEssentialCue: true,
                severity: .error,
                coalesceKey: "error"
            )
        }
    }
}

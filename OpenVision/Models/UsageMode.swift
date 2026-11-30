// OpenVision - UsageMode.swift
// Operating modes and upload/status profiles for OpenVision v3.
// All Codable enums decode unknown future values gracefully (PLAN.md N18).

import Foundation

/// High-level operating mode selected in Settings.
enum UsageMode: String, CaseIterable, Identifiable, Sendable {
    /// Homework / exam solving: pressing the glasses button once captures and immediately
    /// sends the configurable short solve prompt; double-press repeats the previous response.
    case study
    /// Everyday use (scenery, signs, translation, objects): pressing the glasses button once
    /// captures a photo and opens the mic for any free-form command; double-press repeats.
    case general

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .study: return "Giải bài tập"
        case .general: return "Sử dụng bình thường"
        }
    }

    var shortLabel: String {
        switch self {
        case .study: return "Giải bài"
        case .general: return "Bình thường"
        }
    }

    var systemImage: String {
        switch self {
        case .study: return "graduationcap.fill"
        case .general: return "eye.fill"
        }
    }

    var summary: String {
        switch self {
        case .study:
            return "Nhấn 1 lần nút trên kính để chụp nhanh và tự gửi giải bài qua loa A2DP siêu ổn định. Nhấn 2 lần để đọc lại câu trả lời."
        case .general:
            return "Nhấn 1 lần nút trên kính để chụp ảnh rồi nói lệnh tự do (phong cảnh, dịch chữ, hỏi vật thể…). Nhấn 2 lần để đọc lại."
        }
    }

    var systemPromptHint: String? {
        switch self {
        case .study:
            return nil
        case .general:
            return """
            ACTIVE MODE: Everyday assistant (general use).
            The user is walking around, looking at scenery, signs, menus, objects, or asking free-form questions. \
            Prefer TYPE: OTHER with clear, concise spoken ANSWER lines unless the user explicitly shows an exercise or asks to solve a math/homework problem.
            """
        }
    }

    var defaultShortPressAction: GlassesButtonAction {
        switch self {
        case .study: return .captureAndSolve
        case .general: return .captureAndListen
        }
    }

    var defaultDoublePressAction: GlassesButtonAction { .repeatAnswer }

    var defaultHoldAction: GlassesButtonAction {
        switch self {
        case .study: return .captureAndListen
        case .general: return .captureAndSolve
        }
    }

    static let studyPromptPresets: [String] = [
        "Giải bài trong ảnh này.",
        "Chỉ đọc đáp án ngắn gọn nhất cho bài trong ảnh này.",
        "Giải chi tiết từng bước bài trong ảnh này.",
        "Kiểm tra xem bài làm trong ảnh này đúng hay sai và sửa lại."
    ]

    static func resolvedSolvePrompt(customPrompt: String, speaksVietnamese: Bool) -> String {
        let trimmed = customPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return speaksVietnamese ? "Giải bài trong ảnh này." : "Solve the problem in this photo."
    }
}

extension UsageMode: Codable {
    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = UsageMode(rawValue: raw) ?? .study
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Upload compression profile balancing upload speed on weak indoor 4G/5G vs pixel sharpness.
enum PhotoUploadProfile: String, CaseIterable, Identifiable, Sendable {
    /// 2048 px long edge, JPEG 0.78 (~200-350 KB): crisp printed math/text, 4-6x faster upload.
    case fastDocument
    /// 3072 px long edge, JPEG 0.85 (~800 KB-2 MB): maximum Gemini Vision detail for dense tiny print.
    case ultraDetail

    var id: String { rawValue }

    var maxDimension: Int {
        switch self {
        case .fastDocument: return 2048
        case .ultraDetail: return 3072
        }
    }

    var jpegQuality: Double {
        switch self {
        case .fastDocument: return 0.78
        case .ultraDetail: return 0.85
        }
    }

    var displayName: String {
        switch self {
        case .fastDocument: return "Nhanh & ổn định (2048 px, ~300 KB)"
        case .ultraDetail: return "Siêu nét (3072 px, nặng hơn)"
        }
    }

    static func from(raw: String) -> PhotoUploadProfile {
        PhotoUploadProfile(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines)) ?? .fastDocument
    }
}

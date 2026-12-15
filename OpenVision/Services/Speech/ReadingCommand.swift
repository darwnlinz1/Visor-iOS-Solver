// OpenVision - ReadingCommand.swift
// Pure Foundation bilingual parser for voice playback control commands (PLAN.md §4.4, T5.3, v4.0).
// Distinguishes short offline reading commands ("tạm dừng", "đọc lại bước 2", "đọc bảng biến thiên",
// "đánh vần vế phải", "đọc rõ ngoặc", "kiểm tra kết nối") from genuine follow-up questions
// ("tại sao câu 3 chọn C?", "giải thích dòng 2").

import Foundation

enum ReadingCommand: Equatable, Sendable {
    enum JumpScope: Equatable, Sendable {
        case any
        case question
        case line
        case problem
        case step
    }

    case pause
    case resume
    case next
    case previous
    case jump(Int, scope: JumpScope = .any)
    case repeatCurrent
    case restart
    case slower
    case faster
    case stop
    // v4.0 Essay Math & Diagnostics offline commands
    case summary
    case readVariationTable
    case readLHS
    case readRHS
    case readNumerator
    case readDenominator
    case spellCurrentExpression(rhsOnly: Bool = false)
    case readExplicitBrackets
    case jumpToFinal
    case healthCheck
    case captureNextPage

    static func parse(_ rawText: String) -> ReadingCommand? {
        // Strip trailing question marks (iOS STT often adds "?" to polite short commands like "đọc lại dòng 3?").
        let strippedRaw = rawText.trimmingCharacters(in: CharacterSet(charactersIn: "?？!！., ").union(.whitespacesAndNewlines))
        let normalized = normalize(strippedRaw)
        guard !normalized.isEmpty else { return nil }

        let questionIndicators = [
            "tại sao", "tai sao", "vì sao", "vi sao", "giải thích", "giai thich",
            "giải chi tiết", "giai chi tiet", "giải tiếp", "giai tiep", "giải nốt", "giai not",
            "làm sao", "lam sao", "như thế nào", "nhu the nao", "bằng bao nhiêu", "bang bao nhieu",
            "chọn gì", "chon gi", "là gì", "la gi", "còn câu", "con cau", "thì sao", "thi sao",
            "why", "how", "what", "explain", "solve", "calculate", "prove"
        ]
        if questionIndicators.contains(where: { normalized.contains($0) }) { return nil }

        let words = normalized.split(separator: " ").map(String.init)
        guard words.count <= 8 else { return nil }

        // Diagnostics & multi-page capture
        let healthCheckPhrases = [
            "kiểm tra kết nối", "kiem tra ket noi", "kiểm tra kính", "kiem tra kinh",
            "kiểm tra mạng", "kiem tra mang", "kiểm tra hệ thống", "kiem tra he thong",
            "health check", "check connection", "test connection"
        ]
        if healthCheckPhrases.contains(normalized) { return .healthCheck }

        if isCaptureNextPage(normalized) { return .captureNextPage }

        // Restart
        let restartPhrases = [
            "đọc lại từ đầu", "doc lai tu dau", "từ đầu", "tu dau", "nghe lại từ đầu", "nghe lai tu dau",
            "from the start", "from the beginning", "start over", "restart", "read from the start"
        ]
        if restartPhrases.contains(normalized) { return .restart }

        // Essay structural & AST Zoom commands
        let summaryPhrases = [
            "tóm tắt", "tom tat", "tóm tắt hướng giải", "tom tat huong giai",
            "đọc tóm tắt", "doc tom tat", "hướng giải", "huong giai",
            "summary", "overview", "read summary"
        ]
        if summaryPhrases.contains(normalized) { return .summary }

        let variationTablePhrases = [
            "đọc bảng biến thiên", "doc bang bien thien", "bảng biến thiên", "bang bien thien",
            "đọc lại bảng biến thiên", "doc lai bang bien thien", "bảng xét dấu", "bang xet dau",
            "đọc bảng xét dấu", "doc bang xet dau", "variation table", "read variation table"
        ]
        if variationTablePhrases.contains(normalized) { return .readVariationTable }

        let spellRHSPhrases = [
            "đánh vần vế phải", "danh van ve phai", "đọc từng ký hiệu vế phải", "doc tung ky hieu ve phai",
            "spell right side", "spell rhs", "spell right hand side"
        ]
        if spellRHSPhrases.contains(normalized) { return .spellCurrentExpression(rhsOnly: true) }

        let spellPhrases = [
            "đánh vần", "danh van", "đánh vần công thức", "danh van cong thuc",
            "đánh vần biểu thức", "danh van bieu thuc", "đọc từng ký hiệu", "doc tung ky hieu",
            "spell", "spell formula", "spell expression"
        ]
        if spellPhrases.contains(normalized) { return .spellCurrentExpression(rhsOnly: false) }

        let lhsPhrases = [
            "đọc vế trái", "doc ve trai", "vế trái", "ve trai", "đọc lại vế trái", "doc lai ve trai",
            "read left side", "left hand side", "lhs"
        ]
        if lhsPhrases.contains(normalized) { return .readLHS }

        let rhsPhrases = [
            "đọc vế phải", "doc ve phai", "vế phải", "ve phai", "đọc lại vế phải", "doc lai ve phai",
            "read right side", "right hand side", "rhs"
        ]
        if rhsPhrases.contains(normalized) { return .readRHS }

        let numeratorPhrases = [
            "đọc tử số", "doc tu so", "tử số", "tu so", "đọc lại tử số", "doc lai tu so",
            "numerator", "read numerator"
        ]
        if numeratorPhrases.contains(normalized) { return .readNumerator }

        let denominatorPhrases = [
            "đọc mẫu số", "doc mau so", "mẫu số", "mau so", "đọc lại mẫu số", "doc lai mau so",
            "denominator", "read denominator"
        ]
        if denominatorPhrases.contains(normalized) { return .readDenominator }

        let explicitPhrases = [
            "đọc rõ ngoặc", "doc ro ngoac", "đọc rõ", "doc ro", "đọc chậm rõ ngoặc", "doc cham ro ngoac",
            "đọc kỹ công thức", "doc ky cong thuc", "đọc lại công thức", "doc lai cong thuc",
            "read explicitly", "read brackets", "explicit brackets"
        ]
        if explicitPhrases.contains(normalized) { return .readExplicitBrackets }

        let finalPhrases = [
            "đọc đáp số", "doc dap so", "đáp số", "dap so", "đọc kết luận", "doc ket luan",
            "kết luận", "ket luan", "đọc kết quả", "doc ket qua",
            "final answer", "read final answer", "read answer"
        ]
        if finalPhrases.contains(normalized) { return .jumpToFinal }

        // Numbered jump targets ("câu n", "dòng n", "bài n", "bước n")
        if let target = parseJumpTarget(normalized) {
            return .jump(target.number, scope: target.scope)
        }

        let pausePhrases = [
            "tạm dừng", "tam dung", "dừng chút", "dung chut", "chờ chút", "cho chut",
            "đợi chút", "doi chut", "pause", "hold on", "wait"
        ]
        if pausePhrases.contains(normalized) { return .pause }

        let resumePhrases = [
            "tiếp tục", "tiep tuc", "đọc tiếp", "doc tiep", "tiếp", "tiep", "tiếp đi", "tiep di",
            "continue", "resume", "keep going", "go on", "play"
        ]
        if resumePhrases.contains(normalized) { return .resume }

        let nextPhrases = [
            "dòng tiếp", "dong tiep", "dòng tiếp theo", "dong tiep theo", "dòng sau", "dong sau",
            "câu tiếp", "cau tiep", "câu tiếp theo", "cau tiep theo", "câu sau", "cau sau",
            "bước tiếp", "buoc tiep", "bước tiếp theo", "buoc tiep theo", "bỏ qua", "bo qua",
            "next", "next line", "next question", "next step", "skip"
        ]
        if nextPhrases.contains(normalized) { return .next }

        let previousPhrases = [
            "dòng trước", "dong truoc", "câu trước", "cau truoc", "bước trước", "buoc truoc",
            "quay lại", "quay lai", "lùi lại", "lui lai",
            "previous", "previous line", "previous question", "previous step", "back", "go back"
        ]
        if previousPhrases.contains(normalized) { return .previous }

        let repeatPhrases = [
            "đọc lại", "doc lai", "lặp lại", "lap lai", "nhắc lại", "nhac lai",
            "nghe lại", "nghe lai", "đọc lại dòng này", "doc lai dong nay",
            "đọc lại câu này", "doc lai cau nay", "đọc lại bước này", "doc lai buoc nay",
            "nói lại", "noi lai",
            "repeat", "repeat that", "say again", "read again", "again"
        ]
        if repeatPhrases.contains(normalized) { return .repeatCurrent }

        let slowerPhrases = [
            "chậm lại", "cham lai", "đọc chậm", "doc cham", "đọc chậm lại", "doc cham lai",
            "chậm hơn", "cham hon", "chậm thôi", "cham thoi",
            "slower", "slow down", "read slower"
        ]
        if slowerPhrases.contains(normalized) { return .slower }

        let fasterPhrases = [
            "nhanh lên", "nhanh len", "đọc nhanh", "doc nhanh", "đọc nhanh lên", "doc nhanh len",
            "nhanh hơn", "nhanh hon",
            "faster", "speed up", "read faster"
        ]
        if fasterPhrases.contains(normalized) { return .faster }

        let stopPhrases = [
            "dừng lại", "dung lai", "dừng", "dung", "thôi", "thoi", "thôi đi", "thoi di",
            "ngừng", "ngung", "ngừng lại", "ngung lai", "im đi", "im di",
            "stop", "stop reading", "quiet", "silence", "enough", "be quiet"
        ]
        if stopPhrases.contains(normalized) { return .stop }

        return nil
    }

    private static func isCaptureNextPage(_ normalized: String) -> Bool {
        let exact = [
            "chụp tiếp", "chup tiep", "chụp trang tiếp", "chup trang tiep",
            "chụp trang tiếp theo", "chup trang tiep theo", "trang tiếp theo", "trang tiep theo",
            "chụp thêm trang", "chup them trang", "capture next page", "next page"
        ]
        if exact.contains(normalized) { return true }
        for prefix in ["chụp tiếp trang ", "chup tiep trang ", "chụp trang ", "chup trang ", "capture page "] {
            if normalized.hasPrefix(prefix) {
                let tail = String(normalized.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                if let n = parseSmallNumber(tail), n >= 2 { return true }
            }
        }
        return false
    }

    private static func normalize(_ raw: String) -> String {
        let lower = raw.lowercased()
        let cleaned = lower.map { ch -> Character in
            (ch.isLetter || ch.isNumber) ? ch : " "
        }
        return String(cleaned)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    private static func parseJumpTarget(_ normalized: String) -> (number: Int, scope: JumpScope)? {
        let prefixes: [(String, JumpScope)] = [
            ("đọc lại câu ", .question), ("doc lai cau ", .question),
            ("đọc câu ", .question), ("doc cau ", .question),
            ("nhảy tới câu ", .question), ("nhay toi cau ", .question),
            ("câu ", .question), ("cau ", .question),
            ("đọc lại bước ", .step), ("doc lai buoc ", .step),
            ("đọc bước ", .step), ("doc buoc ", .step),
            ("nhảy tới bước ", .step), ("nhay toi buoc ", .step),
            ("bước ", .step), ("buoc ", .step),
            ("đọc lại dòng ", .line), ("doc lai dong ", .line),
            ("đọc dòng ", .line), ("doc dong ", .line),
            ("nhảy tới dòng ", .line), ("nhay toi dong ", .line),
            ("dòng ", .line), ("dong ", .line),
            ("đọc lại bài ", .problem), ("doc lai bai ", .problem),
            ("đọc bài ", .problem), ("doc bai ", .problem),
            ("bài ", .problem), ("bai ", .problem),
            ("repeat question ", .question), ("read question ", .question),
            ("go to question ", .question), ("question ", .question),
            ("repeat step ", .step), ("read step ", .step),
            ("go to step ", .step), ("step ", .step),
            ("repeat line ", .line), ("read line ", .line),
            ("go to line ", .line), ("line ", .line),
            ("repeat problem ", .problem), ("problem ", .problem)
        ]
        for (prefix, scope) in prefixes {
            if normalized.hasPrefix(prefix) {
                let tail = String(normalized.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                if let n = parseSmallNumber(tail), n > 0 {
                    return (n, scope)
                }
            }
        }
        return nil
    }

    private static func parseSmallNumber(_ token: String) -> Int? {
        if let n = Int(token) { return n }
        let singleWords: [String: Int] = [
            "một": 1, "mot": 1, "mốt": 1, "one": 1,
            "hai": 2, "two": 2,
            "ba": 3, "three": 3,
            "bốn": 4, "bon": 4, "tư": 4, "tu": 4, "four": 4,
            "năm": 5, "nam": 5, "lăm": 5, "lam": 5, "nhăm": 5, "nham": 5, "five": 5,
            "sáu": 6, "sau": 6, "six": 6,
            "bảy": 7, "bay": 7, "seven": 7,
            "tám": 8, "tam": 8, "eight": 8,
            "chín": 9, "chin": 9, "nine": 9,
            "mười": 10, "muoi": 10, "ten": 10,
            "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15,
            "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19, "twenty": 20
        ]
        if let direct = singleWords[token] { return direct }

        let parts = token.split(separator: " ").map(String.init)
        if parts.count == 2 {
            if (parts[0] == "mười" || parts[0] == "muoi"), let u = singleWords[parts[1]], (1...9).contains(u) {
                return 10 + u
            }
            if (parts[1] == "mươi" || parts[1] == "muoi"), let t = singleWords[parts[0]], (2...9).contains(t) {
                return t * 10
            }
            if let t = singleWords[parts[0]], (2...9).contains(t), let u = singleWords[parts[1]], (1...9).contains(u) {
                return t * 10 + u
            }
        } else if parts.count == 3, (parts[1] == "mươi" || parts[1] == "muoi"),
                  let t = singleWords[parts[0]], (2...9).contains(t),
                  let u = singleWords[parts[2]], (1...9).contains(u) {
            return t * 10 + u
        }
        return nil
    }
}

// OpenVision - AnswerFormat.swift
// Parser for answer format v2.1 (PLAN.md §4.2, v4.0): a TYPE line, then Q / P / L / FINAL / ANSWER lines.
//
// Pure Foundation (no UIKit/AVFoundation, no regular expressions): built on Linux by
// scripts/swift-local/run.sh and on iOS. Never traps, whatever the model sends.
//
// v4.0 upgrades:
// - Joins multiline LaTeX environments (`\begin{cases}`, `\begin{aligned}`, `$$...$$`) BEFORE line
//   classification while preserving the strict streaming prefix invariant.
// - Preserves variation-table sign/arrow cells (`+`, `-`, `||`, `↗`, `↘`) in Markdown tables.
// - Adds `stripMathDelimitersForLanguageDetection(_:)` so LaTeX-first `L1:` lines never lock
//   Vietnamese essays to an English TTS voice.

import Foundation

/// One piece of an answer, in the order the model wrote it.
struct AnswerSection: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// `Qn:` a multiple-choice, true/false or short answer.
        case question(Int)
        /// `Pn:` the heading of one essay problem.
        case problem(Int)
        /// `Ln:` one line of a worked solution.
        case line(Int)
        /// `FINAL:` the result of a problem.
        case final
        /// `ANSWER:` or text without a tag: one sentence per section.
        case answer
    }

    /// The answer of a `question` section, normalized.
    enum QuestionAnswer: Equatable, Sendable {
        /// An option letter, upper-cased: "C".
        case choice(String)
        /// One verdict per statement: "a Đ, b S, c Đ, d S".
        case trueFalse([TrueFalseItem])
        /// A short answer or anything else, as written: "2,5".
        case value(String)
        /// `Qn: ?` (or nothing): the model could not read the question.
        case unreadable
    }

    struct TrueFalseItem: Equatable, Sendable {
        /// Statement letter, lower-cased: "a".
        var label: String
        var isTrue: Bool
    }

    var kind: Kind
    /// What follows the tag: markdown, tags and protocol tokens removed, formulas kept as written.
    var text: String

    init(_ kind: Kind, _ text: String) {
        self.kind = kind
        self.text = text
    }

    /// The normalized answer of a `question` section (nil for every other kind).
    var questionAnswer: QuestionAnswer? {
        guard case .question = kind else { return nil }
        return AnswerFormat.questionAnswer(from: text)
    }
}

/// A whole reply, parsed (`AnswerFormat.parse`), or the part of it that has streamed in so far
/// (`AnswerFormat.partialAnswer(in:)`).
struct ParsedAnswer: Equatable, Sendable {
    /// Decided once, by the first complete line that can decide it: a TYPE line with a known value,
    /// or else the first tag (Q -> MCQ, L / P -> ESSAY, FINAL / ANSWER -> OTHER). Later lines never
    /// change it, so the type known while streaming is the final type. `.other` when no line decides.
    var type: AnswerType
    /// The value of the TYPE line that decided `type` (nil when the type comes from a tag: no TYPE
    /// line, a value that is not understood, or a TYPE line after the first tag).
    var declaredType: AnswerType?
    /// False only while streaming, until the line that decides `type` is complete (`type` is
    /// `.other` until then). A finished reply always has a known type.
    var isTypeKnown: Bool
    var sections: [AnswerSection]
    /// The model asked to see (reply starts with `[[CAPTURE]]`): nothing is read, the app takes a photo.
    var requestsCapture: Bool
    /// The model closed the conversation with `[[END]]`.
    var endsConversation: Bool
    /// `finishReason == MAX_TOKENS`: the cut-off last line is dropped and the app adds a notice.
    var isTruncated: Bool
}

enum AnswerFormat {
    /// Reply of a model that must see something first (the app takes a photo and asks again).
    static let captureToken = "[[CAPTURE]]"
    /// Last line of a goodbye: the app speaks it and closes the session.
    static let endToken = "[[END]]"
    /// Gemini `finishReason` of a reply that hit `maxOutputTokens`.
    static let maxTokensFinishReason = "MAX_TOKENS"

    // MARK: - Entry points

    /// Parses a finished reply. With `finishReason == "MAX_TOKENS"` the last line is treated as cut
    /// off (it is dropped, like while streaming) and `isTruncated` is set.
    static func parse(_ raw: String, finishReason: String? = nil) -> ParsedAnswer {
        let full = scan(raw, isFinal: true)
        let truncated = isTruncated(finishReason: finishReason)
        var sections = full.sections
        if truncated && !full.requestsCapture {
            sections = scan(raw, isFinal: false).sections
        }
        return ParsedAnswer(type: full.type ?? .other, declaredType: full.declaredType, isTypeKnown: true,
                            sections: full.requestsCapture ? [] : sections,
                            requestsCapture: full.requestsCapture,
                            endsConversation: endsConversation(raw),
                            isTruncated: truncated)
    }

    /// A reply that is still streaming in, as far as it can no longer change: the sections of
    /// `completedSections(in:)`, and the type once the TYPE line (or, without one, the first tag
    /// line) is complete. Until then `type` is `.other` and `isTypeKnown` is false; after that the
    /// type is the one `parse(_:)` gives for the finished reply. `isTruncated` is always false here
    /// (only the finish reason of the finished reply can tell).
    static func partialAnswer(in accumulated: String) -> ParsedAnswer {
        let partial = scan(accumulated, isFinal: false)
        return ParsedAnswer(type: partial.type ?? .other, declaredType: partial.declaredType,
                            isTypeKnown: partial.type != nil,
                            sections: partial.sections,
                            requestsCapture: partial.requestsCapture,
                            endsConversation: endsConversation(accumulated),
                            isTruncated: false)
    }

    /// Sections of a reply that is still streaming in: only the ones that can no longer change.
    /// The last line is held back while it is incomplete (it may be half a tag); ANSWER and
    /// untagged text are released one finished sentence at a time.
    static func completedSections(in accumulated: String) -> [AnswerSection] {
        scan(accumulated, isFinal: false).sections
    }

    static func endsConversation(_ raw: String) -> Bool {
        raw.range(of: endToken, options: .caseInsensitive) != nil
    }

    static func isTruncated(finishReason: String?) -> Bool {
        finishReason?.uppercased() == maxTokensFinishReason
    }

    // MARK: - Language detection helper (v4.0 — fixes LaTeX-first English lock §1.1)

    /// Strips delimited math spans (`$...$`, `$$...$$`, `\(...\)`, `\[...\]`) and bare LaTeX
    /// commands (`\Delta`, `\lim`, `\frac`, `\begin{cases}`, etc.) so natural-language detection
    /// inspects ONLY prose words. Natural text inside `\text{...}` is preserved so Vietnamese
    /// phrases like `\text{với mọi}` still signal Vietnamese.
    static func stripMathDelimitersForLanguageDetection(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        let spans = MathSpanSplitter.splitDelimited(text)
        var proseParts: [String] = []
        for span in spans {
            switch span {
            case .prose(let prose):
                let cleaned = stripBareLatexCommands(prose)
                if !cleaned.isEmpty { proseParts.append(cleaned) }
            case .math(let latex):
                // Preserve only explicit `\text{...}` natural words inside formulas.
                let extracted = extractTextCommandContents(from: latex)
                if !extracted.isEmpty { proseParts.append(extracted) }
            }
        }
        return proseParts.joined(separator: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    /// Pure Foundation language detector using `stripMathDelimitersForLanguageDetection(_:)`.
    /// Returns `"vi"` or `"en"`; never mistakes LaTeX commands (`\Delta`, `\lim`, `\frac`) for English.
    static func detectLanguage(
        sections: [AnswerSection],
        fallbackQuestion: String = "",
        defaultVietnamese: Bool = true
    ) -> String {
        let joinedProse = stripMathDelimitersForLanguageDetection(sections.map(\.text).joined(separator: " "))
        if let decided = classifyProseLanguage(joinedProse) {
            return decided
        }
        let questionProse = stripMathDelimitersForLanguageDetection(fallbackQuestion)
        if let decided = classifyProseLanguage(questionProse) {
            return decided
        }
        return defaultVietnamese ? "vi" : "en"
    }

    private static let vietnameseDiacriticChars: Set<Character> = Set(
        "ăâđêôơưĂÂĐÊÔƠƯáàảãạấầẩẫậắằẳẵặéèẻẽẹếềểễệíìỉĩịóòỏõọốồổỗộớờởỡợúùủũụứừửữựýỳỷỹỵ" +
        "ÁÀẢÃẠẤẦẨẪẬẮẰẲẴẶÉÈẺẼẸẾỀỂỄỆÍÌỈĨỊÓÒỎÕỌỐỒỔỖỘỚỜỞỠỢÚÙỦŨỤỨỪỬỮỰÝỲỶỸỴ"
    )

    private static func classifyProseLanguage(_ prose: String) -> String? {
        guard !prose.isEmpty else { return nil }
        if prose.contains(where: { vietnameseDiacriticChars.contains($0) }) {
            return "vi"
        }
        let words = prose.split(whereSeparator: { !$0.isLetter }).map(String.init)
        let asciiWords = words.filter { $0.count >= 3 && $0.allSatisfy { $0.isASCII } }
        guard asciiWords.count >= 2 else { return nil }
        return "en"
    }

    private static func extractTextCommandContents(from latex: String) -> String {
        let chars = Array(latex)
        let textCmds: Set<String> = ["text", "textrm", "textit", "textbf", "mbox", "textnormal"]
        var out: [String] = []
        var i = 0
        while i < chars.count {
            if chars[i] == "\\", i + 1 < chars.count, chars[i + 1].isASCII && chars[i + 1].isLetter {
                var j = i + 1
                while j < chars.count, chars[j].isASCII && chars[j].isLetter { j += 1 }
                let cmd = String(chars[(i + 1)..<j])
                if textCmds.contains(cmd) {
                    var k = j
                    while k < chars.count, chars[k].isWhitespace { k += 1 }
                    if k < chars.count, chars[k] == "{" {
                        var depth = 1
                        k += 1
                        let start = k
                        while k < chars.count, depth > 0 {
                            if chars[k] == "\\" { k += 2; continue }
                            if chars[k] == "{" { depth += 1 }
                            else if chars[k] == "}" { depth -= 1; if depth == 0 { break } }
                            k += 1
                        }
                        let inner = String(chars[start..<min(k, chars.count)])
                        if !inner.isEmpty { out.append(inner) }
                        i = min(k + 1, chars.count)
                        continue
                    }
                }
                i = j
                continue
            }
            i += 1
        }
        return out.joined(separator: " ")
    }

    private static func stripBareLatexCommands(_ prose: String) -> String {
        let chars = Array(prose)
        var out: [Character] = []
        out.reserveCapacity(chars.count)
        var i = 0
        while i < chars.count {
            if chars[i] == "\\" {
                var j = i + 1
                if j < chars.count, chars[j].isASCII && chars[j].isLetter {
                    while j < chars.count, chars[j].isASCII && chars[j].isLetter { j += 1 }
                    let cmd = String(chars[(i + 1)..<j])
                    // Drop `\begin{env}` / `\end{env}` / `\mathbb{R}` / `\operatorname{...}` argument names.
                    if ["begin", "end", "mathbb", "mathrm", "mathbf", "mathcal", "operatorname", "color", "label", "tag"].contains(cmd) {
                        var k = j
                        while k < chars.count, chars[k].isWhitespace { k += 1 }
                        if k < chars.count, chars[k] == "{" {
                            var depth = 1
                            k += 1
                            while k < chars.count, depth > 0 {
                                if chars[k] == "{" { depth += 1 }
                                else if chars[k] == "}" { depth -= 1 }
                                k += 1
                            }
                            j = k
                        }
                    }
                    out.append(" ")
                    i = j
                    continue
                } else {
                    out.append(" ")
                    i = min(i + 2, chars.count)
                    continue
                }
            }
            out.append(chars[i])
            i += 1
        }
        return String(out)
    }

    /// The notice read after a reply that was cut by `MAX_TOKENS` (PLAN.md §4.2). "giải tiếp" is a
    /// new question for Gemini, not the reading command "tiếp tục".
    static func truncationNotice(after sections: [AnswerSection], languageCode: String) -> String {
        let vietnamese = languageCode.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("vi")
        let place: String
        switch sections.last?.kind {
        case .line(let n)?: place = vietnamese ? "dòng \(n)" : "line \(n)"
        case .question(let n)?: place = vietnamese ? "câu \(n)" : "question \(n)"
        case .problem(let n)?: place = vietnamese ? "bài \(n)" : "problem \(n)"
        default:
            return vietnamese
                ? "Câu trả lời dài nên mình dừng ở đây. Bạn hỏi 'giải tiếp' để mình giải nốt."
                : "The answer is long, so I stopped here. Say 'solve the rest' and I will finish it."
        }
        return vietnamese
            ? "Lời giải dài nên mình dừng ở \(place). Bạn hỏi 'giải tiếp' để mình giải nốt."
            : "The solution is long, so I stopped at \(place). Say 'solve the rest' and I will finish it."
    }

    /// Rebuilds a v2.1 tagged reply from a stored `ReadingRecord` for `GeminiLiveService.seedHistory`,
    /// so continued conversations keep the model in the v2.1 format (PLAN.md T4.3).
    static func text(for record: ReadingRecord) -> String {
        var lines: [String] = ["TYPE: \(record.answerType.rawValue.uppercased())"]
        for segment in record.segments {
            switch segment.kind {
            case .mcq(let n):
                lines.append("Q\(n): \(stripSegmentLabel(segment.displayText, prefixes: ["Câu \(n)", "Question \(n)"]))")
            case .problem(let n):
                lines.append("P\(n): \(segment.displayText)")
            case .line(let n):
                lines.append("L\(n): \(stripSegmentLabel(segment.displayText, prefixes: ["Dòng \(n)", "Line \(n)"]))")
            case .final:
                lines.append("FINAL: \(stripSegmentLabel(segment.displayText, prefixes: ["Đáp số", "Answer"]))")
            case .answer:
                let body = segment.displayText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !body.isEmpty { lines.append("ANSWER: \(body)") }
            case .notice:
                continue
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Fallback when seeding a legacy history entry that has no `ReadingRecord`.
    static func text(forLegacyHistory text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "TYPE: OTHER\nANSWER: " }
        if trimmed.uppercased().hasPrefix("TYPE:") { return trimmed }
        var lines = ["TYPE: OTHER"]
        for line in trimmed.split(whereSeparator: \.isNewline) {
            let s = line.trimmingCharacters(in: .whitespaces)
            if !s.isEmpty { lines.append("ANSWER: \(s)") }
        }
        return lines.joined(separator: "\n")
    }

    private static func stripSegmentLabel(_ text: String, prefixes: [String]) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in prefixes {
            if trimmed.lowercased().hasPrefix(prefix.lowercased()) {
                var rest = trimmed.dropFirst(prefix.count)
                while let first = rest.first, first == ":" || first == "." || first.isWhitespace {
                    rest = rest.dropFirst()
                }
                return String(rest)
            }
        }
        return trimmed
    }

    // MARK: - Question answers (MCQ, true/false, short answer)

    /// Normalizes what follows `Qn:`: "?" -> unreadable, "a Đ, b S, c Đ, d S" (also D/S, T/F,
    /// đúng/sai, true/false, unlabeled "Đ S Đ S" or "ĐSĐS") -> true/false items, a lone letter ->
    /// choice, anything else -> value.
    static func questionAnswer(from text: String) -> AnswerSection.QuestionAnswer {
        var answer = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while answer.last == "." { answer.removeLast() }
        answer = answer.trimmingCharacters(in: .whitespaces)
        if answer.allSatisfy({ $0 == "?" || $0 == "？" }) { return .unreadable }   // also ""
        if let items = trueFalseItems(in: answer) { return .trueFalse(items) }
        if let letter = choiceLetter(in: answer) { return .choice(letter) }
        return .value(answer)
    }

    private static func choiceLetter(in answer: String) -> String? {
        let core = answer.trimmingCharacters(in: CharacterSet(charactersIn: "()[]* "))
        guard core.count == 1, let letter = core.first, letter.isASCII,
              "abcdefgh".contains(letter.lowercased()) else { return nil }
        return letter.uppercased()
    }

    private static func trueFalseItems(in answer: String) -> [AnswerSection.TrueFalseItem]? {
        let separators = Set<Character>(",;:.)(-–—/|=[]*")
        let tokens = answer.split(whereSeparator: { $0.isWhitespace || separators.contains($0) }).map(String.init)
        guard !tokens.isEmpty, tokens.count <= 32 else { return nil }

        // Labeled: "a Đ, b S, c Đ, d S", "a) Đúng b) Sai", "A: True, B: False".
        if tokens.count % 2 == 0 {
            var items: [AnswerSection.TrueFalseItem] = []
            var labels = Set<String>()
            for pair in stride(from: 0, to: tokens.count, by: 2) {
                let label = tokens[pair].lowercased()
                guard label.count == 1, "abcdefgh".contains(label), labels.insert(label).inserted,
                      let isTrue = verdict(tokens[pair + 1]) else {
                    items = []
                    break
                }
                items.append(.init(label: label, isTrue: isTrue))
            }
            if !items.isEmpty && !(items.count == 1 && (tokens[1].lowercased() == "d" || verdict(tokens[0]) != nil)) {
                return items
            }
        }

        // Unlabeled verdicts: "Đ S Đ S", "Đúng, Sai, Đúng, Sai", "True False True False".
        if tokens.count >= 2 {
            let verdicts = tokens.compactMap(verdict)
            if verdicts.count == tokens.count && !tokens.allSatisfy({ $0.lowercased() == "d" }) {
                return labeled(verdicts)
            }
        }

        // Compact: "ĐSĐS", "DSDS", "TFTF".
        if tokens.count == 1, let word = tokens.first, (2...8).contains(word.count) {
            let verdicts = word.compactMap { verdict(String($0)) }
            if verdicts.count == word.count && !word.allSatisfy({ $0 == "d" || $0 == "D" }) {
                return labeled(verdicts)
            }
        }
        return nil
    }

    private static func labeled(_ verdicts: [Bool]) -> [AnswerSection.TrueFalseItem] {
        zip("abcdefghijklmnopqrstuvwxyz", verdicts).map { .init(label: String($0.0), isTrue: $0.1) }
    }

    private static func verdict(_ token: String) -> Bool? {
        switch token.lowercased() {
        case "đ", "ð", "d", "đúng", "dung", "đung", "t", "true": return true
        case "s", "sai", "f", "false": return false
        default: return nil
        }
    }

    // MARK: - TYPE values

    /// "MCQ", "ESSAY", "MIXED", "OTHER" (any case; Vietnamese names accepted). Nil when unknown.
    static func answerType(fromTypeValue value: String) -> AnswerType? {
        let v = value.uppercased()
        let mixed = v.contains("MIXED") || v.contains("HỖN HỢP") || v.contains("HON HOP")
        let mcq = v.contains("MCQ") || v.contains("MULTIPLE") || v.contains("TRẮC NGHIỆM") || v.contains("TRAC NGHIEM")
        let essay = v.contains("ESSAY") || v.contains("TỰ LUẬN") || v.contains("TU LUAN")
        let other = v.contains("OTHER") || v.contains("KHÁC") || v.contains("KHAC")
        if mixed || (mcq && essay) { return .mixed }
        if mcq { return .mcq }
        if essay { return .essay }
        if other { return .other }
        return nil
    }

    // MARK: - Sentences

    private static let sentenceTerminators: Set<Character> = [".", "!", "?", "…"]

    /// Splits text into sentences: a terminator (. ! ? …) followed by whitespace, never inside `$…$`,
    /// so "2.5" and formulas stay whole, and never right after a list marker, so "1. Mở app." stays
    /// one sentence. With `isComplete == false` only finished sentences are returned (the text may
    /// still grow), and they never change as it grows.
    static func sentences(in text: String, isComplete: Bool = true) -> [String] {
        let chars = Array(text)
        var result: [String] = []
        var start = 0
        var inMath = false
        var i = 0

        func take(_ end: Int) {
            guard start < end else { return }
            let sentence = String(chars[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            if sentence.contains(where: { $0.isLetter || $0.isNumber || variationTableSymbols.contains($0) }) {
                result.append(sentence)
            }
            start = end
        }

        while i < chars.count {
            let ch = chars[i]
            if ch == "$" && (i == 0 || chars[i - 1] != "\\") {
                inMath.toggle()
                if i + 1 < chars.count && chars[i + 1] == "$" { i += 1 }   // "$$" is one delimiter
            } else if !inMath && sentenceTerminators.contains(ch) {
                let next = i + 1
                let atBoundary = next < chars.count ? chars[next].isWhitespace : isComplete
                if atBoundary && !isListMarker(chars[start..<next]) {
                    take(next)
                }
            }
            i += 1
        }
        if isComplete { take(chars.count) }
        return result
    }

    /// "1.", "12.", "a.", "B.": a sentence that is only this is the number or letter of a list item,
    /// so it goes on ("1. Paris là thủ đô." is one sentence). "Chọn đáp án a." still ends.
    private static func isListMarker(_ text: ArraySlice<Character>) -> Bool {
        let marker = text.drop(while: { $0.isWhitespace })
        guard marker.last == ".", (2...3).contains(marker.count) else { return false }
        let label = marker.dropLast()
        if label.count == 1, let letter = label.first, letter.isLetter { return true }
        return label.allSatisfy { $0.isASCII && $0.isNumber }
    }

    // MARK: - Logical line assembly (multiline LaTeX environments)

    private struct LogicalLine {
        let text: String
        let isComplete: Bool
    }

    /// Joins physical lines that sit inside an open LaTeX environment (`\begin{cases}...\end{cases}`,
    /// `\begin{aligned}...\end{aligned}`, matrices, etc.) so multiline systems are never shattered
    /// across lines. Preserves the strict streaming prefix invariant: an unclosed environment stays
    /// `isComplete == false` while streaming (`isFinal == false`).
    private static func logicalLines(in raw: String, isFinal: Bool) -> [LogicalLine] {
        let physical = raw.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline })
        var out: [LogicalLine] = []
        var buffer = ""
        var envDepth = 0
        var hasBuffer = false

        for (idx, sub) in physical.enumerated() {
            let line = String(sub)
            let physicalComplete = isFinal || idx < physical.count - 1

            if hasBuffer {
                buffer += " " + line.trimmingCharacters(in: .whitespaces)
            } else {
                buffer = line
                hasBuffer = true
            }

            let delta = environmentDepthDelta(in: line)
            envDepth = max(0, envDepth + delta)

            if envDepth == 0 {
                out.append(LogicalLine(text: buffer, isComplete: physicalComplete))
                buffer = ""
                hasBuffer = false
            } else if idx == physical.count - 1 {
                out.append(LogicalLine(text: buffer, isComplete: isFinal))
                buffer = ""
                hasBuffer = false
            }
        }
        return out
    }

    /// Net change in `\begin{...}` minus `\end{...}` depth on a single line.
    private static func environmentDepthDelta(in line: String) -> Int {
        guard line.contains("\\begin{") || line.contains("\\end{") else { return 0 }
        let chars = Array(line)
        var delta = 0
        var i = 0
        while i < chars.count {
            if chars[i] == "\\" {
                if matchesLiteral("\\begin{", in: chars, at: i) {
                    delta += 1
                    i += 7
                    continue
                }
                if matchesLiteral("\\end{", in: chars, at: i) {
                    delta -= 1
                    i += 5
                    continue
                }
            }
            i += 1
        }
        return delta
    }

    private static func matchesLiteral(_ literal: String, in chars: [Character], at start: Int) -> Bool {
        let target = Array(literal)
        guard start + target.count <= chars.count else { return false }
        for offset in 0..<target.count {
            if chars[start + offset] != target[offset] { return false }
        }
        return true
    }

    // MARK: - Scanner

    private enum Tag: Equatable {
        case type, question(Int), problem(Int), line(Int), final, answer
    }

    private enum LineClass {
        /// Incomplete line that may still become a tag, a code fence or a table row.
        case undecided
        /// Nothing to read: empty, markdown rule, code fence, table separator.
        case skip
        /// Text without a tag (leading markdown markers removed).
        case plain(String)
        /// A tag and the raw text after it.
        case tag(Tag, String)
    }

    private struct ScanResult {
        var sections: [AnswerSection] = []
        /// Set by the first complete line that decides the answer type; never changed afterwards.
        var type: AnswerType?
        /// The value of the TYPE line, when a TYPE line decided `type`.
        var declaredType: AnswerType?
        var requestsCapture = false

        mutating func decideType(_ decided: AnswerType, declared: Bool) {
            guard type == nil else { return }
            type = decided
            if declared { declaredType = decided }
        }
    }

    /// One pass over the reply. `isFinal == false`: the last line may still grow, so it is
    /// classified as a prefix and nothing that could change is emitted.
    private static func scan(_ raw: String, isFinal: Bool) -> ScanResult {
        var result = ScanResult()
        let lines = logicalLines(in: raw, isFinal: isFinal)
        var pending: Tag?          // Q / P / L / FINAL with nothing after it: content on the next line
        var sawContent = false     // a line other than TYPE was seen ([[CAPTURE]] must come first)

        func flushPending() {
            guard let tag = pending else { return }
            pending = nil
            switch tag {
            case .question(let n): result.sections.append(AnswerSection(.question(n), ""))   // read as unreadable
            case .problem(let n): result.sections.append(AnswerSection(.problem(n), ""))     // "Bài n."
            default: break                                                                  // empty L / FINAL
            }
        }

        func appendSentences(of content: String, isComplete: Bool) {
            for sentence in sentences(in: clean(content), isComplete: isComplete) {
                result.sections.append(AnswerSection(.answer, sentence))
            }
        }

        lineLoop: for logical in lines {
            let isComplete = logical.isComplete
            let lineClass = classify(Array(logical.text), isComplete: isComplete)

            if !sawContent {
                var probe: String?
                switch lineClass {
                case .tag(.type, _), .skip, .undecided: probe = nil
                case .tag(_, let content), .plain(let content): probe = content
                }
                if let probe {
                    let head = probe.trimmingCharacters(in: .whitespaces).uppercased()
                    if head.hasPrefix(captureToken) {
                        result.sections = []
                        result.requestsCapture = true
                        return result
                    }
                    if !isComplete && captureToken.hasPrefix(head) { break lineLoop }
                }
            }

            switch lineClass {
            case .undecided:
                break lineLoop
            case .skip:
                continue
            case .tag(.type, let content):
                guard isComplete else { break lineLoop }
                flushPending()
                if let type = answerType(fromTypeValue: clean(content)) { result.decideType(type, declared: true) }
            case .tag(.answer, let content):
                flushPending()
                sawContent = true
                if isComplete { result.decideType(inferredType(from: .answer), declared: false) }
                appendSentences(of: content, isComplete: isComplete)
                if !isComplete { break lineLoop }
            case .tag(let tag, let content):
                flushPending()
                sawContent = true
                guard isComplete else { break lineLoop }
                result.decideType(inferredType(from: tag), declared: false)
                let text = cleanTagged(content)
                if text.isEmpty {
                    pending = tag
                } else if let kind = sectionKind(tag) {
                    result.sections.append(AnswerSection(kind, text))
                }
            case .plain(let content):
                sawContent = true
                if let tag = pending {
                    guard isComplete else { break lineLoop }
                    pending = nil
                    let text = cleanTagged(content)
                    if !text.isEmpty, let kind = sectionKind(tag) {
                        result.sections.append(AnswerSection(kind, text))
                    }
                } else {
                    appendSentences(of: content, isComplete: isComplete)
                    if !isComplete { break lineLoop }
                }
            }
        }
        if isFinal { flushPending() }
        return result
    }

    private static func sectionKind(_ tag: Tag) -> AnswerSection.Kind? {
        switch tag {
        case .type: return nil
        case .question(let n): return .question(n)
        case .problem(let n): return .problem(n)
        case .line(let n): return .line(n)
        case .final: return .final
        case .answer: return .answer
        }
    }

    /// The type a tag implies when no TYPE line came before it (PLAN.md §4.2): Q -> MCQ,
    /// L / P -> ESSAY, anything else -> OTHER.
    private static func inferredType(from tag: Tag) -> AnswerType {
        switch tag {
        case .question: return .mcq
        case .problem, .line: return .essay
        case .type, .final, .answer: return .other
        }
    }

    // MARK: - Content cleaning

    private static func clean(_ content: String) -> String {
        var text = content
        for token in [endToken, captureToken] {
            text = text.replacingOccurrences(of: token, with: "", options: .caseInsensitive)
        }
        text = text.replacingOccurrences(of: "**", with: "")
        var collapsed = ""
        var lastWasSpace = false
        for ch in text {
            let isSpace = ch.isWhitespace
            if isSpace && lastWasSpace { continue }
            collapsed.append(isSpace ? " " : ch)
            lastWasSpace = isSpace
        }
        while collapsed.first == " " { collapsed.removeFirst() }
        return collapsed
    }

    private static func cleanTagged(_ content: String) -> String {
        clean(content).trimmingCharacters(in: CharacterSet(charactersIn: "* ").union(.whitespacesAndNewlines))
    }

    // MARK: - Line classification

    private enum Keyword {
        case type, question, problem, line, final, answer
    }

    private struct KeywordSpec {
        let spelling: [Character]
        let keyword: Keyword
        let numbered: Bool
    }

    /// Tag words, longest first. Case-insensitive; a space matches any run of whitespace.
    private static let keywords: [KeywordSpec] = {
        let table: [(String, Keyword, Bool)] = [
            ("final answer", .final, false), ("kết luận", .final, false), ("ket luan", .final, false),
            ("đáp số", .final, false), ("dap so", .final, false), ("final", .final, false),
            ("trả lời", .answer, false), ("tra loi", .answer, false), ("answer", .answer, false),
            ("type", .type, false),
            ("question", .question, true), ("câu", .question, true), ("cau", .question, true), ("q", .question, true),
            ("problem", .problem, true), ("bài", .problem, true), ("bai", .problem, true), ("p", .problem, true),
            ("line", .line, true), ("dòng", .line, true), ("dong", .line, true), ("l", .line, true),
        ]
        return table.map { KeywordSpec(spelling: Array($0.0), keyword: $0.1, numbered: $0.2) }
            .sorted { $0.spelling.count > $1.spelling.count }
    }()

    /// Markdown that may come before a tag: bullets, headings, quotes, bold, invisible characters.
    private static let leadingDecorations: Set<Character> = ["-", "*", "#", "•", ">", "+", "_", "–", "—", "·", "\u{FEFF}", "\u{200B}"]

    /// Mathematical sign & monotonicity symbols preserved in Markdown variation tables (`bảng biến thiên`).
    private static let variationTableSymbols: Set<Character> = ["+", "-", "−", "↗", "↘", "↑", "↓", "∞", "‖"]

    private static func classify(_ chars: [Character], isComplete: Bool) -> LineClass {
        let n = chars.count
        var i = 0
        var run: Character?
        var runLength = 0
        var boldOpen = false
        while i < n, chars[i].isWhitespace || leadingDecorations.contains(chars[i]) {
            let ch = chars[i]
            if ch == "*" || ch == "_" {
                runLength = (run == ch) ? runLength + 1 : 1
                run = ch
                if runLength >= 2 { boldOpen = true }
            } else {
                run = nil
                runLength = 0
            }
            i += 1
        }
        guard i < n else { return isComplete ? .skip : .undecided }

        var start = i
        var bracketOpen = false
        if chars[start] == "[" {
            bracketOpen = true
            start += 1
            while start < n, chars[start].isWhitespace || chars[start] == "*" { start += 1 }
        }

        var mayBecomeTag = false
        if start < n {
            for spec in keywords {
                switch matchTag(spec, chars, at: start, boldOpen: boldOpen, bracketOpen: bracketOpen, isComplete: isComplete) {
                case .tag(let tag, let contentStart):
                    return .tag(tag, contentStart < n ? String(chars[contentStart...]) : "")
                case .partial:
                    mayBecomeTag = true
                case .failed:
                    continue
                }
            }
        } else if !isComplete {
            mayBecomeTag = true
        }
        if mayBecomeTag && !isComplete { return .undecided }
        return plain(chars, isComplete: isComplete)
    }

    private enum TagMatch {
        case tag(Tag, contentStart: Int)
        case partial
        case failed
    }

    private static func matchTag(_ spec: KeywordSpec, _ c: [Character], at start: Int,
                                 boldOpen: Bool, bracketOpen: Bool, isComplete: Bool) -> TagMatch {
        let n = c.count
        let endOfInput: TagMatch = isComplete ? .failed : .partial
        var i = start

        // 1. The tag word.
        for letter in spec.spelling {
            guard i < n else { return endOfInput }
            if letter == " " {
                guard c[i].isWhitespace else { return .failed }
                while i < n, c[i].isWhitespace { i += 1 }
                continue
            }
            guard c[i].lowercased() == String(letter) else { return .failed }
            i += 1
        }

        // 2. Its number ("Q12", "Câu 12") or, for words, a word boundary ("finally" is not FINAL).
        var number = 0
        if spec.numbered {
            while i < n, c[i].isWhitespace { i += 1 }
            var digits = 0
            while i < n, c[i].isASCII, let digit = c[i].wholeNumberValue {
                digits += 1
                guard digits <= 4 else { return .failed }
                number = number * 10 + digit
                i += 1
            }
            if digits == 0 { return i < n ? .failed : endOfInput }
            if i == n && !isComplete { return .partial }   // more digits may follow
        } else if i < n, c[i].isLetter || c[i].isNumber {
            return .failed
        }

        let tag: Tag
        switch spec.keyword {
        case .type: tag = .type
        case .question: tag = .question(number)
        case .problem: tag = .problem(number)
        case .line: tag = .line(number)
        case .final: tag = .final
        case .answer: tag = .answer
        }

        // 3. Closing markdown: "**Q1**", "[Q1]", "Q1 :".
        var closedBold = false
        var closedBracket = false
        var stars = 0
        while i < n {
            let ch = c[i]
            if ch == "*" || ch == "_" {
                stars += 1
                if stars >= 2 { closedBold = true }
            } else if ch == "]" && bracketOpen && !closedBracket {
                closedBracket = true
            } else if !ch.isWhitespace {
                break
            }
            i += 1
        }
        let labelled = (boldOpen && closedBold) || (bracketOpen && closedBracket)
        guard i < n else { return labelled ? .tag(tag, contentStart: n) : endOfInput }

        // 4. The separator.
        var contentStart: Int
        let ch = c[i]
        if ch == ":" || ch == "：" {
            contentStart = i + 1
        } else if spec.numbered && ch == ")" {
            contentStart = i + 1
        } else if spec.numbered && (ch == "." || ch == "-" || ch == "–" || ch == "—") {
            if i + 1 < n {
                guard c[i + 1].isWhitespace else { return labelled ? .tag(tag, contentStart: i) : .failed }
            } else if !isComplete {
                return labelled ? .tag(tag, contentStart: i) : .partial
            }
            contentStart = i + 1
        } else if labelled {
            contentStart = i
        } else {
            return .failed
        }

        // 5. Bold closed after the colon ("**Q1:** A") and spaces.
        while contentStart < n, c[contentStart] == "*" || c[contentStart].isWhitespace { contentStart += 1 }
        return .tag(tag, contentStart: contentStart)
    }

    private static func markdownPrefixEnd(_ c: [Character]) -> Int {
        let n = c.count
        let bullets: Set<Character> = ["-", "*", "•", "+", ">", "–", "—", "·"]
        var i = 0
        while i < n {
            let ch = c[i]
            if ch.isWhitespace || ch == "\u{FEFF}" || ch == "\u{200B}" {
                i += 1
            } else if (ch == "*" || ch == "_") && i + 1 < n && c[i + 1] == ch {
                while i < n, c[i] == ch { i += 1 }
            } else if ch == "#" {
                while i < n, c[i] == "#" { i += 1 }
            } else if bullets.contains(ch) && i + 1 < n && c[i + 1].isWhitespace {
                i += 2
            } else {
                break
            }
        }
        return i
    }

    /// Parses a Markdown table row (`| a | b |`), preserving variation-table cells (`+`, `-`, `||`, `↗`, `↘`).
    private static func parseMarkdownTableCells(_ line: String) -> [String] {
        // Strip outer leading and trailing `|`, then walk carefully so `||` inside a cell stays intact.
        let inner = String(line.dropFirst().dropLast())
        let chars = Array(inner)
        var cells: [String] = []
        var current = ""
        var i = 0
        while i < chars.count {
            if chars[i] == "|" {
                // `||` surrounded by whitespace (or at cell boundary) is a variation-table undefined bar, NOT two delimiters.
                if i + 1 < chars.count && chars[i + 1] == "|" {
                    let trimmedCur = current.trimmingCharacters(in: .whitespaces)
                    if trimmedCur.isEmpty {
                        current += "||"
                        i += 2
                        continue
                    }
                }
                let cell = current.trimmingCharacters(in: .whitespaces)
                if !cell.isEmpty { cells.append(cell) }
                current = ""
                i += 1
            } else {
                current.append(chars[i])
                i += 1
            }
        }
        let tail = current.trimmingCharacters(in: .whitespaces)
        if !tail.isEmpty { cells.append(tail) }
        return cells
    }

    private static func isMarkdownTableSeparatorCell(_ cell: String) -> Bool {
        guard cell.contains("-") else { return false }
        let trimmed = cell.trimmingCharacters(in: .whitespaces)
        // A single "-" is a minus sign in a variation table, NOT a markdown separator (`---`, `:---:`, `--`).
        if trimmed == "-" { return false }
        return trimmed.allSatisfy { $0 == "-" || $0 == ":" }
    }

    private static func isReadableTableCell(_ cell: String) -> Bool {
        if cell == "||" { return true }
        return cell.contains(where: { $0.isLetter || $0.isNumber || variationTableSymbols.contains($0) })
    }

    private static func plain(_ chars: [Character], isComplete: Bool) -> LineClass {
        let start = markdownPrefixEnd(chars)
        let body = start < chars.count ? String(chars[start...]) : ""
        if body.first == "`" || body.first == "|" {
            guard isComplete else { return .undecided }
            let line = body.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") { return .skip }
            if line.count >= 2, line.hasPrefix("|"), line.hasSuffix("|") {
                let cells = parseMarkdownTableCells(line)
                if cells.count >= 2 {
                    if cells.allSatisfy(isMarkdownTableSeparatorCell) { return .skip }
                    let readable = cells.filter(isReadableTableCell)
                    return readable.isEmpty ? .skip : .plain(readable.joined(separator: ", "))
                }
            }
        }
        if isComplete && !body.contains(where: { $0.isLetter || $0.isNumber }) { return .skip }
        return .plain(body)
    }
}

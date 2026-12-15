// OpenVision - VietMathSpeech.swift
// Entry point of the spoken-math module (PLAN.md §4.3, v4.0 ClearSpeak-VN v2.5):
// answer text -> pieces to speak, one sentence or one formula per piece, with 350ms breath pauses
// around `⇔`/`⇒` and phrase-safe splitting (never chopping `"nhỏ hơn | hoặc bằng"`).
// Pure Swift, Foundation only, Sendable.

import Foundation

/// What the reading engine speaks: words (one utterance each; `isMath` marks a formula, read at
/// `mathRateFactor` and followed by `pauseAfterFormula`) or a pause inside a formula.
enum SpeechPiece: Equatable, Codable, Sendable {
    case words(String, isMath: Bool)
    case pause(milliseconds: Int)
}

/// One step of a formula reading: a word, punctuation glued to the previous word, or a pause.
enum MathReadingItem: Equatable, Sendable {
    case word(String)
    case punct(String)
    /// A short pause (`VietMathSpeech.shortPauseMilliseconds`) after a compound exponent, fraction,
    /// root…; dropped when nothing follows or when punctuation already pauses.
    case pause
    /// An explicit breath pause in milliseconds (e.g. 350ms around `⇔`/`⇒`).
    case pauseMs(Int)
}

enum VietMathSpeech {
    /// Longest `.words` text (PLAN.md §2.4: long utterances can stop mid-way).
    static let maxPieceLength = 200
    /// Pause after a compound exponent, fraction or root when the formula goes on.
    static let shortPauseMilliseconds = 200
    /// Breath pause before logical transitions (`⇔`, `⇒`, `⇐`).
    static let logicBreathPauseMilliseconds = 350
    /// Characters that must never reach the voice.
    static let forbiddenCharacters: Set<Character> = ["\\", "$", "{", "}", "^", "_"]

    /// Multi-word Vietnamese mathematical phrases that `splitLong` must never chop mid-phrase.
    private static let atomicMathPhrases: [String] = [
        "nhỏ hơn hoặc bằng", "lớn hơn hoặc bằng", "giá trị tuyệt đối của", "giá trị lớn nhất",
        "giá trị nhỏ nhất", "không song song với", "vuông góc với", "song song với", "đồng dạng với",
        "không là tập con của", "là tập con của", "không thuộc", "tập hợp gồm",
        "tích có hướng của", "tích vô hướng của", "đạo hàm riêng", "đạo hàm cấp",
        "ma trận nghịch đảo của", "hàm ngược của", "tất cả trên", "ngoài căn",
        "phân phối chuẩn", "phân phối nhị thức", "biến cố đối của", "với điều kiện",
        "lốc nê-pe", "bình phương", "lập phương", "phần trăm", "vô cùng",
        "tọa độ", "mặt phẳng", "khoảng cách từ", "không gian sinh bởi",
    ]

    struct Rendering: Equatable, Sendable {
        var pieces: [SpeechPiece]
        /// Unknown or unsupported commands met while reading (for the debug screen).
        var warnings: [String]
    }

    static func render(_ text: String, vietnamese: Bool, style: MathReadingStyle) -> [SpeechPiece] {
        renderWithDiagnostics(text, vietnamese: vietnamese, style: style).pieces
    }

    static func renderWithDiagnostics(_ text: String, vietnamese: Bool, style: MathReadingStyle) -> Rendering {
        let reader = VietnameseMathReader(style: style)
        var pieces: [SpeechPiece] = []
        var warnings: [String] = []
        for span in MathSpanSplitter.split(text, vietnamese: vietnamese) {
            switch span {
            case .prose(let prose):
                let normalized = vietnamese ? reader.normalizeProse(prose) : prose
                for sentence in sentences(normalized) {
                    let text = String(sentence.drop(while: { [",", ";", ":", "."].contains($0) || $0.isWhitespace }))
                    pieces.append(.words(text, isMath: false))
                }
            case .math(let source):
                let result = MathParser.parseWithDiagnostics(source, decimalComma: vietnamese)
                warnings += result.warnings
                pieces += vietnamese ? reader.pieces(for: result.node) : EnglishMathReader().pieces(for: result.node)
            }
        }
        return Rendering(pieces: finalize(pieces), warnings: warnings)
    }

    /// The words of the pieces, joined (for the "Thử đọc" screen and logs).
    static func spokenText(_ pieces: [SpeechPiece]) -> String {
        pieces.compactMap { piece -> String? in
            if case .words(let text, _) = piece { return text }
            return nil
        }.joined(separator: " ")
    }

    // MARK: - Pieces

    /// Words, punctuation and pauses -> pieces. A pause splits the words into two pieces.
    static func pieces(from items: [MathReadingItem], isMath: Bool) -> [SpeechPiece] {
        var pieces: [SpeechPiece] = []
        var words: [String] = []
        var pendingPauseMs = 0
        for item in items {
            switch item {
            case .word(let w):
                let trimmed = w.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { continue }
                if pendingPauseMs > 0, !words.isEmpty {
                    pieces.append(.words(words.joined(separator: " "), isMath: isMath))
                    pieces.append(.pause(milliseconds: pendingPauseMs))
                    words.removeAll()
                }
                pendingPauseMs = 0
                words.append(trimmed)
            case .punct(let p):
                guard !words.isEmpty else { continue }
                pendingPauseMs = 0
                if let last = words.last, let lastChar = last.last, [",", ";", ":"].contains(lastChar) { continue }
                words[words.count - 1] += p
            case .pause:
                pendingPauseMs = max(pendingPauseMs, shortPauseMilliseconds)
            case .pauseMs(let ms):
                pendingPauseMs = max(pendingPauseMs, ms)
            }
        }
        if !words.isEmpty { pieces.append(.words(words.joined(separator: " "), isMath: isMath)) }
        return pieces
    }

    /// Sanitises, drops empty or punctuation-only pieces, splits long ones and tidies pauses.
    static func finalize(_ pieces: [SpeechPiece]) -> [SpeechPiece] {
        var out: [SpeechPiece] = []
        for piece in pieces {
            switch piece {
            case .words(let raw, let isMath):
                for part in splitLong(sanitized(raw)) where part.contains(where: { $0.isLetter || $0.isNumber }) {
                    out.append(.words(part, isMath: isMath))
                }
            case .pause(let ms):
                guard ms > 0 else { continue }
                if case .pause(let previous)? = out.last {
                    out[out.count - 1] = .pause(milliseconds: max(previous, ms))
                } else if !out.isEmpty {
                    out.append(piece)
                }
            }
        }
        while case .pause? = out.last { out.removeLast() }
        return out
    }

    /// No forbidden characters, single spaces, trimmed.
    static func sanitized(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        var lastWasSpace = true
        for c in text {
            let isSpace = c.isWhitespace || forbiddenCharacters.contains(c)
            if isSpace {
                if !lastWasSpace { out.append(" ") }
                lastWasSpace = true
            } else {
                out.append(c)
                lastWasSpace = false
            }
        }
        if out.last == " " { out.removeLast() }
        return out
    }

    /// Splits text longer than `maxPieceLength` at the last ", " / "; " / ": " that fits, else at
    /// the last phrase-safe space (never chopping inside `"nhỏ hơn hoặc bằng"` etc.), else hard.
    static func splitLong(_ text: String) -> [String] {
        var parts: [String] = []
        var rest = Substring(text)
        while rest.count > maxPieceLength {
            let window = rest.prefix(maxPieceLength)
            var cut: String.Index?
            var index = window.endIndex
            while index > window.startIndex {
                let previous = window.index(before: index)
                if [",", ";", ":"].contains(window[previous]), index < rest.endIndex, rest[index] == " " {
                    cut = index
                    break
                }
                index = previous
            }
            if cut == nil {
                cut = phraseSafeSpaceCut(in: rest, window: window)
            }
            let end = cut ?? window.endIndex
            let head = rest[..<end].trimmingCharacters(in: .whitespaces)
            if !head.isEmpty { parts.append(head) }
            rest = rest[end...].drop(while: { $0 == " " })
        }
        let tail = rest.trimmingCharacters(in: .whitespaces)
        if !tail.isEmpty { parts.append(tail) }
        return parts
    }

    /// Finds the rightmost space inside `window` that does not split any atomic Vietnamese math phrase.
    private static func phraseSafeSpaceCut(in full: Substring, window: Substring) -> String.Index? {
        var candidate = window.endIndex
        var fallbackSpace: String.Index?
        while candidate > window.startIndex {
            let prev = window.index(before: candidate)
            if window[prev] == " " && prev > window.startIndex {
                if fallbackSpace == nil { fallbackSpace = prev }
                if !splitsAtomicPhrase(in: full, at: prev) {
                    return prev
                }
            }
            candidate = prev
        }
        return fallbackSpace
    }

    private static func splitsAtomicPhrase(in text: Substring, at spaceIndex: String.Index) -> Bool {
        // Inspect a small lowercase context window around `spaceIndex` (~32 chars each side).
        let leftStart = text.index(spaceIndex, offsetBy: -32, limitedBy: text.startIndex) ?? text.startIndex
        let rightEnd = text.index(spaceIndex, offsetBy: 32, limitedBy: text.endIndex) ?? text.endIndex
        let leftStr = text[leftStart..<spaceIndex].lowercased()
        let rightStr = text[text.index(after: spaceIndex)..<rightEnd].lowercased()
        let combined = leftStr + " " + rightStr
        let cutOffset = leftStr.count

        for phrase in atomicMathPhrases {
            var searchStart = combined.startIndex
            while let range = combined.range(of: phrase, range: searchStart..<combined.endIndex) {
                let startOff = combined.distance(from: combined.startIndex, to: range.lowerBound)
                let endOff = combined.distance(from: combined.startIndex, to: range.upperBound)
                if startOff < cutOffset && cutOffset < endOff {
                    return true
                }
                searchStart = range.upperBound
            }
        }
        return false
    }

    /// Prose split into sentences: after . ! ? … followed by a space, and at line breaks.
    static func sentences(_ text: String) -> [String] {
        let chars = Array(text)
        var result: [String] = []
        var current: [Character] = []
        func flush() {
            let sentence = String(current).trimmingCharacters(in: .whitespacesAndNewlines)
            if !sentence.isEmpty { result.append(sentence) }
            current.removeAll()
        }
        for (i, c) in chars.enumerated() {
            if c == "\n" || c == "\r" {
                flush()
                continue
            }
            current.append(c)
            if [".", "!", "?", "…"].contains(c), i + 1 < chars.count, chars[i + 1].isWhitespace {
                flush()
            }
        }
        flush()
        return result
    }
}

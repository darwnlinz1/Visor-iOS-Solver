// OpenVision - EssayWireV3Parser.swift
// Pure Foundation streaming, delimiter-collision-free parser for `EssayWireV3` (v4.0 §3).
//
// Syntax invariant:
// - Records start with `@TAG|` (`@META`, `@MCQ`, `@OCR`, `@COND`, `@VARS`, `@GIVEN`, `@GOAL`,
//   `@STEP`, `@LINE`, `@HINTS`, `@SAY`, `@TABLE`, `@TROW`, `@TEXTR`, `@TASYM`, `@ZOOM`,
//   `@VERIFY`, `@BOXED`, `@FINAL`, `@ANS`, `@OTHER`).
// - Any free-text or LaTeX payload (`|text=`, `|latex=`, `|map=`) is ALWAYS sliced verbatim to the
//   end of the record — 100% immune to `|x-1|`, `P(A|B)`, `\|\vec{u}\|`, `\frac`, `\tan`, `\beta`, `\rho`.
// - Non-tag continuation lines automatically join onto the currently open record so multiline
//   `\begin{cases}` / `\begin{aligned}` never shatter.
// - Gracefully falls back to `AnswerFormat.parse` when input is legacy v2.1 or plain text.

import Foundation

public enum EssayWireV3Parser {
    private static let knownTags: Set<String> = [
        "@META", "@MCQ", "@OCR", "@COND", "@VARS", "@GIVEN", "@GOAL",
        "@STEP", "@LINE", "@HINTS", "@SAY",
        "@TABLE", "@TROW", "@TEXTR", "@TASYM",
        "@ZOOM", "@VERIFY", "@BOXED", "@FINAL", "@ANS", "@OTHER",
    ]

    private static let verbatimPayloadKeys: Set<String> = ["text", "latex", "map"]

    // MARK: - Detection

    /// Returns true if `raw` uses the `@TAG|` EssayWireV3 wire format.
    public static func isEssayWireV3(_ raw: String) -> Bool {
        for line in raw.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("```") else { continue }
            if extractTag(from: trimmed) != nil { return true }
            // If the first non-empty line is already a v2.1 tag (`TYPE:`, `Q1:`, `L1:`), bail early.
            let upper = trimmed.uppercased()
            if upper.hasPrefix("TYPE:") || upper.hasPrefix("Q1:") || upper.hasPrefix("L1:") || upper.hasPrefix("ANSWER:") {
                return false
            }
        }
        return false
    }

    // MARK: - Parsing

    /// Parses a completed `EssayWireV3` payload into an `EssayProofIR`.
    public static func parse(_ raw: String, finishReason: String? = nil) -> EssayProofIR {
        let truncated = AnswerFormat.isTruncated(finishReason: finishReason)
        return scan(raw, isFinal: !truncated, markTruncated: truncated)
    }

    /// Parses a streaming `EssayWireV3` prefix, holding back the trailing incomplete record so
    /// streamed steps/lines never mutate after emission.
    public static func partialParse(in accumulated: String) -> EssayProofIR {
        scan(accumulated, isFinal: false, markTruncated: false)
    }

    /// Unified v4.0 entry point: parses `EssayWireV3` into a `ReadingPlan`, or gracefully falls
    /// back to legacy `AnswerFormat.parse` + `ReplyAssembler` for v2.1 / untagged replies.
    static func parseToReadingPlan(
        _ raw: String,
        turnID: UUID = UUID(),
        fallbackLanguageCode: String = "vi",
        readLineNumbers: Bool = true,
        finishReason: String? = nil
    ) -> ReadingPlan {
        if isEssayWireV3(raw) {
            let ir = parse(raw, finishReason: finishReason)
            return ir.compileReadingPlan(turnID: turnID, readLineNumbers: readLineNumbers)
        }
        let parsed = AnswerFormat.parse(raw, finishReason: finishReason)
        let defaultVi = ReplyAssembler.normalizedLanguageCode(fallbackLanguageCode) == "vi"
        let detected = AnswerFormat.detectLanguage(
            sections: parsed.sections,
            fallbackQuestion: "",
            defaultVietnamese: defaultVi
        )
        return ReplyAssembler(languageCode: detected, readLineNumbers: readLineNumbers)
            .plan(turnID: turnID, parsed: parsed)
    }

    // MARK: - Record assembly & field slicing

    private struct RawRecord {
        var tag: String
        var body: String
    }

    /// Groups physical lines into logical `@TAG|...` records, joining multiline continuations
    /// (e.g. `\begin{cases}\n...\n\end{cases}`) onto the currently open record.
    private static func assembleRecords(_ raw: String, isFinal: Bool) -> (records: [RawRecord], requestsCapture: Bool, endsConversation: Bool) {
        let endsConv = AnswerFormat.endsConversation(raw)
        let physical = raw.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline })
        var records: [RawRecord] = []
        var open: RawRecord?
        var openEnvDepth = 0
        var requestsCapture = false

        for (idx, sub) in physical.enumerated() {
            let rawLine = String(sub)
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            let isLastPhysical = idx == physical.count - 1

            if trimmed.hasPrefix("```") { continue }
            if trimmed.uppercased() == AnswerFormat.endToken { continue }
            if records.isEmpty && open == nil && trimmed.uppercased().hasPrefix(AnswerFormat.captureToken) {
                requestsCapture = true
                return ([], true, endsConv)
            }
            if trimmed.isEmpty { continue }

            // Start a new record ONLY when outside an open LaTeX environment and a known `@TAG|` begins the line.
            if openEnvDepth == 0, let (tag, body) = extractTag(from: trimmed) {
                if let current = open {
                    records.append(current)
                }
                open = RawRecord(tag: tag, body: stripProtocolTokens(body))
                openEnvDepth = max(0, envDelta(in: body))
            } else if var current = open {
                // Multiline continuation (e.g. inside `\begin{cases}` or wrapped prose/LaTeX).
                let cleaned = stripProtocolTokens(trimmed)
                if !cleaned.isEmpty {
                    current.body += " " + cleaned
                    open = current
                }
                openEnvDepth = max(0, openEnvDepth + envDelta(in: trimmed))
            }

            if isLastPhysical && isFinal, let current = open {
                records.append(current)
                open = nil
            }
        }

        // When streaming (`!isFinal`), an open record is only released if we are NOT in an open environment
        // AND the input ended with a newline AND the next record cannot be a continuation?
        // Actually, for strict streaming stability, holding back the single active tail record until
        // either the next `@TAG|` arrives or `isFinal == true` guarantees zero mutation of multiline records!
        // Exception: `@META` has no multiline body, so once a trailing newline follows `@META|...`, release it!
        if !isFinal, let current = open, current.tag == "@META", raw.last?.isNewline == true {
            records.append(current)
        }

        return (records, requestsCapture, endsConv)
    }

    private static func scan(_ raw: String, isFinal: Bool, markTruncated: Bool) -> EssayProofIR {
        let assembled = assembleRecords(raw, isFinal: isFinal)
        var ir = EssayProofIR(
            requestsCapture: assembled.requestsCapture,
            endsConversation: assembled.endsConversation,
            isTruncated: markTruncated
        )
        if assembled.requestsCapture { return ir }

        var implicitStepCounter = 0
        var lineCounter = 0

        for record in assembled.records {
            let fields = parseFields(record.body)
            switch record.tag {
            case "@META":
                if let v = fields["v"].flatMap(Int.init) { ir.version = v }
                if let type = fields["type"], !type.isEmpty { ir.answerTypeRaw = type.lowercased() }
                if let lang = fields["lang"], !lang.isEmpty {
                    ir.languageCode = ReplyAssembler.normalizedLanguageCode(lang)
                }
                if let level = fields["level"] { ir.mathLevel = MathEducationLevel.from(raw: level) }
                if let domain = fields["domain"] { ir.domain = MathSpeechDomain.from(raw: domain) }
                if let p = fields["p"].flatMap(Int.init) { ir.problemIndex = p }
                if let label = fields["label"] { ir.problemLabel = label }

            case "@MCQ":
                let num = fields["n"].flatMap(Int.init) ?? (ir.mcqItems.count + 1)
                let text = fields["text"] ?? ""
                ir.mcqItems.append(MCQItemIR(number: num, text: text))

            case "@OCR":
                if let conf = fields["conf"].flatMap(Double.init) { ir.ocrConfidence = conf }
                if let crossed = fields["crossed"].flatMap(Int.init) { ir.ocrCrossedOutCount = crossed }
                if let warn = fields["warn"], warn.lowercased() != "none", !warn.isEmpty {
                    ir.ocrWarning = warn
                }
                if let latex = fields["latex"], !latex.isEmpty { ir.ocrLatex = latex }
                else if let text = fields["text"], !text.isEmpty { ir.ocrLatex = text }

            case "@COND":
                if let text = fields["text"], !text.isEmpty { ir.condition = text }

            case "@VARS":
                if let map = fields["map"] {
                    for (k, v) in parseArrowMap(map) { ir.variableRoles[k] = v }
                }

            case "@GIVEN":
                if let text = fields["text"], !text.isEmpty { ir.given = text }

            case "@GOAL":
                if let text = fields["text"], !text.isEmpty { ir.goal = text }

            case "@STEP":
                let num = fields["n"].flatMap(Int.init) ?? (ir.steps.count + 1)
                let parent = fields["parent"].flatMap(Int.init) ?? 0
                let kind = fields["kind"] ?? "standard"
                let depsRaw = fields["deps"] ?? ""
                let deps = (depsRaw.lowercased() == "none" || depsRaw.isEmpty)
                    ? []
                    : depsRaw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                let title = fields["text"] ?? ""
                ir.steps.append(ProofStepIR(number: num, parentStep: parent, kind: kind, dependencies: deps, title: title))

            case "@LINE":
                lineCounter += 1
                if ir.steps.isEmpty {
                    implicitStepCounter += 1
                    ir.steps.append(ProofStepIR(number: implicitStepCounter, title: ""))
                }
                let id = fields["id"] ?? "\(ir.steps.count).\(lineCounter)"
                let em = fields["em"] ?? "normal"
                let pause = fields["pause"].flatMap(Int.init) ?? (em == "keyResult" ? 450 : 350)
                let text = fields["text"] ?? ""
                let line = ProofLineIR(id: id, lineNumber: lineCounter, emphasis: em, pauseMs: pause, text: text)
                ir.steps[ir.steps.count - 1].lines.append(line)

            case "@HINTS":
                let targetID = fields["id"]
                let parsedMap = parseArrowMap(fields["map"] ?? "")
                if !parsedMap.isEmpty {
                    if let targetID, attachHints(parsedMap, toLineID: targetID, in: &ir) {
                        // Attached to specific line
                    } else if !ir.steps.isEmpty, !ir.steps[ir.steps.count - 1].lines.isEmpty {
                        let sIdx = ir.steps.count - 1
                        let lIdx = ir.steps[sIdx].lines.count - 1
                        for (k, v) in parsedMap { ir.steps[sIdx].lines[lIdx].hints[k] = v }
                    } else {
                        for (k, v) in parsedMap { ir.variableRoles[k] = v }
                    }
                }

            case "@SAY":
                let targetID = fields["id"]
                let sayText = (fields["text"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !sayText.isEmpty {
                    if let targetID, attachSay(sayText, toLineID: targetID, in: &ir) {
                        // Attached to specific line
                    } else if !ir.steps.isEmpty, !ir.steps[ir.steps.count - 1].lines.isEmpty {
                        let sIdx = ir.steps.count - 1
                        let lIdx = ir.steps[sIdx].lines.count - 1
                        ir.steps[sIdx].lines[lIdx].sayOverride = sayText
                    }
                }

            case "@TABLE":
                let kind = fields["kind"] ?? "variation"
                let xRaw = fields["x"] ?? ""
                let xPoints = xRaw.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                let latex = fields["latex"] ?? fields["text"] ?? ""
                ir.tables.append(VariationTableIR(kind: kind, xPoints: xPoints, functionLatex: latex))

            case "@TROW":
                if ir.tables.isEmpty { ir.tables.append(VariationTableIR()) }
                let row = VariationRowIR(
                    sign: fields["sign"] ?? "",
                    monotonicity: fields["mono"] ?? "",
                    range: fields["range"] ?? "",
                    fromValue: fields["from"],
                    toValue: fields["to"]
                )
                ir.tables[ir.tables.count - 1].rows.append(row)

            case "@TEXTR":
                if ir.tables.isEmpty { ir.tables.append(VariationTableIR()) }
                let ext = ExtremumIR(
                    kind: fields["kind"] ?? "cực trị",
                    xValue: fields["x"] ?? "",
                    yValue: fields["y"] ?? ""
                )
                ir.tables[ir.tables.count - 1].extrema.append(ext)

            case "@TASYM":
                if ir.tables.isEmpty { ir.tables.append(VariationTableIR()) }
                if let text = fields["text"], !text.isEmpty {
                    ir.tables[ir.tables.count - 1].asymptotes.append(text)
                }

            case "@ZOOM":
                let region = fields["region"] ?? ""
                let reason = fields["text"] ?? fields["reason"] ?? ""
                ir.zoomRequests.append(ZoomRequestIR(region: region, reason: reason))

            case "@VERIFY":
                let method = fields["method"] ?? "self_check"
                let passedRaw = (fields["passed"] ?? "true").lowercased()
                let passed = passedRaw == "true" || passedRaw == "1" || passedRaw == "yes"
                let expr = fields["text"] ?? ""
                ir.verification = VerificationIR(method: method, passed: passed, expression: expr)

            case "@BOXED":
                if let latex = fields["latex"] ?? fields["text"], !latex.isEmpty {
                    ir.boxedLatex = latex
                }

            case "@FINAL", "@ANS":
                if let text = fields["text"], !text.isEmpty {
                    ir.finalText = text
                }

            case "@OTHER":
                if let text = fields["text"], !text.isEmpty {
                    ir.otherLines.append(text)
                }

            default:
                break
            }
        }
        return ir
    }

    // MARK: - Low-level helpers

    private static func extractTag(from line: String) -> (tag: String, body: String)? {
        guard line.hasPrefix("@"), let bar = line.firstIndex(of: "|") else { return nil }
        let tag = String(line[..<bar]).uppercased()
        guard knownTags.contains(tag) else { return nil }
        let body = String(line[line.index(after: bar)...])
        return (tag, body)
    }

    /// Scans `key=value|key2=value2|text=<verbatim rest>` without splitting the final verbatim payload
    /// (`text=`, `latex=`, `map=`) on `|`. Immune to `|x-1|`, `P(A|B)`, `\|\vec{u}\|`, and backslashes!
    static func parseFields(_ body: String) -> [String: String] {
        var result: [String: String] = [:]
        var cursor = body.startIndex

        while cursor < body.endIndex {
            // Find `=` before the next `|`.
            guard let eqIdx = body[cursor...].firstIndex(of: "=") else { break }
            let rawKey = String(body[cursor..<eqIdx]).trimmingCharacters(in: .whitespaces).lowercased()
            let valStart = body.index(after: eqIdx)

            // Verbatim terminal keys consume EVERYTHING to the end of the record untouched!
            if verbatimPayloadKeys.contains(rawKey) {
                result[rawKey] = String(body[valStart...]).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }

            // Non-verbatim ASCII metadata field: read up to the next `|` that starts another `key=` (or end).
            if let nextBar = findNextFieldSeparator(in: body, from: valStart) {
                result[rawKey] = String(body[valStart..<nextBar]).trimmingCharacters(in: .whitespaces)
                cursor = body.index(after: nextBar)
            } else {
                result[rawKey] = String(body[valStart...]).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        return result
    }

    /// Finds the next `|` followed by an ASCII identifier and `=` (so values like `range=x=1` or `from=||` never break!).
    private static func findNextFieldSeparator(in text: String, from start: String.Index) -> String.Index? {
        var i = start
        while i < text.endIndex {
            if text[i] == "|" {
                let after = text.index(after: i)
                if after < text.endIndex, looksLikeFieldKey(in: text, from: after) {
                    return i
                }
            }
            i = text.index(after: i)
        }
        return nil
    }

    private static func looksLikeFieldKey(in text: String, from start: String.Index) -> Bool {
        var i = start
        var len = 0
        while i < text.endIndex && len < 16 {
            let ch = text[i]
            if ch == "=" { return len > 0 }
            guard ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_") else { return false }
            len += 1
            i = text.index(after: i)
        }
        return false
    }

    /// Parses `key1 => value1 ;; key2 => value2` into a dictionary.
    static func parseArrowMap(_ raw: String) -> [String: String] {
        var out: [String: String] = [:]
        let entries = raw.components(separatedBy: ";;")
        for entry in entries {
            guard let arrow = entry.range(of: "=>") else { continue }
            let key = String(entry[..<arrow.lowerBound]).trimmingCharacters(in: .whitespaces)
            let value = String(entry[arrow.upperBound...]).trimmingCharacters(in: .whitespaces)
            if !key.isEmpty && !value.isEmpty {
                out[key] = value
            }
        }
        return out
    }

    private static func attachHints(_ map: [String: String], toLineID targetID: String, in ir: inout EssayProofIR) -> Bool {
        for sIdx in ir.steps.indices {
            for lIdx in ir.steps[sIdx].lines.indices where ir.steps[sIdx].lines[lIdx].id == targetID {
                for (k, v) in map { ir.steps[sIdx].lines[lIdx].hints[k] = v }
                return true
            }
        }
        return false
    }

    private static func attachSay(_ say: String, toLineID targetID: String, in ir: inout EssayProofIR) -> Bool {
        for sIdx in ir.steps.indices {
            for lIdx in ir.steps[sIdx].lines.indices where ir.steps[sIdx].lines[lIdx].id == targetID {
                ir.steps[sIdx].lines[lIdx].sayOverride = say
                return true
            }
        }
        return false
    }

    private static func stripProtocolTokens(_ text: String) -> String {
        var out = text
        for token in [AnswerFormat.endToken, AnswerFormat.captureToken] {
            out = out.replacingOccurrences(of: token, with: "", options: .caseInsensitive)
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    private static func envDelta(in line: String) -> Int {
        guard line.contains("\\begin{") || line.contains("\\end{") else { return 0 }
        let begins = line.components(separatedBy: "\\begin{").count - 1
        let ends = line.components(separatedBy: "\\end{").count - 1
        return begins - ends
    }
}

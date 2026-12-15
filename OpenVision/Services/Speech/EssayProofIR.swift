// OpenVision - EssayProofIR.swift
// Pure Foundation Intermediate Representation for structured Vietnamese THPT & University
// essay math solutions (`EssayWireV3`, v4.0 §3): steps, atomic lines, variation tables
// (`VariationTableIR`), verification metadata, `@HINTS`/`@SAY` speech guidance, compact
// `rehydratedContext` (~1.5-2.5 KB UTF-8) for multi-key 429 survival, and compilation to `ReadingPlan`.

import Foundation

/// One interval/sign row of a Vietnamese variation table (`bảng biến thiên`, `@TROW`).
public struct VariationRowIR: Codable, Equatable, Sendable {
    /// Derivative sign: `"+"`, `"-"`, `"0"`, or `"undef"` (vertical double bar `||`).
    public var sign: String
    /// Monotonicity label: `"đồng biến"`, `"nghịch biến"`, `"không xác định"`, `"increasing"`, `"decreasing"`.
    public var monotonicity: String
    /// Domain interval or point: `"(1;+\\infty)"`, `"(-\\infty;0)"`, `"x=1"`.
    public var range: String
    /// Starting y-value on the interval (optional): `"-\\infty"`, `"0"`.
    public var fromValue: String?
    /// Ending y-value on the interval (optional): `"+\\infty"`, `"2"`.
    public var toValue: String?

    public init(
        sign: String,
        monotonicity: String,
        range: String,
        fromValue: String? = nil,
        toValue: String? = nil
    ) {
        self.sign = sign
        self.monotonicity = monotonicity
        self.range = range
        self.fromValue = fromValue
        self.toValue = toValue
    }
}

/// One local extremum entry in a variation table (`@TEXTR`).
public struct ExtremumIR: Codable, Equatable, Sendable {
    /// `"cực đại"`, `"cực tiểu"`, `"maximum"`, `"minimum"`.
    public var kind: String
    /// x-coordinate expression: `"1/2"`, `"0"`.
    public var xValue: String
    /// y-value expression: `"-1/4"`, `"2"`.
    public var yValue: String

    public init(kind: String, xValue: String, yValue: String) {
        self.kind = kind
        self.xValue = xValue
        self.yValue = yValue
    }
}

/// Structured variation table (`bảng biến thiên`, `@TABLE` + `@TROW` + `@TEXTR` + `@TASYM`).
public struct VariationTableIR: Codable, Equatable, Sendable {
    public var kind: String
    public var xPoints: [String]
    public var functionLatex: String
    public var rows: [VariationRowIR]
    public var extrema: [ExtremumIR]
    public var asymptotes: [String]

    public init(
        kind: String = "variation",
        xPoints: [String] = [],
        functionLatex: String = "",
        rows: [VariationRowIR] = [],
        extrema: [ExtremumIR] = [],
        asymptotes: [String] = []
    ) {
        self.kind = kind
        self.xPoints = xPoints
        self.functionLatex = functionLatex
        self.rows = rows
        self.extrema = extrema
        self.asymptotes = asymptotes
    }

    /// 3-pass classroom narration for `bảng biến thiên`:
    /// Pass 1: function & critical x-points.
    /// Pass 2: derivative sign & monotonicity per interval (including `sign=undef` double bars).
    /// Pass 3: local extrema and asymptotes.
    public func narrate(vietnamese: Bool = true) -> [String] {
        var passes: [String] = []

        // Pass 1: Overview & x-axis landmarks
        if !functionLatex.isEmpty || !xPoints.isEmpty {
            let fnPart = functionLatex.isEmpty ? "" : (vietnamese ? " của hàm số \(ensureDelimited(functionLatex))" : " of \(ensureDelimited(functionLatex))")
            let pointsStr = xPoints.map(Self.normalizePointLatex).joined(separator: ", ")
            if vietnamese {
                if pointsStr.isEmpty {
                    passes.append("Bảng biến thiên\(fnPart).")
                } else {
                    passes.append("Bảng biến thiên\(fnPart), xét các mốc $x$ lần lượt là \(pointsStr).")
                }
            } else {
                if pointsStr.isEmpty {
                    passes.append("Variation table\(fnPart).")
                } else {
                    passes.append("Variation table\(fnPart), critical points \(pointsStr).")
                }
            }
        }

        // Pass 2: Sign & monotonicity intervals
        if !rows.isEmpty {
            var sentences: [String] = []
            for row in rows {
                let signLower = row.sign.trimmingCharacters(in: .whitespaces).lowercased()
                let rangeExpr = ensureDelimited(Self.normalizeInfTokens(row.range))
                if signLower == "undef" || signLower == "||" || signLower == "undefined" {
                    if vietnamese {
                        sentences.append("Tại \(rangeExpr), hàm số không xác định, có hai gạch đứng.")
                    } else {
                        sentences.append("At \(rangeExpr), the function is undefined.")
                    }
                    continue
                }
                let signWord: String
                if vietnamese {
                    switch signLower {
                    case "+", "pos", "positive": signWord = "mang dấu dương"
                    case "-", "neg", "negative": signWord = "mang dấu âm"
                    case "0": signWord = "bằng 0"
                    default: signWord = row.sign
                    }
                } else {
                    switch signLower {
                    case "+", "pos", "positive": signWord = "is positive"
                    case "-", "neg", "negative": signWord = "is negative"
                    case "0": signWord = "equals 0"
                    default: signWord = row.sign
                    }
                }
                let mono = row.monotonicity.trimmingCharacters(in: .whitespaces)
                var phrase: String
                if vietnamese {
                    phrase = "Trên \(rangeExpr), đạo hàm \(signWord)"
                    if !mono.isEmpty { phrase += ", hàm số \(mono)" }
                    if let from = row.fromValue, !from.isEmpty, let to = row.toValue, !to.isEmpty {
                        let arrowWord = (signLower == "-" || mono.lowercased().contains("nghịch")) ? "giảm" : "tăng"
                        phrase += ", \(arrowWord) từ \(ensureDelimited(Self.normalizeInfTokens(from))) đến \(ensureDelimited(Self.normalizeInfTokens(to)))"
                    }
                    phrase += "."
                } else {
                    phrase = "On \(rangeExpr), the derivative \(signWord)"
                    if !mono.isEmpty { phrase += ", \(mono)" }
                    if let from = row.fromValue, !from.isEmpty, let to = row.toValue, !to.isEmpty {
                        phrase += " from \(ensureDelimited(Self.normalizeInfTokens(from))) to \(ensureDelimited(Self.normalizeInfTokens(to)))"
                    }
                    phrase += "."
                }
                sentences.append(phrase)
            }
            if !sentences.isEmpty {
                passes.append(sentences.joined(separator: " "))
            }
        }

        // Pass 3: Extrema & asymptotes
        var closing: [String] = []
        for ext in extrema {
            let xExpr = ensureDelimited(Self.normalizeInfTokens(ext.xValue))
            let yExpr = ensureDelimited(Self.normalizeInfTokens(ext.yValue))
            if vietnamese {
                closing.append("Hàm số đạt \(ext.kind) tại $x =$ \(xExpr) với $y =$ \(yExpr).")
            } else {
                closing.append("Local \(ext.kind) at $x =$ \(xExpr) with $y =$ \(yExpr).")
            }
        }
        for asym in asymptotes where !asym.trimmingCharacters(in: .whitespaces).isEmpty {
            let trimmed = asym.trimmingCharacters(in: .whitespaces)
            closing.append(trimmed.hasSuffix(".") ? trimmed : trimmed + ".")
        }
        if !closing.isEmpty {
            passes.append(closing.joined(separator: " "))
        }
        return passes
    }

    private static func normalizeInfTokens(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespaces)
        s = s.replacingOccurrences(of: "-inf", with: "-\\infty")
        s = s.replacingOccurrences(of: "+inf", with: "+\\infty")
        return s
    }

    private static func normalizePointLatex(_ raw: String) -> String {
        let normalized = normalizeInfTokens(raw)
        if normalized.hasPrefix("$") && normalized.hasSuffix("$") { return normalized }
        return "$\(normalized)$"
    }

    private func ensureDelimited(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return trimmed }
        if trimmed.contains("$") { return trimmed }
        return "$\(trimmed)$"
    }
}

/// Verification record from SymPy sandbox or self-check (`@VERIFY`).
public struct VerificationIR: Codable, Equatable, Sendable {
    public var method: String
    public var passed: Bool
    public var expression: String

    public init(method: String, passed: Bool, expression: String) {
        self.method = method
        self.passed = passed
        self.expression = expression
    }
}

/// One MCQ answer emitted via `@MCQ|n=...|text=...`.
public struct MCQItemIR: Codable, Equatable, Sendable {
    public var number: Int
    public var text: String

    public init(number: Int, text: String) {
        self.number = number
        self.text = text
    }
}

/// Optional zoom request emitted when a region of the photo is unreadable (`@ZOOM`).
public struct ZoomRequestIR: Codable, Equatable, Sendable {
    public var region: String
    public var reason: String

    public init(region: String, reason: String) {
        self.region = region
        self.reason = reason
    }
}

/// One atomic line inside a proof step (`@LINE` + optional `@HINTS` + optional `@SAY`).
public struct ProofLineIR: Codable, Equatable, Sendable {
    public var id: String
    public var lineNumber: Int
    public var emphasis: String
    public var pauseMs: Int
    public var text: String
    public var hints: [String: String]
    public var sayOverride: String?

    public init(
        id: String,
        lineNumber: Int,
        emphasis: String = "normal",
        pauseMs: Int = 350,
        text: String,
        hints: [String: String] = [:],
        sayOverride: String? = nil
    ) {
        self.id = id
        self.lineNumber = lineNumber
        self.emphasis = emphasis
        self.pauseMs = pauseMs
        self.text = text
        self.hints = hints
        self.sayOverride = sayOverride
    }
}

/// One hierarchical step of an essay solution (`@STEP`).
public struct ProofStepIR: Codable, Equatable, Sendable {
    public var number: Int
    public var parentStep: Int
    public var kind: String
    public var dependencies: [String]
    public var title: String
    public var lines: [ProofLineIR]

    public init(
        number: Int,
        parentStep: Int = 0,
        kind: String = "standard",
        dependencies: [String] = [],
        title: String,
        lines: [ProofLineIR] = []
    ) {
        self.number = number
        self.parentStep = parentStep
        self.kind = kind
        self.dependencies = dependencies
        self.title = title
        self.lines = lines
    }
}

/// Complete structured representation of an `EssayWireV3` answer.
public struct EssayProofIR: Codable, Equatable, Sendable {
    public var version: Int
    public var answerTypeRaw: String
    public var languageCode: String
    public var mathLevel: MathEducationLevel
    public var domain: MathSpeechDomain
    public var problemIndex: Int
    public var problemLabel: String
    public var ocrLatex: String?
    public var ocrConfidence: Double?
    public var ocrCrossedOutCount: Int
    public var ocrWarning: String?
    public var condition: String?
    public var variableRoles: [String: String]
    public var given: String?
    public var goal: String?
    public var steps: [ProofStepIR]
    public var tables: [VariationTableIR]
    public var zoomRequests: [ZoomRequestIR]
    public var verification: VerificationIR?
    public var boxedLatex: String?
    public var finalText: String?
    public var mcqItems: [MCQItemIR]
    public var otherLines: [String]
    public var requestsCapture: Bool
    public var endsConversation: Bool
    public var isTruncated: Bool

    public init(
        version: Int = 3,
        answerTypeRaw: String = "essay",
        languageCode: String = "vi",
        mathLevel: MathEducationLevel = .auto,
        domain: MathSpeechDomain = .general,
        problemIndex: Int = 1,
        problemLabel: String = "",
        ocrLatex: String? = nil,
        ocrConfidence: Double? = nil,
        ocrCrossedOutCount: Int = 0,
        ocrWarning: String? = nil,
        condition: String? = nil,
        variableRoles: [String: String] = [:],
        given: String? = nil,
        goal: String? = nil,
        steps: [ProofStepIR] = [],
        tables: [VariationTableIR] = [],
        zoomRequests: [ZoomRequestIR] = [],
        verification: VerificationIR? = nil,
        boxedLatex: String? = nil,
        finalText: String? = nil,
        mcqItems: [MCQItemIR] = [],
        otherLines: [String] = [],
        requestsCapture: Bool = false,
        endsConversation: Bool = false,
        isTruncated: Bool = false
    ) {
        self.version = version
        self.answerTypeRaw = answerTypeRaw
        self.languageCode = ReplyAssembler.normalizedLanguageCode(languageCode)
        self.mathLevel = mathLevel
        self.domain = domain
        self.problemIndex = problemIndex
        self.problemLabel = problemLabel
        self.ocrLatex = ocrLatex
        self.ocrConfidence = ocrConfidence
        self.ocrCrossedOutCount = ocrCrossedOutCount
        self.ocrWarning = ocrWarning
        self.condition = condition
        self.variableRoles = variableRoles
        self.given = given
        self.goal = goal
        self.steps = steps
        self.tables = tables
        self.zoomRequests = zoomRequests
        self.verification = verification
        self.boxedLatex = boxedLatex
        self.finalText = finalText
        self.mcqItems = mcqItems
        self.otherLines = otherLines
        self.requestsCapture = requestsCapture
        self.endsConversation = endsConversation
        self.isTruncated = isTruncated
    }

    /// Last parsed line ID (e.g. `"1.3"`) for resume & multi-key rehydration.
    public var lastCompleteLineID: String? {
        for step in steps.reversed() {
            if let last = step.lines.last { return last.id }
        }
        return nil
    }

    var resolvedAnswerType: AnswerType {
        AnswerType(rawValue: answerTypeRaw.lowercased())
            ?? AnswerFormat.answerType(fromTypeValue: answerTypeRaw)
            ?? (mcqItems.isEmpty ? (steps.isEmpty && finalText == nil ? .other : .essay) : (steps.isEmpty ? .mcq : .mixed))
    }

    /// Compact UTF-8 continuation context (~1.5–2.5 KB, 0 bytes of photo re-upload) used when
    /// rotating to Key B after Key A exhausts 429/403 mid-stream (Master Plan §2 & §4).
    public func rehydratedContext(upToLineID: String? = nil, maxBytes: Int = 2400) -> String {
        var headerLines: [String] = []
        let labelPart = problemLabel.isEmpty ? "" : "|label=\(problemLabel)"
        headerLines.append("@META|v=\(version)|type=\(answerTypeRaw.uppercased())|lang=\(languageCode)|level=\(mathLevel.rawValue)|domain=\(domain.rawValue)|p=\(problemIndex)\(labelPart)")
        if let ocr = ocrLatex, !ocr.isEmpty {
            let conf = ocrConfidence.map { String(format: "%.2f", $0) } ?? "0.95"
            headerLines.append("@OCR|conf=\(conf)|crossed=\(ocrCrossedOutCount)|warn=\(ocrWarning ?? "none")|latex=\(ocr)")
        }
        if let condition, !condition.isEmpty {
            headerLines.append("@COND|text=\(condition)")
        }
        if !variableRoles.isEmpty {
            let mapStr = variableRoles.keys.sorted().map { "\($0) => \(variableRoles[$0] ?? "")" }.joined(separator: " ;; ")
            headerLines.append("@VARS|map=\(mapStr)")
        }
        if let given, !given.isEmpty {
            headerLines.append("@GIVEN|text=\(given)")
        }
        if let goal, !goal.isEmpty {
            headerLines.append("@GOAL|text=\(goal)")
        }

        // Collect step + line records up to `upToLineID` (inclusive).
        var bodyLines: [String] = []
        var reachedCutoff = false
        var lastIncludedID: String? = nil
        for step in steps {
            if reachedCutoff { break }
            bodyLines.append("@STEP|n=\(step.number)|parent=\(step.parentStep)|kind=\(step.kind)|text=\(step.title)")
            for line in step.lines {
                bodyLines.append("@LINE|id=\(line.id)|em=\(line.emphasis)|pause=\(line.pauseMs)|text=\(line.text)")
                lastIncludedID = line.id
                if let cutoff = upToLineID, line.id == cutoff {
                    reachedCutoff = true
                    break
                }
            }
        }

        let targetID = upToLineID ?? lastIncludedID ?? "start"
        let footer = "CONTINUE_ESSAYWIREV3_STRICTLY_AFTER: \(targetID) (do not repeat earlier @STEP/@LINE records; finish remaining steps, @BOXED, and @FINAL)."

        // Assemble and enforce strict UTF-8 byte ceiling (preserving header + most recent lines + footer).
        var candidate = (headerLines + bodyLines + [footer]).joined(separator: "\n")
        if candidate.utf8.count <= maxBytes {
            return candidate
        }

        // Drop oldest middle body lines first while retaining header, most recent proof state, and footer.
        var keptBody = bodyLines
        while keptBody.count > 2 {
            keptBody.removeFirst()
            candidate = (headerLines + ["@STEP|n=0|kind=omitted|text=..."] + keptBody + [footer]).joined(separator: "\n")
            if candidate.utf8.count <= maxBytes {
                return candidate
            }
        }

        // Final hard UTF-8 trim if a single OCR/line string was extraordinarily long.
        var trimmed = ""
        trimmed.reserveCapacity(maxBytes)
        var bytes = 0
        for scalar in candidate.unicodeScalars {
            let scalarBytes = String(scalar).utf8.count
            if bytes + scalarBytes > maxBytes { break }
            trimmed.unicodeScalars.append(scalar)
            bytes += scalarBytes
        }
        return trimmed
    }

    /// Compiles this `EssayProofIR` into a `ReadingPlan` compatible with `ReadingMachine`, `ReadingEngine`,
    /// `SegmentCardView`, and `ClearSpeak-VN v2.5` (including 3-pass variation table narration & `@HINTS`/`@SAY`).
    func compileReadingPlan(turnID: UUID = UUID(), readLineNumbers: Bool = true) -> ReadingPlan {
        let lang = ReplyAssembler.normalizedLanguageCode(languageCode)
        let vi = lang == "vi"
        let assembler = ReplyAssembler(languageCode: lang, readLineNumbers: readLineNumbers)
        let resolvedType = resolvedAnswerType
        var segments: [ReadingSegment] = []

        func nextID() -> Int { segments.count }

        func terminated(_ text: String) -> String {
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let last = t.last else { return t }
            return ".!?…:;,".contains(last) ? t : t + "."
        }

        if requestsCapture {
            return ReadingPlan(turnID: turnID, languageCode: lang, answerType: resolvedType, segments: [], isComplete: true)
        }

        // 1. MCQ items (if any)
        for item in mcqItems {
            var seg = assembler.segment(for: AnswerSection(.question(item.number), item.text), id: nextID())
            seg.role = .mcq
            seg.domain = domain
            seg.mathLevel = mathLevel
            segments.append(seg)
        }

        // 2. Problem heading (when labeled)
        if !problemLabel.isEmpty {
            var seg = assembler.segment(for: AnswerSection(.problem(problemIndex), problemLabel), id: nextID())
            seg.domain = domain
            seg.mathLevel = mathLevel
            segments.append(seg)
        }

        // 3. Condition & executive roadmap (`@COND`, `@GOAL`)
        if let condition, !condition.isEmpty {
            let title = vi ? "Điều kiện" : "Condition"
            let display = "\(title): \(condition)"
            segments.append(ReadingSegment(
                id: nextID(),
                kind: .answer,
                title: title,
                displayText: display,
                speechText: terminated(display),
                role: .condition,
                semanticHints: variableRoles.isEmpty ? nil : variableRoles,
                domain: domain,
                mathLevel: mathLevel
            ))
        }

        if let goal, !goal.isEmpty {
            let title = vi ? "Hướng giải" : "Strategy"
            let display = "\(title): \(goal)"
            segments.append(ReadingSegment(
                id: nextID(),
                kind: .answer,
                title: title,
                displayText: display,
                speechText: terminated(display),
                role: .goal,
                semanticHints: variableRoles.isEmpty ? nil : variableRoles,
                domain: domain,
                mathLevel: mathLevel
            ))
        }

        // 4. Hierarchical steps and atomic lines
        var runningLineNumber = 0
        for step in steps {
            let stepTitle = vi ? "Bước \(step.number)" : "Step \(step.number)"
            let heading = step.title.isEmpty ? stepTitle : "\(stepTitle): \(step.title)"
            segments.append(ReadingSegment(
                id: nextID(),
                kind: .answer,
                title: stepTitle,
                displayText: heading,
                speechText: terminated(heading),
                stepNumber: step.number,
                role: .stepHeader,
                semanticHints: variableRoles.isEmpty ? nil : variableRoles,
                domain: domain,
                mathLevel: mathLevel,
                pauseAfterMs: 350
            ))

            for line in step.lines {
                runningLineNumber += 1
                let lineNum = line.lineNumber > 0 ? line.lineNumber : runningLineNumber
                let title = vi ? "Dòng \(lineNum)" : "Line \(lineNum)"
                let baseSpeech = readLineNumbers ? "\(title). \(terminated(line.text))" : terminated(line.text)
                var mergedHints = variableRoles
                for (k, v) in line.hints { mergedHints[k] = v }
                segments.append(ReadingSegment(
                    id: nextID(),
                    kind: .line(lineNum),
                    title: title,
                    displayText: "\(title): \(line.text)",
                    speechText: baseSpeech,
                    stepNumber: step.number,
                    lineID: line.id,
                    role: .line,
                    sayOverride: line.sayOverride,
                    semanticHints: mergedHints.isEmpty ? nil : mergedHints,
                    domain: domain,
                    mathLevel: mathLevel,
                    pauseAfterMs: line.pauseMs
                ))
            }
        }

        // 5. Variation tables (3-pass narration)
        for table in tables {
            let passes = table.narrate(vietnamese: vi)
            for (passIdx, text) in passes.enumerated() {
                let title = vi ? "Bảng biến thiên (\(passIdx + 1)/\(passes.count))" : "Variation table (\(passIdx + 1)/\(passes.count))"
                segments.append(ReadingSegment(
                    id: nextID(),
                    kind: .answer,
                    title: title,
                    displayText: text,
                    speechText: terminated(text),
                    role: .variationTable,
                    semanticHints: variableRoles.isEmpty ? nil : variableRoles,
                    domain: domain,
                    mathLevel: mathLevel,
                    pauseAfterMs: 400
                ))
            }
        }

        // 6. Final answer (prefer `@FINAL`, fall back to `@BOXED`)
        if let finalText, !finalText.isEmpty {
            var seg = assembler.segment(for: AnswerSection(.final, finalText), id: nextID())
            seg.role = .final
            seg.semanticHints = variableRoles.isEmpty ? nil : variableRoles
            seg.domain = domain
            seg.mathLevel = mathLevel
            segments.append(seg)
        } else if let boxedLatex, !boxedLatex.isEmpty {
            var seg = assembler.segment(for: AnswerSection(.final, boxedLatex), id: nextID())
            seg.role = .boxed
            seg.semanticHints = variableRoles.isEmpty ? nil : variableRoles
            seg.domain = domain
            seg.mathLevel = mathLevel
            segments.append(seg)
        }

        // 7. Plain `@OTHER` lines
        for line in otherLines where !line.isEmpty {
            segments.append(ReadingSegment(
                id: nextID(),
                kind: .answer,
                title: "",
                displayText: line,
                speechText: terminated(line),
                role: .answer,
                domain: domain,
                mathLevel: mathLevel
            ))
        }

        // 8. Truncation notice
        if isTruncated {
            let noticeText = vi
                ? "Lời giải dài nên mình dừng ở đây. Bạn hỏi 'giải tiếp' để mình giải nốt."
                : "The solution is long, so I stopped here. Say 'solve the rest' and I will finish it."
            var notice = assembler.noticeSegment(noticeText, id: nextID())
            notice.role = .notice
            segments.append(notice)
        }

        return ReadingPlan(
            turnID: turnID,
            languageCode: lang,
            answerType: resolvedType,
            segments: segments,
            isComplete: true
        )
    }
}

// OpenVision - ReadingMachine.swift
// Pure Foundation state machine for structured answer playback (PLAN.md §4.4, T5.2, v4.0 §3C).
// Compiles on Linux (scripts/swift-local/run.sh) and iOS without AVFoundation/Combine/UIKit.
//
// v4.0 upgrades:
// - True Bookmark Pause/Resume (`ReadingBookmark(segmentIndex, pieceIndex, charOffset)` +
//   `pauseAtBookmark()` + `resumeFromBookmark(forceRestartPiece:)`).
// - Problem-scoped `jump(toNumber:scope:)` (jumping to line N stays inside active problem; supports `.step`).
// - Whole-formula dictation repeat (no `A, A, B, B` stutter when a formula has internal pauses).
// - Offline AST Zoom (`readLHS`, `readRHS`, `readNumerator`, `readDenominator`, `spellCurrentExpression`,
//   `readSummary`, `readVariationTable`, `jumpToFinal`) + `repeatSlowExplicit(rateMultiplier: 0.70)`.
// - Per-segment EssayWireV3 metadata (`sayOverride`, `semanticHints`, `domain`, `mathLevel`, `pauseAfterMs`).

import Foundation

struct ReadingConfig: Equatable, Sendable {
    var speechRate: Float = 0.5
    var mcqRate: Float = 0.5
    var essayRate: Float = 0.42
    var pauseBetweenAnswers: TimeInterval = 0.5
    var pauseBetweenLines: TimeInterval = 1.2
    var readLineNumbers: Bool = true
    var mathRateFactor: Double = 0.85
    var pauseAfterFormula: TimeInterval = 0.3
    var dictationMode: Bool = false
    var dictationAutoContinue: TimeInterval = 0
    var repeatFormulaInDictation: Bool = false
    var mathStyle: MathReadingStyle = .default
    var bluetoothLeadIn: TimeInterval = 0.3

    static let `default` = ReadingConfig()
}

/// Exact playback position saved on pause so long Bluetooth A2DP pauses resume cleanly
/// from the bookmarked segment/piece without dropping words or restarting the whole essay.
struct ReadingBookmark: Codable, Equatable, Sendable {
    var segmentIndex: Int
    var pieceIndex: Int
    var charOffset: Int

    init(segmentIndex: Int, pieceIndex: Int, charOffset: Int = 0) {
        self.segmentIndex = segmentIndex
        self.pieceIndex = pieceIndex
        self.charOffset = charOffset
    }
}

enum ReadingState: Equatable, Sendable {
    case idle
    case reading
    case paused
    case waitingForNext
    case finished

    var isActive: Bool {
        switch self {
        case .reading, .paused, .waitingForNext: return true
        case .idle, .finished: return false
        }
    }
}

struct ScheduledUtterance: Equatable, Sendable {
    let segmentID: Int
    let segmentIndex: Int
    let pieceIndex: Int
    let text: String
    let isMath: Bool
    let languageCode: String
    let rate: Float
    let preDelay: TimeInterval
    let postDelay: TimeInterval
}

enum ReadingEffect: Equatable, Sendable {
    case speak(ScheduledUtterance)
    case stopSpeech
    case pauseSpeech
    case resumeSpeech
    case startAutoContinueTimer(seconds: TimeInterval)
    case cancelAutoContinueTimer
    case segmentChanged(index: Int)
    case didFinish
}

struct ReadingMachine: Equatable, Sendable {
    static let ratePresets: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5]
    static let minUtteranceRate: Float = 0.1
    static let maxUtteranceRate: Float = 0.75

    private(set) var state: ReadingState = .idle
    private(set) var plan: ReadingPlan?
    private(set) var config: ReadingConfig = .default
    private(set) var currentSegmentIndex: Int = 0
    private(set) var currentPieceIndex: Int = 0
    private(set) var liveRateMultiplier: Float = 1.0
    private(set) var lastWarnings: [String] = []
    private(set) var currentSegmentPieces: [PieceItem] = []
    /// Exact saved bookmark updated on `pause()` / `pauseAtBookmark(charOffset:)`.
    private(set) var bookmark: ReadingBookmark?

    private var currentCharOffset: Int = 0
    private var temporaryRateMultiplier: Float?
    private var hasSpokenFirstUtterance = false
    private var waitingForStreamedSegment = false

    struct PieceItem: Equatable, Sendable {
        let text: String
        let isMath: Bool
        let extraPauseAfter: TimeInterval
        /// True only on the last piece of a contiguous math formula run (prevents spurious pauses mid-formula).
        let isEndOfMathRun: Bool

        init(text: String, isMath: Bool, extraPauseAfter: TimeInterval, isEndOfMathRun: Bool = true) {
            self.text = text
            self.isMath = isMath
            self.extraPauseAfter = extraPauseAfter
            self.isEndOfMathRun = isEndOfMathRun
        }
    }

    init(config: ReadingConfig = .default) {
        self.config = config
    }

    var currentSegment: ReadingSegment? {
        guard let plan, plan.segments.indices.contains(currentSegmentIndex) else { return nil }
        return plan.segments[currentSegmentIndex]
    }

    // MARK: - Plan lifecycle

    @discardableResult
    mutating func start(plan: ReadingPlan, config: ReadingConfig? = nil, startingAt index: Int = 0) -> [ReadingEffect] {
        if let config { self.config = config }
        var effects: [ReadingEffect] = [.cancelAutoContinueTimer, .stopSpeech]
        self.plan = plan
        self.currentSegmentIndex = 0
        self.currentPieceIndex = 0
        self.currentSegmentPieces = []
        self.lastWarnings = []
        self.bookmark = nil
        self.currentCharOffset = 0
        self.temporaryRateMultiplier = nil
        self.hasSpokenFirstUtterance = false
        self.waitingForStreamedSegment = false

        if plan.segments.isEmpty {
            if plan.isComplete {
                state = .finished
                effects.append(.didFinish)
            } else {
                state = .reading
                waitingForStreamedSegment = true
            }
            return effects
        }

        let startIndex = plan.segments.indices.contains(index) ? index : 0
        state = .reading
        effects += beginSegment(at: startIndex)
        return effects
    }

    @discardableResult
    mutating func append(_ segments: [ReadingSegment], answerType: AnswerType? = nil) -> [ReadingEffect] {
        guard var currentPlan = plan, !currentPlan.isComplete else { return [] }
        if let answerType { currentPlan.answerType = answerType }
        guard !segments.isEmpty else {
            plan = currentPlan
            return []
        }
        currentPlan.segments.append(contentsOf: segments)
        plan = currentPlan

        guard waitingForStreamedSegment, state == .reading else { return [] }
        waitingForStreamedSegment = false
        return beginSegment(at: currentSegmentIndex)
    }

    @discardableResult
    mutating func finishAppending(answerType: AnswerType? = nil) -> [ReadingEffect] {
        guard var currentPlan = plan else { return [] }
        if let answerType { currentPlan.answerType = answerType }
        currentPlan.isComplete = true
        plan = currentPlan

        if waitingForStreamedSegment && state == .reading {
            waitingForStreamedSegment = false
            state = .finished
            return [.cancelAutoContinueTimer, .didFinish]
        }
        return []
    }

    // MARK: - Utterance progress

    @discardableResult
    mutating func utteranceFinished() -> [ReadingEffect] {
        guard state == .reading, let plan else { return [] }
        currentCharOffset = 0
        let nextPiece = currentPieceIndex + 1
        if nextPiece < currentSegmentPieces.count {
            currentPieceIndex = nextPiece
            return [makeSpeakEffect()]
        }

        temporaryRateMultiplier = nil
        let completedSegment = plan.segments.indices.contains(currentSegmentIndex) ? plan.segments[currentSegmentIndex] : nil
        let nextSegment = currentSegmentIndex + 1
        let hasMoreSegments = nextSegment < plan.segments.count || !plan.isComplete

        if config.dictationMode, let completedSegment, case .line = completedSegment.kind, hasMoreSegments {
            state = .waitingForNext
            if config.dictationAutoContinue > 0 {
                return [.startAutoContinueTimer(seconds: config.dictationAutoContinue)]
            }
            return []
        }

        if nextSegment < plan.segments.count {
            return beginSegment(at: nextSegment)
        }
        if !plan.isComplete {
            currentSegmentIndex = nextSegment
            currentPieceIndex = 0
            currentSegmentPieces = []
            waitingForStreamedSegment = true
            return []
        }

        state = .finished
        return [.cancelAutoContinueTimer, .didFinish]
    }

    // MARK: - True Bookmark Pause/Resume (§3C)

    /// Tracks the latest spoken character offset within the active piece (fed by `onWordRange`).
    mutating func updateBookmarkCharOffset(_ charOffset: Int) {
        currentCharOffset = max(0, charOffset)
    }

    /// Pauses playback and records an exact `ReadingBookmark(segmentIndex, pieceIndex, charOffset)`.
    @discardableResult
    mutating func pauseAtBookmark(charOffset: Int? = nil) -> [ReadingEffect] {
        guard state == .reading else { return [] }
        if let charOffset { currentCharOffset = max(0, charOffset) }
        bookmark = ReadingBookmark(
            segmentIndex: currentSegmentIndex,
            pieceIndex: currentPieceIndex,
            charOffset: currentCharOffset
        )
        state = .paused
        return [.cancelAutoContinueTimer, .pauseSpeech]
    }

    @discardableResult
    mutating func pause() -> [ReadingEffect] {
        pauseAtBookmark(charOffset: nil)
    }

    /// Resumes from the saved bookmark.
    /// - Parameter forceRestartPiece: When `false`, issues fast `.resumeSpeech` (`AVSpeechSynthesizer.continueSpeaking()`).
    ///   When `true` (e.g., `ReadingEngine`'s 600ms Bluetooth A2DP resume watchdog fires while `state == .reading`
    ///   because `continueSpeaking()` stalled or dropped the paused utterance, or directly from `.paused`),
    ///   replays cleanly from the start of the bookmarked `(segmentIndex, pieceIndex)` without losing text or restarting the essay!
    @discardableResult
    mutating func resumeFromBookmark(forceRestartPiece: Bool = false) -> [ReadingEffect] {
        switch state {
        case .paused:
            guard forceRestartPiece else {
                state = .reading
                return [.resumeSpeech]
            }
            return restartFromSavedBookmarkPiece()

        case .reading:
            guard forceRestartPiece else { return [] }
            return restartFromSavedBookmarkPiece()

        case .waitingForNext:
            return advanceFromDictationWait()
        case .finished:
            return restartFromBeginning()
        case .idle:
            return []
        }
    }

    private mutating func restartFromSavedBookmarkPiece() -> [ReadingEffect] {
        guard let plan, !plan.segments.isEmpty else {
            state = .idle
            return []
        }
        let targetSeg = min(max(0, bookmark?.segmentIndex ?? currentSegmentIndex), plan.segments.count - 1)
        let targetPiece = max(0, bookmark?.pieceIndex ?? currentPieceIndex)
        if targetSeg != currentSegmentIndex || currentSegmentPieces.isEmpty {
            currentSegmentIndex = targetSeg
            currentSegmentPieces = buildPieces(for: plan.segments[targetSeg], languageCode: plan.languageCode)
        }
        guard !currentSegmentPieces.isEmpty else {
            state = .reading
            return [.stopSpeech] + beginSegment(at: targetSeg)
        }
        currentPieceIndex = min(targetPiece, currentSegmentPieces.count - 1)
        currentCharOffset = 0
        state = .reading
        return [.cancelAutoContinueTimer, .stopSpeech, makeSpeakEffect()]
    }

    @discardableResult
    mutating func resume() -> [ReadingEffect] {
        resumeFromBookmark(forceRestartPiece: false)
    }

    // MARK: - Playback navigation

    @discardableResult
    mutating func next() -> [ReadingEffect] {
        guard let plan, !plan.segments.isEmpty else { return [] }
        temporaryRateMultiplier = nil
        let target = currentSegmentIndex + 1
        if target < plan.segments.count {
            state = .reading
            waitingForStreamedSegment = false
            return [.cancelAutoContinueTimer, .stopSpeech] + beginSegment(at: target)
        }
        if !plan.isComplete {
            state = .reading
            currentSegmentIndex = target
            currentPieceIndex = 0
            currentSegmentPieces = []
            waitingForStreamedSegment = true
            return [.cancelAutoContinueTimer, .stopSpeech]
        }
        state = .finished
        return [.cancelAutoContinueTimer, .stopSpeech, .didFinish]
    }

    @discardableResult
    mutating func previous() -> [ReadingEffect] {
        guard let plan, !plan.segments.isEmpty else { return [] }
        temporaryRateMultiplier = nil
        let target = max(0, min(currentSegmentIndex - 1, plan.segments.count - 1))
        state = .reading
        waitingForStreamedSegment = false
        return [.cancelAutoContinueTimer, .stopSpeech] + beginSegment(at: target)
    }

    @discardableResult
    mutating func repeatCurrent() -> [ReadingEffect] {
        guard let plan, !plan.segments.isEmpty else { return [] }
        temporaryRateMultiplier = nil
        let clamped = min(max(0, currentSegmentIndex), plan.segments.count - 1)
        state = .reading
        waitingForStreamedSegment = false
        return [.cancelAutoContinueTimer, .stopSpeech] + beginSegment(at: clamped)
    }

    /// Re-reads the current segment slowly (`0.70×`) with explicit brackets/delimiters (e.g. second double-press or `"đọc rõ ngoặc"`).
    @discardableResult
    mutating func repeatSlowExplicit(rateMultiplier: Float = 0.70) -> [ReadingEffect] {
        guard let plan, !plan.segments.isEmpty else { return [] }
        let clamped = min(max(0, currentSegmentIndex), plan.segments.count - 1)
        let segment = plan.segments[clamped]
        let built = buildPieces(for: segment, languageCode: plan.languageCode, forceExplicit: true)
        guard !built.isEmpty else { return repeatCurrent() }
        state = .reading
        waitingForStreamedSegment = false
        currentSegmentIndex = clamped
        currentPieceIndex = 0
        currentCharOffset = 0
        currentSegmentPieces = built
        temporaryRateMultiplier = min(max(rateMultiplier, 0.5), 1.0)
        return [.cancelAutoContinueTimer, .stopSpeech, .segmentChanged(index: clamped), makeSpeakEffect()]
    }

    @discardableResult
    mutating func restartFromBeginning() -> [ReadingEffect] {
        guard let plan, !plan.segments.isEmpty else { return [] }
        temporaryRateMultiplier = nil
        bookmark = nil
        state = .reading
        waitingForStreamedSegment = false
        hasSpokenFirstUtterance = false
        return [.cancelAutoContinueTimer, .stopSpeech] + beginSegment(at: 0)
    }

    @discardableResult
    mutating func jump(to index: Int) -> [ReadingEffect] {
        guard let plan, plan.segments.indices.contains(index) else { return [] }
        temporaryRateMultiplier = nil
        state = .reading
        waitingForStreamedSegment = false
        return [.cancelAutoContinueTimer, .stopSpeech] + beginSegment(at: index)
    }

    /// Jumps to a numbered item (`câu n`, `dòng n`, `bài n`, `bước n`).
    /// For `.line` and `.step`, searches inside the **current problem's slice** FIRST so saying
    /// `"đọc lại dòng 2"` while listening to `Bài 2` never jumps backwards into `Bài 1`!
    @discardableResult
    mutating func jump(toNumber number: Int, scope: ReadingCommand.JumpScope = .any) -> [ReadingEffect] {
        guard let plan, !plan.segments.isEmpty else { return [] }

        if scope == .line || scope == .step {
            let problemRange = currentProblemSegmentRange(in: plan)
            if let scopedIdx = problemRange.first(where: { Self.matchesScope(plan.segments[$0], scope: scope, number: number) }) {
                return jump(to: scopedIdx)
            }
        }

        if scope != .any,
           let idx = plan.segments.firstIndex(where: { Self.matchesScope($0, scope: scope, number: number) }) {
            return jump(to: idx)
        }
        if let idx = plan.segments.firstIndex(where: { $0.kind.number == number }) {
            return jump(to: idx)
        }
        let oneBased = number - 1
        if plan.segments.indices.contains(oneBased) {
            return jump(to: oneBased)
        }
        return []
    }

    private func currentProblemSegmentRange(in plan: ReadingPlan) -> Range<Int> {
        let clamped = min(max(0, currentSegmentIndex), plan.segments.count - 1)
        var start = 0
        for i in stride(from: clamped, through: 0, by: -1) {
            if case .problem = plan.segments[i].kind {
                start = i
                break
            }
        }
        var end = plan.segments.count
        if clamped + 1 < plan.segments.count {
            for i in (clamped + 1)..<plan.segments.count {
                if case .problem = plan.segments[i].kind {
                    end = i
                    break
                }
            }
        }
        return start..<end
    }

    private static func matchesScope(_ segment: ReadingSegment, scope: ReadingCommand.JumpScope, number: Int) -> Bool {
        switch scope {
        case .question:
            if case .mcq(let n) = segment.kind { return n == number }
            return false
        case .line:
            if case .line(let n) = segment.kind { return n == number }
            return false
        case .problem:
            if case .problem(let n) = segment.kind { return n == number }
            return false
        case .step:
            if segment.stepNumber == number {
                return segment.role == .stepHeader || segment.role == nil
            }
            let lowerTitle = segment.title.lowercased()
            if lowerTitle == "bước \(number)" || lowerTitle == "step \(number)" { return true }
            if case .problem(let n) = segment.kind { return n == number }
            return false
        case .any:
            return segment.kind.number == number
        }
    }

    // MARK: - Essay Navigation & Offline AST Zoom (§3C)

    /// Jumps to the `.final` conclusion segment (preferring the current problem's `.final`).
    @discardableResult
    mutating func jumpToFinal() -> [ReadingEffect] {
        guard let plan, !plan.segments.isEmpty else { return [] }
        let range = currentProblemSegmentRange(in: plan)
        if let idx = range.last(where: { plan.segments[$0].kind == .final }) {
            return jump(to: idx)
        }
        if let idx = plan.segments.lastIndex(where: { $0.kind == .final }) {
            return jump(to: idx)
        }
        return []
    }

    /// Jumps to the executive summary / strategy (`@GOAL` or `@COND`) segment.
    @discardableResult
    mutating func readSummary() -> [ReadingEffect] {
        guard let plan, !plan.segments.isEmpty else { return [] }
        if let idx = plan.segments.firstIndex(where: { $0.role == .goal }) {
            return jump(to: idx)
        }
        if let idx = plan.segments.firstIndex(where: { $0.role == .condition }) {
            return jump(to: idx)
        }
        return jump(to: 0)
    }

    /// Jumps to the first variation table (`bảng biến thiên`) narration segment.
    @discardableResult
    mutating func readVariationTable() -> [ReadingEffect] {
        guard let plan, !plan.segments.isEmpty else { return [] }
        if let idx = plan.segments.firstIndex(where: { $0.role == .variationTable }) {
            return jump(to: idx)
        }
        if let idx = plan.segments.firstIndex(where: { $0.displayText.lowercased().contains("bảng biến thiên") }) {
            return jump(to: idx)
        }
        return []
    }

    /// Offline AST Zoom: speaks the left-hand side of the primary equation/relation in the current segment.
    @discardableResult
    mutating func readLHS() -> [ReadingEffect] {
        guard let (lhs, _) = currentSegmentRelationSides() else { return [] }
        return speakZoomedNode(lhs, viPrefix: "Vế trái là", enPrefix: "Left side is", explicitMode: false, slowRate: nil)
    }

    /// Offline AST Zoom: speaks the right-hand side of the primary equation/relation in the current segment.
    @discardableResult
    mutating func readRHS() -> [ReadingEffect] {
        guard let (_, rhs) = currentSegmentRelationSides() else { return [] }
        return speakZoomedNode(rhs, viPrefix: "Vế phải là", enPrefix: "Right side is", explicitMode: false, slowRate: nil)
    }

    /// Offline AST Zoom: speaks the numerator of the first fraction in the current segment.
    @discardableResult
    mutating func readNumerator() -> [ReadingEffect] {
        guard let (num, _) = currentSegmentFractionParts() else { return [] }
        return speakZoomedNode(num, viPrefix: "Tử số là", enPrefix: "Numerator is", explicitMode: true, slowRate: 0.85)
    }

    /// Offline AST Zoom: speaks the denominator of the first fraction in the current segment.
    @discardableResult
    mutating func readDenominator() -> [ReadingEffect] {
        guard let (_, den) = currentSegmentFractionParts() else { return [] }
        return speakZoomedNode(den, viPrefix: "Mẫu số là", enPrefix: "Denominator is", explicitMode: true, slowRate: 0.85)
    }

    /// Offline AST Zoom: spells out the current formula (or its RHS when `rhsOnly == true`)
    /// slowly at `0.70×` with explicit brackets and delimiters.
    @discardableResult
    mutating func spellCurrentExpression(rhsOnly: Bool = false) -> [ReadingEffect] {
        if rhsOnly, let (_, rhs) = currentSegmentRelationSides() {
            return speakZoomedNode(rhs, viPrefix: "Đánh vần vế phải", enPrefix: "Spelling right side", explicitMode: true, slowRate: 0.70)
        }
        if let node = currentSegmentFormulaNode() {
            return speakZoomedNode(node, viPrefix: "Đánh vần công thức", enPrefix: "Spelling formula", explicitMode: true, slowRate: 0.70)
        }
        return repeatSlowExplicit(rateMultiplier: 0.70)
    }

    private func currentSegmentFormulaNode() -> MathNode? {
        guard let plan, let segment = currentSegment else { return nil }
        let vi = plan.languageCode.lowercased().hasPrefix("vi")
        let spans = MathSpanSplitter.split(segment.speechText, vietnamese: vi)
        // Prefer the last formula if it contains a relation, otherwise the first formula.
        var fallback: MathNode?
        for span in spans {
            if case .math(let src) = span {
                let parsed = MathParser.parse(src, decimalComma: vi)
                if fallback == nil { fallback = parsed }
                if splitTopRelation(parsed) != nil { return parsed }
            }
        }
        return fallback
    }

    private func currentSegmentRelationSides() -> (MathNode, MathNode)? {
        guard let node = currentSegmentFormulaNode() else { return nil }
        return splitTopRelation(node)
    }

    private func splitTopRelation(_ node: MathNode) -> (MathNode, MathNode)? {
        switch node {
        case .binary(let op, let l, let r) where op.isRelation || op == .iff || op == .implies || op == .impliedBy:
            return (l, r)
        case .list(let xs, ":") where xs.count == 2:
            return splitTopRelation(xs[1]) ?? (xs[0], xs[1])
        case .group(let inner):
            return splitTopRelation(inner)
        default:
            return nil
        }
    }

    private func currentSegmentFractionParts() -> (MathNode, MathNode)? {
        guard let node = currentSegmentFormulaNode() else { return nil }
        return findFirstFraction(in: node)
    }

    private func findFirstFraction(in node: MathNode) -> (MathNode, MathNode)? {
        switch node {
        case .fraction(let n, let d):
            return (n, d)
        case .binary(.slash, let n, let d):
            return (n.unwrappingGroups, d.unwrappingGroups)
        default:
            for child in node.children {
                if let found = findFirstFraction(in: child) { return found }
            }
            return nil
        }
    }

    private mutating func speakZoomedNode(
        _ node: MathNode,
        viPrefix: String,
        enPrefix: String,
        explicitMode: Bool,
        slowRate: Float?
    ) -> [ReadingEffect] {
        guard let plan, let segment = currentSegment else { return [] }
        let vi = plan.languageCode.lowercased().hasPrefix("vi")
        let style = effectiveMathStyle(for: segment, forceExplicit: explicitMode)
        let renderedPieces = vi
            ? VietnameseMathReader(style: style).pieces(for: node)
            : EnglishMathReader().pieces(for: node)
        let finalized = VietMathSpeech.finalize(renderedPieces)
        var items: [PieceItem] = [PieceItem(text: vi ? viPrefix : enPrefix, isMath: false, extraPauseAfter: 0.15, isEndOfMathRun: false)]
        for piece in finalized {
            switch piece {
            case .words(let text, let isMath):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    items.append(PieceItem(text: trimmed, isMath: isMath, extraPauseAfter: 0, isEndOfMathRun: true))
                }
            case .pause(let ms):
                if ms > 0, !items.isEmpty {
                    let last = items[items.count - 1]
                    items[items.count - 1] = PieceItem(
                        text: last.text,
                        isMath: last.isMath,
                        extraPauseAfter: last.extraPauseAfter + TimeInterval(ms) / 1000.0,
                        isEndOfMathRun: false
                    )
                }
            }
        }
        guard items.count > 1 else { return [] }
        state = .reading
        waitingForStreamedSegment = false
        currentPieceIndex = 0
        currentCharOffset = 0
        currentSegmentPieces = items
        temporaryRateMultiplier = slowRate
        return [.cancelAutoContinueTimer, .stopSpeech, makeSpeakEffect()]
    }

    // MARK: - Sync, stop, rate

    mutating func syncExternalPause(_ paused: Bool) {
        if paused && state == .reading {
            bookmark = ReadingBookmark(segmentIndex: currentSegmentIndex, pieceIndex: currentPieceIndex, charOffset: currentCharOffset)
            state = .paused
        } else if !paused && state == .paused {
            state = .reading
        }
    }

    @discardableResult
    mutating func stop() -> [ReadingEffect] {
        let wasActive = state.isActive
        state = .idle
        waitingForStreamedSegment = false
        temporaryRateMultiplier = nil
        var effects: [ReadingEffect] = [.cancelAutoContinueTimer, .stopSpeech]
        if wasActive { effects.append(.didFinish) }
        return effects
    }

    @discardableResult
    mutating func setRateMultiplier(_ multiplier: Float) -> [ReadingEffect] {
        let clamped = min(max(multiplier, 0.5), 2.0)
        guard clamped != liveRateMultiplier else { return [] }
        liveRateMultiplier = clamped
        temporaryRateMultiplier = nil
        guard state == .reading, currentSegmentPieces.indices.contains(currentPieceIndex) else {
            return []
        }
        return [.stopSpeech, makeSpeakEffect()]
    }

    @discardableResult
    mutating func stepRate(faster: Bool) -> [ReadingEffect] {
        let presets = Self.ratePresets
        if faster {
            let next = presets.first(where: { $0 > liveRateMultiplier + 0.01 }) ?? presets.last ?? 1.5
            return setRateMultiplier(next)
        } else {
            let prev = presets.last(where: { $0 < liveRateMultiplier - 0.01 }) ?? presets.first ?? 0.75
            return setRateMultiplier(prev)
        }
    }

    mutating func updateConfig(_ newConfig: ReadingConfig) {
        self.config = newConfig
    }

    // MARK: - Internal helpers

    private mutating func advanceFromDictationWait() -> [ReadingEffect] {
        guard let plan else { return [] }
        temporaryRateMultiplier = nil
        let nextSegment = currentSegmentIndex + 1
        if nextSegment < plan.segments.count {
            state = .reading
            return [.cancelAutoContinueTimer] + beginSegment(at: nextSegment)
        }
        if !plan.isComplete {
            state = .reading
            currentSegmentIndex = nextSegment
            currentPieceIndex = 0
            currentSegmentPieces = []
            waitingForStreamedSegment = true
            return [.cancelAutoContinueTimer]
        }
        state = .finished
        return [.cancelAutoContinueTimer, .didFinish]
    }

    private mutating func beginSegment(at index: Int) -> [ReadingEffect] {
        guard let plan else { return [] }
        var idx = index
        while idx < plan.segments.count {
            let segment = plan.segments[idx]
            let built = buildPieces(for: segment, languageCode: plan.languageCode)
            if !built.isEmpty {
                currentSegmentIndex = idx
                currentPieceIndex = 0
                currentCharOffset = 0
                currentSegmentPieces = built
                return [.segmentChanged(index: idx), makeSpeakEffect()]
            }
            idx += 1
        }

        if !plan.isComplete {
            currentSegmentIndex = idx
            currentPieceIndex = 0
            currentSegmentPieces = []
            waitingForStreamedSegment = true
            return []
        }

        state = .finished
        return [.cancelAutoContinueTimer, .didFinish]
    }

    private func effectiveMathStyle(for segment: ReadingSegment, forceExplicit: Bool) -> MathReadingStyle {
        var style = config.mathStyle
        if forceExplicit { style.verbosity = .explicit }
        if let level = segment.mathLevel, style.mathLevel == .auto { style.mathLevel = level }
        if let domain = segment.domain, domain != .general { style.domain = domain }
        if let hints = segment.semanticHints {
            for (k, v) in hints { style.semanticHints[k] = v }
        }
        return style
    }

    private mutating func buildPieces(
        for segment: ReadingSegment,
        languageCode: String,
        forceExplicit: Bool = false
    ) -> [PieceItem] {
        let vietnamese = languageCode.lowercased().hasPrefix("vi")

        // Use `@SAY` teacher override when present and not doing explicit bracket replay.
        let sourceText: String
        if !forceExplicit, let say = segment.sayOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !say.isEmpty {
            if case .line(let n) = segment.kind {
                sourceText = Self.applyLineNumberPreference(say, lineNumber: n, vietnamese: vietnamese, readLineNumbers: config.readLineNumbers)
            } else {
                sourceText = say
            }
        } else if case .line(let n) = segment.kind {
            sourceText = Self.applyLineNumberPreference(
                segment.speechText,
                lineNumber: n,
                vietnamese: vietnamese,
                readLineNumbers: config.readLineNumbers
            )
        } else {
            sourceText = segment.speechText
        }

        let style = effectiveMathStyle(for: segment, forceExplicit: forceExplicit)
        let rendered = VietMathSpeech.renderWithDiagnostics(sourceText, vietnamese: vietnamese, style: style)
        if !rendered.warnings.isEmpty {
            lastWarnings.append(contentsOf: rendered.warnings)
        }

        let repeatMath: Bool
        if case .line = segment.kind {
            repeatMath = config.dictationMode && config.repeatFormulaInDictation && !forceExplicit
        } else {
            repeatMath = false
        }

        // Convert rendered pieces into PieceItems while grouping contiguous math runs so
        // (1) `repeatFormulaInDictation` repeats the WHOLE formula (`A B, A B`) instead of stuttering (`A, A, B, B`), and
        // (2) `pauseAfterFormula` is applied only at the end of a math run, not after internal split chunks.
        var items: [PieceItem] = []
        var pendingMathRun: [PieceItem] = []

        func flushMathRun() {
            guard !pendingMathRun.isEmpty else { return }
            // Mark only the last item of the math run as `isEndOfMathRun = true`.
            for i in pendingMathRun.indices {
                let p = pendingMathRun[i]
                let isLast = i == pendingMathRun.count - 1
                pendingMathRun[i] = PieceItem(text: p.text, isMath: p.isMath, extraPauseAfter: p.extraPauseAfter, isEndOfMathRun: isLast)
            }
            items.append(contentsOf: pendingMathRun)
            if repeatMath {
                // Add a clear breath between first pass and whole-formula repeat pass.
                if let last = items.last {
                    items[items.count - 1] = PieceItem(
                        text: last.text,
                        isMath: last.isMath,
                        extraPauseAfter: max(last.extraPauseAfter, 0.35),
                        isEndOfMathRun: false
                    )
                }
                items.append(contentsOf: pendingMathRun)
            }
            pendingMathRun.removeAll()
        }

        for piece in rendered.pieces {
            switch piece {
            case .words(let text, let isMath):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                if isMath {
                    pendingMathRun.append(PieceItem(text: trimmed, isMath: true, extraPauseAfter: 0, isEndOfMathRun: false))
                } else {
                    flushMathRun()
                    items.append(PieceItem(text: trimmed, isMath: false, extraPauseAfter: 0, isEndOfMathRun: false))
                }
            case .pause(let ms):
                guard ms > 0 else { continue }
                let pauseSec = TimeInterval(ms) / 1000.0
                if !pendingMathRun.isEmpty {
                    let last = pendingMathRun[pendingMathRun.count - 1]
                    pendingMathRun[pendingMathRun.count - 1] = PieceItem(
                        text: last.text,
                        isMath: last.isMath,
                        extraPauseAfter: last.extraPauseAfter + pauseSec,
                        isEndOfMathRun: false
                    )
                } else if !items.isEmpty {
                    let last = items[items.count - 1]
                    items[items.count - 1] = PieceItem(
                        text: last.text,
                        isMath: last.isMath,
                        extraPauseAfter: last.extraPauseAfter + pauseSec,
                        isEndOfMathRun: last.isEndOfMathRun
                    )
                }
            }
        }
        flushMathRun()

        // Apply optional `@LINE|pause=...` hint on the last piece.
        if let customPauseMs = segment.pauseAfterMs, customPauseMs > 0, !items.isEmpty {
            let last = items[items.count - 1]
            let customSec = TimeInterval(customPauseMs) / 1000.0
            items[items.count - 1] = PieceItem(
                text: last.text,
                isMath: last.isMath,
                extraPauseAfter: max(last.extraPauseAfter, customSec),
                isEndOfMathRun: last.isEndOfMathRun
            )
        }
        return items
    }

    static func applyLineNumberPreference(
        _ speechText: String,
        lineNumber: Int,
        vietnamese: Bool,
        readLineNumbers: Bool
    ) -> String {
        let trimmed = speechText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        let pattern = #"^(?:Dòng|Line)\s+"# + "\(lineNumber)" + #"\s*[\.:]?\s*"#
        if readLineNumbers {
            if trimmed.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil {
                return trimmed
            }
            let prefix = vietnamese ? "Dòng \(lineNumber). " : "Line \(lineNumber). "
            return prefix + trimmed
        } else {
            let stripped = trimmed.replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return stripped.isEmpty ? trimmed : stripped
        }
    }

    private mutating func makeSpeakEffect() -> ReadingEffect {
        let segment = plan!.segments[currentSegmentIndex]
        let piece = currentSegmentPieces[currentPieceIndex]
        let isLastPieceInSegment = currentPieceIndex == currentSegmentPieces.count - 1

        let baseRate: Float
        let interSegmentPause: TimeInterval
        switch segment.kind {
        case .mcq:
            baseRate = config.mcqRate
            interSegmentPause = config.pauseBetweenAnswers
        case .problem, .line, .final:
            baseRate = config.essayRate
            interSegmentPause = config.pauseBetweenLines
        case .answer, .notice:
            baseRate = config.speechRate
            interSegmentPause = 0.25
        }

        let mathFactor: Float = piece.isMath ? Float(config.mathRateFactor) : 1.0
        let multiplier = temporaryRateMultiplier ?? liveRateMultiplier
        let rawRate = baseRate * mathFactor * multiplier
        let clampedRate = min(max(rawRate, Self.minUtteranceRate), Self.maxUtteranceRate)

        var postDelay = piece.extraPauseAfter
        if piece.isMath && piece.isEndOfMathRun { postDelay += config.pauseAfterFormula }
        if isLastPieceInSegment { postDelay += interSegmentPause }

        let preDelay: TimeInterval = hasSpokenFirstUtterance ? 0 : config.bluetoothLeadIn
        hasSpokenFirstUtterance = true

        let utterance = ScheduledUtterance(
            segmentID: segment.id,
            segmentIndex: currentSegmentIndex,
            pieceIndex: currentPieceIndex,
            text: piece.text,
            isMath: piece.isMath,
            languageCode: plan!.languageCode,
            rate: clampedRate,
            preDelay: preDelay,
            postDelay: postDelay
        )
        return .speak(utterance)
    }
}

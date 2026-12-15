// OpenVision - ReadingEngineTests.swift
// Pure Foundation unit tests for `ReadingMachine` (PLAN.md §4.4, T5.2).
// Runs on Linux/macOS via scripts/swift-local/run.sh and in OpenVisionTests on iOS simulator.

import XCTest
@testable import OpenVision

final class ReadingEngineTests: XCTestCase {

    private func makePlan(raw: String, lang: String = "vi", readLineNumbers: Bool = true) -> ReadingPlan {
        let parsed = AnswerFormat.parse(raw)
        return ReplyAssembler(languageCode: lang, readLineNumbers: readLineNumbers).plan(turnID: UUID(), parsed: parsed)
    }

    private func spokenUtterances(in effects: [ReadingEffect]) -> [ScheduledUtterance] {
        effects.compactMap {
            if case .speak(let u) = $0 { return u }
            return nil
        }
    }

    private func firstSpoken(in effects: [ReadingEffect]) -> ScheduledUtterance? {
        spokenUtterances(in: effects).first
    }

    func testMcqAndEssayUseSeparateRatesAndPauses() {
        var config = ReadingConfig.default
        config.mcqRate = 0.55
        config.essayRate = 0.38
        config.pauseBetweenAnswers = 0.6
        config.pauseBetweenLines = 1.5
        config.mathRateFactor = 0.8

        let plan = makePlan(raw: """
        TYPE: MIXED
        Q1: A
        L1: Ta có $x^2 = 4$.
        FINAL: Vậy $x = 2$.
        """)
        var machine = ReadingMachine(config: config)
        let e1 = machine.start(plan: plan)
        let u1 = firstSpoken(in: e1)
        XCTAssertEqual(u1?.rate ?? 0, 0.55, accuracy: 0.001)
        XCTAssertEqual(u1?.preDelay ?? 0, config.bluetoothLeadIn, accuracy: 0.001)
        XCTAssertEqual(u1?.postDelay ?? 0, 0.6, accuracy: 0.001)

        // Advance to L1
        var sawEssayProse = false
        var sawEssayMath = false
        for _ in 0..<10 where machine.state == .reading {
            let effects = machine.utteranceFinished()
            if let u = firstSpoken(in: effects), machine.currentSegmentIndex == 1 {
                if u.isMath {
                    sawEssayMath = true
                    XCTAssertEqual(u.rate, 0.38 * 0.8, accuracy: 0.005)
                } else {
                    sawEssayProse = true
                    XCTAssertEqual(u.rate, 0.38, accuracy: 0.005)
                }
            }
        }
        XCTAssertTrue(sawEssayProse && sawEssayMath)
    }

    func testDictationModeWaitsAfterEachEssayLineAndResumes() {
        var config = ReadingConfig.default
        config.dictationMode = true
        config.dictationAutoContinue = 5.0

        let plan = makePlan(raw: """
        TYPE: ESSAY
        L1: Bước một.
        L2: Bước hai.
        FINAL: Đáp số 2.
        """)
        var machine = ReadingMachine(config: config)
        _ = machine.start(plan: plan)
        XCTAssertEqual(machine.state, .reading)

        // L1 has 2 spoken pieces when readLineNumbers is true ("Dòng 1." then "Bước một.").
        // Finish all pieces of L1 until dictation pauses after the segment.
        var afterL1: [ReadingEffect] = []
        for _ in 0..<5 where machine.state == .reading {
            afterL1 = machine.utteranceFinished()
        }
        XCTAssertEqual(machine.state, .waitingForNext)
        XCTAssertTrue(afterL1.contains(.startAutoContinueTimer(seconds: 5.0)))

        let resumed = machine.resume()
        XCTAssertEqual(machine.state, .reading)
        XCTAssertEqual(machine.currentSegmentIndex, 1)
        XCTAssertNotNil(firstSpoken(in: resumed))
    }

    func testJumpByScopeDistinguishesQuestionAndLineInMixedAnswer() {
        let plan = makePlan(raw: """
        TYPE: MIXED
        Q1: B
        Q2: C
        L1: Dòng một.
        L2: Dòng hai.
        """)
        var machine = ReadingMachine()
        _ = machine.start(plan: plan)

        _ = machine.jump(toNumber: 1, scope: .line)
        XCTAssertEqual(machine.currentSegment?.kind, .line(1))

        _ = machine.jump(toNumber: 2, scope: .question)
        XCTAssertEqual(machine.currentSegment?.kind, .mcq(2))
    }

    func testLiveRateChangeRestartsCurrentPieceAndStopPreservesPlan() {
        let plan = makePlan(raw: "TYPE: MCQ\nQ1: A\nQ2: B")
        var machine = ReadingMachine()
        _ = machine.start(plan: plan)

        let speedEffects = machine.setRateMultiplier(1.25)
        XCTAssertTrue(speedEffects.contains(.stopSpeech))
        XCTAssertNotNil(firstSpoken(in: speedEffects))

        let stopEffects = machine.stop()
        XCTAssertEqual(machine.state, .idle)
        XCTAssertNotNil(machine.plan, "stop preserves plan for repeat/replay")
        XCTAssertTrue(stopEffects.contains(.didFinish))
    }

    func testStreamingAppendResumesWaitingMachine() {
        let assembler = ReplyAssembler(languageCode: "vi")
        let empty = assembler.emptyPlan(turnID: UUID(), answerType: .mcq)
        var machine = ReadingMachine()
        _ = machine.start(plan: empty)
        XCTAssertEqual(machine.state, .reading)

        let segs = assembler.segments(for: [AnswerSection(.question(1), "A")])
        let effects = machine.append(segs, answerType: .mcq)
        XCTAssertNotNil(firstSpoken(in: effects))

        _ = machine.utteranceFinished()
        let done = machine.finishAppending()
        XCTAssertEqual(machine.state, .finished)
        XCTAssertTrue(done.contains(.didFinish))
    }

    func testPauseResumeCycleAndLiveRateChangeReSpeaksCurrentPiece() {
        let plan = makePlan(raw: "TYPE: MCQ\nQ1: A\nQ2: B")
        var machine = ReadingMachine()
        _ = machine.start(plan: plan)

        let pauseEffects = machine.pause()
        XCTAssertEqual(machine.state, .paused)
        XCTAssertTrue(pauseEffects.contains(.pauseSpeech))

        let resumeEffects = machine.resume()
        XCTAssertEqual(machine.state, .reading)
        XCTAssertTrue(resumeEffects.contains(.resumeSpeech))

        let rateEffects = machine.setRateMultiplier(1.25)
        XCTAssertEqual(machine.liveRateMultiplier, 1.25)
        XCTAssertTrue(rateEffects.contains(.stopSpeech))
        let resaid = firstSpoken(in: rateEffects)
        XCTAssertEqual(resaid?.rate ?? 0, 0.5 * 1.25, accuracy: 0.001)
    }

    func testNavigationPreviousClampsAtIndexZeroAndStopKeepsPlan() {
        let plan = makePlan(raw: "TYPE: MCQ\nQ1: A\nQ2: B\nQ3: C")
        var machine = ReadingMachine()
        _ = machine.start(plan: plan)

        // Previous at index 0 stays clamped at 0.
        _ = machine.previous()
        XCTAssertEqual(machine.currentSegmentIndex, 0)

        _ = machine.next()
        XCTAssertEqual(machine.currentSegmentIndex, 1)

        _ = machine.jump(toNumber: 3)
        XCTAssertEqual(machine.currentSegmentIndex, 2)

        _ = machine.repeatCurrent()
        XCTAssertEqual(machine.currentSegmentIndex, 2)

        let stopEffects = machine.stop()
        XCTAssertEqual(machine.state, .idle)
        XCTAssertNotNil(machine.plan, "stop() must preserve plan for later 'đọc lại'")
        XCTAssertTrue(stopEffects.contains(.stopSpeech))

        _ = machine.restartFromBeginning()
        XCTAssertEqual(machine.state, .reading)
        XCTAssertEqual(machine.currentSegmentIndex, 0)
    }

    func testReadLineNumbersConfigAppliesDynamicallyOnReplay() {
        // Assembled WITH "Dòng 1." baked in, then replayed with readLineNumbers = false.
        let planWithNumbers = makePlan(raw: "TYPE: ESSAY\nL1: Ta có $x = 2$.")
        var config = ReadingConfig.default
        config.readLineNumbers = false
        var machine = ReadingMachine(config: config)
        let withoutNum = spokenUtterances(in: machine.start(plan: planWithNumbers))
        XCTAssertFalse(withoutNum.first?.text.hasPrefix("Dòng 1") ?? true)

        // Now toggle readLineNumbers = true on a plan assembled WITHOUT line numbers.
        let parsed = AnswerFormat.parse("TYPE: ESSAY\nL1: Ta có $x = 2$.")
        let planWithoutNumbers = ReplyAssembler(languageCode: "vi", readLineNumbers: false).plan(turnID: UUID(), parsed: parsed)
        config.readLineNumbers = true
        machine.updateConfig(config)
        let withNum = spokenUtterances(in: machine.start(plan: planWithoutNumbers))
        XCTAssertTrue(withNum.first?.text.hasPrefix("Dòng 1") ?? false)
    }

    func testSlowRatePresetIncludesHalfSpeed() {
        XCTAssertEqual(ReadingMachine.ratePresets.first, 0.5)
        let plan = makePlan(raw: "TYPE: ESSAY\nL1: Xin chào.")
        var machine = ReadingMachine()
        _ = machine.start(plan: plan)
        _ = machine.stepRate(faster: false)
        XCTAssertEqual(machine.liveRateMultiplier, 0.75)
        _ = machine.stepRate(faster: false)
        XCTAssertEqual(machine.liveRateMultiplier, 0.5)
    }
}

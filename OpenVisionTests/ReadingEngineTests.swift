// OpenVision - ReadingEngineTests.swift
// Pure Foundation unit tests for `ReadingMachine` (PLAN.md §4.4, T5.2).

import XCTest
@testable import OpenVision

final class ReadingEngineTests: XCTestCase {

    private func makePlan(raw: String, lang: String = "vi", readLineNumbers: Bool = true) -> ReadingPlan {
        let parsed = AnswerFormat.parse(raw)
        return ReplyAssembler(languageCode: lang, readLineNumbers: readLineNumbers).plan(turnID: UUID(), parsed: parsed)
    }

    private func firstSpoken(in effects: [ReadingEffect]) -> ScheduledUtterance? {
        for effect in effects {
            if case .speak(let u) = effect { return u }
        }
        return nil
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
}

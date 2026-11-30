// OpenVision - ReadingCommandTests.swift
// Pure Foundation tests for bilingual voice reading commands (PLAN.md §4.4, T5.3).

import XCTest
@testable import OpenVision

final class ReadingCommandTests: XCTestCase {

    func testVietnameseAndEnglishPlaybackCommandsParseCorrectly() {
        XCTAssertEqual(ReadingCommand.parse("tạm dừng"), .pause)
        XCTAssertEqual(ReadingCommand.parse("pause"), .pause)
        XCTAssertEqual(ReadingCommand.parse("tiếp"), .resume)
        XCTAssertEqual(ReadingCommand.parse("tiếp tục"), .resume)
        XCTAssertEqual(ReadingCommand.parse("continue"), .resume)
        XCTAssertEqual(ReadingCommand.parse("dòng tiếp"), .next)
        XCTAssertEqual(ReadingCommand.parse("câu trước"), .previous)
        XCTAssertEqual(ReadingCommand.parse("đọc lại"), .repeatCurrent)
        XCTAssertEqual(ReadingCommand.parse("đọc lại từ đầu"), .restart)
        XCTAssertEqual(ReadingCommand.parse("chậm lại"), .slower)
        XCTAssertEqual(ReadingCommand.parse("nhanh lên"), .faster)
        XCTAssertEqual(ReadingCommand.parse("dừng lại"), .stop)
        XCTAssertEqual(ReadingCommand.parse("stop"), .stop)
    }

    func testJumpTargetsParseDigitsAndVietnameseNumberWords() {
        XCTAssertEqual(ReadingCommand.parse("đọc lại câu 3"), .jump(3, scope: .question))
        XCTAssertEqual(ReadingCommand.parse("dòng 5"), .jump(5, scope: .line))
        XCTAssertEqual(ReadingCommand.parse("câu mười hai"), .jump(12, scope: .question))
        XCTAssertEqual(ReadingCommand.parse("câu hai mươi mốt"), .jump(21, scope: .question))
        XCTAssertEqual(ReadingCommand.parse("line 4"), .jump(4, scope: .line))
        XCTAssertEqual(ReadingCommand.parse("bài 2"), .jump(2, scope: .problem))
    }

    func testGenuineQuestionsAreNeverMisclassifiedAsPlaybackCommands() {
        for q in [
            "tại sao câu 3 chọn C?",
            "giải chi tiết câu 2",
            "giải tiếp đi",
            "còn câu 4 thì sao",
            "why is question 3 C?",
            "explain line 2 please",
            "solve the next equation on the paper"
        ] {
            XCTAssertNil(ReadingCommand.parse(q), "question should flow to Gemini: \(q)")
        }
    }
}

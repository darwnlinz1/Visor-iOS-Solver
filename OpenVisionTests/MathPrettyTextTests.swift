// OpenVision - MathPrettyTextTests.swift
// Pure Foundation tests for native Unicode math rendering (PLAN.md §4.5, T6.1).

import XCTest
@testable import OpenVision

final class MathPrettyTextTests: XCTestCase {

    func testInlineLatexConvertsToReadableUnicode() {
        XCTAssertEqual(MathPrettyText.format(#"Ta có $x^2 - 5x + 6 = 0$."#), "Ta có x² - 5x + 6 = 0.")
        XCTAssertEqual(MathPrettyText.format(#"$\frac{3}{4}$"#), "3/4")
        XCTAssertEqual(MathPrettyText.format(#"$\frac{x+1}{x-1}$"#), "(x+1)/(x-1)")
        XCTAssertEqual(MathPrettyText.format(#"$\sqrt{x^2 + 1}$"#), "√(x² + 1)")
        XCTAssertEqual(MathPrettyText.format(#"$\sqrt[3]{8} = 2$"#), "∛8 = 2")
        XCTAssertEqual(MathPrettyText.format(#"$\Delta = b^2 - 4ac$"#), "Δ = b² - 4ac")
        XCTAssertEqual(MathPrettyText.format(#"$x \in \mathbb{R}, x \le 2$"#), "x ∈ ℝ, x ≤ 2")
        XCTAssertEqual(MathPrettyText.format(#"$\overrightarrow{AB} \perp \overrightarrow{CD}$"#), "→AB ⊥ →CD")
        XCTAssertEqual(MathPrettyText.format(#"$d_1 \nparallel d_2$"#), "d₁ ∦ d₂")
    }

    func testFormattedOutputNeverLeaksDollarOrBackslash() {
        let sample = #"$\int_0^1 \frac{\sin x}{x}\,dx \approx 0.946$ và $30^\circ$"#
        let rendered = MathPrettyText.format(sample)
        XCTAssertFalse(rendered.contains("$"), rendered)
        XCTAssertFalse(rendered.contains("\\"), rendered)
        XCTAssertTrue(rendered.contains("∫"), rendered)
        XCTAssertTrue(rendered.contains("30°"), rendered)
    }
}

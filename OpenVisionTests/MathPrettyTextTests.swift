// OpenVision - MathPrettyTextTests.swift
// Pure Foundation tests for native Unicode math rendering (PLAN.md §4.5, T6.1, v4.0).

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

    func testV4SetBracesWordBoundariesOverlineAndArraySpecs() {
        // Set braces `\{ \}` are preserved while LaTeX grouping braces are stripped!
        XCTAssertEqual(MathPrettyText.format(#"$S = \{\frac{1}{2}; 2\}$"#), "S = {1/2; 2}")
        XCTAssertEqual(MathPrettyText.format(#"$D = \mathbb{R} \setminus \{0\}$"#), "D = ℝ ∖ {0}")

        // Word-boundary stripping never breaks `\leftrightarrow`, `\bigtriangleup`, `\bigcap`!
        XCTAssertEqual(MathPrettyText.format(#"$A \leftrightarrow B$"#), "A ↔ B")
        XCTAssertEqual(MathPrettyText.format(#"$\bigtriangleup ABC$"#), "△ ABC")
        XCTAssertEqual(MathPrettyText.format(#"$\bigcap A_i$"#), "⋂ Aᵢ")

        // `\overline{z}` renders Unicode combining overline (`z̄`)
        XCTAssertEqual(MathPrettyText.format(#"$\overline{z}$"#), "z\u{0304}")
        XCTAssertEqual(MathPrettyText.format(#"$\bar{X}$"#), "X\u{0304}")

        // `\begin{array}{l}` / `{cc}` strips column spec cleanly
        let arrayRendered = MathPrettyText.format(#"$\left\{\begin{array}{l} x=1 \\ y=2 \end{array}\right.$"#)
        XCTAssertEqual(arrayRendered, "{ x=1 ; y=2")
        XCTAssertFalse(arrayRendered.contains("l "), arrayRendered)

        // University & negation compounds
        XCTAssertEqual(MathPrettyText.format(#"$x \not\in A$"#), "x ∉ A")
        XCTAssertEqual(MathPrettyText.format(#"$\|x\|_2$"#), "‖x‖₂")
        XCTAssertEqual(MathPrettyText.format(#"$A^T$"#), "Aᵀ")
    }
}

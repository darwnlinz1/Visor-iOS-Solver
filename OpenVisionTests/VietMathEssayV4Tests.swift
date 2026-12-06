// OpenVision - VietMathEssayV4Tests.swift
// Pure Foundation Golden Suite (M-01..M-15) for Wave 1+2 ClearSpeak-VN v2.5 (THPT & University),
// EssayWireV3Parser, EssayProofIR/VariationTableIR/rehydratedContext, AnswerFormat multiline &
// anti-English-lock, ReadingMachine True Bookmark Pause/Resume & offline AST Zoom.
// Compiled and run on Linux by `scripts/swift-local/run.sh` and on iOS CI.

import XCTest
@testable import OpenVision

final class VietMathEssayV4Tests: XCTestCase {

    // MARK: - Helpers

    private func spoken(_ text: String, style: MathReadingStyle = .default, vietnamese: Bool = true) -> String {
        VietMathSpeech.spokenText(VietMathSpeech.render(text, vietnamese: vietnamese, style: style))
    }

    private func withPauses(_ text: String, style: MathReadingStyle = .default, vietnamese: Bool = true) -> String {
        VietMathSpeech.render(text, vietnamese: vietnamese, style: style).map { piece -> String in
            switch piece {
            case .words(let s, _): return s
            case .pause(let ms): return "|\(ms)|"
            }
        }.joined(separator: " ")
    }

    private func spokenUtterances(in effects: [ReadingEffect]) -> [ScheduledUtterance] {
        effects.compactMap {
            if case .speak(let u) = $0 { return u }
            return nil
        }
    }

    // MARK: - M-01: ClearSpeak-VN v2.5 Natural Classroom Scope Disambiguation (No Robotic "hết phân số")

    func testM01NaturalClassroomFractionsRootsPowersNeverCollide() {
        let frac1 = spoken(#"$\frac{1}{x+1} + 2$"#)
        let frac2 = spoken(#"$\frac{1}{x} + 1$"#)
        XCTAssertNotEqual(frac1, frac2, "Scope collision between 1/(x+1) and (1/x)+1 must be impossible")
        XCTAssertEqual(frac1, "1 trên tổng ích cộng 1, rồi cộng 2")
        XCTAssertFalse(frac1.contains("hết phân số"), "Default natural mode must avoid robotic delimiters")

        let polyFrac = spoken(#"$\frac{x^2+1}{x-1}$"#)
        XCTAssertEqual(polyFrac, "ích bình cộng 1, tất cả trên ích trừ 1")
        XCTAssertFalse(polyFrac.contains("hết phân số"))

        let rootSub = spoken(#"$\sqrt{x^2+1} - x$"#)
        XCTAssertEqual(rootSub, "căn của ích bình cộng 1, ngoài căn trừ ích")
        XCTAssertFalse(rootSub.contains("hết căn"))

        let powerSub = spoken(#"$2^{n+1} - 1$"#)
        XCTAssertEqual(powerSub, "2 mũ tổng nờ cộng 1, rồi trừ 1")
    }

    // MARK: - M-02: All 11 Semantic Corruption Fixes

    func testM02AllElevenSemanticBugFixes() {
        // 1. \not lookahead (never drop negation and invert truth value!)
        XCTAssertEqual(spoken(#"$x \not\in A$"#), "ích không thuộc a")
        XCTAssertEqual(spoken(#"$d_1 \not\parallel d_2$"#), "đê một không song song với đê hai")
        XCTAssertEqual(spoken(#"$a \not= b$"#), "a khác bê")
        XCTAssertEqual(spoken(#"$A \not\subset B$"#), "a không là tập con của bê")

        // 2. \overline preserved (conjugate, complement, sample mean)
        XCTAssertEqual(spoken(#"$z + \overline{z} = 4$"#), "dét cộng dét ngang bằng 4")
        XCTAssertEqual(spoken(#"$P(\overline{A}) = 1 - P(A)$"#), "xác suất biến cố đối của a bằng 1 trừ xác suất của a")
        XCTAssertEqual(spoken(#"$\bar{X}$"#), "ích ngang")

        // 3. Norm \|...\| (never lexed as \parallel!)
        let normU = spoken(#"$\|\vec{u}\| = 5$"#)
        XCTAssertFalse(normU.contains("song song"), "Norm must never read as parallel: \(normU)")
        XCTAssertEqual(normU, "chuẩn của véc-tơ u bằng 5")
        XCTAssertEqual(spoken(#"$\|x\|_2$"#), "chuẩn hai của ích")
        XCTAssertEqual(spoken(#"$\|x\|_\infty$"#), "chuẩn vô cùng của ích")

        // 4. Cross product [\vec{u}, \vec{v}] (never read as "đoạn")
        let cross = spoken(#"$[\vec{u}, \vec{v}]$"#)
        XCTAssertFalse(cross.contains("đoạn"))
        XCTAssertEqual(cross, "tích có hướng của hai véc-tơ u và vê")

        // 5. Multi-letter 3D planes (never read `:` as "chia"!)
        let oxy = spoken(#"$(Oxy): z = 0$"#)
        XCTAssertFalse(oxy.contains("chia"))
        XCTAssertEqual(oxy, "mặt phẳng o ích i có phương trình dét bằng 0")
        XCTAssertEqual(spoken(#"$(Oxz): y = 0$"#), "mặt phẳng o ích dét có phương trình i bằng 0")
        XCTAssertEqual(spoken(#"$(ABC): x + y + z - 1 = 0$"#), "mặt phẳng a bê xê có phương trình ích cộng i cộng dét trừ 1 bằng 0")

        // 6. Distance notation d(A; (P)), d(M; d) (never read as "khoảng"!)
        let distPlane = spoken(#"$d(A; (P))$"#)
        XCTAssertFalse(distPlane.contains("khoảng từ"))
        XCTAssertEqual(distPlane, "khoảng cách từ a đến mặt phẳng pê")
        XCTAssertEqual(spoken(#"$d(M; d)$"#), "khoảng cách từ mờ đến đê")

        // 7. Primed & subscripted 3D points
        XCTAssertEqual(spoken(#"$A'(1; 2; 3)$"#), "a phẩy tọa độ 1; 2; 3")
        XCTAssertEqual(spoken(#"$A_1(1; 2)$"#), "a một tọa độ 1; 2")
        XCTAssertEqual(spoken(#"$M = (1; 2)$"#), "mờ có tọa độ 1, 2")

        // 8. Conditional probability P(A | B) (never read as "giá trị tuyệt đối"!)
        let condP = spoken(#"$P(A | B)$"#)
        XCTAssertFalse(condP.contains("tuyệt đối"))
        XCTAssertEqual(condP, "xác suất của a với điều kiện bê")
        XCTAssertEqual(spoken(#"$P(A \mid B)$"#), "xác suất của a với điều kiện bê")

        // 9. \hat unit vectors vs estimators vs \widehat angle
        XCTAssertEqual(spoken(#"$\hat{i}$"#), "véc-tơ đơn vị i")
        XCTAssertEqual(spoken(#"$\hat{j}$"#), "véc-tơ đơn vị gi")
        XCTAssertEqual(spoken(#"$\hat{k}$"#), "véc-tơ đơn vị ca")
        XCTAssertEqual(spoken(#"$\hat{\beta}$"#), "bê-ta mũ")
        XCTAssertEqual(spoken(#"$\widehat{ABC}$"#), "góc a bê xê")

        // 10. \cancel and \underbrace
        XCTAssertEqual(spoken(#"$\cancel{x}$"#), "triệt tiêu ích")
        XCTAssertTrue(spoken(#"$\underbrace{a+b}_{=0}$"#).contains("chú thích"))

        // 11. Additional operators: \Leftarrow, \mapsto, \lfloor/\rfloor, \lceil/\rceil, \langle/\rangle, \xrightarrow, \stackrel
        XCTAssertTrue(spoken(#"$a \Leftarrow b$"#).contains("được suy ra từ"))
        XCTAssertEqual(spoken(#"$f: x \mapsto x^2$"#), "ép: ích biến thành ích bình")
        XCTAssertEqual(spoken(#"$\lfloor x \rfloor$"#), "phần nguyên của ích")
        XCTAssertEqual(spoken(#"$\lceil x \rceil$"#), "làm tròn lên của ích")
        XCTAssertEqual(spoken(#"$\langle u, v \rangle$"#), "tích vô hướng của u và vê")
        XCTAssertTrue(spoken(#"$A \xrightarrow{f} B$"#).contains("suy ra theo ép thành bê"))
        XCTAssertTrue(spoken(#"$\stackrel{\text{def}}{=}$"#).contains("theo"))
    }

    // MARK: - M-03: Integral, Evaluation Bar & Limit Edge Bugs

    func testM03IntegralEvalAndLimitEdgeFixes() {
        // \int_0^1 \frac{dx}{x+1} + 2 must NOT swallow `+ 2` into the integral!
        let parsedInt = MathParser.parse(#"\int_0^1 \frac{dx}{x+1} + 2"#)
        if case .binary(.plus, .integral, .number("2")) = parsedInt {
            // Expected structure
        } else {
            XCTFail("Expected `+ 2` outside integral, got: \(parsedInt)")
        }
        let spokenInt = spoken(#"$\int_0^1 \frac{dx}{x+1} + 2$"#)
        XCTAssertTrue(spokenInt.contains("đê ích, rồi cộng 2"), spokenInt)

        // Evaluation bar inside absolute value: \left| \left. F(x) \right|_0^1 \right|
        let parsedEval = MathParser.parse(#"\left| \left. F(x) \right|_0^1 \right|"#)
        if case .abs(.evaluation(_, .number("0")?, .number("1")?)) = parsedEval {
            // Expected structure
        } else {
            XCTFail("Expected evaluation inside abs, got: \(parsedEval)")
        }

        // Additive unparenthesized limit: \lim_{x \to +\infty} \sqrt{x^2+x} - x
        let parsedLim = MathParser.parse(#"\lim_{x \to +\infty} \sqrt{x^2+x} - x"#)
        if case .limit(.identifier("x")?, _, .binary(.minus, _, .identifier("x"))?) = parsedLim {
            // Expected structure
        } else {
            XCTFail("Expected `- x` inside limit body, got: \(parsedLim)")
        }

        // Bare limit has no dangling "của"
        XCTAssertEqual(spoken(#"$\lim_{x \to 0}$"#), "giới hạn khi ích tiến tới 0")
    }

    // MARK: - M-04: THPT Geometry Areas & Volumes

    func testM04THPTGeometryAreaAndVolume() {
        XCTAssertEqual(spoken(#"$S_{ABC}$"#), "diện tích tam giác a bê xê")
        XCTAssertEqual(spoken(#"$V_{S.ABC}$"#), "thể tích khối chóp ét a bê xê")
    }

    // MARK: - M-05: Complex Numbers, Sets & Decimal Leading Zeros

    func testM05ComplexDisambiguationSetsAndLeadingZeroDecimals() {
        let complex = spoken(#"$z = x + yi$"#)
        XCTAssertEqual(complex, "dét bằng ích cộng i dài nhân i ngắn")

        let complexDomain = MathReadingStyle(domain: .complex)
        XCTAssertEqual(spoken(#"$z = 3 + 4i$"#, style: complexDomain), "dét bằng 3 cộng 4 i ngắn")

        XCTAssertEqual(spoken(#"$\mathbb{R} \setminus \{1\}$"#), "e-rờ hiệu đi phần tử 1")
        XCTAssertEqual(spoken(#"$2,05$"#), "2 phẩy không năm")
        XCTAssertEqual(spoken("Kết quả là 2,05."), "Kết quả là 2 phẩy không năm.")
    }

    // MARK: - M-06: Aligned Systems & Equation Tags

    func testM06AlignedCasesSystemAndEquationTags() {
        let aligned = spoken(#"$\begin{cases} x &= 1 + 2t \\ y &= -1 + t \end{cases}$"#)
        XCTAssertTrue(aligned.hasPrefix("hệ phương trình:"), aligned)
        XCTAssertFalse(aligned.contains("trường hợp"), aligned)
        XCTAssertFalse(aligned.contains("nếu"), aligned)

        let explicitAligned = spoken(#"$\begin{cases} x &= 1 + 2t \\ y &= -1 + t \end{cases}$"#,
                                     style: MathReadingStyle(verbosity: .explicit))
        XCTAssertTrue(explicitAligned.contains("hệ gồm 2 phương trình"), explicitAligned)
        XCTAssertFalse(explicitAligned.contains("trường hợp"), explicitAligned)

        let tagged = spoken(#"$\begin{cases} x + y = 3 & (1) \\ x - y = 1 & (2) \end{cases}$"#)
        XCTAssertTrue(tagged.contains("phương trình 1"), tagged)
        XCTAssertTrue(tagged.contains("phương trình 2"), tagged)
        XCTAssertFalse(tagged.contains("3 1"), tagged)
    }

    // MARK: - M-07: University Multivariable Calculus & Vector Operators

    func testM07UniversityCalculusAndVectorOperators() {
        let partialRes = MathParser.parseWithDiagnostics(#"\frac{\partial f}{\partial x}"#)
        XCTAssertEqual(partialRes.warnings, [], "Valid partial derivative should have 0 warnings")
        XCTAssertEqual(spoken(#"$\frac{\partial f}{\partial x}$"#), "đạo hàm riêng của ép theo ích")
        XCTAssertEqual(spoken(#"$\frac{\partial^2 z}{\partial x \partial y}$"#), "đạo hàm riêng cấp hai của dét theo ích và i")
        XCTAssertEqual(spoken(#"$\frac{dy}{dx}$"#), "đạo hàm của i theo ích")
        XCTAssertEqual(spoken(#"$\frac{d^2y}{dx^2}$"#), "đạo hàm cấp hai của i theo ích")
        XCTAssertEqual(spoken(#"$f^{(n)}(x)$"#), "đạo hàm cấp nờ của ép tại ích")
        XCTAssertEqual(spoken(#"$\nabla f$"#), "gra-đi-en của ép")
        XCTAssertEqual(spoken(#"$\operatorname{div} F$"#), "đi-véc-găng của ép")
        XCTAssertEqual(spoken(#"$\operatorname{rot} F$"#), "rô-ta của ép")
        XCTAssertEqual(spoken(#"$\operatorname{grad} f$"#), "gra-đi-en của ép")
        XCTAssertTrue(spoken(#"$\iint_D f(x, y)\,dx\,dy$"#).hasPrefix("tích phân kép trên miền đê của"))
        XCTAssertEqual(spoken(#"$\oint_L$"#), "tích phân đường kín trên lờ")
    }

    // MARK: - M-08: University Linear Algebra

    func testM08UniversityLinearAlgebra() {
        let linAlg = MathReadingStyle(mathLevel: .university, domain: .linearAlgebra)
        XCTAssertEqual(spoken(#"$A^T$"#, style: linAlg), "a chuyển vị")
        XCTAssertEqual(spoken(#"$A^{-1}$"#, style: linAlg), "ma trận nghịch đảo của a")
        XCTAssertEqual(spoken(#"$f^{-1}$"#), "hàm ngược của ép")
        XCTAssertEqual(spoken(#"$|A|$"#, style: linAlg), "định thức của a")
        XCTAssertEqual(spoken(#"$|A|$"#, style: MathReadingStyle(semanticHints: ["|A|": "det"])), "định thức của a")
        XCTAssertEqual(spoken(#"$\text{rank}(A)$"#), "hạng của a")
        XCTAssertEqual(spoken(#"$\text{tr}(A)$"#), "vết của a")
        XCTAssertEqual(spoken(#"$\ker(f)$"#), "hạt nhân của ép")
        XCTAssertEqual(spoken(#"$\text{Im}(f)$"#), "ảnh của ép")
        XCTAssertEqual(spoken(#"$\text{span}(u, v)$"#), "không gian sinh bởi u, vê")
        XCTAssertEqual(spoken(#"$\dim(V)$"#), "số chiều của vê")
        XCTAssertEqual(spoken(#"$\mathbb{R}^n$"#), "không gian e-rờ mũ nờ")
    }

    // MARK: - M-09: University Probability & Statistics

    func testM09UniversityProbabilityAndStatistics() {
        let prob = MathReadingStyle(mathLevel: .university, domain: .probability)
        XCTAssertEqual(spoken(#"$E(X)$"#, style: prob), "kỳ vọng của ích lớn")
        XCTAssertEqual(spoken(#"$\mathbb{E}[X]$"#), "kỳ vọng của ích lớn")
        XCTAssertEqual(spoken(#"$\text{Var}(X)$"#), "phương sai của ích lớn")
        XCTAssertEqual(spoken(#"$\text{Cov}(X, Y)$"#), "hiệp phương sai của ích lớn, i lớn")
        XCTAssertEqual(
            spoken(#"$X \sim N(\mu, \sigma^2)$"#),
            "ích lớn tuân theo phân phối chuẩn với kỳ vọng muy, phương sai xích-ma bình"
        )
        XCTAssertEqual(
            spoken(#"$X \sim B(n, p)$"#),
            "ích lớn tuân theo phân phối nhị thức với tham số nờ và pê"
        )
        XCTAssertEqual(
            spoken(#"$X \sim P(\lambda)$"#),
            "ích lớn tuân theo phân phối poa-xông với tham số lam-đa"
        )
    }

    // MARK: - M-10: Vietnamized Dictionary, 350ms Breath Pauses & Phrase-Safe Splitting

    func testM10VietnamizedDictionaryBreathPausesAndPhraseSafeSplitting() {
        XCTAssertEqual(PronunciationDictionary.functions["max"], "giá trị lớn nhất")
        XCTAssertEqual(PronunciationDictionary.functions["min"], "giá trị nhỏ nhất")
        XCTAssertEqual(PronunciationDictionary.functions["sec"], "xéc")
        XCTAssertEqual(PronunciationDictionary.functions["csc"], "cô-xéc")
        XCTAssertEqual(PronunciationDictionary.greek["psi"], "pờ-xi")
        XCTAssertEqual(PronunciationDictionary.units["mol"], "mon")

        // 350ms breath pauses around ⇔ / ⇒
        let chain = withPauses(#"$x^2 = 1 \Leftrightarrow x = 1 \lor x = -1$"#)
        XCTAssertTrue(chain.contains("|350| tương đương"), chain)
        let imp = withPauses(#"$x > 0 \Rightarrow x + 1 > 1$"#)
        XCTAssertTrue(imp.contains("|350| suy ra"), imp)

        // Phrase-safe splitting never chops "nhỏ hơn hoặc bằng" mid-phrase
        let padding = String(repeating: "ích cộng ", count: 21) // ~189 chars
        let longText = padding + "nhỏ hơn hoặc bằng 100 và lớn hơn hoặc bằng 0"
        let parts = VietMathSpeech.splitLong(longText)
        XCTAssertGreaterThanOrEqual(parts.count, 2)
        for part in parts {
            XCTAssertLessThanOrEqual(part.count, VietMathSpeech.maxPieceLength)
            XCTAssertFalse(part.hasSuffix("nhỏ hơn"), "Must not chop 'nhỏ hơn | hoặc bằng': \(parts)")
            XCTAssertFalse(part.hasPrefix("hoặc bằng"), "Must not chop 'nhỏ hơn | hoặc bằng': \(parts)")
        }
    }

    // MARK: - M-11: EssayWireV3 Streaming, Pipe/Backslash Immunity, Multiline, VariationTable & Rehydration

    func testM11EssayWireV3ParserStreamingPipeImmunityAndRehydration() {
        let wire = #"""
        @META|v=3|type=ESSAY|lang=vi|level=thpt|domain=calculus|p=1|label=Bài 1
        @OCR|conf=0.96|crossed=0|warn=none|latex=\int_0^1 |x^2-x|\,dx
        @COND|text=$x \in \mathbb{R}$
        @VARS|map=i => imaginary_unit ;; y => coordinate_y
        @GIVEN|text=Tính tích phân chứa trị tuyệt đối và xác suất $P(A|B)$ với $\|\vec{u}\|$.
        @GOAL|text=Xét dấu $x^2-x$ trên $[0;1]$, phá trị tuyệt đối rồi lấy nguyên hàm.
        @STEP|n=1|parent=0|kind=standard|deps=none|text=Xét dấu và lập hệ
        @LINE|id=1.1|em=normal|pause=350|text=Hệ $\begin{cases}
        x + y = 3 \\
        x - y = 1
        \end{cases}$ và $\frac{\tan\beta}{\rho}$.
        @LINE|id=1.2|em=keyResult|pause=450|text=Suy ra $|x^2 - x| = x - x^2$ với $|A| = 2$.
        @HINTS|id=1.2|map=|x^2-x| => abs ;; |A| => det
        @SAY|id=1.2|text=Suy ra giá trị tuyệt đối của ích bình trừ ích bằng ích trừ ích bình.
        @TABLE|kind=variation|x=-inf;0;1;+inf|latex=$y = x^2 - x$
        @TROW|sign=+|mono=đồng biến|range=(1;+\infty)|from=0|to=+\infty
        @TROW|sign=undef|mono=không xác định|range=x=1|from=||to=
        @TEXTR|kind=cực tiểu|x=1/2|y=-1/4
        @TASYM|text=Không có tiệm cận.
        @VERIFY|method=sympy_sandbox|passed=true|text=integrate(abs(x**2-x),(x,0,1))==Rational(1,6)
        @BOXED|latex=$I = \frac{1}{6}$
        @FINAL|text=Vậy giá trị tích phân là $I = \frac{1}{6}$.
        """#

        XCTAssertTrue(EssayWireV3Parser.isEssayWireV3(wire))
        let ir = EssayWireV3Parser.parse(wire)
        XCTAssertEqual(ir.version, 3)
        XCTAssertEqual(ir.languageCode, "vi")
        XCTAssertEqual(ir.mathLevel, .thpt)
        XCTAssertEqual(ir.domain, .calculus)
        XCTAssertEqual(ir.ocrLatex, #"\int_0^1 |x^2-x|\,dx"#)
        XCTAssertEqual(ir.variableRoles["i"], "imaginary_unit")
        XCTAssertEqual(ir.steps.count, 1)
        XCTAssertEqual(ir.steps[0].lines.count, 2)

        // Multiline \begin{cases} joined verbatim without backslash corruption!
        let line1 = ir.steps[0].lines[0]
        XCTAssertTrue(line1.text.contains(#"\begin{cases}"#), line1.text)
        XCTAssertTrue(line1.text.contains(#"\end{cases}"#), line1.text)
        XCTAssertTrue(line1.text.contains(#"\frac{\tan\beta}{\rho}"#), line1.text)

        // Pipe-safe payload + @HINTS + @SAY
        let line2 = ir.steps[0].lines[1]
        XCTAssertTrue(line2.text.contains("|x^2 - x|"), line2.text)
        XCTAssertEqual(line2.hints["|A|"], "det")
        XCTAssertEqual(line2.sayOverride, "Suy ra giá trị tuyệt đối của ích bình trừ ích bằng ích trừ ích bình.")

        // VariationTableIR + sign=undef 3-pass narration
        XCTAssertEqual(ir.tables.count, 1)
        XCTAssertEqual(ir.tables[0].rows.count, 2)
        XCTAssertEqual(ir.tables[0].rows[1].sign, "undef")
        let narration = ir.tables[0].narrate(vietnamese: true)
        XCTAssertEqual(narration.count, 3)
        XCTAssertTrue(narration[1].contains("không xác định"))
        XCTAssertTrue(narration[2].contains("cực tiểu"))

        // Rehydrated context for Multi-Key 429 survival <= 2400 bytes UTF-8
        let rehydrated = ir.rehydratedContext(upToLineID: "1.1")
        XCTAssertLessThanOrEqual(rehydrated.utf8.count, 2400)
        XCTAssertTrue(rehydrated.contains("@OCR|"))
        XCTAssertTrue(rehydrated.contains("id=1.1"))
        XCTAssertFalse(rehydrated.contains("id=1.2"))
        XCTAssertTrue(rehydrated.contains("CONTINUE_ESSAYWIREV3_STRICTLY_AFTER: 1.1"))

        // Streaming partial parse holds back incomplete tail record
        let partial = EssayWireV3Parser.partialParse(in: "@META|v=3|type=ESSAY|lang=vi\n@STEP|n=1|text=Bước một\n@LINE|id=1.1|text=Đang gõ")
        XCTAssertEqual(partial.steps.count, 1)
        XCTAssertEqual(partial.steps[0].lines.count, 0, "Incomplete @LINE must be held back while streaming")

        // Compiles cleanly to ReadingPlan with @SAY and variation table segments
        let plan = ir.compileReadingPlan()
        XCTAssertEqual(plan.languageCode, "vi")
        XCTAssertTrue(plan.segments.contains { $0.role == .variationTable })
        XCTAssertTrue(plan.segments.contains { $0.sayOverride != nil })

        // Graceful fallback to legacy v2.1 AnswerFormat
        let legacy = "TYPE: MCQ\nQ1: A\nQ2: C"
        XCTAssertFalse(EssayWireV3Parser.isEssayWireV3(legacy))
        let legacyPlan = EssayWireV3Parser.parseToReadingPlan(legacy)
        XCTAssertEqual(legacyPlan.answerType, .mcq)
        XCTAssertEqual(legacyPlan.segments.count, 2)
    }

    // MARK: - M-12: AnswerFormat Multiline \begin{cases} & Markdown Variation Table Preservation

    func testM12AnswerFormatMultilineCasesAndVariationTableSigns() {
        let multiline = #"""
        TYPE: ESSAY
        L1: Giải hệ $\begin{cases}
        x + y = 3 \\
        x - y = 1
        \end{cases}$.
        L2: Suy ra $x = 2, y = 1$.
        FINAL: Vậy $(x; y) = (2; 1)$.
        """#
        let parsed = AnswerFormat.parse(multiline)
        XCTAssertEqual(parsed.type, .essay)
        XCTAssertEqual(parsed.sections.count, 3)
        XCTAssertTrue(parsed.sections[0].text.contains(#"\begin{cases}"#))
        XCTAssertTrue(parsed.sections[0].text.contains(#"\end{cases}"#))

        // Streaming prefix check on multiline environment
        let mid = "TYPE: ESSAY\nL1: Giải hệ $\\begin{cases}\nx + y = 3 \\\\\n"
        XCTAssertEqual(AnswerFormat.completedSections(in: mid), [], "Unclosed multiline cases must wait until \\end{cases}")

        // Markdown variation table keeps +, -, ||, ↗, ↘ cells!
        let table = """
        | $x$ | $-\\infty$ | 0 | 1 | $+\\infty$ |
        |---|---|---|---|---|
        | $y'$ | + | 0 | - | || | + |
        | $y$ | ↗ | 2 | ↘ | || | ↗ |
        """
        let tableParsed = AnswerFormat.parse(table)
        XCTAssertEqual(tableParsed.sections.count, 3)
        XCTAssertTrue(tableParsed.sections[1].text.contains("+"), tableParsed.sections[1].text)
        XCTAssertTrue(tableParsed.sections[1].text.contains("-"), tableParsed.sections[1].text)
        XCTAssertTrue(tableParsed.sections[1].text.contains("||"), tableParsed.sections[1].text)
        XCTAssertTrue(tableParsed.sections[2].text.contains("↗"), tableParsed.sections[2].text)
        XCTAssertTrue(tableParsed.sections[2].text.contains("↘"), tableParsed.sections[2].text)
    }

    // MARK: - M-13: Anti-English-Lock Language Detection

    func testM13LatexFirstVietnameseLinesNeverLockToEnglish() {
        let latexFirstSamples = [
            #"$\Delta = b^2 - 4ac = 9$"#,
            #"$\lim_{x \to 0} \frac{\sin x}{x} = 1$"#,
            #"$\begin{cases} 2x + y = 3 \\ x - y = 0 \end{cases}$"#,
            #"$AB \perp CD \Rightarrow \widehat{ABC} = 90^\circ$"#,
        ]
        for sample in latexFirstSamples {
            let stripped = AnswerFormat.stripMathDelimitersForLanguageDetection(sample)
            XCTAssertTrue(stripped.isEmpty, "LaTeX-only span should strip to empty prose: \(sample) -> '\(stripped)'")
            let lang = AnswerFormat.detectLanguage(
                sections: [AnswerSection(.line(1), sample)],
                fallbackQuestion: "",
                defaultVietnamese: true
            )
            XCTAssertEqual(lang, "vi", "LaTeX-first line must NEVER lock Vietnamese essay to English: \(sample)")
        }

        // Genuine English prose still detects English cleanly!
        let englishLang = AnswerFormat.detectLanguage(
            sections: [AnswerSection(.line(1), "Subtract $3$ from both sides to get $2x = 8$.")],
            fallbackQuestion: "Solve this equation",
            defaultVietnamese: true
        )
        XCTAssertEqual(englishLang, "en")
    }

    // MARK: - M-14: ReadingMachine True Bookmark Resume, Problem-Scoped Jump, Dictation Repeat & AST Zoom

    func testM14ReadingMachineTrueBookmarkScopedJumpWholeRepeatAndASTZoom() {
        let multiProblem = #"""
        TYPE: ESSAY
        P1: Bài 1
        L1: Ta có $x^2 - 1 = 0 \Leftrightarrow x = 1$.
        L2: Kiểm tra $x = 1$.
        FINAL: Vậy $x = 1$.
        P2: Bài 2
        L1: Ta có $y = \frac{x^2 + 1}{x - 1}$.
        L2: Thay $x = 2$ được $y = 5$.
        FINAL: Vậy $y = 5$.
        """#
        let parsed = AnswerFormat.parse(multiProblem)
        let plan = ReplyAssembler(languageCode: "vi").plan(turnID: UUID(), parsed: parsed)

        // 1. Problem-scoped jump: when on Bài 2, jumping to line 2 stays in Bài 2 (index 6), NOT Bài 1 line 2 (index 2)!
        var machine = ReadingMachine()
        _ = machine.start(plan: plan)
        _ = machine.jump(toNumber: 2, scope: .problem) // Bài 2 (index 4)
        XCTAssertEqual(machine.currentSegment?.kind, .problem(2))
        _ = machine.jump(toNumber: 2, scope: .line)
        XCTAssertEqual(machine.currentSegmentIndex, 6, "Should jump to Bài 2 L2, not backwards to Bài 1 L2")
        XCTAssertTrue(machine.currentSegment?.displayText.contains("y = 5") ?? false)

        // 2. True Bookmark Pause/Resume (fast resume + 600ms watchdog forceRestartPiece)
        _ = machine.jump(to: 5) // Bài 2 L1: "Dòng 1." (piece 0), "Ta có" (piece 1), formula (piece 2)
        _ = machine.utteranceFinished() // advance to piece 1
        machine.updateBookmarkCharOffset(4)
        let pauseEffects = machine.pauseAtBookmark()
        XCTAssertEqual(machine.state, .paused)
        XCTAssertTrue(pauseEffects.contains(.pauseSpeech))
        XCTAssertEqual(machine.bookmark, ReadingBookmark(segmentIndex: 5, pieceIndex: 1, charOffset: 4))

        // Fast resume issues `.resumeSpeech` and moves state to `.reading`.
        let fastResume = machine.resumeFromBookmark(forceRestartPiece: false)
        XCTAssertEqual(machine.state, .reading)
        XCTAssertEqual(fastResume, [.resumeSpeech])

        // Watchdog fallback fires 600ms later while `state == .reading` and force-restarts right at bookmarked piece (segment 5, piece 1)!
        let recovered = machine.resumeFromBookmark(forceRestartPiece: true)
        XCTAssertEqual(machine.state, .reading)
        XCTAssertEqual(machine.currentSegmentIndex, 5)
        XCTAssertEqual(machine.currentPieceIndex, 1)
        XCTAssertTrue(recovered.contains(.stopSpeech))
        XCTAssertNotNil(spokenUtterances(in: recovered).first)

        // 3. Offline AST Zoom: readLHS, readRHS, readNumerator, readDenominator, spellCurrentExpression, repeatSlowExplicit
        _ = machine.readLHS()
        XCTAssertTrue(machine.currentSegmentPieces.map(\.text).joined(separator: " ").contains("Vế trái là"))
        _ = machine.readRHS()
        XCTAssertTrue(machine.currentSegmentPieces.map(\.text).joined(separator: " ").contains("Vế phải là"))
        _ = machine.readNumerator()
        XCTAssertTrue(machine.currentSegmentPieces.map(\.text).joined(separator: " ").contains("Tử số là"))
        _ = machine.readDenominator()
        XCTAssertTrue(machine.currentSegmentPieces.map(\.text).joined(separator: " ").contains("Mẫu số là"))
        _ = machine.spellCurrentExpression(rhsOnly: true)
        XCTAssertTrue(machine.currentSegmentPieces.map(\.text).joined(separator: " ").contains("Đánh vần vế phải"))

        let slowExplicitEffects = machine.repeatSlowExplicit(rateMultiplier: 0.70)
        XCTAssertNotNil(spokenUtterances(in: slowExplicitEffects).first)
        XCTAssertTrue(machine.currentSegmentPieces.map(\.text).joined(separator: " ").contains("hết phân số"))

        // 4. Whole-formula dictation repeat (NO A, A, B, B stutter when formula has internal 350ms pause!)
        var dictConfig = ReadingConfig.default
        dictConfig.dictationMode = true
        dictConfig.repeatFormulaInDictation = true
        dictConfig.readLineNumbers = false
        var dictMachine = ReadingMachine(config: dictConfig)
        let singleLinePlan = ReplyAssembler(languageCode: "vi", readLineNumbers: false).plan(
            turnID: UUID(),
            parsed: AnswerFormat.parse(#"TYPE: ESSAY\nL1: $x^2 = 1 \Leftrightarrow x = 1$."#.replacingOccurrences(of: #"\n"#, with: "\n"))
        )
        _ = dictMachine.start(plan: singleLinePlan)
        let pieces = dictMachine.currentSegmentPieces.map(\.text)
        // Expected whole-formula repeat: [A, B, A, B], NOT [A, A, B, B]!
        XCTAssertEqual(pieces.count, 4, "Formula with 2 chunks repeated whole should be 4 pieces: \(pieces)")
        XCTAssertEqual(pieces[0], pieces[2], "Whole formula repeats cleanly (A, B, A, B): \(pieces)")
        XCTAssertEqual(pieces[1], pieces[3], "Whole formula repeats cleanly (A, B, A, B): \(pieces)")
        XCTAssertNotEqual(pieces[0], pieces[1], "Must NOT stutter A, A, B, B: \(pieces)")
    }

    // MARK: - M-15: PromptV2 EssayWireV3 Contract & Blueprint Invariants

    func testM15PromptV2EssayWireV3ContractAndInvariants() throws {
        let ir = EssayWireV3Parser.parse(PromptV2.essayWireV3Example)
        XCTAssertEqual(ir.steps.count, 2)
        XCTAssertNotNil(ir.finalText)
        XCTAssertNotNil(ir.boxedLatex)

        let hanoi = try XCTUnwrap(TimeZone(secondsFromGMT: 7 * 3600))
        let prompt = PromptV2.systemPrompt(
            now: Date(timeIntervalSince1970: 1_795_276_020),
            timeZone: hanoi,
            userPrompt: "",
            memories: [:],
            preferEssayWireV3: true,
            mathLevel: .university,
            pageCount: 2
        )
        XCTAssertTrue(prompt.contains("@META|"))
        XCTAssertTrue(prompt.contains("@HINTS|"))
        XCTAssertTrue(prompt.contains("@SAY|"))
        XCTAssertTrue(prompt.contains("@TABLE|"))
        XCTAssertTrue(prompt.contains("MULTI-PAGE CAPTURE BUNDLE"))
        XCTAssertTrue(prompt.contains("TYPE:"))
        XCTAssertTrue(prompt.contains("Q1:"))
        XCTAssertTrue(prompt.contains("L1:"))
        XCTAssertTrue(prompt.contains("FINAL:"))
        XCTAssertFalse(prompt.contains("DISPLAY:"))
        XCTAssertFalse(prompt.lowercased().contains("phone screen"))
    }
}

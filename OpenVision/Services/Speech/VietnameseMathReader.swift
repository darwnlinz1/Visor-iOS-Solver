// OpenVision - VietnameseMathReader.swift
// ClearSpeak-VN v2.5: MathNode -> Natural Vietnamese THPT & University Classroom Speech.
// Pure Swift, Foundation only, Sendable.

import Foundation

struct VietnameseMathReader: Sendable {
    let style: MathReadingStyle
    let dictionary: PronunciationDictionary

    init(style: MathReadingStyle) {
        self.style = style
        self.dictionary = PronunciationDictionary(overrides: style.pronunciationOverrides)
    }

    private var explicit: Bool { style.verbosity == .explicit }

    /// Per-expression contextual flags inferred from the AST, `style.domain`, `style.mathLevel`, and `style.semanticHints`.
    private struct Context {
        let disambiguateIY: Bool
        let isLinearAlgebra: Bool
        let isProbability: Bool
        let isGeometry: Bool
        let isComplex: Bool
        let isUniversity: Bool
    }

    // MARK: - Entry points

    func pieces(for node: MathNode) -> [SpeechPiece] {
        VietMathSpeech.pieces(from: items(for: node), isMath: true)
    }

    func items(for node: MathNode) -> [MathReadingItem] {
        let ctx = inferContext(for: node)
        return read(node, ctx: ctx)
    }

    private func inferContext(for node: MathNode) -> Context {
        let hints = style.semanticHints
        let hasI = node.containsIdentifier("i")
        let hasY = node.containsIdentifier("y")
        let isComplex = style.domain == .complex
            || hints["i"] == "imaginary_unit"
            || (hasI && hasY)
        let disambiguateIY = style.domain == .complex
            || hints["i"] == "imaginary_unit"
            || (hasI && hasY)

        let isLinearAlgebra = style.domain == .linearAlgebra
            || hints.values.contains("det")
            || hints.values.contains("inverse_matrix")
            || containsLinearAlgebraSignal(node)

        let isProbability = style.domain == .probability
            || hints.values.contains("complement")
            || hints.values.contains("random_var")
            || containsProbabilitySignal(node)

        let isGeometry = style.domain == .geometryOxyz
            || containsGeometrySignal(node)

        let isUniversity = style.mathLevel == .university
            || (style.mathLevel == .auto && (isLinearAlgebra || isProbability || containsUniversitySignal(node)))

        return Context(
            disambiguateIY: disambiguateIY,
            isLinearAlgebra: isLinearAlgebra,
            isProbability: isProbability,
            isGeometry: isGeometry,
            isComplex: isComplex,
            isUniversity: isUniversity
        )
    }

    private func containsLinearAlgebraSignal(_ node: MathNode) -> Bool {
        switch node {
        case .matrix(_, .matrix), .matrix(_, .determinant), .innerProduct, .norm:
            return true
        case .power(.identifier(let name), .identifier("T")) where name.count == 1 && name.first?.isUppercase == true:
            return true
        case .function(let f, _) where ["rank", "tr", "ker", "Im", "span", "dim", "det"].contains(f.name):
            return true
        default:
            return node.children.contains { containsLinearAlgebraSignal($0) }
        }
    }

    private func containsProbabilitySignal(_ node: MathNode) -> Bool {
        switch node {
        case .conditionalProb, .expectation:
            return true
        case .function(let f, let arg):
            if ["Var", "Cov", "Pr"].contains(f.name) { return true }
            if f.name == "P", case .overline? = arg { return true }
            return node.children.contains { containsProbabilitySignal($0) }
        case .binary(.similar, _, let r) where isDistributionNode(r):
            return true
        default:
            return node.children.contains { containsProbabilitySignal($0) }
        }
    }

    private func containsGeometrySignal(_ node: MathNode) -> Bool {
        switch node {
        case .vector, .crossProduct, .distance, .angle, .triangle:
            return true
        default:
            return node.children.contains { containsGeometrySignal($0) }
        }
    }

    private func containsUniversitySignal(_ node: MathNode) -> Bool {
        switch node {
        case .partialDerivative, .leibnizDerivative, .higherDerivative, .vectorOp, .norm, .innerProduct, .expectation:
            return true
        case .power(.symbol("ℝ"), let exp) where exp != .empty:
            if case .unary(_, .empty) = exp { return false }
            if case .symbol("*") = exp { return false }
            return true
        default:
            return node.children.contains { containsUniversitySignal($0) }
        }
    }

    // MARK: - Words

    private func w(_ s: String) -> MathReadingItem { .word(s) }

    private func op(_ op: BinaryOperator) -> String {
        let spoken: String
        switch op {
        case .plus: spoken = "cộng"
        case .minus: spoken = "trừ"
        case .times: spoken = "nhân"
        case .divide: spoken = "chia"
        case .slash: spoken = style.symbolicFraction.word
        case .equals: spoken = "bằng"
        case .notEqual: spoken = "khác"
        case .less: spoken = "nhỏ hơn"
        case .greater: spoken = "lớn hơn"
        case .lessEqual: spoken = "nhỏ hơn hoặc bằng"
        case .greaterEqual: spoken = "lớn hơn hoặc bằng"
        case .approx: spoken = "xấp xỉ"
        case .plusMinus: spoken = "cộng trừ"
        case .minusPlus: spoken = "trừ cộng"
        case .elementOf: spoken = "thuộc"
        case .notElementOf: spoken = "không thuộc"
        case .subset: spoken = "là tập con của"
        case .notSubset: spoken = "không là tập con của"
        case .superset: spoken = "chứa"
        case .union: spoken = "hợp"
        case .intersection: spoken = "giao"
        case .setMinus: spoken = "hiệu"
        case .perpendicular: spoken = "vuông góc với"
        case .parallel: spoken = "song song với"
        case .notParallel: spoken = "không song song với"
        case .similar: spoken = "đồng dạng với"
        case .congruent: spoken = "bằng"
        case .equivalent: spoken = "đồng dư với"
        case .notEquivalent: spoken = "không đồng dư với"
        case .implies: spoken = "suy ra"
        case .impliedBy: spoken = "được suy ra từ"
        case .iff: spoken = "tương đương"
        case .tendsTo: spoken = "tiến tới"
        case .mapsTo: spoken = "biến thành"
        case .and: spoken = "và"
        case .or: spoken = "hoặc"
        case .compose: spoken = "hợp"
        case .suchThat: spoken = "sao cho"
        }
        return dictionary.word(op.rawValue, default: spoken)
    }

    private var negative: String { style.negativeWord.word }

    // MARK: - Shape helpers

    func isAtomic(_ node: MathNode) -> Bool { node.isAtomicTerm }
    func isSimple(_ node: MathNode) -> Bool { node.isSimpleTerm }
    private func isSimplePower(_ node: MathNode) -> Bool { node.isSimplePower }
    private func isProductOfAtoms(_ node: MathNode) -> Bool { node.isProductOfAtoms }
    private func integerValue(_ node: MathNode) -> Int? { node.integerValue }
    private func isCompoundGroup(_ node: MathNode) -> Bool { node.isCompoundGroup }

    // MARK: - Reading

    private func read(_ node: MathNode, ctx: Context) -> [MathReadingItem] {
        switch node {
        case .empty:
            return []
        case .number(let digits):
            return readNumber(digits)
        case .identifier(let name):
            return [w(readIdentifier(name, ctx: ctx))]
        case .symbol(let name):
            let spoken = dictionary.symbol(name)
            return spoken.isEmpty ? [] : [w(spoken)]
        case .unit(let symbol):
            return [w(dictionary.unit(symbol))]
        case .text(let text):
            let spoken = normalizeProse(text).trimmingCharacters(in: .whitespacesAndNewlines)
            return spoken.isEmpty ? [] : [w(spoken)]
        case .binary(let o, let l, let r):
            return readBinary(o, l, r, ctx: ctx)
        case .unary(let o, let x):
            return readUnary(o, x, ctx: ctx)
        case .juxtaposition(let xs):
            return readJuxtaposition(xs, ctx: ctx)
        case .fraction(let n, let d):
            return readFraction(n, d, ctx: ctx)
        case .power(let b, let e):
            return readPower(b, e, ctx: ctx)
        case .subscript(let b, let s):
            return readSubscript(b, s, ctx: ctx)
        case .root(let index, let x):
            return readRoot(index, x, ctx: ctx)
        case .function(let f, let arg):
            return readFunction(f, arg, ctx: ctx)
        case .group(let x):
            return readGroup(x, ctx: ctx)
        case .abs(let x):
            return readAbs(x, ctx: ctx)
        case .norm(let x, let p):
            return readNorm(x, p: p, ctx: ctx)
        case .overline(let x):
            return readOverline(x, ctx: ctx)
        case .hat(let x):
            return readHat(x, ctx: ctx)
        case .crossProduct(let u, let v):
            return readCrossProduct(u, v, ctx: ctx)
        case .innerProduct(let u, let v):
            return [w("tích vô hướng của")] + read(u, ctx: ctx) + [w("và")] + read(v, ctx: ctx)
        case .distance(let a, let b):
            return readDistance(a, b, ctx: ctx)
        case .conditionalProb(let event, let given):
            return [w("xác suất của")] + read(event, ctx: ctx) + [w("với điều kiện")] + read(given, ctx: ctx)
        case .floor(let x):
            return [w("phần nguyên của")] + read(x, ctx: ctx) + (isAtomic(x) ? [] : [.pause])
        case .ceil(let x):
            return [w("làm tròn lên của")] + read(x, ctx: ctx) + (isAtomic(x) ? [] : [.pause])
        case .cancelled(let x):
            return [w("triệt tiêu")] + read(x, ctx: ctx)
        case .underbrace(let x, let label):
            var out = read(x, ctx: ctx)
            if let label, label != .empty {
                out += [.punct(","), w("với chú thích")] + read(label, ctx: ctx)
            }
            return out
        case .overbrace(let x, let label):
            var out = read(x, ctx: ctx)
            if let label, label != .empty {
                out += [.punct(","), w("gồm")] + read(label, ctx: ctx)
            }
            return out
        case .annotatedArrow(let l, let label, let r):
            return read(l, ctx: ctx) + [w("suy ra theo")] + read(label, ctx: ctx) + [w("thành")] + read(r, ctx: ctx)
        case .stacked(let top, let base):
            return read(base, ctx: ctx) + [w("theo")] + read(top, ctx: ctx)
        case .partialDerivative(let order, let fn, let vars):
            return readPartialDerivative(order: order, function: fn, variables: vars, ctx: ctx)
        case .leibnizDerivative(let order, let fn, let variable):
            return readLeibnizDerivative(order: order, function: fn, variable: variable, ctx: ctx)
        case .higherDerivative(let fn, let order, let arg):
            return readHigherDerivative(function: fn, order: order, argument: arg, ctx: ctx)
        case .expectation(let x):
            return [w("kỳ vọng của")] + readRandomVariableOrExpr(x, ctx: ctx)
        case .vectorOp(let opName, let arg):
            let spokenOp = dictionary.function(opName == "nabla" ? "grad" : opName)
            return [w(spokenOp), w("của")] + read(arg, ctx: ctx)
        case .integral(let kind, let lower, let upper, let body, let variable):
            return readIntegral(kind, lower, upper, body, variable, ctx: ctx)
        case .limit(let variable, let target, let body):
            var out: [MathReadingItem] = [w(dictionary.function("lim"))]
            if let variable {
                if let target {
                    out += [w("khi")] + read(variable, ctx: ctx) + [w(op(.tendsTo))] + read(target, ctx: ctx)
                } else {
                    out += [w("theo")] + read(variable, ctx: ctx)
                }
            }
            if let body, body != .empty {
                out.append(w("của"))
                out += read(body, ctx: ctx)
            }
            return out
        case .sum(let from, let to, let body):
            return readBigOperator("tổng", from, to, body, ctx: ctx)
        case .product(let from, let to, let body):
            return readBigOperator("tích", from, to, body, ctx: ctx)
        case .combination(let n, let k):
            return [w("tổ hợp chập")] + read(k, ctx: ctx) + [w("của")] + read(n, ctx: ctx)
        case .arrangement(let n, let k):
            return [w("chỉnh hợp chập")] + read(k, ctx: ctx) + [w("của")] + read(n, ctx: ctx)
        case .vector(let x):
            return [w("véc-tơ")] + read(x, ctx: ctx)
        case .angle(let x):
            return [w("góc")] + read(x, ctx: ctx)
        case .triangle(let x):
            return [w("tam giác")] + read(x, ctx: ctx)
        case .set(let elements):
            guard !elements.isEmpty else { return [w(dictionary.symbol("emptyset"))] }
            var out: [MathReadingItem] = [w("tập hợp gồm")]
            for (n, element) in elements.enumerated() {
                if n > 0 { out += n == elements.count - 1 ? [w("và")] : [.punct(",")] }
                out += read(element, ctx: ctx)
            }
            return out
        case .setBuilder(let subject, let condition):
            return [w("tập hợp các")] + read(subject, ctx: ctx) + [w("sao cho")] + read(condition, ctx: ctx)
        case .interval(let lowerClosed, let a, let b, let upperClosed):
            let name = lowerClosed && upperClosed ? "đoạn" : (!lowerClosed && !upperClosed ? "khoảng" : "nửa khoảng")
            return [w(name), w("từ")] + read(a, ctx: ctx) + [w("đến")] + read(b, ctx: ctx)
        case .tuple(let xs):
            return joined(xs.map { read($0, ctx: ctx) }, by: .punct(","))
        case .list(let xs, let separator):
            return readList(xs, separator: separator, ctx: ctx)
        case .cases(let rows):
            return readCases(rows, ctx: ctx)
        case .alternatives(let rows):
            return joined(rows.map { readRow($0, ctx: ctx) }, by: w("hoặc"))
        case .matrix(let rows, let matrixStyle):
            return readMatrix(rows, matrixStyle, ctx: ctx)
        case .evaluation(let x, let lower, let upper):
            var out = read(x, ctx: ctx) + [.punct(","), w("cận")]
            if let lower { out += [w("từ")] + read(lower, ctx: ctx) }
            if let upper { out += [w("đến")] + read(upper, ctx: ctx) }
            return out
        case .unknown(_, let args):
            return args.flatMap { read($0, ctx: ctx) }
        }
    }

    private func joined(_ parts: [[MathReadingItem]], by separator: MathReadingItem) -> [MathReadingItem] {
        var out: [MathReadingItem] = []
        for part in parts where !part.isEmpty {
            if !out.isEmpty { out.append(separator) }
            out += part
        }
        return out
    }

    /// Reads numbers cleanly, spelling leading zeros in decimals (`2,05` -> `"2 phẩy không năm"`)
    /// so Apple `vi-VN` TTS never collapses `"05"` to `"năm"`.
    func readNumber(_ digits: String) -> [MathReadingItem] {
        let parts = digits.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count == 2 {
            let integer = parts[0].isEmpty ? "0" : String(parts[0])
            let frac = String(parts[1])
            if frac.hasPrefix("0") && frac.count >= 2 {
                let spelled = frac.compactMap { ch -> String? in
                    guard let d = ch.wholeNumberValue, (0...9).contains(d) else { return nil }
                    return Self.digitWords[d]
                }
                if spelled.count == frac.count {
                    return [w(integer), w("phẩy")] + spelled.map { w($0) }
                }
            }
            return [w(integer), w("phẩy"), w(frac)]
        }
        return [w(digits)]
    }

    func readIdentifier(_ name: String) -> String {
        if name.count == 1 { return dictionary.letter(name, style: style.letterStyle) }
        return dictionary.greekLetter(name)
    }

    private func readIdentifier(_ name: String, ctx: Context, randomVar: Bool = false) -> String {
        if name.count == 1 {
            return dictionary.letter(
                name,
                style: style.letterStyle,
                disambiguateIY: ctx.disambiguateIY,
                uppercaseRandomVariable: randomVar
            )
        }
        return dictionary.greekLetter(name)
    }

    private func readRandomVariableOrExpr(_ node: MathNode, ctx: Context) -> [MathReadingItem] {
        if case .identifier(let name) = node, name.count == 1, name.first?.isUppercase == true {
            return [w(readIdentifier(name, ctx: ctx, randomVar: true))]
        }
        return read(node, ctx: ctx)
    }

    // MARK: - List & Plane Naming (`(Oxy): z = 0`, `(ABC): ...`)

    private func readList(_ xs: [MathNode], separator: Character, ctx: Context) -> [MathReadingItem] {
        if separator == ":", xs.count == 2 {
            if let planeSpoken = readPlaneName(xs[0], ctx: ctx) {
                return planeSpoken + [w("có phương trình")] + read(xs[1], ctx: ctx)
            }
        }
        return joined(xs.map { read($0, ctx: ctx) }, by: .punct(String(separator)))
    }

    /// Recognizes multi-letter 3D planes like `(Oxy)`, `(Oxz)`, `(Oyz)`, `(ABC)`, `(SAB)`
    /// (and single-letter `(P)` when in `geometryOxyz` domain).
    private func readPlaneName(_ node: MathNode, ctx: Context) -> [MathReadingItem]? {
        guard case .group(let inner) = node else { return nil }
        if case .juxtaposition(let letters) = inner, (2...4).contains(letters.count),
           letters.allSatisfy({ if case .identifier(let n) = $0 { return n.count == 1 } else { return false } }) {
            // Check for coordinate planes (Oxy), (Oxz), (Oyz): read letters directly without i/y disambiguation confusion.
            let plainCtx = Context(
                disambiguateIY: false,
                isLinearAlgebra: ctx.isLinearAlgebra,
                isProbability: ctx.isProbability,
                isGeometry: true,
                isComplex: false,
                isUniversity: ctx.isUniversity
            )
            return [w("mặt phẳng")] + letters.flatMap { read($0, ctx: plainCtx) }
        }
        if ctx.isGeometry, case .identifier(let name) = inner,
           (name.count == 1 && name.first?.isUppercase == true) || MathLexer.greekLetterNames.contains(name) {
            return [w("mặt phẳng"), w(readIdentifier(name, ctx: ctx))]
        }
        return nil
    }

    // MARK: - Binary & Logical Breath Pauses

    private func readBinary(_ o: BinaryOperator, _ l: MathNode, _ r: MathNode, ctx: Context) -> [MathReadingItem] {
        if o == .slash { return readFraction(l.unwrappingGroups, r.unwrappingGroups, ctx: ctx) }

        // Probability distributions: `X \sim N(\mu, \sigma^2)`, `X \sim B(n, p)`, `X \sim P(\lambda)`.
        if o == .similar, let dist = readDistribution(r, ctx: ctx) {
            return readRandomVariableOrExpr(l, ctx: ctx) + [w("tuân theo")] + dist
        }

        // `\mathbb{R} \setminus \{1\}` -> "e-rờ hiệu đi phần tử 1"
        if o == .setMinus, case .symbol("ℝ") = l, case .set(let elems) = r, !elems.isEmpty {
            let rWord = dictionary.override(for: "ℝ") ?? "e-rờ"
            let prefix = elems.count == 1 ? "hiệu đi phần tử" : "hiệu đi các phần tử"
            var out: [MathReadingItem] = [w(rWord), w(prefix)]
            for (idx, elem) in elems.enumerated() {
                if idx > 0 { out += idx == elems.count - 1 ? [w("và")] : [.punct(",")] }
                out += read(elem, ctx: ctx)
            }
            return out
        }

        // Point coordinate assignment: `M = (1; 2)` -> "mờ có tọa độ 1, 2" (for uppercase points, not vectors).
        if o == .equals, case .tuple(let coords) = r, isNamedPoint(l) {
            return read(l, ctx: ctx) + [w("có tọa độ")] + joined(coords.map { read($0, ctx: ctx) }, by: .punct(","))
        }

        // Breath pauses (350ms) before `⇔`, `⇒`, `⇐` so multi-step equivalence chains never become walls of sound.
        if o == .iff || o == .implies || o == .impliedBy {
            var out: [MathReadingItem] = []
            if l != .empty {
                out += read(l, ctx: ctx)
                out.append(.pauseMs(350))
            }
            out.append(w(op(o)))
            out += read(r, ctx: ctx)
            return out
        }

        // Natural classroom scope termination when an outer `+` or `-` follows a compound root / fraction / exponent!
        if !explicit && (o == .plus || o == .minus) {
            if isCompoundRoot(l) {
                return read(l, ctx: ctx) + [.punct(","), w("ngoài căn"), w(op(o))] + read(r, ctx: ctx)
            }
            if isCompoundScopeTerm(l) {
                return read(l, ctx: ctx) + [.punct(","), w("rồi"), w(op(o))] + read(r, ctx: ctx)
            }
        }

        return read(l, ctx: ctx) + [w(op(o))] + read(r, ctx: ctx)
    }

    private func isNamedPoint(_ node: MathNode) -> Bool {
        switch node {
        case .identifier(let n):
            return n.count == 1 && n.first?.isUppercase == true && !["S", "D", "T"].contains(n)
        case .subscript(.identifier(let n), _):
            return n.count == 1 && n.first?.isUppercase == true && !["S", "D", "T"].contains(n)
        case .function(let f, nil):
            return f.name.count == 1 && f.name.first?.isUppercase == true && f.primes > 0
        default:
            return false
        }
    }

    private func isCompoundRoot(_ node: MathNode) -> Bool {
        guard case .root(_, let x) = node else { return false }
        let inner = x.unwrappingGroups
        return !(isAtomic(inner) || (isProductOfAtoms(inner) && !isSimplePower(inner)))
    }

    private func isCompoundScopeTerm(_ node: MathNode) -> Bool {
        switch node {
        case .fraction(let n, let d):
            if integerValue(n) != nil && integerValue(d) != nil { return false }
            return !isSimple(n) || !isSimple(d)
        case .power(_, let e):
            return !isAtomic(e)
        case .integral:
            return true
        default:
            return false
        }
    }

    private func isDistributionNode(_ node: MathNode) -> Bool {
        guard case .function(let f, let arg) = node, let arg else { return false }
        switch f.name {
        case "N", "B":
            if case .tuple(let xs) = arg { return xs.count == 2 }
            return false
        case "P":
            if case .tuple = arg { return false }
            return true
        default:
            return false
        }
    }

    private func readDistribution(_ node: MathNode, ctx: Context) -> [MathReadingItem]? {
        guard case .function(let f, let arg) = node, let arg else { return nil }
        switch f.name {
        case "N":
            guard case .tuple(let xs) = arg, xs.count == 2 else { return nil }
            return [w("phân phối chuẩn với kỳ vọng")] + read(xs[0], ctx: ctx)
                + [.punct(","), w("phương sai")] + read(xs[1], ctx: ctx)
        case "B":
            guard case .tuple(let xs) = arg, xs.count == 2 else { return nil }
            return [w("phân phối nhị thức với tham số")] + read(xs[0], ctx: ctx) + [w("và")] + read(xs[1], ctx: ctx)
        case "P":
            if case .tuple = arg { return nil }
            return [w("phân phối poa-xông với tham số")] + read(arg, ctx: ctx)
        default:
            return nil
        }
    }

    // MARK: - Unary & Juxtaposition

    private func readUnary(_ o: UnaryOperator, _ x: MathNode, ctx: Context) -> [MathReadingItem] {
        switch o {
        case .minus:
            return x == .empty ? [w("trừ")] : [w(negative)] + read(x, ctx: ctx)
        case .plus:
            return x == .empty ? [w("cộng")] : [w("dương")] + read(x, ctx: ctx)
        case .plusMinus:
            return [w(op(.plusMinus))] + read(x, ctx: ctx)
        case .minusPlus:
            return [w(op(.minusPlus))] + read(x, ctx: ctx)
        case .factorial:
            if isCompoundGroup(x) { return read(x.unwrappingGroups, ctx: ctx) + [.punct(","), w("tất cả giai thừa")] }
            return read(x, ctx: ctx) + [w("giai thừa")]
        case .degree:
            return read(x, ctx: ctx) + [w(dictionary.symbol("°"))]
        case .percent:
            return read(x, ctx: ctx) + [w(dictionary.symbol("%"))]
        }
    }

    private func readJuxtaposition(_ xs: [MathNode], ctx: Context) -> [MathReadingItem] {
        var factors: [MathNode] = []
        for x in xs {
            if case .juxtaposition(let inner) = x { factors += inner } else { factors.append(x) }
        }
        var out: [MathReadingItem] = []
        for (n, factor) in factors.enumerated() {
            if n > 0 {
                let previous = factors[n - 1]
                let bothNumbers: Bool = {
                    if case .number = previous, case .number = factor { return true }
                    return false
                }()
                let complexIYPair: Bool = {
                    guard ctx.disambiguateIY else { return false }
                    if case .identifier(let p) = previous, case .identifier(let f) = factor {
                        return (p == "y" && f == "i") || (p == "i" && f == "y")
                    }
                    return false
                }()
                if factor.isGroupedBase || previous.isGroupedBase || bothNumbers || complexIYPair {
                    out.append(w(op(.times)))
                }
            }
            out += read(factor, ctx: ctx)
        }
        return out
    }

    private func readGroup(_ x: MathNode, ctx: Context) -> [MathReadingItem] {
        if isAtomic(x) { return read(x, ctx: ctx) }
        if explicit { return [w("mở ngoặc")] + read(x, ctx: ctx) + [w("đóng ngoặc")] }
        return read(x, ctx: ctx) + [.pause]
    }

    // MARK: - Fractions (ClearSpeak-VN v2.5 Natural Classroom Grouping)

    private func readFraction(_ n: MathNode, _ d: MathNode, ctx: Context) -> [MathReadingItem] {
        // Numeric: "một phần hai", "ba phần tư", "âm một phần hai".
        var numerator = n
        var sign: [MathReadingItem] = []
        if case .unary(.minus, let inner) = n, integerValue(inner) != nil {
            numerator = inner
            sign = [w(negative)]
        }
        if let a = integerValue(numerator), let b = integerValue(d), b != 0 {
            let denominator = b == 4 ? "tư" : Self.spell(b)
            return sign + [w(Self.spell(a)), w("phần"), w(denominator)]
        }
        let word = w(style.symbolicFraction.word)
        let nested = containsFraction(n) || containsFraction(d)
        let simpleN = isSimple(n)
        let simpleD = isSimple(d)
        if explicit, !(simpleN && simpleD) || nested {
            return [w("phân số"), .punct(","), w("tử số")] + read(n, ctx: ctx)
                + [.punct(","), w("mẫu số")] + read(d, ctx: ctx)
                + [.punct(","), w("hết phân số")]
        }
        if nested {
            return [w("phân số với tử là")] + read(n, ctx: ctx) + [.punct(","), w("mẫu là")] + read(d, ctx: ctx) + [.pause]
        }
        if simpleN && simpleD {
            return read(n, ctx: ctx) + [word] + read(d, ctx: ctx)
        }
        // Simple numerator over additive denominator: `\frac{1}{x+1}` -> `"1 trên tổng ích cộng 1"` (zero collision with `\frac{1}{x}+1`!)
        if simpleN && !simpleD {
            if case .binary(.plus, let a, let b) = d.unwrappingGroups {
                return read(n, ctx: ctx) + [word, w("tổng")] + read(a, ctx: ctx) + [w("cộng")] + read(b, ctx: ctx) + [.pause]
            }
            if case .binary(.minus, let a, let b) = d.unwrappingGroups {
                return read(n, ctx: ctx) + [word, w("hiệu")] + read(a, ctx: ctx) + [w("trừ")] + read(b, ctx: ctx) + [.pause]
            }
            return read(n, ctx: ctx) + [word, w("cả")] + read(d, ctx: ctx) + [.pause]
        }
        // Compound numerator: `\frac{x^2+1}{x-1}` -> `"ích bình cộng 1, tất cả trên ích trừ 1"`!
        return read(n, ctx: ctx) + [.punct(","), w("tất cả"), word] + read(d, ctx: ctx) + [.pause]
    }

    private func containsFraction(_ node: MathNode) -> Bool {
        if case .fraction = node { return true }
        if case .binary(.slash, _, _) = node { return true }
        return node.children.contains { containsFraction($0) }
    }

    // MARK: - Powers (ClearSpeak-VN v2.5 + University Transpose / Inverse / R^n)

    private func readPower(_ base: MathNode, _ exponent: MathNode, ctx: Context) -> [MathReadingItem] {
        // Lone signs: 0⁺, ℝ⁺, ℕ*.
        if case .unary(let sign, .empty) = exponent, sign == .plus || sign == .minus {
            if case .symbol(let set) = base, ["ℝ", "ℕ", "ℤ", "ℚ"].contains(set) {
                return read(base, ctx: ctx) + [w(sign == .plus ? "dương" : "âm")]
            }
            return read(base, ctx: ctx) + [w(sign == .plus ? "cộng" : "trừ")]
        }
        if case .symbol("*") = exponent {
            if case .symbol(let set) = base, ["ℝ", "ℕ", "ℤ", "ℚ"].contains(set) {
                return read(base, ctx: ctx) + [w("khác 0")]
            }
            return read(base, ctx: ctx) + [w("sao")]
        }

        // University vector space `\mathbb{R}^n` -> "không gian e-rờ mũ nờ"
        if case .symbol("ℝ") = base {
            let rWord = dictionary.override(for: "ℝ") ?? "e-rờ"
            return [w("không gian"), w(rWord), w("mũ")] + read(exponent, ctx: ctx)
        }

        // Matrix transpose: `A^T`, `(AB)^T` -> "a chuyển vị"
        if case .identifier("T") = exponent {
            if case .identifier(let name) = base, name.count == 1, name.first?.isUppercase == true {
                return read(base, ctx: ctx) + [w("chuyển vị")]
            }
            if case .group(let inner) = base {
                return read(inner, ctx: ctx) + [.punct(","), w("tất cả chuyển vị")]
            }
        }

        // Matrix inverse `A^{-1}` vs Inverse function `f^{-1}`
        if case .unary(.minus, let inner) = exponent, integerValue(inner) == 1 {
            if case .identifier(let name) = base, name.count == 1 {
                let hintKey = "\(name)^{-1}"
                let hint = style.semanticHints[hintKey] ?? style.semanticHints[name]
                if hint == "inverse_matrix" || (hint == nil && (ctx.isLinearAlgebra || (name.first?.isUppercase == true && ["A", "B", "C", "M", "P", "Q"].contains(name) && ctx.isUniversity))) {
                    return [w("ma trận nghịch đảo của")] + read(base, ctx: ctx)
                }
                if hint == "inverse_function" || (hint == nil && ["f", "g", "h"].contains(name)) {
                    return [w("hàm ngược của")] + read(base, ctx: ctx)
                }
            }
        }

        let exponentWords: [MathReadingItem]
        switch integerValue(exponent) {
        case 2?:
            exponentWords = [w(explicit ? "bình phương" : "bình")]
        case 3?:
            exponentWords = [w("lập phương")]
        default:
            if !explicit, case .binary(.plus, let a, let b) = exponent {
                exponentWords = [w("mũ tổng")] + read(a, ctx: ctx) + [w("cộng")] + read(b, ctx: ctx)
            } else if !explicit, case .binary(.minus, let a, let b) = exponent {
                exponentWords = [w("mũ hiệu")] + read(a, ctx: ctx) + [w("trừ")] + read(b, ctx: ctx)
            } else {
                exponentWords = [w("mũ")] + read(exponent, ctx: ctx)
            }
        }

        var out: [MathReadingItem]
        if base.isGroupedBase {
            out = read(base.unwrappingGroups, ctx: ctx) + [.punct(","), w("tất cả")] + exponentWords
        } else {
            out = read(base, ctx: ctx) + exponentWords
        }
        if !isAtomic(exponent) {
            out += explicit ? [.punct(","), w("hết mũ")] : [.pause]
        }
        return out
    }

    // MARK: - Subscripts (THPT Geometry `S_{ABC}`, `V_{S.ABC}`)

    private func readSubscript(_ base: MathNode, _ sub: MathNode, ctx: Context) -> [MathReadingItem] {
        // THPT Geometry area `S_{ABC}` -> "diện tích tam giác a bê xê", `S_{ABCD}` -> "diện tích tứ giác a bê xê đê"
        if case .identifier("S") = base, let letters = uppercasePointLetters(sub), (3...4).contains(letters.count) {
            let shape = letters.count == 3 ? "tam giác" : "tứ giác"
            return [w("diện tích"), w(shape)] + letters.map { w(readIdentifier($0, ctx: ctx)) }
        }
        // THPT Geometry volume `V_{S.ABC}` -> "thể tích khối chóp ét a bê xê"
        if case .identifier("V") = base, let letters = uppercasePointLetters(sub), (4...6).contains(letters.count) {
            if letters.first == "S" {
                return [w("thể tích khối chóp")] + letters.map { w(readIdentifier($0, ctx: ctx)) }
            }
            return [w("thể tích khối")] + letters.map { w(readIdentifier($0, ctx: ctx)) }
        }

        if explicit { return read(base, ctx: ctx) + [w("chỉ số")] + read(sub, ctx: ctx) }
        if let value = integerValue(sub) { return read(base, ctx: ctx) + [w(Self.spell(value))] }
        return read(base, ctx: ctx) + read(sub, ctx: ctx) + (isAtomic(sub) ? [] : [.pause])
    }

    private func uppercasePointLetters(_ node: MathNode) -> [String]? {
        var out: [String] = []
        func collect(_ n: MathNode) -> Bool {
            switch n {
            case .identifier(let s) where s.count == 1 && s.first?.isUppercase == true:
                out.append(s)
                return true
            case .juxtaposition(let xs):
                return xs.allSatisfy { collect($0) }
            default:
                return false
            }
        }
        return collect(node) ? out : nil
    }

    // MARK: - Roots, Abs, Norm, Overline, Hat, CrossProduct, Distance

    private func readRoot(_ index: MathNode?, _ radicand: MathNode, ctx: Context) -> [MathReadingItem] {
        let x = radicand.unwrappingGroups
        let simple = isAtomic(x) || (isProductOfAtoms(x) && !isSimplePower(x))
        let square = index == nil || index == .empty || integerValue(index!) == 2
        var out: [MathReadingItem]
        if square {
            if simple {
                return explicit ? [w("căn bậc hai của")] + read(x, ctx: ctx) : [w("căn")] + read(x, ctx: ctx)
            }
            out = [w("căn của")] + read(x, ctx: ctx)
        } else {
            let indexWords: [MathReadingItem] = integerValue(index!).map { [w(Self.spell($0))] } ?? read(index!, ctx: ctx)
            out = [w("căn bậc")] + indexWords + [w("của")] + read(x, ctx: ctx)
            if simple { return out }
        }
        return out + (explicit ? [.punct(","), w("hết căn")] : [.pause])
    }

    private func readAbs(_ x: MathNode, ctx: Context) -> [MathReadingItem] {
        if case .identifier(let name) = x, name.count == 1, name.first?.isUppercase == true {
            let hint = style.semanticHints["|\(name)|"] ?? style.semanticHints[name]
            if hint == "det" || (hint != "abs" && ctx.isLinearAlgebra) {
                return [w("định thức của"), w(readIdentifier(name, ctx: ctx))]
            }
        }
        return [w("giá trị tuyệt đối của")] + read(x, ctx: ctx) + (isAtomic(x) ? [] : [.pause])
    }

    private func readNorm(_ x: MathNode, p: MathNode?, ctx: Context) -> [MathReadingItem] {
        var out: [MathReadingItem] = [w("chuẩn")]
        if let p, p != .empty {
            if let intP = integerValue(p) {
                out.append(w(Self.spell(intP)))
            } else {
                out += read(p, ctx: ctx)
            }
        }
        out.append(w("của"))
        out += read(x, ctx: ctx)
        return out
    }

    private func readOverline(_ x: MathNode, ctx: Context) -> [MathReadingItem] {
        if case .identifier(let name) = x {
            let hint = style.semanticHints["\\overline{\(name)}"] ?? style.semanticHints[name]
            if hint == "complement" || (hint == nil && ctx.isProbability && name.count == 1 && name.first?.isUppercase == true && ["A", "B", "C", "D", "E"].contains(name)) {
                return [w("biến cố đối của"), w(readIdentifier(name, ctx: ctx))]
            }
            if hint == "conjugate" {
                return [w("số phức liên hợp của"), w(readIdentifier(name, ctx: ctx))]
            }
            if hint == "mean" || (name == "X" || name == "Y") {
                return [w(readIdentifier(name, ctx: ctx)), w("ngang")]
            }
            return [w(readIdentifier(name, ctx: ctx)), w("ngang")]
        }
        return read(x, ctx: ctx) + [w("ngang")]
    }

    private func readHat(_ x: MathNode, ctx: Context) -> [MathReadingItem] {
        if case .identifier(let name) = x, ["i", "j", "k"].contains(name) {
            return [w("véc-tơ đơn vị"), w(dictionary.letter(name, style: style.letterStyle))]
        }
        return read(x, ctx: ctx) + [w("mũ")]
    }

    private func readCrossProduct(_ u: MathNode, _ v: MathNode, ctx: Context) -> [MathReadingItem] {
        if case .vector(let a) = u, case .vector(let b) = v {
            return [w("tích có hướng của hai véc-tơ")] + read(a, ctx: ctx) + [w("và")] + read(b, ctx: ctx)
        }
        return [w("tích có hướng của")] + read(u, ctx: ctx) + [w("và")] + read(v, ctx: ctx)
    }

    private func readDistance(_ a: MathNode, _ b: MathNode, ctx: Context) -> [MathReadingItem] {
        let bWords: [MathReadingItem]
        if case .group(let inner) = b {
            if let plane = readPlaneName(.group(inner), ctx: Context(
                disambiguateIY: ctx.disambiguateIY,
                isLinearAlgebra: ctx.isLinearAlgebra,
                isProbability: ctx.isProbability,
                isGeometry: true,
                isComplex: ctx.isComplex,
                isUniversity: ctx.isUniversity
            )) {
                bWords = plane
            } else {
                bWords = read(inner, ctx: ctx)
            }
        } else {
            bWords = read(b, ctx: ctx)
        }
        return [w("khoảng cách từ")] + read(a, ctx: ctx) + [w("đến")] + bWords
    }

    // MARK: - University Derivatives

    private func readPartialDerivative(order: MathNode?, function: MathNode?, variables: [MathNode], ctx: Context) -> [MathReadingItem] {
        var out: [MathReadingItem] = [w("đạo hàm riêng")]
        if let order {
            out.append(w("cấp"))
            if let n = integerValue(order) { out.append(w(Self.spell(n))) } else { out += read(order, ctx: ctx) }
        }
        if let function {
            out.append(w("của"))
            out += read(function, ctx: ctx)
        }
        out.append(w("theo"))
        for (idx, v) in variables.enumerated() {
            if idx > 0 { out.append(w("và")) }
            out += read(v, ctx: ctx)
        }
        return out
    }

    private func readLeibnizDerivative(order: MathNode?, function: MathNode?, variable: MathNode, ctx: Context) -> [MathReadingItem] {
        var out: [MathReadingItem] = [w("đạo hàm")]
        if let order {
            out.append(w("cấp"))
            if let n = integerValue(order) { out.append(w(Self.spell(n))) } else { out += read(order, ctx: ctx) }
        }
        if let function {
            out.append(w("của"))
            out += read(function, ctx: ctx)
        }
        out.append(w("theo"))
        out += read(variable, ctx: ctx)
        return out
    }

    private func readHigherDerivative(function: MathNode, order: MathNode, argument: MathNode?, ctx: Context) -> [MathReadingItem] {
        var out: [MathReadingItem] = [w("đạo hàm cấp")]
        if let n = integerValue(order) { out.append(w(Self.spell(n))) } else { out += read(order, ctx: ctx) }
        out.append(w("của"))
        out += read(function, ctx: ctx)
        if let argument {
            out.append(w("tại"))
            out += read(argument, ctx: ctx)
        }
        return out
    }

    // MARK: - Functions

    private func readFunction(_ f: MathFunction, _ arg: MathNode?, ctx: Context) -> [MathReadingItem] {
        if f.name.isEmpty {
            guard let arg else { return [] }
            return [w("đạo hàm của")] + read(arg.unwrappingGroups, ctx: ctx) + (isAtomic(arg) ? [] : [.pause])
        }

        // Probability `P(\overline{A})` -> "xác suất biến cố đối của a", `P(A)` in probability domain -> "xác suất của a"
        if f.name == "P" && f.primes == 0 && f.power == nil && f.base == nil, let arg {
            if case .overline(let inner) = arg {
                return [w("xác suất biến cố đối của")] + read(inner, ctx: ctx)
            }
            if ctx.isProbability, case .tuple = arg {
                // Keep point coordinates if tuple
            } else if ctx.isProbability {
                return [w("xác suất của")] + read(arg, ctx: ctx)
            }
        }

        // Expectation `E(X)` when argument is an uppercase random variable (or probability domain)
        if f.name == "E" && f.primes == 0 && f.power == nil && f.base == nil, let arg {
            let isUpperRandVar: Bool = {
                if case .identifier(let n) = arg, n.count == 1, let c = n.first, c.isUppercase { return true }
                return false
            }()
            if ctx.isProbability || isUpperRandVar {
                return [w("kỳ vọng của")] + readRandomVariableOrExpr(arg, ctx: ctx)
            }
        }

        if f.name.count == 1 || MathLexer.greekLetterNames.contains(f.name) {
            var out: [MathReadingItem] = [w(readIdentifier(f.name, ctx: ctx))]
            if let base = f.base {
                if explicit {
                    out += [w("chỉ số")] + read(base, ctx: ctx)
                } else if let val = integerValue(base) {
                    out.append(w(Self.spell(val)))
                } else {
                    out += read(base, ctx: ctx)
                }
            }
            switch f.primes {
            case 0: break
            case 1: out.append(w("phẩy"))
            default: out += [w(Self.spell(f.primes)), w("phẩy")]
            }
            if let power = f.power { out += [w("mũ")] + read(power, ctx: ctx) }
            guard let arg else { return out }
            if case .tuple(let xs) = arg {
                let isPoint = f.name.first?.isUppercase == true
                out.append(w(isPoint ? "tọa độ" : "của"))
                return out + joined(xs.map { read($0, ctx: ctx) }, by: .punct(isPoint ? ";" : ","))
            }
            if isAtomic(arg) {
                return out + (explicit ? [w("của")] : []) + read(arg, ctx: ctx)
            }
            return out + [w("của")] + read(arg, ctx: ctx) + [.pause]
        }

        var out: [MathReadingItem]
        if f.name == "log", let base = f.base {
            out = [w(dictionary.function("logarit"))] + powerWords(f.power, ctx: ctx) + [w("cơ số")] + read(base, ctx: ctx)
            guard let arg else { return out }
            return out + [w("của")] + read(arg, ctx: ctx) + (isAtomic(arg) ? [] : [.pause])
        }
        out = [w(dictionary.function(f.name))] + powerWords(f.power, ctx: ctx)
        if let base = f.base { out += [w("trên")] + read(base, ctx: ctx) }
        guard let arg else { return out }

        // Probability operators Var(X), Cov(X, Y) read uppercase random variables as "ích lớn"
        if f.name == "Var" || f.name == "Cov" {
            if case .tuple(let xs) = arg {
                return out + [w("của")] + joined(xs.map { readRandomVariableOrExpr($0, ctx: ctx) }, by: .punct(","))
            }
            return out + [w("của")] + readRandomVariableOrExpr(arg, ctx: ctx)
        }

        // `span(u, v)` reads directly as "không gian sinh bởi u, vê" (no extra "của")
        if f.name == "span" {
            return out + read(arg, ctx: ctx)
        }

        let alwaysOf: Set<String> = ["ln", "gcd", "lcm", "det", "sgn", "rank", "tr", "ker", "Im", "dim", "max", "min"]
        if alwaysOf.contains(f.name) || f.base != nil {
            return out + [w("của")] + read(arg, ctx: ctx) + (isSimple(arg) ? [] : [.pause])
        }
        if isAtomic(arg) || isProductOfAtoms(arg) || (isSimple(arg) && !isFunction(arg)) || isSimpleFraction(arg) {
            return out + read(arg, ctx: ctx)
        }
        return out + [w("của")] + read(arg, ctx: ctx) + [.pause]
    }

    private func isSimpleFraction(_ node: MathNode) -> Bool {
        if case .fraction(let n, let d) = node { return isSimple(n) && isSimple(d) }
        return false
    }

    private func isFunction(_ node: MathNode) -> Bool {
        if case .function = node { return true }
        return false
    }

    private func powerWords(_ power: MathNode?, ctx: Context) -> [MathReadingItem] {
        guard let power else { return [] }
        switch integerValue(power) {
        case 2?: return [w(explicit ? "bình phương" : "bình")]
        case 3?: return [w("lập phương")]
        default: return [w("mũ")] + read(power, ctx: ctx)
        }
    }

    // MARK: - Integrals, Big Operators, Cases & Matrices

    private func readIntegral(_ kind: IntegralKind, _ lower: MathNode?, _ upper: MathNode?, _ body: MathNode,
                              _ variable: MathNode?, ctx: Context) -> [MathReadingItem] {
        let definite = lower != nil || upper != nil
        var out: [MathReadingItem]
        switch kind {
        case .single: out = [w(definite ? "tích phân" : "nguyên hàm")]
        case .double: out = [w("tích phân kép")]
        case .triple: out = [w("tích phân bội ba")]
        case .contour: out = [w("tích phân đường kín")]
        }
        switch (lower, upper) {
        case let (l?, u?):
            out += [w("từ")] + read(l, ctx: ctx) + [w("đến")] + read(u, ctx: ctx)
        case let (l?, nil):
            let domainWord = (kind == .double || kind == .triple) ? "trên miền" : "trên"
            out += [w(domainWord)] + read(l, ctx: ctx)
        case let (nil, u?):
            out += [w("đến")] + read(u, ctx: ctx)
        default:
            break
        }
        if body != .empty {
            out.append(w("của"))
            out += read(body, ctx: ctx)
        }
        if let variable {
            let variables: [MathNode]
            if case .juxtaposition(let vs) = variable { variables = vs } else { variables = [variable] }
            out.append(.punct(","))
            for v in variables { out += [w("đê")] + read(v, ctx: ctx) }
        }
        return out
    }

    private func readBigOperator(_ name: String, _ from: MathNode?, _ to: MathNode?, _ body: MathNode, ctx: Context) -> [MathReadingItem] {
        var out: [MathReadingItem] = [w(name)]
        switch (from, to) {
        case let (f?, t?): out += [w("từ")] + read(f, ctx: ctx) + [w("đến")] + read(t, ctx: ctx)
        case let (f?, nil): out += [w("theo")] + read(f, ctx: ctx)
        case let (nil, t?): out += [w("đến")] + read(t, ctx: ctx)
        default: break
        }
        return out + [w("của")] + read(body, ctx: ctx)
    }

    /// Reads one row of a system/aligned block, separating trailing equation tags like `(1)` cleanly.
    private func readRow(_ cells: [MathNode], ctx: Context) -> [MathReadingItem] {
        if cells.count >= 2, let tagNum = equationTagNumber(cells.last!) {
            let main = cells.dropLast().flatMap { read($0, ctx: ctx) }
            return main + [.punct(","), w("phương trình"), w(tagNum)]
        }
        return cells.flatMap { read($0, ctx: ctx) }
    }

    private func equationTagNumber(_ node: MathNode) -> String? {
        guard case .group(let inner) = node else { return nil }
        if case .number(let n) = inner { return n }
        return nil
    }

    private func readPiece(_ cells: [MathNode], ctx: Context) -> [MathReadingItem] {
        guard cells.count >= 2, !cells[1].startsWithWordsOrNothing else { return readRow(cells, ctx: ctx) }
        return read(cells[0], ctx: ctx) + [w("nếu")] + readRow(Array(cells.dropFirst()), ctx: ctx)
    }

    private func readCases(_ rows: [[MathNode]], ctx: Context) -> [MathReadingItem] {
        guard !rows.isEmpty else { return [] }
        // Fix audit §1.4.3: an aligned system (`x &= 1 + 2t`) has `row[1].startsWithRelation == true`,
        // and a tagged system (`x + y = 3 & (1)`) has `row[0].topRelation != nil` — NEITHER is piecewise!
        let alignedSystem = rows.allSatisfy { $0.count >= 2 && $0[1].startsWithRelation }
        let piecewise = !alignedSystem && rows.allSatisfy { $0.count >= 2 && $0[0].topRelation == nil }
        let relations = rows.map { $0.lazy.compactMap { $0.topRelation }.first }
        let kind: String
        if piecewise {
            kind = "trường hợp"
        } else if relations.allSatisfy({ $0 == .equals }) {
            kind = "phương trình"
        } else if relations.allSatisfy({ $0?.isInequality == true }) {
            kind = "bất phương trình"
        } else {
            kind = "dòng"
        }
        let readings = rows.map { piecewise ? readPiece($0, ctx: ctx) : readRow($0, ctx: ctx) }
        if explicit {
            var out: [MathReadingItem] = [w(piecewise ? "gồm" : "hệ gồm"), w("\(rows.count)"), w(kind), .punct(":")]
            for (n, reading) in readings.enumerated() {
                if n > 0 { out.append(.punct(";")) }
                out += [w("thứ " + Self.ordinal(n + 1)), .punct(",")] + reading
            }
            return out
        }
        var out: [MathReadingItem] = []
        if !piecewise {
            out = [w(kind == "dòng" ? "hệ" : "hệ " + kind), .punct(":")]
        }
        return out + joined(readings, by: .punct(";"))
    }

    private func readMatrix(_ rows: [[MathNode]], _ matrixStyle: MatrixStyle, ctx: Context) -> [MathReadingItem] {
        guard !rows.isEmpty else { return [] }
        if matrixStyle == .rows { return joined(rows.map { readRow($0, ctx: ctx) }, by: .punct(";")) }
        let columns = rows.map(\.count).max() ?? 0
        var out: [MathReadingItem] = [w(matrixStyle == .determinant ? "định thức" : "ma trận"),
                                      w("\(rows.count) hàng \(columns) cột"), .punct(":")]
        for (n, row) in rows.enumerated() {
            if n > 0 { out.append(.punct(";")) }
            out += [w("hàng \(n + 1)"), .punct(":")] + joined(row.map { read($0, ctx: ctx) }, by: .punct(","))
        }
        return out
    }

    // MARK: - Vietnamese numbers

    fileprivate static let digitWords = ["không", "một", "hai", "ba", "bốn", "năm", "sáu", "bảy", "tám", "chín"]

    /// 0…999 999 999 in words: 21 -> "hai mươi mốt", 105 -> "một trăm linh năm", 15 -> "mười lăm".
    static func spell(_ value: Int) -> String {
        if value == Int.min { return String(value) }
        guard value >= 0 else { return "âm " + spell(-value) }
        guard value < 1_000_000_000 else { return String(value) }
        if value == 0 { return "không" }
        var groups: [Int] = []
        var rest = value
        while rest > 0 {
            groups.append(rest % 1000)
            rest /= 1000
        }
        let scales = ["", "nghìn", "triệu"]
        var words: [String] = []
        for index in stride(from: groups.count - 1, through: 0, by: -1) {
            let group = groups[index]
            if group == 0 { continue }
            let isLeading = index == groups.count - 1
            words.append(spellHundreds(group, full: !isLeading))
            if !scales[index].isEmpty { words.append(scales[index]) }
        }
        return words.joined(separator: " ")
    }

    private static func spellHundreds(_ n: Int, full: Bool) -> String {
        let hundreds = n / 100
        let tens = (n / 10) % 10
        let units = n % 10
        var words: [String] = []
        if hundreds > 0 || full {
            words += [digitWords[hundreds], "trăm"]
        }
        if tens == 0 {
            if units > 0 {
                if !words.isEmpty { words.append("linh") }
                words.append(digitWords[units])
            }
        } else if tens == 1 {
            words.append("mười")
            if units > 0 { words.append(units == 5 ? "lăm" : digitWords[units]) }
        } else {
            words += [digitWords[tens], "mươi"]
            switch units {
            case 0: break
            case 1: words.append("mốt")
            case 5: words.append("lăm")
            default: words.append(digitWords[units])
            }
        }
        return words.joined(separator: " ")
    }

    static func ordinal(_ n: Int) -> String {
        switch n {
        case 1: return "nhất"
        case 4: return "tư"
        default: return spell(n)
        }
    }

    // MARK: - Prose

    func normalizeProse(_ text: String) -> String {
        ProseNormalizer(reader: self).normalize(text)
    }
}

// MARK: - Prose normalizer

private struct ProseNormalizer {
    let reader: VietnameseMathReader
    private var dictionary: PronunciationDictionary { reader.dictionary }

    init(reader: VietnameseMathReader) {
        self.reader = reader
    }

    private enum Token: Equatable {
        case space(String)
        case word(String)
        case number(String)
        case other(Character)
    }

    private func tokenize(_ text: String) -> [Token] {
        let chars = Array(text)
        var tokens: [Token] = []
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c.isWhitespace {
                var j = i
                while j < chars.count, chars[j].isWhitespace { j += 1 }
                tokens.append(.space(String(chars[i..<j])))
                i = j
            } else if MathLexer.isDigit(c) {
                var j = i
                while j < chars.count {
                    if MathLexer.isDigit(chars[j]) {
                        j += 1
                    } else if (chars[j] == "," || chars[j] == "."), j + 1 < chars.count, MathLexer.isDigit(chars[j + 1]) {
                        j += 1
                    } else {
                        break
                    }
                }
                tokens.append(.number(String(chars[i..<j])))
                i = j
            } else if c.isLetter {
                var j = i
                while j < chars.count {
                    if chars[j].isLetter {
                        j += 1
                    } else if chars[j] == "-" || chars[j] == "'", j + 1 < chars.count, chars[j + 1].isLetter {
                        j += 1
                    } else {
                        break
                    }
                }
                tokens.append(.word(String(chars[i..<j])))
                i = j
            } else {
                tokens.append(.other(c))
                i += 1
            }
        }
        return tokens
    }

    func normalize(_ text: String) -> String {
        let tokens = tokenize(text)
        var out = ""
        var i = 0
        func token(_ j: Int) -> Token? { j >= 0 && j < tokens.count ? tokens[j] : nil }
        while i < tokens.count {
            switch tokens[i] {
            case .space(let s):
                out += s
                i += 1
            case .other(let c):
                if c == "-" || c == "−", case .number? = token(i + 1) {
                    let before = token(i - 1)
                    let startsNumber: Bool
                    switch before {
                    case nil, .space?: startsNumber = true
                    case .other(let b)?: startsNumber = b == "(" || b == "[" || b == ":"
                    default: startsNumber = false
                    }
                    if startsNumber {
                        out += reader.style.negativeWord.word + " "
                        i += 1
                        continue
                    }
                }
                out.append(c)
                i += 1
            case .number(let raw):
                out += isSectionNumber(raw, tokens, at: i) ? raw.split(separator: ".").joined(separator: " chấm ")
                    : spokenNumber(raw)
                i += 1
                if let (spoken, used) = unitAfterNumber(tokens, from: i) {
                    out += " " + spoken
                    i += used
                }
            case .word(let word):
                if let (spoken, used) = compoundUnit(tokens, at: i) {
                    out += spoken
                    i += used
                    continue
                }
                out += spokenWord(word, before: token(i - 1), after: token(i + 1))
                i += 1
            }
        }
        return out
    }

    private static let headingWords: Set<String> = ["bài", "câu", "hình", "mục", "bảng", "trang", "chương", "phần"]
    private static let twoWordHeadings: Set<String> = ["ví dụ", "định lí", "định lý"]

    private func isSectionNumber(_ raw: String, _ tokens: [Token], at i: Int) -> Bool {
        guard raw.contains("."), !raw.contains(",") else { return false }
        guard case .space? = tokens[safe: i - 1], case .word(let last)? = tokens[safe: i - 2] else { return false }
        let smallFirst = { (word: String) in word.prefix(1).lowercased() + word.dropFirst() }
        if Self.headingWords.contains(smallFirst(last)) { return true }
        guard case .space? = tokens[safe: i - 3], case .word(let first)? = tokens[safe: i - 4] else { return false }
        return Self.twoWordHeadings.contains(smallFirst(first) + " " + last)
    }

    /// "2,5" -> "2 phẩy 5"; "2,05" -> "2 phẩy không năm"; "1.000.000" and "2.500" unchanged.
    private func spokenNumber(_ raw: String) -> String {
        let groups = raw.split(whereSeparator: { $0 == "," || $0 == "." }).map(String.init)
        let separators = raw.filter { $0 == "," || $0 == "." }
        guard !separators.isEmpty else { return raw }
        let leadOK = groups[0].count <= 3 && !(groups[0].count > 1 && groups[0].hasPrefix("0"))
        if separators.count == 1 {
            if separators == ".", leadOK, groups[1].count == 3, groups[0] != "0" { return raw }
            return groups[0] + " phẩy " + formatFractionalDigits(groups[1])
        }
        let seps = Array(separators)
        if leadOK, seps.dropLast().allSatisfy({ $0 == "." }), groups.dropFirst().dropLast().allSatisfy({ $0.count == 3 }) {
            if seps.last == ".", groups.last?.count == 3 { return raw }
            if seps.last == "," {
                return groups.dropLast().joined(separator: ".") + " phẩy " + formatFractionalDigits(groups.last ?? "")
            }
        }
        return raw
    }

    private func formatFractionalDigits(_ frac: String) -> String {
        guard frac.hasPrefix("0") && frac.count >= 2 else { return frac }
        let words = frac.compactMap { ch -> String? in
            guard let d = ch.wholeNumberValue, (0...9).contains(d) else { return nil }
            return VietnameseMathReader.digitWords[d]
        }
        return words.count == frac.count ? words.joined(separator: " ") : frac
    }

    private func unitAfterNumber(_ tokens: [Token], from start: Int) -> (String, Int)? {
        var j = start
        if case .space(let s)? = tokens[safe: j], s == " " { j += 1 }
        guard let first = tokens[safe: j] else { return nil }
        switch first {
        case .other("%"):
            return (dictionary.symbol("%"), j + 1 - start)
        case .other("°"), .other("º"):
            var spoken = dictionary.symbol("°")
            var used = j + 1 - start
            if case .word(let scale)? = tokens[safe: j + 1], scale == "C" || scale == "F" {
                spoken += " " + dictionary.letter(scale, style: reader.style.letterStyle)
                used += 1
            }
            return (spoken, used)
        case .word(let head):
            var symbol = head
            var end = j + 1
            if case .other("/")? = tokens[safe: end], case .word(let tail)? = tokens[safe: end + 1] {
                let compound = head + "/" + tail
                if isUnit(compound) || (isUnit(head) && isUnit(tail)) {
                    symbol = compound
                    end += 2
                }
            }
            if case .other(let mark)? = tokens[safe: end], mark == "²" || mark == "³" {
                symbol += mark == "²" ? "^2" : "^3"
                end += 1
            } else if case .number(let n)? = tokens[safe: end], n == "2" || n == "3",
                      MathParser.lengthUnits.contains(symbol) {
                symbol += "^" + n
                end += 1
            }
            guard isUnit(symbol) else { return nil }
            if let after = tokens[safe: end] {
                switch after {
                case .word, .number: return nil
                default: break
                }
            }
            if head.count == 1 && !symbol.contains("/") {
                guard proseSingleLetterUnits.contains(head) else { return nil }
            }
            return (dictionary.unit(symbol), end - start)
        default:
            return nil
        }
    }

    private let proseSingleLetterUnits: Set<String> = ["m", "g", "s", "l", "h", "N", "J", "W", "V", "K"]
    private let timeUnits: Set<String> = ["h", "s", "min", "ms"]

    private func compoundUnit(_ tokens: [Token], at j: Int) -> (String, Int)? {
        guard case .word(let head)? = tokens[safe: j], case .other("/")? = tokens[safe: j + 1],
              case .word(let tail)? = tokens[safe: j + 2] else { return nil }
        let symbol = head + "/" + tail
        guard isUnit(symbol), !(timeUnits.contains(head) && timeUnits.contains(tail)) else { return nil }
        for neighbour in [tokens[safe: j - 1], tokens[safe: j + 3]] {
            switch neighbour {
            case .word?, .number?, .other("/")?: return nil
            default: break
            }
        }
        return (dictionary.unit(symbol), 3)
    }

    private func isUnit(_ symbol: String) -> Bool {
        let parts = symbol.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard (1...2).contains(parts.count) else { return false }
        return parts.allSatisfy { part in
            let base = part.hasSuffix("^2") || part.hasSuffix("^3") ? String(part.dropLast(2)) : part
            return MathParser.unitSymbols.contains(base)
        }
    }

    private func spokenWord(_ word: String, before: Token?, after: Token?) -> String {
        if let custom = dictionary.override(for: word) { return custom }
        guard word.count == 1, let c = word.first, MathLexer.isASCIILetter(c) else { return word }
        let glued: (Token?) -> Bool = { token in
            switch token {
            case .number?, .word?: return true
            case .other(let o)?: return o == "-" || o == "'" || o == "’"
            default: return false
            }
        }
        if glued(before) || glued(after) { return word }
        return dictionary.letter(word, style: reader.style.letterStyle)
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        index >= 0 && index < count ? self[index] : nil
    }
}

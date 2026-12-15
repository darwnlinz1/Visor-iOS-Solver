// OpenVision - MathParser.swift
// Recursive-descent parser: MathLexer tokens -> MathNode (PLAN.md §4.3, v4.0 THPT & University).
// Never throws, never traps: unknown commands become `.unknown`, stray tokens are skipped, nesting is capped.

import Foundation

struct MathParser {
    /// The tree and what the reader could not interpret (for the debug screen).
    struct Result: Equatable, Sendable {
        var node: MathNode
        /// Unknown or unsupported command names, without the backslash ("foo").
        var warnings: [String]
    }

    static func parse(_ source: String, decimalComma: Bool = true) -> MathNode {
        parseWithDiagnostics(source, decimalComma: decimalComma).node
    }

    static func parseWithDiagnostics(_ source: String, decimalComma: Bool = true) -> Result {
        var parser = MathParser(tokens: MathLexer.tokenize(source, decimalComma: decimalComma))
        let node = parser.parseTop()
        return Result(node: node, warnings: parser.warnings)
    }

    // MARK: - Tables shared with the splitter and the readers

    /// Function names that may be written without a backslash ("sin x", "lnx"), longest first.
    static let functionNames: [String] = [
        "arccotg", "arcsin", "arccos", "arctan", "arccot", "arctg", "cotg", "sinh", "cosh", "tanh", "sin",
        "cos", "tan", "cot", "sec", "csc", "log", "exp", "max", "min", "gcd", "lcm", "det", "sgn", "lim",
        "tg", "ln", "lg",
    ]
    static let functionNameSet = Set(functionNames)

    /// University function/operator commands recognized with `\cmd`, `\text{cmd}`, `\operatorname{cmd}`,
    /// or `cmd(...)` (never accidentally triggered on bare implicit letter products like `tr` or `dim` without `(`).
    static let universityOperatorNames: Set<String> = [
        "rank", "tr", "ker", "Im", "span", "dim", "Var", "Cov", "div", "rot", "grad", "Pr",
    ]
    static let vectorCalcOperators: Set<String> = ["div", "rot", "grad"]

    /// Letters that name a function when "(" follows without a space: f(x), g(t), P(A).
    /// Other lowercase letters multiply: x(x+1), m(x-1). Every uppercase letter is a function or a
    /// point: F(x), A(1; 3).
    static let functionLetters: Set<Character> = ["f", "g", "h", "p", "q", "u", "v", "s", "y"]

    /// Uppercase single-letter names that commonly denote solution sets / domains rather than geometry points.
    private static let setOrIntervalNames: Set<String> = ["S", "D", "T"]

    /// Unit symbols recognised after a number. Compounds are built from these: "km/h", "m/s^2", "cm^2".
    static let unitSymbols: Set<String> = [
        "mm", "cm", "dm", "m", "km", "mg", "g", "kg", "ml", "mL", "l", "L", "s", "ms", "min", "h", "ha",
        "N", "kN", "J", "kJ", "W", "kW", "kWh", "Wh", "V", "mV", "kV", "A", "mA", "Hz", "kHz", "Pa", "kPa",
        "atm", "mol", "K", "cal", "kcal", "rad", "Ω",
    ]
    /// Units that can be squared or cubed (area, volume).
    static let lengthUnits: Set<String> = ["mm", "cm", "dm", "m", "km"]
    /// Single-letter units need a space before them and nothing math-like after them ("5 m").
    static let singleLetterUnits: Set<String> = ["m", "g", "s", "l", "L", "h", "N", "J", "W", "V", "A", "K"]

    static let maxDepth = 40

    // MARK: - State

    private enum Closer: Equatable {
        case brace, paren, probParen, abs, norm, setBrace, angleBracket, floor, ceil, environment
    }

    private let tokens: [MathToken]
    private var pos = 0
    private var depth = 0
    private var closers: [Closer] = []
    private var stopAtDifferential = 0
    private var colonSplits = 0
    private(set) var warnings: [String] = []

    private init(tokens: [MathToken]) {
        self.tokens = tokens
    }

    // MARK: - Token helpers

    private var atEnd: Bool { pos >= tokens.count }

    private func token(_ offset: Int = 0) -> MathToken? {
        let j = pos + offset
        return j >= 0 && j < tokens.count ? tokens[j] : nil
    }

    private func kind(_ offset: Int = 0) -> MathToken.Kind? { token(offset)?.kind }

    private func isSymbol(_ c: Character, _ offset: Int = 0) -> Bool {
        if case .symbol(let s)? = kind(offset) { return s == c }
        return false
    }

    private func isCommand(_ name: String, _ offset: Int = 0) -> Bool {
        if case .command(let n)? = kind(offset) { return n == name }
        return false
    }

    private func commandName(_ offset: Int = 0) -> String? {
        if case .command(let n)? = kind(offset) { return n }
        return nil
    }

    private mutating func advance() { if pos < tokens.count { pos += 1 } }

    private func closes(_ kind: MathToken.Kind, _ closer: Closer) -> Bool {
        switch (closer, kind) {
        case (.brace, .symbol("}")): return true
        case (.paren, .symbol(")")), (.paren, .symbol("]")): return true
        case (.probParen, .symbol(")")): return true
        case (.abs, .symbol("|")): return true
        case (.norm, .command("normbar")): return true
        case (.angleBracket, .command("rangle")): return true
        case (.floor, .command("rfloor")): return true
        case (.ceil, .command("rceil")): return true
        case (.setBrace, .command("rbrace")), (.setBrace, .command("rightdot")): return true
        case (.environment, .rowBreak), (.environment, .symbol("&")): return true
        case (.environment, .command(let n)): return n.hasPrefix("end:")
        default: return false
        }
    }

    /// True when the current token ends an enclosing construct (so this level must stop).
    private func atTerminator() -> Bool {
        guard let k = kind() else { return true }
        if case .symbol("|") = k {
            if let top = closers.last { return top == .abs || top == .setBrace || top == .probParen }
            return false
        }
        if case .command("normbar") = k {
            return closers.last == .norm
        }
        if case .command("mid") = k, closers.contains(.setBrace) || closers.last == .probParen {
            return true
        }
        if case .symbol(":") = k, closers.last == .setBrace { return true }
        return closers.contains { closes(k, $0) }
    }

    /// Tokens that can never start an operand and only make sense after one.
    private func isStrayToken(_ k: MathToken.Kind) -> Bool {
        switch k {
        case .rowBreak: return true
        case .symbol(let c): return [")", "]", "}", "&", "!", "'", "%", ".", "|", "^", "_"].contains(c)
        case .command(let n):
            return n.hasPrefix("end:")
                || ["rbrace", "rightdot", "choose", "mid", "rangle", "rfloor", "rceil"].contains(n)
        default: return false
        }
    }

    // MARK: - Entry

    private mutating func parseTop() -> MathNode {
        if let node = parseNamingColon() { return node }
        if let node = parseQuantifierColon() { return node }
        return parseItems()
    }

    private mutating func parseItems() -> MathNode {
        var items: [MathNode] = []
        while !atEnd {
            let start = pos
            let node = parseList()
            if node != .empty { items.append(node) }
            if !atEnd && pos == start { advance() }
            else if !atEnd, let k = kind(), isStrayToken(k) { advance() }
        }
        switch items.count {
        case 0: return .empty
        case 1: return items[0]
        default: return .juxtaposition(items)
        }
    }

    // MARK: - Colons that are not division

    private func isNamingRelation(_ kind: MathToken.Kind) -> Bool {
        switch kind {
        case .symbol("="), .symbol("<"), .symbol(">"),
             .command("le"), .command("ge"), .command("neq"), .command("mapsto"):
            return true
        default:
            return false
        }
    }

    /// `d: x + 2y - 3 = 0`, `\Delta: …`, `(P): 2x - y + z = 0`, `(Oxy): z = 0`, `(ABC): x + y + z - 1 = 0`,
    /// `f: x \mapsto x^2`: a name, a colon read as a pause, then an equation or mapping.
    private mutating func parseNamingColon() -> MathNode? {
        let inBrackets: Bool
        switch (kind(), kind(1)) {
        case (.letter("d")?, _), (.letter("f")?, _), (.letter("g")?, _), (.greek("Delta")?, _):
            inBrackets = false
        case (.symbol("(")?, .letter?), (.symbol("(")?, .greek?):
            inBrackets = true
        default:
            return nil
        }
        let saved = (pos, warnings)
        let name = parsePostfix()
        let isName: Bool
        if inBrackets {
            if case .group(let inner) = name { isName = isNamePart(inner, anyLetter: true) } else { isName = false }
        } else {
            isName = isNamePart(name, anyLetter: false)
        }
        guard isName, isSymbol(":"), tokens[(pos + 1)...].contains(where: { isNamingRelation($0.kind) }) else {
            (pos, warnings) = saved
            return nil
        }
        // For bare `f:` / `g:`, require `\mapsto` or `->` so `f : 2 = 3` remains division.
        if !inBrackets, case .identifier(let idName) = name, idName == "f" || idName == "g" {
            let hasMap = tokens[(pos + 1)...].contains { $0.kind == .command("mapsto") || $0.kind == .command("to") }
            guard hasMap else { (pos, warnings) = saved; return nil }
        }
        advance()  // ":"
        return .list([name, parseItems()], separator: ":")
    }

    /// `d`, `d_1`, `d'`, `\Delta_2`, or inside brackets `(P)`, `(C)`, `(\alpha)`, `(Oxy)`, `(Oxz)`, `(ABC)`, `(P')`, `(P_1)`.
    private func isNamePart(_ node: MathNode, anyLetter: Bool) -> Bool {
        let isLetter = { (name: String) -> Bool in
            anyLetter ? name.count == 1 || MathLexer.greekLetterNames.contains(name)
                      : name == "d" || name == "Delta" || name == "f" || name == "g"
        }
        switch node {
        case .identifier(let name):
            return isLetter(name)
        case .subscript(.identifier(let name), let sub):
            return isLetter(name) && sub.isAtomicTerm
        case .function(let f, nil):
            return f.primes > 0 && f.power == nil && f.base == nil && isLetter(f.name)
        case .juxtaposition(let xs) where anyLetter && (2...4).contains(xs.count):
            // Multi-letter 3D planes: (Oxy), (Oxz), (Oyz), (ABC), (SAB), (ABCD).
            return xs.allSatisfy { item in
                if case .identifier(let n) = item { return n.count == 1 }
                return false
            }
        default:
            return false
        }
    }

    /// `\exists x \in \mathbb{R}: x^2 < 0` and `\forall x \in \mathbb{R}: x^2 \ge 0`.
    private mutating func parseQuantifierColon() -> MathNode? {
        guard colonSplits < 8 else { return nil }
        var nesting = 0
        var quantifier: String?
        for (j, token) in tokens.enumerated() {
            switch token.kind {
            case .symbol("{"), .symbol("("), .symbol("["), .command("lbrace"), .command("leftdot"):
                nesting += 1
            case .symbol("}"), .symbol(")"), .symbol("]"), .command("rbrace"), .command("rightdot"):
                nesting = max(0, nesting - 1)
            case .command(let name) where name.hasPrefix("begin:"):
                nesting += 1
            case .command(let name) where name.hasPrefix("end:"):
                nesting = max(0, nesting - 1)
            case .command(let name) where nesting == 0 && ["forall", "exists", "nexists"].contains(name):
                quantifier = name
            case .symbol(":") where nesting == 0:
                guard let quantifier else { return nil }
                let clause = parseSlice(tokens[..<j])
                let rest = parseSlice(tokens[(j + 1)...])
                pos = tokens.count
                if quantifier == "forall" { return .list([clause, rest], separator: ",") }
                return .binary(.suchThat, clause, rest)
            default:
                break
            }
        }
        return nil
    }

    private mutating func parseSlice(_ slice: ArraySlice<MathToken>) -> MathNode {
        var parser = MathParser(tokens: Array(slice))
        parser.colonSplits = colonSplits + 1
        let node = parser.parseTop()
        warnings += parser.warnings
        return node
    }

    // MARK: - Precedence levels

    private mutating func parseList() -> MathNode {
        let first = parseLogic()
        var items = first == .empty ? [] : [first]
        var separator: Character?
        while let k = kind(), case .symbol(let c) = k, c == "," || c == ";", !atTerminator() {
            if separator == nil { separator = c }
            advance()
            let item = parseLogic()
            if item != .empty { items.append(item) }
        }
        if let separator, items.count > 1 { return .list(items, separator: separator) }
        return items.first ?? .empty
    }

    private func logicOperator() -> BinaryOperator? {
        switch commandName() {
        case "Rightarrow": return .implies
        case "Leftarrow": return .impliedBy
        case "Leftrightarrow": return .iff
        case "land": return .and
        case "lor": return .or
        default: return nil
        }
    }

    private mutating func parseLogic() -> MathNode {
        var left = parseRelation()
        while let op = logicOperator() {
            advance()
            let right = parseRelation()
            left = .binary(op, left, right)
        }
        return left
    }

    private func relationOperator() -> BinaryOperator? {
        guard let k = kind() else { return nil }
        switch k {
        case .symbol("="): return .equals
        case .symbol("<"): return .less
        case .symbol(">"): return .greater
        case .command(let n):
            switch n {
            case "neq": return .notEqual
            case "le": return .lessEqual
            case "ge": return .greaterEqual
            case "approx": return .approx
            case "in": return .elementOf
            case "notin": return .notElementOf
            case "subset": return .subset
            case "nsubset": return .notSubset
            case "supset": return .superset
            case "perp": return .perpendicular
            case "parallel": return .parallel
            case "nparallel": return .notParallel
            case "sim": return .similar
            case "cong": return .congruent
            case "equiv": return .equivalent
            case "nequiv": return .notEquivalent
            case "to": return .tendsTo
            case "mapsto": return .mapsTo
            case "mid": return (closers.contains(.setBrace) || closers.last == .probParen) ? nil : .suchThat
            default: return nil
            }
        default: return nil
        }
    }

    private mutating func parseRelation() -> MathNode {
        var left = parseEvaluated()
        var operand = left
        while true {
            if isCommand("xrightarrow") {
                advance()
                // Skip optional [below]
                if isSymbol("[") {
                    advance()
                    closers.append(.paren)
                    _ = parseList()
                    closers.removeLast()
                    if isSymbol("]") { advance() }
                }
                let label = parseArgument()
                let right = parseEvaluated()
                left = .annotatedArrow(left, label: label, right)
                operand = right
                continue
            }
            guard let op = relationOperator() else { break }
            advance()
            var right = parseEvaluated()
            if op == .equals, case .interval(false, let a, let b, false) = left,
               case .interval(false, let c, let d, false) = right {
                left = .tuple([a, b])
                right = .tuple([c, d])
            } else if op == .equals, isPointOrVector(operand), case .interval(false, let a, let b, false) = right,
                      !isInfinity(a), !isInfinity(b) {
                // \vec{u} = (1; 2), M = (1; 2), A' = (1; 2), A_1 = (1; 2): coordinates, not an open interval.
                // S = (2; +\infty) and D = (1; +\infty) stay intervals.
                right = .tuple([a, b])
            }
            left = .binary(op, left, right)
            operand = right
        }
        return left
    }

    private func isPointOrVector(_ node: MathNode) -> Bool {
        switch node {
        case .vector:
            return true
        case .identifier(let name):
            guard name.count == 1, let first = name.first, first.isUppercase else { return false }
            return !Self.setOrIntervalNames.contains(name)
        case .subscript(.identifier(let name), _):
            guard name.count == 1, let first = name.first, first.isUppercase else { return false }
            return !Self.setOrIntervalNames.contains(name)
        case .function(let f, nil):
            guard f.name.count == 1, let first = f.name.first, first.isUppercase else { return false }
            return !Self.setOrIntervalNames.contains(f.name)
        default:
            return false
        }
    }

    private func isInfinity(_ node: MathNode) -> Bool {
        switch node {
        case .symbol("infty"), .unary(.plus, .symbol("infty")), .unary(.minus, .symbol("infty")): return true
        default: return false
        }
    }

    /// An additive expression, optionally followed by an evaluation bar `\Big|_a^b` (including inside `|...|`
    /// such as `\left| \left. F(x) \right|_0^1 \right|` when another closing `|` follows!).
    private mutating func parseEvaluated() -> MathNode {
        let node = parseAdditive()
        guard isSymbol("|"), isEvaluationBarHere() else { return node }
        advance()
        let (lower, upper) = parseScripts()
        return .evaluation(node, lower: lower, upper: upper)
    }

    private func isEvaluationBarHere() -> Bool {
        guard isSymbol("|") else { return false }
        let hasLower = isSymbol("_", 1)
        let hasUpper = isSymbol("^", 1)
        guard hasLower || hasUpper else { return false }
        if closers.last != .abs { return true }
        // Inside `|...|`: only treat `|_a^b` as an evaluation bar if `_` follows AND another closing `|`
        // appears later for the outer `.abs` (so `|x|^2` closes `.abs` first!).
        guard hasLower else { return false }
        var j = pos + 1
        var braceDepth = 0
        while j < tokens.count {
            switch tokens[j].kind {
            case .symbol("{"): braceDepth += 1
            case .symbol("}"): braceDepth = max(0, braceDepth - 1)
            case .symbol("|") where braceDepth == 0: return true
            default: break
            }
            j += 1
        }
        return false
    }

    private func additiveOperator() -> BinaryOperator? {
        guard let k = kind() else { return nil }
        switch k {
        case .symbol("+"): return .plus
        case .symbol("-"): return .minus
        case .command("pm"): return .plusMinus
        case .command("mp"): return .minusPlus
        case .command("cup"): return .union
        case .command("cap"): return .intersection
        case .command("setminus"): return .setMinus
        default: return nil
        }
    }

    private mutating func parseAdditive() -> MathNode {
        var left = parseMultiplicative()
        while let op = additiveOperator() {
            advance()
            let right = parseMultiplicative()
            left = .binary(op, left, right)
        }
        return left
    }

    private func multiplicativeOperator() -> BinaryOperator? {
        guard let k = kind() else { return nil }
        switch k {
        case .symbol("*"): return .times
        case .symbol("/"): return .slash
        case .symbol(":"): return closers.last == .setBrace ? nil : .divide
        case .command("times"): return .times
        case .command("div"): return .divide
        case .command("circ"): return .compose
        default: return nil
        }
    }

    private mutating func parseMultiplicative() -> MathNode {
        var left = parseUnary()
        while let op = multiplicativeOperator() {
            advance()
            let right = parseUnary()
            left = .binary(op, left, right)
        }
        return left
    }

    private mutating func parseUnary() -> MathNode {
        let op: UnaryOperator?
        switch kind() {
        case .symbol("-")?: op = .minus
        case .symbol("+")?: op = .plus
        case .command("pm")?: op = .plusMinus
        case .command("mp")?: op = .minusPlus
        default: op = nil
        }
        guard let op else { return parseJuxtaposition() }
        advance()
        guard depth < Self.maxDepth else { return .unary(op, .empty) }
        depth += 1
        defer { depth -= 1 }
        return .unary(op, parseUnary())
    }

    // MARK: - Juxtaposition (implicit multiplication)

    private func isFunctionCommand(_ name: String) -> Bool {
        Self.functionNameSet.contains(name)
            || Self.universityOperatorNames.contains(name)
            || ["int", "iint", "iiint", "oint", "sum", "prod"].contains(name)
    }

    private func canStartPrimary(continuing: Bool) -> Bool {
        guard let k = kind() else { return false }
        if case .symbol("|") = k {
            if isEvaluationBarHere() { return false }
            return continuing ? !atTerminator() : true
        }
        if case .command("normbar") = k {
            return continuing ? !atTerminator() : true
        }
        guard !atTerminator() else { return false }
        switch k {
        case .number, .letter, .greek, .word, .text: return true
        case .rowBreak: return false
        case .symbol(let c):
            switch c {
            case "(", "[", "{": return true
            default: return false
            }
        case .command(let n):
            if n.hasPrefix("end:") { return false }
            if ["rbrace", "rightdot", "rangle", "rfloor", "rceil", "choose", "mid",
                "times", "div", "circ", "pm", "mp", "cup", "cap", "setminus",
                "neq", "le", "ge", "approx", "in", "notin", "subset", "nsubset", "supset",
                "perp", "parallel", "nparallel", "sim", "cong", "equiv", "nequiv",
                "to", "mapsto", "xrightarrow", "Rightarrow", "Leftarrow", "Leftrightarrow",
                "land", "lor"].contains(n) {
                return false
            }
            return true
        }
    }

    private mutating func parseJuxtaposition(stopAtFunctions: Bool = false) -> MathNode {
        var factors: [MathNode] = []
        while canStartPrimary(continuing: !factors.isEmpty) {
            if stopAtDifferential > 0, isDifferentialAhead() { break }
            if stopAtFunctions, !factors.isEmpty, startsFunction() { break }
            let start = pos
            let factor = parsePostfix()
            if pos == start { advance(); continue }
            if factor != .empty { factors.append(factor) }
            if case .number = factor, let unit = parseUnitAfterNumber() {
                factors.append(unit)
            }
        }
        switch factors.count {
        case 0: return .empty
        case 1: return factors[0]
        default: return .juxtaposition(factors)
        }
    }

    private func startsFunction() -> Bool {
        if let n = commandName() { return isFunctionCommand(n) || n == "lim" }
        if case .letter = kind() { return letterRunFunctionName() != nil }
        return false
    }

    private func letterRun() -> [Character] {
        var run: [Character] = []
        var j = pos
        while j < tokens.count, run.count < 8, case .letter(let c) = tokens[j].kind, j == pos || !tokens[j].spaceBefore {
            run.append(c)
            j += 1
        }
        return run
    }

    private func letterRunFunctionName() -> String? {
        let run = String(letterRun())
        if let standard = Self.functionNames.first(where: { run.hasPrefix($0) }) { return standard }
        // University bare operator names only match when directly followed by "(" (e.g. `rank(A)`, `Var(X)`).
        if Self.universityOperatorNames.contains(run),
           case .symbol("(")? = kind(run.count),
           !(token(run.count)?.spaceBefore ?? true) {
            return run
        }
        return nil
    }

    private func isDifferentialAhead() -> Bool {
        let isD: Bool
        switch kind() {
        case .letter("d")?: isD = true
        case .text(let t, _)? where t.trimmingCharacters(in: .whitespaces) == "d": isD = true
        default: isD = false
        }
        guard isD, let next = token(1) else { return false }
        switch next.kind {
        case .letter, .greek: break
        default: return false
        }
        guard let after = token(2) else { return true }
        switch after.kind {
        case .letter("d"): return true
        case .symbol(let c): return ["=", "<", ">", "+", "-", ",", ";", ")", "]", "}", "|", "&"].contains(c)
        case .rowBreak: return true
        case .command(let n):
            return n.hasPrefix("end:") || relationCommands.contains(n) || n == "rightdot" || n == "rbrace"
        case .text(let t, _): return t.trimmingCharacters(in: .whitespaces) == "d" || after.spaceBefore
        default: return after.spaceBefore && (token(0)?.spaceBefore ?? false)
        }
    }

    private let relationCommands: Set<String> = [
        "neq", "le", "ge", "approx", "in", "notin", "subset", "nsubset", "supset",
        "perp", "parallel", "nparallel", "sim", "cong", "equiv", "nequiv",
        "to", "mapsto", "Rightarrow", "Leftarrow", "Leftrightarrow", "pm", "mp",
    ]

    // MARK: - Postfix

    private mutating func parsePostfix() -> MathNode {
        var base = parsePrimary()
        while let k = kind() {
            if case .symbol("^") = k {
                advance()
                base = makePower(base, parseScriptArgument())
            } else if case .symbol("_") = k {
                advance()
                let sub = parseScriptArgument()
                // Subscripted point or function: `A_1(1; 2)`, `M_0(1; 2; 3)`, `f_1(x)`.
                if case .identifier(let name) = base, name.count == 1, let ch = name.first,
                   isSymbol("("), !(token()?.spaceBefore ?? true),
                   ch.isUppercase || Self.functionLetters.contains(ch) {
                    base = .function(MathFunction(name: name, base: sub), parseCallArguments())
                } else {
                    base = .subscript(base, sub)
                }
            } else if case .symbol("!") = k {
                advance()
                base = .unary(.factorial, base)
            } else if case .symbol("%") = k {
                advance()
                base = .unary(.percent, base)
            } else if case .symbol("'") = k {
                var primes = 0
                while isSymbol("'") { primes += 1; advance() }
                base = makePrime(base, primes)
            } else if case .command("prime") = k {
                advance()
                base = makePrime(base, 1)
            } else {
                break
            }
        }
        return combinationIfAny(base)
    }

    private mutating func makePower(_ base: MathNode, _ exponent: MathNode) -> MathNode {
        // Higher-order derivative: `f^{(n)}(x)`, `y^{(4)}`, `g^{(k)}(t)`.
        if case .identifier(let name) = base, name.count == 1,
           case .group(let order) = exponent, order != .empty {
            let hasCallArg = isSymbol("(") && !(token()?.spaceBefore ?? true)
            if hasCallArg {
                let arg = parseCallArguments()
                return .higherDerivative(function: base, order: order, argument: arg)
            }
            if ["f", "g", "h", "y", "u", "v"].contains(name) {
                return .higherDerivative(function: base, order: order, argument: nil)
            }
        }
        switch exponent {
        case .symbol("circ"):
            return .unary(.degree, base)
        case .identifier("o") where isNumber(base):
            return .unary(.degree, base)
        case .symbol("prime"):
            return makePrime(base, 1)
        default:
            return .power(base, exponent)
        }
    }

    private func isNumber(_ node: MathNode) -> Bool {
        if case .number = node { return true }
        return false
    }

    private mutating func makePrime(_ base: MathNode, _ primes: Int) -> MathNode {
        switch base {
        case .identifier(let name):
            let f = MathFunction(name: name, primes: primes)
            if isSymbol("("), !(token()?.spaceBefore ?? true) {
                return .function(f, parseCallArguments())
            }
            return .function(f, nil)
        case .function(var f, let arg) where f.power == nil && f.base == nil && f.name.count == 1:
            f.primes += primes
            return .function(f, arg)
        case .number:
            return base
        default:
            return .function(MathFunction(name: "", primes: primes), base)
        }
    }

    private func combinationIfAny(_ node: MathNode) -> MathNode {
        if case .power(.subscript(.identifier(let name), let n), let k) = node {
            if name == "C" { return .combination(n: n, k: k) }
            if name == "A" { return .arrangement(n: n, k: k) }
        }
        if case .subscript(.power(.identifier(let name), let k), let n) = node {
            if name == "C" { return .combination(n: n, k: k) }
            if name == "A" { return .arrangement(n: n, k: k) }
        }
        return node
    }

    private mutating func parseScriptArgument() -> MathNode {
        guard let k = kind() else { return .empty }
        switch k {
        case .symbol("{"):
            if isSymbol("}", 2), let name = commandName(1), name == "circ" || name == "prime" {
                pos += 3
                return .symbol(name)
            }
            return parseBraced()
        case .symbol("-"), .symbol("+"):
            let op: UnaryOperator = isSymbol("-") ? .minus : .plus
            advance()
            if canStartPrimary(continuing: false) { return .unary(op, parsePrimary()) }
            return .unary(op, .empty)
        case .command("circ"):
            advance()
            return .symbol("circ")
        case .command("prime"), .symbol("'"):
            advance()
            return .symbol("prime")
        case .symbol("*"):
            advance()
            return .symbol("*")
        case .number(let n):
            advance()
            return .number(n)
        case .letter(let c):
            advance()
            return .identifier(String(c))
        case .greek(let g):
            advance()
            return .identifier(g)
        default:
            if canStartPrimary(continuing: false) { return parsePrimary() }
            return .empty
        }
    }

    private mutating func parseScripts() -> (MathNode?, MathNode?) {
        var lower: MathNode?
        var upper: MathNode?
        while true {
            if isSymbol("_"), lower == nil {
                advance()
                lower = parseScriptArgument()
            } else if isSymbol("^"), upper == nil {
                advance()
                upper = parseScriptArgument()
            } else {
                break
            }
        }
        return (lower, upper)
    }

    // MARK: - Primary

    private mutating func parsePrimary() -> MathNode {
        guard let k = kind() else { return .empty }
        guard depth < Self.maxDepth else {
            advance()
            return .empty
        }
        depth += 1
        defer { depth -= 1 }

        switch k {
        case .number(let n):
            advance()
            return .number(n)
        case .letter:
            return parseLetters()
        case .greek(let g):
            advance()
            if g == "Delta", let points = trianglePointsAfterDelta() { return .triangle(points) }
            return .identifier(g)
        case .word(let w):
            advance()
            return .text(w)
        case .text(let content, let style):
            advance()
            return textNode(content, style)
        case .symbol("("), .symbol("["):
            return parseParenthesized()
        case .symbol("{"):
            return parseBraced()
        case .symbol("|"):
            return parseAbs()
        case .command(let name):
            return parseCommand(name)
        default:
            advance()
            return .empty
        }
    }

    private mutating func textNode(_ content: String, _ style: MathToken.TextStyle) -> MathNode {
        let trimmed = content.trimmingCharacters(in: .whitespaces)
        if Self.vectorCalcOperators.contains(trimmed) {
            let arg = parseTerm()
            return .vectorOp(trimmed, arg)
        }
        if Self.universityOperatorNames.contains(trimmed) {
            return parseFunctionTail(MathFunction(name: trimmed))
        }
        switch style {
        case .words:
            return .text(content)
        case .roman:
            if trimmed.count == 1, let c = trimmed.first, MathLexer.isASCIILetter(c) { return .identifier(trimmed) }
            if Self.unitSymbols.contains(trimmed) { return .unit(trimmed) }
            return .text(trimmed)
        case .operatorName:
            return parseFunctionTail(MathFunction(name: trimmed))
        }
    }

    private mutating func parseLetters() -> MathNode {
        if let name = letterRunFunctionName() {
            for _ in 0..<name.count { advance() }
            if name == "lim" { return parseLimitTail() }
            if Self.vectorCalcOperators.contains(name) {
                return .vectorOp(name, parseCallArguments())
            }
            return parseFunctionTail(MathFunction(name: name))
        }
        guard case .letter(let c)? = kind() else { advance(); return .empty }
        advance()
        let identifier = MathNode.identifier(String(c))

        // Distance notation: `d(A; (P))`, `d(M; d)`, `d(A, B)`.
        if c == "d", isSymbol("("), !(token()?.spaceBefore ?? true) {
            let saved = (pos, warnings)
            let arg = parseCallArguments()
            if case .tuple(let xs) = arg, xs.count == 2 {
                return .distance(xs[0], xs[1])
            }
            (pos, warnings) = saved
            return identifier
        }

        // Expectation `E[X]`.
        if c == "E", isSymbol("["), !(token()?.spaceBefore ?? true) {
            let inner = parseParenthesized().unwrappingGroups
            return .expectation(inner)
        }

        // Conditional probability `P(A | B)` / `P(A \mid B)` or regular `P(A)`.
        if c == "P", isSymbol("("), !(token()?.spaceBefore ?? true) {
            return parseProbabilityCall(name: "P")
        }

        // f(x), g(t), A(1; 3): a call when "(" follows without a space.
        if isSymbol("("), !(token()?.spaceBefore ?? true), Self.functionLetters.contains(c) || c.isUppercase {
            return .function(MathFunction(name: String(c)), parseCallArguments())
        }
        return identifier
    }

    /// Parses `P(A | B)`, `P(A \mid B)`, `P(\overline{A})`, `P(1; 2)`.
    private mutating func parseProbabilityCall(name: String) -> MathNode {
        advance() // "("
        let savedStop = stopAtDifferential
        stopAtDifferential = 0
        closers.append(.probParen)
        defer {
            closers.removeLast()
            stopAtDifferential = savedStop
        }
        let first = parseLogic()
        if isSymbol("|") || isCommand("mid") {
            advance()
            let condition = parseList()
            if isSymbol(")") { advance() }
            return .conditionalProb(first, condition)
        }
        // Multiple items like `P(1; 2)` (a point named P!)
        if isSymbol(";") || isSymbol(",") {
            var items = first == .empty ? [] : [first]
            while isSymbol(";") || isSymbol(",") {
                advance()
                let next = parseLogic()
                if next != .empty { items.append(next) }
            }
            if isSymbol(")") { advance() }
            return .function(MathFunction(name: name), .tuple(items))
        }
        if isSymbol(")") { advance() }
        return .function(MathFunction(name: name), first)
    }

    private mutating func parseCallArguments() -> MathNode {
        let node = parseParenthesized()
        switch node {
        case .group(let inner): return inner
        case .interval(_, let a, let b, _): return .tuple([a, b])
        default: return node
        }
    }

    private mutating func parseBraced() -> MathNode {
        advance()
        let savedStop = stopAtDifferential
        stopAtDifferential = 0
        closers.append(.brace)
        defer {
            closers.removeLast()
            stopAtDifferential = savedStop
        }
        var parts: [MathNode] = []
        while !atEnd {
            if isSymbol("}") { advance(); break }
            var node = parseList()
            if isCommand("choose") {
                advance()
                node = .combination(n: node, k: parseList())
            }
            if node != .empty { parts.append(node) }
            if isSymbol("}") { advance(); break }
            if atEnd || leaveOrSkipStray() { break }
        }
        switch parts.count {
        case 0: return .empty
        case 1: return parts[0]
        default: return .juxtaposition(parts)
        }
    }

    private mutating func leaveOrSkipStray() -> Bool {
        guard let k = kind() else { return true }
        if closers.dropLast().contains(where: { closes(k, $0) }) { return true }
        advance()
        return false
    }

    private mutating func parseAbs() -> MathNode {
        advance()  // "|"
        closers.append(.abs)
        let content = parseList()
        closers.removeLast()
        if isSymbol("|") { advance() }
        return .abs(content)
    }

    private mutating func parseNorm() -> MathNode {
        advance()  // normbar
        closers.append(.norm)
        let content = parseList()
        closers.removeLast()
        if isCommand("normbar") { advance() }
        var p: MathNode? = nil
        if isSymbol("_") {
            advance()
            p = parseScriptArgument()
        }
        return .norm(content, p: p)
    }

    private mutating func parseInnerProduct() -> MathNode {
        advance()  // langle
        let savedStop = stopAtDifferential
        stopAtDifferential = 0
        closers.append(.angleBracket)
        defer {
            closers.removeLast()
            stopAtDifferential = savedStop
        }
        var items: [MathNode] = []
        while !atEnd {
            let elem = parseLogic()
            if elem != .empty { items.append(elem) }
            if isSymbol(",") || isSymbol(";") { advance(); continue }
            if isCommand("rangle") || atEnd || leaveOrSkipStray() { break }
        }
        if isCommand("rangle") { advance() }
        if items.count == 2 { return .innerProduct(items[0], items[1]) }
        if items.count == 1 { return .group(items[0]) }
        return .tuple(items)
    }

    private mutating func parseParenthesized() -> MathNode {
        let opensSquare = isSymbol("[")
        advance()
        let savedStop = stopAtDifferential
        stopAtDifferential = 0
        defer { stopAtDifferential = savedStop }

        if let env = commandName(), env.hasPrefix("begin:") {
            let rows = parseEnvironmentRows()
            if isCommand("rightdot") {
                advance()
                return opensSquare ? .alternatives(rows) : .matrix(rows, style: .matrix)
            }
            if isSymbol(")") || isSymbol("]") { advance() }
            return .matrix(rows, style: .matrix)
        }

        closers.append(.paren)
        var elements: [MathNode] = []
        var separator: Character?
        while true {
            let element = parseLogic()
            elements.append(element)
            if let k = kind(), case .symbol(let c) = k, c == ";" || c == "," {
                if separator == nil { separator = c }
                advance()
                continue
            }
            if atEnd || isSymbol(")") || isSymbol("]") || leaveOrSkipStray() { break }
        }
        closers.removeLast()

        var closesSquare = false
        if isSymbol(")") { advance() } else if isSymbol("]") { closesSquare = true; advance() }
        let items = elements.filter { $0 != .empty }

        if items.count <= 1 {
            let inner = items.first ?? .empty
            if opensSquare, closesSquare, isSymbol("_") || isSymbol("^") {
                let (lower, upper) = parseScripts()
                return .evaluation(inner, lower: lower, upper: upper)
            }
            return .group(inner)
        }
        // Vietnamese cross product `[\vec{u}, \vec{v}]` (two vectors in square brackets).
        if opensSquare && closesSquare && items.count == 2,
           case .vector = items[0], case .vector = items[1] {
            return .crossProduct(items[0], items[1])
        }
        if items.count == 2, separator == ";" || opensSquare || closesSquare {
            return .interval(lowerClosed: opensSquare, items[0], items[1], upperClosed: closesSquare)
        }
        return .tuple(items)
    }

    private mutating func parseSetLiteral() -> MathNode {
        advance()  // \{
        let savedStop = stopAtDifferential
        stopAtDifferential = 0
        defer { stopAtDifferential = savedStop }

        if let env = commandName(), env.hasPrefix("begin:") {
            let rows = parseEnvironmentRows()
            if isCommand("rightdot") || isCommand("rbrace") { advance() }
            return .cases(rows)
        }

        closers.append(.setBrace)
        var elements: [MathNode] = []
        var builder: MathNode?
        while !atEnd {
            let element = parseLogic()
            if element != .empty { elements.append(element) }
            if isSymbol(";") || isSymbol(",") { advance(); continue }
            if isCommand("mid") || isSymbol("|") || isSymbol(":") {
                advance()
                builder = parseList()
                break
            }
            if isCommand("rbrace") || isCommand("rightdot") || atEnd || leaveOrSkipStray() { break }
        }
        closers.removeLast()
        if isCommand("rbrace") || isCommand("rightdot") { advance() }
        if let builder {
            let subject: MathNode = elements.count == 1 ? elements[0] : .juxtaposition(elements)
            return .setBuilder(subject, builder)
        }
        return .set(elements)
    }

    private mutating func parseEnvironmentRows() -> [[MathNode]] {
        advance()  // begin:…
        closers.append(.environment)
        defer { closers.removeLast() }
        var rows: [[MathNode]] = [[]]
        while !atEnd {
            let cell = parseList()
            rows[rows.count - 1].append(cell)
            guard let k = kind() else { break }
            if case .symbol("&") = k {
                advance()
            } else if case .rowBreak = k {
                advance()
                rows.append([])
            } else if case .command(let n) = k, n.hasPrefix("end:") {
                advance()
                break
            } else if leaveOrSkipStray() {
                break
            }
        }
        return rows
            .map { row in row.filter { $0 != .empty } }
            .filter { !$0.isEmpty }
    }

    // MARK: - Commands

    private mutating func parseArgument() -> MathNode {
        guard let k = kind(), !atTerminator() else { return .empty }
        switch k {
        case .symbol("{"):
            return parseBraced()
        case .number(let n):
            advance()
            return .number(n)
        case .letter(let c):
            advance()
            return .identifier(String(c))
        case .greek(let g):
            advance()
            return .identifier(g)
        default:
            if canStartPrimary(continuing: false) { return parsePostfix() }
            return .empty
        }
    }

    private mutating func parseCommand(_ name: String) -> MathNode {
        switch name {
        case "frac":
            advance()
            let warnBaseline = warnings.count
            let numerator = parseArgument()
            let denominator = parseArgument()
            if let partial = tryMakePartialDerivative(numerator: numerator, denominator: denominator) {
                // Valid partial derivative: remove any `"partial"` warnings added while parsing it.
                if warnings.count > warnBaseline {
                    warnings = Array(warnings[..<warnBaseline])
                        + warnings[warnBaseline...].filter { $0 != "partial" }
                }
                return partial
            }
            if let leibniz = tryMakeLeibnizDerivative(numerator: numerator, denominator: denominator) {
                return leibniz
            }
            return .fraction(numerator, denominator)
        case "sqrt":
            advance()
            var index: MathNode?
            if isSymbol("[") {
                advance()
                closers.append(.paren)
                index = parseList()
                closers.removeLast()
                if isSymbol("]") { advance() }
            }
            return .root(index: index, parseArgument())
        case "binom":
            advance()
            let n = parseArgument()
            let k = parseArgument()
            return .combination(n: n, k: k)
        case "vec":
            advance()
            return .vector(parseArgument())
        case "widehat":
            advance()
            return .angle(parseArgument())
        case "hat":
            advance()
            let arg = parseArgument()
            if isThreeUppercasePoints(arg) { return .angle(arg) }
            return .hat(arg)
        case "overline":
            advance()
            return .overline(parseArgument())
        case "mathbf":
            advance()
            return parseArgument()
        case "cancel":
            advance()
            return .cancelled(parseArgument())
        case "underbrace":
            advance()
            let body = parseArgument()
            var label: MathNode? = nil
            if isSymbol("_") {
                advance()
                label = parseScriptArgument()
            }
            return .underbrace(body, label: label)
        case "overbrace":
            advance()
            let body = parseArgument()
            var label: MathNode? = nil
            if isSymbol("^") {
                advance()
                label = parseScriptArgument()
            }
            return .overbrace(body, label: label)
        case "stackrel":
            advance()
            let top = parseArgument()
            let base = parseArgument()
            return .stacked(top: top, base: base)
        case "normbar":
            return parseNorm()
        case "langle":
            return parseInnerProduct()
        case "lfloor":
            advance()
            closers.append(.floor)
            let inner = parseList()
            closers.removeLast()
            if isCommand("rfloor") { advance() }
            return .floor(inner)
        case "lceil":
            advance()
            closers.append(.ceil)
            let inner = parseList()
            closers.removeLast()
            if isCommand("rceil") { advance() }
            return .ceil(inner)
        case "angle":
            advance()
            return .angle(parsePointNames())
        case "triangle":
            advance()
            return .triangle(parsePointNames())
        case "mathbb":
            advance()
            let arg = parseArgument()
            if case .identifier(let letter) = arg {
                if letter == "E", (isSymbol("[") || isSymbol("(")), !(token()?.spaceBefore ?? true) {
                    let inner = parseParenthesized().unwrappingGroups
                    return .expectation(inner)
                }
                if letter == "P", isSymbol("("), !(token()?.spaceBefore ?? true) {
                    return parseProbabilityCall(name: "P")
                }
                if let set = ["R": "ℝ", "N": "ℕ", "Z": "ℤ", "Q": "ℚ", "C": "ℂ", "E": "𝔼", "P": "ℙ"][letter] {
                    return .symbol(set)
                }
            }
            return arg
        case "nabla":
            advance()
            if canStartPrimary(continuing: false) {
                return .vectorOp("nabla", parseTerm())
            }
            return .symbol("nabla")
        case "infty", "emptyset", "forall", "exists", "nexists", "neg", "therefore", "because", "dots":
            advance()
            return .symbol(name)
        case "partial":
            advance()
            warnings.append(name)
            return .symbol(name)
        case "circ":
            advance()
            return .symbol("circ")
        case "prime":
            advance()
            return .symbol("prime")
        case "lbrace":
            return parseSetLiteral()
        case "leftdot":
            advance()
            return .empty
        case "int", "iint", "iiint", "oint":
            advance()
            return parseIntegralTail(name)
        case "sum", "prod":
            advance()
            let (from, to) = parseScripts()
            let body = parseTerm()
            return name == "sum" ? .sum(from: from, to: to, body: body) : .product(from: from, to: to, body: body)
        case "lim":
            advance()
            return parseLimitTail()
        case "Pr":
            advance()
            if isSymbol("(") { return parseProbabilityCall(name: "P") }
            return parseFunctionTail(MathFunction(name: "Pr"))
        default:
            if name.hasPrefix("begin:") {
                let env = String(name.dropFirst("begin:".count))
                let rows = parseEnvironmentRows()
                switch env {
                case "cases", "dcases", "rcases": return .cases(rows)
                case "pmatrix", "bmatrix", "Bmatrix", "matrix", "smallmatrix": return .matrix(rows, style: .matrix)
                case "vmatrix", "Vmatrix": return .matrix(rows, style: .determinant)
                default: return .matrix(rows, style: .rows)
                }
            }
            if Self.vectorCalcOperators.contains(name) {
                advance()
                return .vectorOp(name, parseTerm())
            }
            if Self.functionNameSet.contains(name) || Self.universityOperatorNames.contains(name) {
                advance()
                return parseFunctionTail(MathFunction(name: name))
            }
            return parseUnknownCommand(name)
        }
    }

    private func isThreeUppercasePoints(_ node: MathNode) -> Bool {
        guard case .juxtaposition(let xs) = node, xs.count == 3 else { return false }
        return xs.allSatisfy { item in
            if case .identifier(let n) = item, n.count == 1, let ch = n.first { return ch.isUppercase }
            return false
        }
    }

    // MARK: - University derivative recognizers

    /// Recognizes `\frac{\partial f}{\partial x}`, `\frac{\partial^2 z}{\partial x \partial y}`,
    /// `\frac{\partial^2 f}{\partial x^2}`, `\frac{\partial}{\partial x}`.
    private func tryMakePartialDerivative(numerator: MathNode, denominator: MathNode) -> MathNode? {
        let numFactors = flattenedFactors(numerator)
        guard let firstNum = numFactors.first else { return nil }
        let order: MathNode?
        switch firstNum {
        case .symbol("partial"):
            order = nil
        case .power(.symbol("partial"), let n):
            order = n
        default:
            return nil
        }
        let fnParts = Array(numFactors.dropFirst())
        let fn: MathNode? = fnParts.isEmpty ? nil : (fnParts.count == 1 ? fnParts[0] : .juxtaposition(fnParts))

        let denFactors = flattenedFactors(denominator)
        var vars: [MathNode] = []
        var i = 0
        while i < denFactors.count {
            guard denFactors[i] == .symbol("partial"), i + 1 < denFactors.count else { return nil }
            let next = denFactors[i + 1]
            if case .power(let v, _) = next {
                vars.append(v)
            } else {
                vars.append(next)
            }
            i += 2
        }
        guard !vars.isEmpty else { return nil }
        return .partialDerivative(order: order, function: fn, variables: vars)
    }

    /// Recognizes `\frac{dy}{dx}`, `\frac{d^2y}{dx^2}`, `\frac{df}{dt}`, `\frac{d}{dx}`.
    private func tryMakeLeibnizDerivative(numerator: MathNode, denominator: MathNode) -> MathNode? {
        let numFactors = flattenedFactors(numerator)
        guard let firstNum = numFactors.first else { return nil }
        let order: MathNode?
        switch firstNum {
        case .identifier("d"):
            order = nil
        case .power(.identifier("d"), let n):
            order = n
        default:
            return nil
        }
        let fnParts = Array(numFactors.dropFirst())
        let fn: MathNode?
        if fnParts.isEmpty {
            fn = nil
        } else if fnParts.count == 1, case .identifier(let fName) = fnParts[0], fName.count == 1 {
            fn = fnParts[0]
        } else {
            return nil
        }

        let denFactors = flattenedFactors(denominator)
        guard denFactors.count == 2, denFactors[0] == .identifier("d") else { return nil }
        let variable: MathNode
        if let order {
            guard case .power(let v, let denOrder) = denFactors[1], denOrder == order,
                  case .identifier(let vName) = v, vName.count == 1 else { return nil }
            variable = v
        } else {
            guard case .identifier(let vName) = denFactors[1], vName.count == 1 else { return nil }
            variable = denFactors[1]
        }
        if let fn, fn == variable { return nil } // `\frac{dx}{dx}` stays fraction
        return .leibnizDerivative(order: order, function: fn, variable: variable)
    }

    private func flattenedFactors(_ node: MathNode) -> [MathNode] {
        if case .juxtaposition(let xs) = node { return xs.flatMap { flattenedFactors($0) } }
        return [node]
    }

    private mutating func parseUnknownCommand(_ name: String) -> MathNode {
        advance()
        warnings.append(name)
        var args: [MathNode] = []
        while isSymbol("{") || (isSymbol("[") && !(token()?.spaceBefore ?? true)) {
            if isSymbol("{") {
                args.append(parseBraced())
            } else {
                advance()
                closers.append(.paren)
                let optional = parseList()
                closers.removeLast()
                if isSymbol("]") { advance() }
                if optional != .empty { args.append(optional) }
            }
        }
        return .unknown(name, args.filter { $0 != .empty })
    }

    private mutating func parsePointNames() -> MathNode {
        if isSymbol("{") { return parseBraced() }
        var names: [MathNode] = []
        while case .letter(let c)? = kind(), names.isEmpty || !(token()?.spaceBefore ?? true) {
            names.append(.identifier(String(c)))
            advance()
            if !c.isUppercase { break }
        }
        if names.isEmpty, case .greek(let g)? = kind() {
            advance()
            return .identifier(g)
        }
        switch names.count {
        case 0: return .empty
        case 1: return names[0]
        default: return .juxtaposition(names)
        }
    }

    private mutating func trianglePointsAfterDelta() -> MathNode? {
        var points: [MathNode] = []
        for n in 0..<3 {
            guard case .letter(let c)? = kind(n), c.isUppercase, n == 0 || token(n)?.spaceBefore == false else {
                return nil
            }
            points.append(.identifier(String(c)))
        }
        if case .letter? = kind(3), token(3)?.spaceBefore == false { return nil }
        pos += 3
        return .juxtaposition(points)
    }

    private mutating func parseTerm() -> MathNode {
        guard depth < Self.maxDepth else { return .empty }
        depth += 1
        defer { depth -= 1 }
        return parseUnary()
    }

    private mutating func parseFunctionTail(_ start: MathFunction) -> MathNode {
        var f = start
        while true {
            if isSymbol("^"), f.power == nil {
                advance()
                f.power = parseScriptArgument()
            } else if isSymbol("_"), f.base == nil {
                advance()
                f.base = parseScriptArgument()
            } else {
                break
            }
        }
        if isSymbol("(") {
            return .function(f, parseCallArguments())
        }
        guard depth < Self.maxDepth else { return .function(f, nil) }
        depth += 1
        defer { depth -= 1 }
        var argument = parseJuxtaposition(stopAtFunctions: true)
        if argument == .empty, isSymbol("-") {
            argument = parseUnary()
        }
        return .function(f, argument == .empty ? nil : argument)
    }

    private mutating func parseLimitTail() -> MathNode {
        var variable: MathNode?
        var target: MathNode?
        if isSymbol("_") {
            advance()
            let sub = parseScriptArgument()
            if case .binary(.tendsTo, let v, let t) = sub {
                variable = v
                target = t
            } else if sub != .empty {
                variable = sub
            }
        }
        guard depth < Self.maxDepth else {
            return .limit(variable: variable, target: target, body: nil)
        }
        depth += 1
        defer { depth -= 1 }
        var body = parseMultiplicative()
        // Support unparenthesized additive limit expressions like `\lim_{x \to +\infty} \sqrt{x^2+x} - x`
        // when the trailing additive term uses the limit variable and is NOT a second `\lim`.
        if case .identifier(let varName)? = variable, body != .empty {
            while let op = additiveOperator(), op == .plus || op == .minus {
                let saved = (pos, warnings)
                advance()
                if isCommand("lim") || letterRunFunctionName() == "lim" {
                    (pos, warnings) = saved
                    break
                }
                let rhs = parseMultiplicative()
                if rhs != .empty && rhs.containsIdentifier(varName) {
                    body = .binary(op, body, rhs)
                } else {
                    (pos, warnings) = saved
                    break
                }
            }
        }
        return .limit(variable: variable, target: target, body: body == .empty ? nil : body)
    }

    private mutating func parseIntegralTail(_ name: String) -> MathNode {
        let integralKind: IntegralKind
        switch name {
        case "iint": integralKind = .double
        case "iiint": integralKind = .triple
        case "oint": integralKind = .contour
        default: integralKind = .single
        }
        let (lower, upper) = parseScripts()
        stopAtDifferential += 1
        var body: MathNode = .empty
        var embeddedVar: MathNode? = nil
        if depth < Self.maxDepth {
            let first = parseMultiplicative()
            if !isDifferentialAhead(), let extracted = extractEmbeddedDifferential(from: first) {
                // `\int_0^1 \frac{dx}{x+1} + 2`: `dx` was inside the fraction numerator!
                // Stop BEFORE `+ 2` so `+ 2` stays outside the integral.
                body = extracted.body
                embeddedVar = extracted.variable
            } else {
                var acc = first
                while let op = additiveOperator(), !isDifferentialAhead() {
                    advance()
                    let rhs = parseMultiplicative()
                    acc = .binary(op, acc, rhs)
                }
                body = acc
            }
        }
        stopAtDifferential -= 1

        var variables: [MathNode] = embeddedVar.map { [$0] } ?? []
        while isDifferentialAhead() {
            advance()  // d
            switch kind() {
            case .letter(let c)?: variables.append(.identifier(String(c)))
            case .greek(let g)?: variables.append(.identifier(g))
            default: break
            }
            advance()
        }
        let variable: MathNode?
        switch variables.count {
        case 0: variable = nil
        case 1: variable = variables[0]
        default: variable = .juxtaposition(variables)
        }
        return .integral(kind: integralKind, lower: lower, upper: upper, body: body, variable: variable)
    }

    /// Detects `\frac{dx}{x+1}` or `\frac{2x\,dx}{x^2+1}` inside an integral body and splits out `dx`.
    private func extractEmbeddedDifferential(from node: MathNode) -> (body: MathNode, variable: MathNode)? {
        guard case .fraction(let num, let den) = node else { return nil }
        let factors = flattenedFactors(num)
        guard factors.count >= 2 else { return nil }
        let n = factors.count
        guard factors[n - 2] == .identifier("d"), case .identifier(let v) = factors[n - 1] else { return nil }
        let remaining = Array(factors.dropLast(2))
        let newNum: MathNode
        switch remaining.count {
        case 0: newNum = .number("1")
        case 1: newNum = remaining[0]
        default: newNum = .juxtaposition(remaining)
        }
        return (.fraction(newNum, den), .identifier(v))
    }

    // MARK: - Units

    private mutating func parseUnitAfterNumber() -> MathNode? {
        guard let first = token() else { return nil }
        switch first.kind {
        case .text(let content, _):
            let trimmed = content.trimmingCharacters(in: .whitespaces)
            guard Self.unitSymbols.contains(trimmed) || compoundUnitIsValid(trimmed) else { return nil }
            advance()
            if let (e, used) = unitExponent(at: pos), compoundUnitIsValid(trimmed + "^" + e) {
                for _ in 0..<used { advance() }
                return .unit(trimmed + "^" + e)
            }
            return .unit(trimmed)
        case .greek("Omega") where first.spaceBefore:
            advance()
            return .unit("Ω")
        case .letter:
            break
        default:
            return nil
        }
        var candidates: [(text: String, count: Int)] = []
        let (text, afterHead) = adjacentLetters(at: pos)
        let j = afterHead
        candidates.append((text, j - pos))
        if let (e, used) = unitExponent(at: j) {
            candidates.append((text + "^" + e, j + used - pos))
        }
        if j + 1 < tokens.count, case .symbol("/") = tokens[j].kind, !tokens[j].spaceBefore {
            let (tail, afterTail) = adjacentLetters(at: j + 1)
            if !tail.isEmpty {
                let compound = text + "/" + tail
                candidates.append((compound, afterTail - pos))
                if let (e, used) = unitExponent(at: afterTail) {
                    candidates.append((compound + "^" + e, afterTail + used - pos))
                }
            }
        }
        for candidate in candidates.reversed() where compoundUnitIsValid(candidate.text) {
            let after = token(candidate.count)
            if let after, after.kind.isLetterLike, !after.spaceBefore { continue }
            let isSingle = candidate.text.count == 1
            if isSingle {
                guard first.spaceBefore, Self.singleLetterUnits.contains(candidate.text) else { continue }
                if let after, !after.kind.endsQuantity { continue }
            }
            for _ in 0..<candidate.count { advance() }
            return .unit(candidate.text)
        }
        return nil
    }

    private func unitExponent(at j: Int) -> (String, Int)? {
        guard j < tokens.count, case .symbol("^") = tokens[j].kind else { return nil }
        if j + 1 < tokens.count, case .number(let e) = tokens[j + 1].kind, e == "2" || e == "3" { return (e, 2) }
        if j + 3 < tokens.count, case .symbol("{") = tokens[j + 1].kind, case .number(let e) = tokens[j + 2].kind,
           e == "2" || e == "3", case .symbol("}") = tokens[j + 3].kind {
            return (e, 4)
        }
        return nil
    }

    private func adjacentLetters(at start: Int) -> (String, Int) {
        var s = ""
        var k = start
        while k < tokens.count, case .letter(let c) = tokens[k].kind, k == start || !tokens[k].spaceBefore {
            s.append(c)
            k += 1
        }
        return (s, k)
    }

    private func compoundUnitIsValid(_ text: String) -> Bool {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard (1...2).contains(parts.count) else { return false }
        for (n, part) in parts.enumerated() {
            var base = part
            if part.hasSuffix("^2") || part.hasSuffix("^3") {
                base = String(part.dropLast(2))
                guard Self.lengthUnits.contains(base) || (n == 1 && base == "s") else { return false }
            }
            guard Self.unitSymbols.contains(base) else { return false }
        }
        return true
    }
}

private extension MathToken.Kind {
    var isLetterLike: Bool {
        switch self {
        case .letter, .greek, .number, .word: return true
        default: return false
        }
    }

    var endsQuantity: Bool {
        switch self {
        case .symbol(let c): return ["=", "<", ">", ",", ";", ")", "]", "}", "+", "-", "|", "&", "."].contains(c)
        case .command(let n):
            return n.hasPrefix("end:") || ["neq", "le", "ge", "approx", "Rightarrow", "Leftarrow", "Leftrightarrow",
                                           "rbrace", "rightdot", "times", "pm", "to"].contains(n)
        case .rowBreak, .text: return true
        default: return false
        }
    }
}

// OpenVision - MathPrettyText.swift
// Pure Foundation lightweight LaTeX-to-Unicode prettifier for native SwiftUI Text (PLAN.md §4.5, T6.1, v4.0).
// Fixes set braces `\{ \}`, word-boundary command stripping (`\left` vs `\leftrightarrow`, `\big` vs `\bigtriangleup`),
// combining overlines (`\overline{z}` -> `z̄`), array column specs (`{l}`, `{cc}`), and university notation.

import Foundation

enum MathPrettyText {
    private static let escapedLBraceSentinel = "\u{E001}"
    private static let escapedRBraceSentinel = "\u{E002}"

    private static let superscripts: [Character: Character] = [
        "0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴",
        "5": "⁵", "6": "⁶", "7": "⁷", "8": "⁸", "9": "⁹",
        "+": "⁺", "-": "⁻", "=": "⁼", "(": "⁽", ")": "⁾",
        "a": "ᵃ", "b": "ᵇ", "c": "ᶜ", "i": "ⁱ", "k": "ᵏ",
        "m": "ᵐ", "n": "ⁿ", "t": "ᵗ", "T": "ᵀ", "x": "ˣ", "y": "ʸ",
    ]

    private static let subscripts: [Character: Character] = [
        "0": "₀", "1": "₁", "2": "₂", "3": "₃", "4": "₄",
        "5": "₅", "6": "₆", "7": "₇", "8": "₈", "9": "₉",
        "+": "₊", "-": "₋", "=": "₌", "(": "₍", ")": "₎",
        "a": "ₐ", "e": "ₑ", "i": "ᵢ", "j": "ⱼ", "k": "ₖ",
        "m": "ₘ", "n": "ₙ", "o": "ₒ", "p": "ₚ", "r": "ᵣ",
        "s": "ₛ", "t": "ₜ", "u": "ᵤ", "v": "ᵥ", "x": "ₓ",
    ]

    private static let symbolMap: [(String, String)] = [
        ("\\Longleftrightarrow", "⇔"), ("\\Leftrightarrow", "⇔"),
        ("\\Longrightarrow", "⇒"), ("\\Rightarrow", "⇒"),
        ("\\Longleftarrow", "⇐"), ("\\Leftarrow", "⇐"),
        ("\\longleftrightarrow", "↔"), ("\\leftrightarrow", "↔"),
        ("\\longrightarrow", "→"), ("\\rightarrow", "→"), ("\\to", "→"), ("\\mapsto", "↦"),
        ("\\leqslant", "≤"), ("\\leq", "≤"), ("\\le", "≤"),
        ("\\geqslant", "≥"), ("\\geq", "≥"), ("\\ge", "≥"),
        ("\\neq", "≠"), ("\\ne", "≠"), ("\\approx", "≈"), ("\\equiv", "≡"),
        ("\\backsim", "∼"), ("\\sim", "∼"), ("\\cong", "≅"), ("\\simeq", "≅"),
        ("\\pm", "±"), ("\\mp", "∓"), ("\\times", "×"), ("\\cdot", "·"), ("\\div", "÷"),
        ("\\infty", "∞"), ("\\emptyset", "∅"), ("\\varnothing", "∅"),
        ("\\notin", "∉"), ("\\in", "∈"), ("\\subseteq", "⊆"), ("\\subset", "⊂"),
        ("\\supseteq", "⊇"), ("\\supset", "⊃"), ("\\bigcup", "⋃"), ("\\bigcap", "⋂"),
        ("\\cup", "∪"), ("\\cap", "∩"), ("\\setminus", "∖"), ("\\backslash", "∖"),
        ("\\forall", "∀"), ("\\exists", "∃"), ("\\nexists", "∄"),
        ("\\perp", "⊥"), ("\\bot", "⊥"), ("\\nparallel", "∦"), ("\\parallel", "∥"),
        ("\\measuredangle", "∠"), ("\\angle", "∠"),
        ("\\bigtriangleup", "△"), ("\\vartriangle", "△"), ("\\triangle", "△"),
        ("\\iiint", "∭"), ("\\iint", "∬"), ("\\oint", "∮"), ("\\int", "∫"),
        ("\\sum", "∑"), ("\\prod", "∏"), ("\\partial", "∂"), ("\\nabla", "∇"),
        ("\\therefore", "∴"), ("\\because", "∵"), ("\\ldots", "…"), ("\\cdots", "⋯"), ("\\dots", "…"),
        ("\\circ", "°"), ("\\degree", "°"),
        ("\\lVert", "‖"), ("\\rVert", "‖"), ("\\Vert", "‖"), ("\\|", "‖"),
        ("\\mid", "|"), ("\\lvert", "|"), ("\\rvert", "|"), ("\\vert", "|"),
        ("\\langle", "⟨"), ("\\rangle", "⟩"),
        ("\\lfloor", "⌊"), ("\\rfloor", "⌋"), ("\\lceil", "⌈"), ("\\rceil", "⌉"),
        ("\\land", "∧"), ("\\wedge", "∧"), ("\\lor", "∨"), ("\\vee", "∨"), ("\\neg", "¬"), ("\\lnot", "¬"),
        ("\\otimes", "⊗"), ("\\oplus", "⊕"),
        ("\\alpha", "α"), ("\\beta", "β"), ("\\gamma", "γ"), ("\\delta", "δ"),
        ("\\varepsilon", "ε"), ("\\epsilon", "ε"), ("\\zeta", "ζ"), ("\\eta", "η"),
        ("\\vartheta", "θ"), ("\\theta", "θ"), ("\\iota", "ι"), ("\\kappa", "κ"), ("\\lambda", "λ"),
        ("\\mu", "μ"), ("\\nu", "ν"), ("\\xi", "ξ"), ("\\pi", "π"),
        ("\\varrho", "ρ"), ("\\rho", "ρ"), ("\\varsigma", "σ"), ("\\sigma", "σ"), ("\\tau", "τ"),
        ("\\varphi", "φ"), ("\\phi", "φ"), ("\\chi", "χ"), ("\\psi", "ψ"), ("\\omega", "ω"),
        ("\\Gamma", "Γ"), ("\\Delta", "Δ"), ("\\Theta", "Θ"), ("\\Lambda", "Λ"),
        ("\\Xi", "Ξ"), ("\\Pi", "Π"), ("\\Sigma", "Σ"), ("\\Phi", "Φ"),
        ("\\Psi", "Ψ"), ("\\Omega", "Ω"),
        ("\\%", "%"),
        ("\\,", " "), ("\\;", " "), ("\\:", " "), ("\\!", ""), ("\\quad", " "), ("\\qquad", "  "),
    ]

    private static let blackboardMap: [String: String] = [
        "R": "ℝ", "N": "ℕ", "Z": "ℤ", "Q": "ℚ", "C": "ℂ", "E": "𝔼", "P": "ℙ",
    ]

    private static let functionCommands: [String] = [
        "arccotg", "arcsin", "arccos", "arctan", "arccot", "arctg", "cotg",
        "sinh", "cosh", "tanh", "sin", "cos", "tan", "cot", "sec", "csc",
        "log", "ln", "lg", "exp", "lim", "max", "min", "gcd", "lcm", "det", "sgn", "tg",
        "rank", "tr", "ker", "Im", "span", "dim", "Var", "Cov", "div", "rot", "grad",
    ]

    static func format(_ input: String) -> String {
        guard !input.isEmpty else { return "" }
        let spans = MathSpanSplitter.splitDelimited(input)
        var out = ""
        for span in spans {
            switch span {
            case .prose(let prose): out += prose
            case .math(let latex): out += formatFormula(latex)
            }
        }
        return collapseSpaces(out)
    }

    static func formatFormula(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }

        // 1. Protect escaped literal set braces `\{` and `\}` BEFORE removing LaTeX grouping braces.
        s = s.replacingOccurrences(of: "\\{", with: escapedLBraceSentinel)
        s = s.replacingOccurrences(of: "\\}", with: escapedRBraceSentinel)

        // 2. Strip sizing & layout commands ONLY on full command word boundaries (never corrupting `\leftrightarrow` or `\bigtriangleup`!).
        s = s.replacingOccurrences(of: "\\left.", with: "")
        s = s.replacingOccurrences(of: "\\right.", with: "")
        for cmd in ["\\displaystyle", "\\textstyle", "\\scriptstyle", "\\scriptscriptstyle",
                    "\\limits", "\\nolimits", "\\nonumber", "\\notag",
                    "\\left", "\\right", "\\middle",
                    "\\Biggl", "\\Biggr", "\\biggl", "\\biggr", "\\Bigl", "\\Bigr", "\\bigl", "\\bigr",
                    "\\Bigg", "\\bigg", "\\Big", "\\big"] {
            s = replaceWordCommand(cmd, with: "", in: s)
        }

        // 3. Handle `\not` negation compounds before individual symbol replacements.
        s = replaceNotCompounds(in: s)

        // 4. Environments (including `{l}` / `{cc}` column specs after `\begin{array}`).
        s = replaceEnvironments(in: s)

        // 5. Text / font / styling wrappers.
        for cmd in ["\\textbf", "\\textit", "\\textrm", "\\textsf", "\\texttt", "\\textnormal",
                    "\\text", "\\mathrm", "\\mathbf", "\\mathit", "\\mathcal", "\\mathscr",
                    "\\mathsf", "\\mathtt", "\\boldsymbol", "\\bm", "\\operatorname", "\\boxed",
                    "\\cancel", "\\underline"] {
            s = replaceUnaryCommand(cmd, in: s) { $0 }
        }

        s = replaceUnaryCommand("\\underbrace", in: s) { $0 }
        s = replaceUnaryCommand("\\overbrace", in: s) { $0 }
        s = replaceUnaryCommand("\\xrightarrow", in: s) { label in
            let trimmed = label.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? "→" : "→(\(formatFormula(trimmed)))"
        }
        s = replaceBinaryCommand("\\stackrel", in: s) { top, base in
            let b = formatFormula(base)
            let t = formatFormula(top)
            return t.isEmpty ? b : "\(b)(\(t))"
        }

        s = replaceUnaryCommand("\\mathbb", in: s) { inner in
            let key = inner.trimmingCharacters(in: .whitespaces)
            return blackboardMap[key] ?? key
        }

        s = replaceUnaryCommand("\\overrightarrow", in: s) { "→\($0)" }
        s = replaceUnaryCommand("\\overleftrightarrow", in: s) { "↔\($0)" }
        s = replaceUnaryCommand("\\vec", in: s) { "→\($0)" }
        s = replaceUnaryCommand("\\widehat", in: s) { "∠\($0)" }
        s = replaceUnaryCommand("\\hat", in: s) { inner in
            let formatted = formatFormula(inner)
            return formatted.count == 1 ? "\(formatted)\u{0302}" : "\(formatted)^"
        }
        s = replaceUnaryCommand("\\overline", in: s) { inner in
            applyOverline(formatFormula(inner))
        }
        s = replaceUnaryCommand("\\bar", in: s) { inner in
            applyOverline(formatFormula(inner))
        }

        for cmd in ["\\dfrac", "\\tfrac", "\\cfrac", "\\frac"] {
            s = replaceBinaryCommand(cmd, in: s) { num, den in
                let n = formatFormula(num)
                let d = formatFormula(den)
                let nWrap = needsParensInFraction(n) ? "(\(n))" : n
                let dWrap = needsParensInFraction(d) ? "(\(d))" : d
                return "\(nWrap)/\(dWrap)"
            }
        }

        for cmd in ["\\dbinom", "\\tbinom", "\\binom"] {
            s = replaceBinaryCommand(cmd, in: s) { n, k in
                "C(\(formatFormula(n)), \(formatFormula(k)))"
            }
        }

        s = replaceSqrt(in: s)

        for fn in functionCommands {
            s = replaceWordCommand("\\\(fn)", with: fn, in: s)
        }

        for (latex, unicode) in symbolMap {
            if latex.last?.isLetter == true {
                s = replaceWordCommand(latex, with: unicode, in: s)
            } else {
                s = s.replacingOccurrences(of: latex, with: unicode)
            }
        }

        s = s.replacingOccurrences(of: "^°", with: "°")
        s = s.replacingOccurrences(of: "^{°}", with: "°")
        s = replaceScripts(in: s)

        // Strip remaining LaTeX grouping braces and backslashes, then restore literal set braces `{` `}`.
        s = s.replacingOccurrences(of: "{", with: "")
        s = s.replacingOccurrences(of: "}", with: "")
        s = s.replacingOccurrences(of: "\\", with: "")
        s = s.replacingOccurrences(of: escapedLBraceSentinel, with: "{")
        s = s.replacingOccurrences(of: escapedRBraceSentinel, with: "}")
        return collapseSpaces(s)
    }

    // MARK: - Helpers

    private static func applyOverline(_ formatted: String) -> String {
        let trimmed = formatted.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.count <= 2 && !trimmed.contains(" ") {
            var out = ""
            for ch in trimmed {
                out.append(ch)
                out.append("\u{0304}")
            }
            return out
        }
        return "(\(trimmed))\u{0304}"
    }

    private static func replaceNotCompounds(in text: String) -> String {
        var s = text
        let compounds: [(String, String)] = [
            ("\\not\\in", "∉"), ("\\not \\in", "∉"),
            ("\\not\\parallel", "∦"), ("\\not \\parallel", "∦"),
            ("\\not\\subset", "⊄"), ("\\not \\subset", "⊄"),
            ("\\not\\subseteq", "⊈"), ("\\not \\subseteq", "⊈"),
            ("\\not=", "≠"), ("\\not =", "≠"),
            ("\\not\\equiv", "≢"), ("\\not \\equiv", "≢"),
        ]
        for (pattern, replacement) in compounds {
            if pattern.last?.isLetter == true {
                s = replaceWordCommand(pattern, with: replacement, in: s)
            } else {
                s = s.replacingOccurrences(of: pattern, with: replacement)
            }
        }
        return s
    }

    private static func needsParensInFraction(_ part: String) -> Bool {
        let trimmed = part.trimmingCharacters(in: .whitespaces)
        if trimmed.contains(" ") { return true }
        var depth = 0
        for (idx, ch) in trimmed.enumerated() {
            if ch == "(" { depth += 1 }
            else if ch == ")" { depth = max(0, depth - 1) }
            else if depth == 0 && idx > 0 && (ch == "+" || ch == "-") { return true }
        }
        return false
    }

    private static func replaceEnvironments(in text: String) -> String {
        var s = text
        // Strip `\begin{array}{...}` and `\begin{tabular}{...}` together with their column alignment spec!
        for env in ["array", "tabular"] {
            let beginTag = "\\begin{\(env)}"
            while let range = s.range(of: beginTag) {
                let after = skipSpaces(in: s, from: range.upperBound)
                if let (_, specEnd) = readBraceGroup(in: s, from: after) {
                    s.replaceSubrange(range.lowerBound..<specEnd, with: "")
                } else {
                    s.replaceSubrange(range, with: "")
                }
            }
            s = s.replacingOccurrences(of: "\\end{\(env)}", with: "")
        }

        for env in ["cases", "cases*", "dcases", "rcases",
                    "pmatrix", "bmatrix", "Bmatrix", "vmatrix", "Vmatrix", "matrix", "smallmatrix",
                    "aligned", "aligned*", "align", "align*", "gathered", "gather", "gather*", "split"] {
            s = s.replacingOccurrences(of: "\\begin{\(env)}", with: "")
            s = s.replacingOccurrences(of: "\\end{\(env)}", with: "")
        }
        s = s.replacingOccurrences(of: "\\\\", with: "; ")
        s = s.replacingOccurrences(of: "&", with: " ")
        return s
    }

    private static func replaceWordCommand(_ command: String, with replacement: String, in text: String) -> String {
        let chars = Array(text)
        let cmd = Array(command)
        guard cmd.count <= chars.count else { return text }
        var out = ""
        out.reserveCapacity(text.count)
        var i = 0
        while i < chars.count {
            if i + cmd.count <= chars.count && Array(chars[i..<(i + cmd.count)]) == cmd {
                let after = i + cmd.count
                let followedByLetter = after < chars.count && chars[after].isLetter
                if !followedByLetter {
                    out += replacement
                    i = after
                    continue
                }
            }
            out.append(chars[i])
            i += 1
        }
        return out
    }

    private static func replaceUnaryCommand(_ command: String, in text: String, transform: (String) -> String) -> String {
        var s = text
        var searchStart = s.startIndex
        while searchStart < s.endIndex,
              let range = s.range(of: command, range: searchStart..<s.endIndex) {
            if range.upperBound < s.endIndex, s[range.upperBound].isLetter {
                searchStart = range.upperBound
                continue
            }
            let afterCmd = skipSpaces(in: s, from: range.upperBound)
            guard let (arg, end) = readBraceGroup(in: s, from: afterCmd) else {
                s.replaceSubrange(range, with: "")
                searchStart = range.lowerBound
                continue
            }
            s.replaceSubrange(range.lowerBound..<end, with: transform(arg))
            searchStart = s.startIndex
        }
        return s
    }

    private static func replaceBinaryCommand(_ command: String, in text: String, transform: (String, String) -> String) -> String {
        var s = text
        var searchStart = s.startIndex
        while searchStart < s.endIndex,
              let range = s.range(of: command, range: searchStart..<s.endIndex) {
            if range.upperBound < s.endIndex, s[range.upperBound].isLetter {
                searchStart = range.upperBound
                continue
            }
            let afterCmd = skipSpaces(in: s, from: range.upperBound)
            guard let (first, afterFirst) = readBraceOrAtom(in: s, from: afterCmd) else {
                s.replaceSubrange(range, with: "")
                searchStart = range.lowerBound
                continue
            }
            let beforeSecond = skipSpaces(in: s, from: afterFirst)
            guard let (second, afterSecond) = readBraceOrAtom(in: s, from: beforeSecond) else {
                s.replaceSubrange(range.lowerBound..<afterFirst, with: first)
                searchStart = range.lowerBound
                continue
            }
            s.replaceSubrange(range.lowerBound..<afterSecond, with: transform(first, second))
            searchStart = s.startIndex
        }
        return s
    }

    private static func replaceSqrt(in text: String) -> String {
        var s = text
        var searchStart = s.startIndex
        while searchStart < s.endIndex,
              let range = s.range(of: "\\sqrt", range: searchStart..<s.endIndex) {
            if range.upperBound < s.endIndex, s[range.upperBound].isLetter {
                searchStart = range.upperBound
                continue
            }
            var cursor = skipSpaces(in: s, from: range.upperBound)
            var indexStr: String? = nil
            if cursor < s.endIndex, s[cursor] == "[" {
                if let close = s[cursor...].firstIndex(of: "]") {
                    indexStr = String(s[s.index(after: cursor)..<close]).trimmingCharacters(in: .whitespaces)
                    cursor = skipSpaces(in: s, from: s.index(after: close))
                }
            }
            guard let (radicand, end) = readBraceOrAtom(in: s, from: cursor) else {
                s.replaceSubrange(range, with: "√")
                searchStart = range.lowerBound
                continue
            }
            let body = formatFormula(radicand)
            let radical: String
            switch indexStr {
            case nil, "2": radical = "√"
            case "3": radical = "∛"
            case "4": radical = "∜"
            case let idx?: radical = "\(toSuperscript(idx) ?? idx)√"
            }
            let simple = body.count <= 2 && !body.contains(" ") && !body.hasPrefix("-")
            let rendered = simple ? "\(radical)\(body)" : "\(radical)(\(body))"
            s.replaceSubrange(range.lowerBound..<end, with: rendered)
            searchStart = s.startIndex
        }
        return s
    }

    private static func replaceScripts(in text: String) -> String {
        let chars = Array(text)
        var out = ""
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if (c == "^" || c == "_"), i + 1 < chars.count {
                let isSuper = c == "^"
                var j = i + 1
                var content = ""
                if chars[j] == "{" {
                    var depth = 1
                    j += 1
                    while j < chars.count && depth > 0 {
                        if chars[j] == "{" { depth += 1 }
                        else if chars[j] == "}" { depth -= 1; if depth == 0 { j += 1; break } }
                        content.append(chars[j])
                        j += 1
                    }
                } else {
                    content.append(chars[j])
                    j += 1
                }
                let trimmed = content.trimmingCharacters(in: .whitespaces)
                if isSuper, let sup = toSuperscript(trimmed) {
                    out += sup
                } else if !isSuper, let sub = toSubscript(trimmed) {
                    out += sub
                } else if isSuper {
                    out += "^(\(trimmed))"
                } else if trimmed.contains(" ") {
                    out += "_(\(trimmed))"
                } else {
                    out += "_\(trimmed)"
                }
                i = j
                continue
            }
            out.append(c)
            i += 1
        }
        return out
    }

    private static func toSuperscript(_ text: String) -> String? {
        guard !text.isEmpty else { return nil }
        var out = ""
        for ch in text {
            guard let mapped = superscripts[ch] else { return nil }
            out.append(mapped)
        }
        return out
    }

    private static func toSubscript(_ text: String) -> String? {
        guard !text.isEmpty else { return nil }
        var out = ""
        for ch in text {
            guard let mapped = subscripts[ch] else { return nil }
            out.append(mapped)
        }
        return out
    }

    private static func skipSpaces(in s: String, from index: String.Index) -> String.Index {
        var i = index
        while i < s.endIndex, s[i].isWhitespace { i = s.index(after: i) }
        return i
    }

    private static func readBraceGroup(in s: String, from start: String.Index) -> (String, String.Index)? {
        guard start < s.endIndex, s[start] == "{" else { return nil }
        var i = s.index(after: start)
        var depth = 1
        let bodyStart = i
        while i < s.endIndex && depth > 0 {
            if s[i] == "\\" {
                i = s.index(after: i)
                if i < s.endIndex { i = s.index(after: i) }
                continue
            }
            if s[i] == "{" { depth += 1 }
            else if s[i] == "}" {
                depth -= 1
                if depth == 0 { return (String(s[bodyStart..<i]), s.index(after: i)) }
            }
            i = s.index(after: i)
        }
        return nil
    }

    private static func readBraceOrAtom(in s: String, from start: String.Index) -> (String, String.Index)? {
        if let group = readBraceGroup(in: s, from: start) { return group }
        guard start < s.endIndex else { return nil }
        return (String(s[start]), s.index(after: start))
    }

    private static func collapseSpaces(_ s: String) -> String {
        var out = ""
        var prevSpace = false
        for ch in s {
            if ch == " " || ch == "\t" {
                if !prevSpace { out.append(" ") }
                prevSpace = true
            } else {
                out.append(ch)
                prevSpace = false
            }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }
}

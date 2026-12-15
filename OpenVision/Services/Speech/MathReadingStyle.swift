// OpenVision - MathReadingStyle.swift
// How formulas are read aloud (PLAN.md §4.3, v4.0 ClearSpeak-VN v2.5 for THPT & University).
// Pure Swift, Foundation only.

import Foundation

/// Target academic level for Vietnamese mathematical speech (`ClearSpeak-VN v2.5`).
public enum MathEducationLevel: String, Codable, CaseIterable, Equatable, Sendable {
    /// Detect THPT vs University automatically from notation and `@META|level=...`.
    case auto
    /// Vietnamese high-school math (THPT, GDPT 2018): geometry Oxyz, calculus, combinatorics, complex numbers.
    case thpt
    /// Vietnamese university math: multivariable calculus, linear algebra, probability & statistics, ODE/PDE.
    case university

    public var displayName: String {
        switch self {
        case .auto: return "Tự động"
        case .thpt: return "Phổ thông (THPT)"
        case .university: return "Đại học"
        }
    }

    public static func from(raw: String) -> MathEducationLevel {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch key {
        case "thpt", "highschool", "high_school", "pho_thong", "phothong": return .thpt
        case "university", "uni", "college", "dai_hoc", "daihoc", "dh": return .university
        default: return .auto
        }
    }
}

/// Subject domain hint (`@META|domain=...`) that resolves ambiguous mathematical notation
/// (e.g., `|A|` as determinant vs absolute value, `A^{-1}` as inverse matrix vs inverse function,
/// `i`/`y` disambiguation in complex numbers, `M = (1; 2)` as point coordinates in Oxyz).
public enum MathSpeechDomain: String, Codable, CaseIterable, Equatable, Sendable {
    case general
    case algebra
    case calculus
    case geometryOxyz
    case linearAlgebra
    case probability
    case complex
    case diffeq

    public static func from(raw: String) -> MathSpeechDomain {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        switch key {
        case "algebra", "dai_so": return .algebra
        case "calculus", "giai_tich", "analysis": return .calculus
        case "geometryoxyz", "geometry_oxyz", "geometry", "oxyz", "hinh_hoc": return .geometryOxyz
        case "linearalgebra", "linear_algebra", "linalg", "dai_so_tuyen_tinh", "matrix": return .linearAlgebra
        case "probability", "prob", "statistics", "stats", "xac_suat", "xac_suat_thong_ke": return .probability
        case "complex", "so_phuc": return .complex
        case "diffeq", "ode", "pde", "differential", "phuong_trinh_vi_phan": return .diffeq
        default: return .general
        }
    }
}

struct MathReadingStyle: Equatable, Sendable {
    enum Verbosity: String, CaseIterable, Sendable {
        /// Natural Vietnamese classroom phrasing (`ClearSpeak-VN v2.5`).
        case natural
        /// Explicit dictation phrasing with explicit delimiters ("mở ngoặc … đóng ngoặc", "hết căn", "hết phân số").
        case explicit
    }

    /// Word for a fraction with letters ("a trên b" / "a phần b"). Numeric fractions are always
    /// "một phần hai".
    enum SymbolicFraction: String, CaseIterable, Sendable {
        case tren
        case phan

        var word: String { self == .tren ? "trên" : "phần" }
    }

    /// Word for a unary minus ("âm 3" / "trừ 3").
    enum NegativeWord: String, CaseIterable, Sendable {
        case am
        case tru

        var word: String { self == .am ? "âm" : "trừ" }
    }

    enum LetterStyle: String, CaseIterable, Sendable {
        /// Vietnamese letter names: x -> "ích", b -> "bê" (decision D3).
        case vietnameseNames
        /// Latin letters handed to the voice as written.
        case asWritten
    }

    var verbosity: Verbosity
    var symbolicFraction: SymbolicFraction
    var negativeWord: NegativeWord
    var letterStyle: LetterStyle
    /// The user's pronunciation dictionary (Settings): whole token -> spoken words.
    var pronunciationOverrides: [String: String]
    /// THPT vs University phrasing preference (`ClearSpeak-VN v2.5`).
    var mathLevel: MathEducationLevel
    /// Subject domain hint from `@META|domain=...` or user context.
    var domain: MathSpeechDomain
    /// Per-expression semantic disambiguation hints from `@HINTS|id=...|map=...`
    /// (e.g. `["|A|": "det", "A^{-1}": "inverse_matrix", "i": "imaginary_unit"]`).
    var semanticHints: [String: String]

    init(verbosity: Verbosity = .natural,
         symbolicFraction: SymbolicFraction = .tren,
         negativeWord: NegativeWord = .am,
         letterStyle: LetterStyle = .vietnameseNames,
         pronunciationOverrides: [String: String] = [:],
         mathLevel: MathEducationLevel = .auto,
         domain: MathSpeechDomain = .general,
         semanticHints: [String: String] = [:]) {
        self.verbosity = verbosity
        self.symbolicFraction = symbolicFraction
        self.negativeWord = negativeWord
        self.letterStyle = letterStyle
        self.pronunciationOverrides = pronunciationOverrides
        self.mathLevel = mathLevel
        self.domain = domain
        self.semanticHints = semanticHints
    }

    /// From the raw `AppSettings` strings (`mathVerbosity`, `symbolicFractionWord`, `negativeWord`,
    /// `letterStyle`, optional `mathLevel`/`domain`). Unknown or empty values fall back to the defaults,
    /// so a damaged settings file never changes how math is read (rule N18).
    init(mathVerbosity: String,
         symbolicFractionWord: String,
         negativeWord: String,
         letterStyle: String,
         pronunciationOverrides: [String: String] = [:],
         mathLevel: String = "auto",
         domain: String = "general",
         semanticHints: [String: String] = [:]) {
        self.init(verbosity: Self.option(mathVerbosity, default: .natural, aliases: [:]),
                  symbolicFraction: Self.option(symbolicFractionWord, default: .tren,
                                                aliases: ["trên": .tren, "phần": .phan]),
                  negativeWord: Self.option(negativeWord, default: .am, aliases: ["âm": .am, "trừ": .tru]),
                  letterStyle: Self.option(letterStyle, default: .vietnameseNames, aliases: [:]),
                  pronunciationOverrides: pronunciationOverrides,
                  mathLevel: MathEducationLevel.from(raw: mathLevel),
                  domain: MathSpeechDomain.from(raw: domain),
                  semanticHints: semanticHints)
    }

    static let `default` = MathReadingStyle()

    /// Returns a copy with selective overrides for per-segment `@META`/`@HINTS` or slow-explicit replay.
    func with(
        verbosity: Verbosity? = nil,
        mathLevel: MathEducationLevel? = nil,
        domain: MathSpeechDomain? = nil,
        semanticHints: [String: String]? = nil
    ) -> MathReadingStyle {
        var copy = self
        if let verbosity { copy.verbosity = verbosity }
        if let mathLevel { copy.mathLevel = mathLevel }
        if let domain { copy.domain = domain }
        if let semanticHints {
            for (k, v) in semanticHints { copy.semanticHints[k] = v }
        }
        return copy
    }

    /// Case- and space-insensitive lookup of a raw setting value.
    private static func option<T: RawRepresentable & CaseIterable>(_ raw: String, default fallback: T,
                                                                  aliases: [String: T]) -> T where T.RawValue == String {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let match = T.allCases.first(where: { $0.rawValue.lowercased() == key }) { return match }
        return aliases[key] ?? fallback
    }
}

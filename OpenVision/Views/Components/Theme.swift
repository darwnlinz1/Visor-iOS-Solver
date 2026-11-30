// OpenVision - Theme.swift
// App-wide visual theme: emerald-on-black OpenVision aesthetic + design tokens (PLAN.md §4.5, T6.1).

import SwiftUI

enum Theme {
    // MARK: - Core accent (emerald)

    static let accent = Color(red: 0.16, green: 0.85, blue: 0.47)        // ~#29D978
    static let accentBright = Color(red: 0.45, green: 0.96, blue: 0.58)  // ~#73F594
    static let accentDeep = Color(red: 0.04, green: 0.55, blue: 0.30)    // ~#0A8C4D
    static let glow = Color(red: 0.22, green: 0.95, blue: 0.52)
    static let accentMuted = accent.opacity(0.14)

    // MARK: - Backgrounds

    static let bg = Color(red: 0.02, green: 0.03, blue: 0.025)
    static let bgElevated = Color(red: 0.07, green: 0.09, blue: 0.075)
    static let bgCard = Color(red: 0.08, green: 0.105, blue: 0.09)
    static let bgCardHighlight = Color(red: 0.10, green: 0.22, blue: 0.15)
    static let bgElevatedStroke = Color.white.opacity(0.08)

    // MARK: - Text

    static let textPrimary = Color.white
    static let textSecondary = Color.white.opacity(0.60)
    static let heading = Color(red: 0.62, green: 0.98, blue: 0.66)

    // MARK: - Gradients

    static var buttonGradient: LinearGradient {
        LinearGradient(
            colors: [Color(red: 0.34, green: 0.96, blue: 0.58), Color(red: 0.10, green: 0.78, blue: 0.42)],
            startPoint: .top, endPoint: .bottom
        )
    }

    static var ringGradient: AngularGradient {
        AngularGradient(
            colors: [accentBright, accent, accentDeep, accent, accentBright],
            center: .center
        )
    }

    static var loopGradient: LinearGradient {
        LinearGradient(
            colors: [accentBright, glow, accent.opacity(0.35)],
            startPoint: .leading, endPoint: .trailing
        )
    }

    static func glowGradient(_ opacity: Double = 0.9) -> RadialGradient {
        RadialGradient(
            colors: [glow.opacity(opacity), accent.opacity(opacity * 0.35), .clear],
            center: .center, startRadius: 0, endRadius: 220
        )
    }

    // MARK: - Semantic status colors

    static let success = accent
    static let info = Color(red: 0.35, green: 0.76, blue: 1.0)
    static let danger = Color(red: 0.96, green: 0.30, blue: 0.30)
    static let warning = Color(red: 1.0, green: 0.70, blue: 0.25)
    static let inactive = Color.white.opacity(0.4)
    static let glass = Color.white.opacity(0.05)

    // MARK: - Layout & Typography tokens (T6.1)

    enum Spacing {
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 24
    }

    enum Radius {
        static let chip: CGFloat = 10
        static let row: CGFloat = 12
        static let card: CGFloat = 16
        static let composer: CGFloat = 24
    }

    enum Typography {
        static let badge: Font = .caption2.weight(.semibold)
        static let caption: Font = .caption
        static let math: Font = .callout
    }
}

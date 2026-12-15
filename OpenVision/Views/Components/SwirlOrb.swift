// OpenVision - SwirlOrb.swift
// Assistant identity orb with lifelike state motion and 0fps idle GPU suspension (v4.0 §3).
// Pauses its TimelineView completely when `mode == .idle` or Reduce Motion is enabled so Bluetooth
// DAT + Audio never compete with continuous 120Hz blurred ellipse redraws.

import SwiftUI

struct SwirlOrb: View {
    enum Mode: Equatable { case idle, listening, thinking, speaking }

    var mode: Mode = .idle
    var size: CGFloat = 250

    private let loopCount = 9
    private let slowFreq: Double = 1.2
    private let fastFreq: Double = 3.3

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var baseScale: CGFloat = 1.0
    @State private var glowOpacity: Double = 0.0

    private var isAnimationPaused: Bool {
        mode == .idle || reduceMotion
    }

    var body: some View {
        TimelineView(.animation(paused: isAnimationPaused)) { timeline in
            let t = isAnimationPaused ? 0.0 : timeline.date.timeIntervalSinceReferenceDate
            let rot = isAnimationPaused ? 0.35 : t * 0.06
            let breathe = isAnimationPaused
                ? 1.0
                : 1.0 + sin(t * slowFreq) * ampSlow + sin(t * fastFreq) * ampFast

            core(rotation: rot)
                .scaleEffect(breathe)
        }
        .scaleEffect(baseScale)
        .overlay(stateGlow)
        .onChange(of: mode) { _, newMode in apply(newMode) }
        .onAppear { apply(mode) }
    }

    // MARK: - Motion params (per state)

    private var ampSlow: Double {
        switch mode {
        case .idle: return 0.0
        case .listening: return 0.006
        case .thinking: return 0.014
        case .speaking: return 0.060
        }
    }

    private var ampFast: Double {
        switch mode {
        case .idle: return 0.0
        case .listening: return 0.0
        case .thinking: return 0.030
        case .speaking: return 0.010
        }
    }

    private func apply(_ m: Mode) {
        withAnimation(.easeInOut(duration: 0.45)) {
            switch m {
            case .idle:      baseScale = 1.00; glowOpacity = 0.00
            case .listening: baseScale = 0.90; glowOpacity = 0.35
            case .thinking:  baseScale = 0.98; glowOpacity = 0.24
            case .speaking:  baseScale = 1.09; glowOpacity = 0.55
            }
        }
    }

    private var stateGlow: some View {
        Circle()
            .fill(RadialGradient(colors: [Theme.glow, .clear], center: .center, startRadius: 0, endRadius: size * 0.55))
            .frame(width: size * 1.15, height: size * 1.15)
            .blur(radius: 24)
            .opacity(glowOpacity)
            .blendMode(.plusLighter)
            .allowsHitTesting(false)
    }

    // MARK: - The orb itself

    @ViewBuilder
    private func core(rotation: Double) -> some View {
        ZStack {
            Circle()
                .fill(RadialGradient(colors: [Theme.glow.opacity(0.42), Theme.accent.opacity(0.14), .clear],
                                     center: .center, startRadius: 0, endRadius: size * 0.60))
                .frame(width: size * 1.2, height: size * 1.2)
                .blur(radius: 28)

            Circle()
                .fill(RadialGradient(colors: [Theme.accent.opacity(0.22), .clear],
                                     center: .center, startRadius: 0, endRadius: size * 0.24))
                .frame(width: size * 0.55, height: size * 0.55)
                .blur(radius: 14)

            rosette(spin: rotation).blur(radius: 8).opacity(0.82)
            rosette(spin: rotation)
        }
        .frame(width: size * 1.3, height: size * 1.3)
    }

    @ViewBuilder
    private func rosette(spin: Double) -> some View {
        ZStack {
            ForEach(0..<loopCount, id: \.self) { i in
                let angle = Double(i) / Double(loopCount) * 2 * .pi + spin
                Ellipse()
                    .stroke(Theme.loopGradient, style: StrokeStyle(lineWidth: size * 0.012, lineCap: .round))
                    .frame(width: size * 0.88, height: size * 0.50)
                    .rotationEffect(.radians(angle))
            }
        }
    }
}

/// Compact line-art orb mark for compact chrome.
struct SwirlMark: View {
    var size: CGFloat = 28
    var color: Color = Theme.accent

    var body: some View {
        ZStack {
            ForEach(0..<3, id: \.self) { i in
                Ellipse()
                    .stroke(color, style: StrokeStyle(lineWidth: size * 0.07, lineCap: .round))
                    .frame(width: size * 0.9, height: size * 0.52)
                    .rotationEffect(.degrees(Double(i) * 60))
            }
        }
        .frame(width: size, height: size)
    }
}

#Preview {
    ZStack {
        Theme.bg.ignoresSafeArea()
        SwirlOrb(mode: .speaking)
    }
    .preferredColorScheme(.dark)
}

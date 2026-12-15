// OpenVision - StatusChip.swift
// Liquid Glass interactive status chips and the v4.0 5-step real-time pipeline progress card (`LiveActivityCard`).

import SwiftUI

struct StatusChip: View {
    let icon: String
    let label: String
    let tint: Color
    var isEmphasized: Bool = false
    var accessibilityHintText: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        Group {
            if let action {
                Button(action: action) { chipContent }
                    .buttonStyle(.plain)
            } else {
                chipContent
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
        .accessibilityHint(accessibilityHintText ?? "")
    }

    private var chipContent: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption.weight(.semibold))
                .foregroundColor(tint)

            Text(label)
                .font(.caption.weight(.medium))
                .foregroundColor(Theme.textPrimary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .liquidGlassPill(tint: isEmphasized ? tint : nil, interactive: action != nil)
    }
}

/// Real-time 5-step pipeline status card showing exact progress ("Chụp" -> "Gửi ảnh" -> "Phân tích" -> "Phản hồi" -> "Đọc kính"),
/// percentage bar, elapsed timer, active model/key, and clear v4.0 continuous telemetry feedback.
struct LiveActivityCard: View {
    let activity: LiveActivity
    let outputLabel: String
    var turnStartedAt: Date? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if showsSpinner {
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle(tint: accentColor))
                        .scaleEffect(0.8)
                } else {
                    Image(systemName: iconName)
                        .font(.subheadline.weight(.bold))
                        .foregroundColor(accentColor)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(activity.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(Theme.textPrimary)
                    if let detail = activity.detail, !detail.isEmpty {
                        Text(detail)
                            .font(.caption)
                            .foregroundColor(Theme.textSecondary)
                            .lineLimit(2)
                    }
                }

                Spacer(minLength: 4)

                VStack(alignment: .trailing, spacing: 2) {
                    if let start = turnStartedAt, showsElapsedTimer {
                        TimelineView(.periodic(from: .now, by: 1)) { ctx in
                            let sec = max(0, Int(ctx.date.timeIntervalSince(start)))
                            Text("\(sec)s")
                                .font(.caption2.monospacedDigit().weight(.bold))
                                .foregroundColor(accentColor)
                        }
                    }
                    Text(outputLabel)
                        .font(.caption2)
                        .foregroundColor(Theme.textSecondary)
                        .lineLimit(1)
                }
            }

            if let phase = activity.phase {
                phaseStepper(current: phase)
            }

            if let progress = activity.progress {
                ProgressView(value: min(1.0, max(0.0, progress)))
                    .tint(accentColor)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .liquidGlassCard(cornerRadius: Theme.Radius.card, style: .tinted(accentColor))
    }

    private func phaseStepper(current: PipelinePhase) -> some View {
        HStack(spacing: 4) {
            ForEach(PipelinePhase.allCases, id: \.rawValue) { step in
                let isDone = step.rawValue < current.rawValue
                let isCurrent = step == current
                HStack(spacing: 3) {
                    Circle()
                        .fill(isDone ? Theme.success : (isCurrent ? accentColor : Theme.inactive.opacity(0.35)))
                        .frame(width: 6, height: 6)
                    Text(step.shortLabel)
                        .font(.system(size: 10, weight: isCurrent ? .bold : .medium))
                        .foregroundColor(isCurrent ? Theme.textPrimary : (isDone ? Theme.accentBright : Theme.textSecondary))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.top, 2)
    }

    private var showsSpinner: Bool {
        switch activity.stage {
        case .connectingGlasses, .reconnectingGlasses, .capturingPhoto,
             .transferringPhoto, .transferringHighResPhoto,
             .optimizingPhoto, .uploadingPhoto, .uploadingProgress, .uploadInterruptedResuming,
             .agentThinking, .analyzingProblem, .verifyingMath, .thinkingHeartbeat,
             .retrying, .retryingAttempt, .networkHandover, .switchingKey, .switchingModel,
             .agentResponding, .aiResponding, .responseProgress,
             .recoveringAudioRoute:
            return true
        default:
            return false
        }
    }

    private var showsElapsedTimer: Bool {
        switch activity.stage {
        case .capturingPhoto, .transferringPhoto, .transferringHighResPhoto,
             .optimizingPhoto, .uploadingPhoto, .uploadingProgress, .uploadInterruptedResuming,
             .agentThinking, .analyzingProblem, .verifyingMath, .thinkingHeartbeat,
             .retrying, .retryingAttempt, .networkHandover, .switchingKey, .switchingModel,
             .agentResponding, .aiResponding, .responseProgress:
            return true
        default:
            return false
        }
    }

    private var iconName: String {
        switch activity.severity {
        case .error: return "exclamationmark.triangle.fill"
        case .warning: return "bolt.trianglebadge.exclamationmark.fill"
        case .success: return "speaker.wave.2.fill"
        case .active: return "waveform"
        case .neutral: return "info.circle.fill"
        }
    }

    private var accentColor: Color {
        switch activity.severity {
        case .error: return Theme.danger
        case .warning: return Theme.warning
        case .success: return Theme.success
        case .active: return Theme.info
        case .neutral: return Theme.textSecondary
        }
    }
}

#Preview {
    let stage = TurnStage.analyzingProblem(model: "gemini-4-hydrogen", keyLabel: "key 1/3", hasPhoto: true)
    let pres = PipelineStatusPolicy.present(stage, cueMode: .full, vietnamese: true)
    ZStack {
        Theme.bg.ignoresSafeArea()
        VStack(spacing: 12) {
            StatusChip(icon: "eyeglasses", label: "Kính: Sẵn sàng", tint: Theme.success, isEmphasized: true)
            LiveActivityCard(activity: LiveActivity(stage: stage, presentation: pres), outputLabel: "Kính (A2DP)", turnStartedAt: Date().addingTimeInterval(-4))
        }
        .padding()
    }
    .preferredColorScheme(.dark)
}

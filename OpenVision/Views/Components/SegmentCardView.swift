// OpenVision - SegmentCardView.swift
// Structured v2.1 / v4.0 EssayWireV3 answer card rendered natively with MathPrettyText (no KaTeX/WebView).
// Preserves exact interleaved order of MCQ & Essay segments, caches formatted math text, and isolates
// 10-20x/sec TTS word ticks inside a tiny `ActiveSpokenHighlightLeaf` driven by `WordHighlightStore`.

import SwiftUI

struct SegmentCardView: View {
    let record: ReadingRecord
    var cardID: String = ""
    var activeSegmentIndex: Int? = nil
    var activeSpokenPiece: String? = nil
    var activeWordRange: NSRange? = nil
    var wordHighlightStore: WordHighlightStore? = nil
    var isReadingActive: Bool = false
    var onSelectSegment: ((Int) -> Void)? = nil
    var onReplay: (() -> Void)? = nil

    private enum SegmentGroup: Identifiable {
        case mcqRun(id: Int, items: [(index: Int, segment: ReadingSegment)])
        case single(index: Int, segment: ReadingSegment)

        var id: Int {
            switch self {
            case .mcqRun(let id, _): return id
            case .single(let index, _): return index
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            cardHeader

            // Preserve original segment order while grouping contiguous MCQ runs into compact grids (fixes §3 reordering).
            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                ForEach(groupedSegments) { group in
                    switch group {
                    case .mcqRun(_, let items):
                        mcqGrid(items)
                    case .single(let index, let segment):
                        let isActive = activeSegmentIndex == index
                        SegmentRow(
                            segment: segment,
                            segmentIndex: index,
                            isActive: isActive,
                            fallbackSpokenPiece: isActive ? activeSpokenPiece : nil,
                            fallbackWordRange: isActive ? activeWordRange : nil,
                            wordHighlightStore: isActive ? wordHighlightStore : nil,
                            isReadingActive: isReadingActive && isActive
                        ) {
                            onSelectSegment?(index)
                        }
                        .id("\(cardID)seg-\(segment.id)")
                    }
                }
            }
        }
        .padding(Theme.Spacing.md)
        .liquidGlassCard(
            cornerRadius: Theme.Radius.card,
            style: activeSegmentIndex != nil ? .tinted(Theme.accent) : .surface
        )
    }

    private var groupedSegments: [SegmentGroup] {
        var groups: [SegmentGroup] = []
        var currentMCQRun: [(index: Int, segment: ReadingSegment)] = []

        func flushMCQ() {
            guard let first = currentMCQRun.first else { return }
            groups.append(.mcqRun(id: first.index, items: currentMCQRun))
            currentMCQRun.removeAll(keepingCapacity: true)
        }

        for (idx, seg) in record.segments.enumerated() {
            if case .mcq = seg.kind {
                currentMCQRun.append((index: idx, segment: seg))
            } else {
                flushMCQ()
                groups.append(.single(index: idx, segment: seg))
            }
        }
        flushMCQ()
        return groups
    }

    private var cardHeader: some View {
        HStack(spacing: Theme.Spacing.sm) {
            answerTypeBadge

            Text("\(record.segments.count) mục")
                .font(Theme.Typography.caption)
                .foregroundColor(Theme.textSecondary)

            Spacer()

            if let onReplay {
                Button(action: onReplay) {
                    Label("Đọc lại", systemImage: "speaker.wave.2.fill")
                        .font(Theme.Typography.badge)
                        .foregroundColor(Theme.ctaForeground)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Theme.buttonGradient))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Đọc lại câu trả lời này")
            }
        }
    }

    private var answerTypeBadge: some View {
        let (title, icon, tint) = answerTypeMeta
        return HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2.weight(.bold))
            Text(title)
                .font(Theme.Typography.badge)
        }
        .foregroundColor(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            Capsule()
                .fill(tint.opacity(0.16))
                .overlay(Capsule().stroke(tint.opacity(0.4), lineWidth: 1))
        )
    }

    private var answerTypeMeta: (String, String, Color) {
        switch record.answerType {
        case .mcq: return ("Trắc nghiệm", "checklist", Theme.accent)
        case .essay: return ("Tự luận", "function", Theme.info)
        case .mixed: return ("Hỗn hợp", "square.grid.2x2", Theme.warning)
        case .other: return ("Trả lời", "text.bubble", Theme.heading)
        }
    }

    private func mcqGrid(_ items: [(index: Int, segment: ReadingSegment)]) -> some View {
        let columns = [GridItem(.adaptive(minimum: 130), spacing: Theme.Spacing.sm)]
        return LazyVGrid(columns: columns, alignment: .leading, spacing: Theme.Spacing.sm) {
            ForEach(items, id: \.index) { item in
                let isActive = activeSegmentIndex == item.index
                Button {
                    onSelectSegment?(item.index)
                } label: {
                    HStack(spacing: 6) {
                        if isActive {
                            Image(systemName: "speaker.wave.2.fill")
                                .font(.caption2)
                                .foregroundColor(Theme.accent)
                        }
                        FormattedMathText(raw: item.segment.displayText)
                            .font(.subheadline.weight(isActive ? .bold : .semibold))
                            .foregroundColor(isActive ? Theme.accentBright : Theme.textPrimary)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                            .fill(isActive ? Theme.bgCardHighlight : Theme.bgElevated)
                            .overlay(
                                RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                                    .stroke(isActive ? Theme.accent : Theme.bgElevatedStroke, lineWidth: isActive ? 1.5 : 1)
                            )
                    )
                }
                .buttonStyle(.plain)
                .id("\(cardID)seg-\(item.segment.id)")
                .accessibilityLabel(item.segment.displayText)
                .accessibilityHint("Chạm để đọc từ mục này")
            }
        }
    }
}

/// Equatable leaf view that avoids re-running `MathPrettyText.format` when raw text is unchanged.
struct FormattedMathText: View, Equatable {
    let raw: String
    private let formatted: String

    init(raw: String) {
        self.raw = raw
        self.formatted = MathPrettyText.format(raw)
    }

    static func == (lhs: FormattedMathText, rhs: FormattedMathText) -> Bool {
        lhs.raw == rhs.raw
    }

    var body: some View {
        Text(formatted)
    }
}

/// Isolated leaf view observing `WordHighlightStore` so 10-20x/sec TTS word ticks ONLY redraw this 1-line view.
private struct ActiveSpokenHighlightLeaf: View {
    @ObservedObject var store: WordHighlightStore
    let segmentIndex: Int

    var body: some View {
        if store.activeSegmentIndex == segmentIndex, !store.currentPieceText.isEmpty {
            highlightedSpokenLine(piece: store.currentPieceText, range: store.currentWordRange)
                .font(.caption)
                .padding(.top, 2)
        }
    }

    private func highlightedSpokenLine(piece: String, range: NSRange?) -> Text {
        var attributed = AttributedString(piece)
        attributed.foregroundColor = Theme.textSecondary
        if let range, let swiftRange = Range(range, in: piece),
           let attrRange = Range(swiftRange, in: attributed) {
            attributed[attrRange].foregroundColor = Theme.accentBright
            attributed[attrRange].underlineStyle = .single
        }
        return Text("Đang đọc: ").foregroundColor(Theme.accent) + Text(attributed)
    }
}

struct SegmentRow: View {
    let segment: ReadingSegment
    var segmentIndex: Int = 0
    let isActive: Bool
    var fallbackSpokenPiece: String? = nil
    var fallbackWordRange: NSRange? = nil
    var wordHighlightStore: WordHighlightStore? = nil
    var isReadingActive: Bool = false
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: Theme.Spacing.sm) {
                    if let badge = shortBadge {
                        Text(badge)
                            .font(.caption2.monospacedDigit().weight(.bold))
                            .foregroundColor(badgeColor)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(badgeColor.opacity(0.16))
                            )
                    }

                    FormattedMathText(raw: bodyText)
                        .equatable()
                        .font(textFont)
                        .foregroundColor(textColor)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if isActive {
                        Image(systemName: isReadingActive ? "speaker.wave.2.fill" : "pause.circle.fill")
                            .font(.caption)
                            .foregroundColor(Theme.accent)
                            .padding(.top, 2)
                    }
                }

                if isActive {
                    if let store = wordHighlightStore {
                        ActiveSpokenHighlightLeaf(store: store, segmentIndex: segmentIndex)
                    } else if let piece = fallbackSpokenPiece, !piece.isEmpty {
                        highlightedSpokenLine(piece: piece, range: fallbackWordRange)
                            .font(.caption)
                            .padding(.top, 2)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .background(rowBackground)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(segment.displayText)
        .accessibilityHint("Chạm để đọc từ mục này")
    }

    private var shortBadge: String? {
        switch segment.kind {
        case .line(let n): return "D\(n)"
        case .problem(let n): return "B\(n)"
        case .final: return "ĐS"
        case .notice: return "!"
        case .mcq(let n): return "C\(n)"
        case .answer: return nil
        }
    }

    private var badgeColor: Color {
        switch segment.kind {
        case .line: return isActive ? Theme.accentBright : Theme.info
        case .problem: return Theme.heading
        case .final: return Theme.accent
        case .notice: return Theme.warning
        case .mcq: return Theme.accent
        case .answer: return Theme.textSecondary
        }
    }

    private var bodyText: String {
        switch segment.kind {
        case .line(let n):
            for prefix in ["Dòng \(n): ", "Line \(n): "] {
                if segment.displayText.hasPrefix(prefix) {
                    return String(segment.displayText.dropFirst(prefix.count))
                }
            }
            return segment.displayText
        default:
            return segment.displayText
        }
    }

    private var textFont: Font {
        switch segment.kind {
        case .problem: return .subheadline.weight(.bold)
        case .final: return .callout.weight(.semibold)
        case .notice: return .footnote.weight(.medium)
        default: return Theme.Typography.math
        }
    }

    private var textColor: Color {
        switch segment.kind {
        case .final: return Theme.accentBright
        case .notice: return Theme.warning
        default: return Theme.textPrimary
        }
    }

    @ViewBuilder
    private var rowBackground: some View {
        let fill: Color = {
            if isActive { return Theme.bgCardHighlight }
            if case .final = segment.kind { return Theme.accentMuted }
            if case .notice = segment.kind { return Theme.warning.opacity(0.12) }
            return Color.white.opacity(0.035)
        }()
        let stroke: Color = {
            if isActive { return Theme.accent }
            if case .final = segment.kind { return Theme.accent.opacity(0.45) }
            if case .notice = segment.kind { return Theme.warning.opacity(0.45) }
            return Theme.bgElevatedStroke
        }()
        RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
            .fill(fill)
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
                    .stroke(stroke, lineWidth: isActive ? 1.5 : 1)
            )
    }

    private func highlightedSpokenLine(piece: String, range: NSRange?) -> Text {
        var attributed = AttributedString(piece)
        attributed.foregroundColor = Theme.textSecondary
        if let range, let swiftRange = Range(range, in: piece),
           let attrRange = Range(swiftRange, in: attributed) {
            attributed[attrRange].foregroundColor = Theme.accentBright
            attributed[attrRange].underlineStyle = .single
        }
        return Text("Đang đọc: ").foregroundColor(Theme.accent) + Text(attributed)
    }
}

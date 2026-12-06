// OpenVision - MathSpeechSettingsView.swift
// Vietnamese math reading configuration (ClearSpeak-VN v2.5 THPT + University),
// Pronunciation Dictionary editor, and isolated 16-sample Test Reader.

import SwiftUI
import AVFoundation

struct MathSpeechSettingsView: View {
    @EnvironmentObject var settingsManager: SettingsManager

    var body: some View {
        Form {
            Section {
                Picker("Cấp học đọc toán", selection: $settingsManager.settings.mathEducationLevel) {
                    ForEach(MathEducationLevel.allCases, id: \.self) { level in
                        Text(level.displayName).tag(level)
                    }
                }

                Picker("Kiểu đọc toán", selection: $settingsManager.settings.mathVerbosity) {
                    Text("Tự nhiên (chuẩn giảng bài)").tag("natural")
                    Text("Rõ ràng (đọc ngoặc, hết căn)").tag("explicit")
                }
                Picker("Phân số có chữ (a/b)", selection: $settingsManager.settings.symbolicFractionWord) {
                    Text("a trên b").tag("tren")
                    Text("a phần b").tag("phan")
                }
                Picker("Số âm (-3)", selection: $settingsManager.settings.negativeWord) {
                    Text("âm 3").tag("am")
                    Text("trừ 3").tag("tru")
                }
                Picker("Tên chữ cái biến", selection: $settingsManager.settings.letterStyle) {
                    Text("Tên tiếng Việt (ích, bê, xê…)").tag("vietnameseNames")
                    Text("Để nguyên chữ cái (x, b, c…)").tag("asWritten")
                }
            } header: {
                Text("Quy tắc đọc công thức (ClearSpeak-VN v2.5)")
            } footer: {
                Text("Hỗ trợ đầy đủ THPT (Oxyz, bảng biến thiên, số phức) và Đại học (đạo hàm riêng, ma trận chuyển vị, tích phân kép, xác suất thống kê).")
            }

            Section("Tuỳ chỉnh & Kiểm tra") {
                NavigationLink {
                    PronunciationDictionaryView()
                } label: {
                    HStack {
                        Label("Từ điển phát âm", systemImage: "character.book.closed")
                        Spacer()
                        Text("\(settingsManager.settings.pronunciationOverrides.count) tuỳ chỉnh").foregroundColor(.secondary)
                    }
                }
                NavigationLink {
                    MathSpeechTesterView()
                } label: {
                    Label("Thử đọc công thức (16 mẫu THPT & ĐH)", systemImage: "waveform")
                }
            }
        }
        .navigationTitle("Đọc toán tiếng Việt")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: settingsManager.settings) { _, _ in ReadingEngine.shared.refreshConfigFromSettings() }
    }
}

struct PronunciationDictionaryView: View {
    @EnvironmentObject var settingsManager: SettingsManager
    @State private var newToken: String = ""
    @State private var newSpoken: String = ""
    @State private var showResetConfirm = false

    private var sortedOverrideKeys: [String] { settingsManager.settings.pronunciationOverrides.keys.sorted() }

    var body: some View {
        Form {
            Section("Thêm ghi đè mới") {
                TextField("Ký hiệu / token (ví dụ: cos, x, \\Delta)", text: $newToken)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                TextField("Cách đọc (ví dụ: cốt, ích, đen-ta)", text: $newSpoken)
                Button {
                    let key = PronunciationDictionary.normalizedKey(newToken)
                    let val = newSpoken.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !key.isEmpty, !val.isEmpty else { return }
                    settingsManager.settings.pronunciationOverrides[key] = val
                    ReadingEngine.shared.refreshConfigFromSettings()
                    newToken = ""; newSpoken = ""
                    HapticFeedback.success()
                } label: {
                    Label("Thêm vào từ điển", systemImage: "plus.circle.fill")
                }
                .disabled(newToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || newSpoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            Section("Mục đã tuỳ chỉnh (\(sortedOverrideKeys.count))") {
                if sortedOverrideKeys.isEmpty {
                    Text("Đang dùng bảng phát âm chuẩn lớp học.").font(.footnote).foregroundColor(.secondary)
                } else {
                    ForEach(sortedOverrideKeys, id: \.self) { key in
                        HStack {
                            Text(key).font(.body.monospaced())
                            Spacer()
                            Text(settingsManager.settings.pronunciationOverrides[key] ?? "").foregroundColor(Theme.accent)
                        }
                    }
                    .onDelete { offsets in
                        for key in offsets.map({ sortedOverrideKeys[$0] }) {
                            settingsManager.settings.pronunciationOverrides.removeValue(forKey: key)
                        }
                        ReadingEngine.shared.refreshConfigFromSettings()
                    }
                }
            }

            if !sortedOverrideKeys.isEmpty {
                Section {
                    Button(role: .destructive) { showResetConfirm = true } label: {
                        Label("Khôi phục từ điển mặc định", systemImage: "arrow.counterclockwise")
                    }
                }
            }
        }
        .navigationTitle("Từ điển phát âm")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Khôi phục mặc định?", isPresented: $showResetConfirm, titleVisibility: .visible) {
            Button("Xoá mọi tuỳ chỉnh", role: .destructive) {
                settingsManager.settings.pronunciationOverrides = [:]
                ReadingEngine.shared.refreshConfigFromSettings()
            }
            Button("Huỷ", role: .cancel) {}
        }
    }
}

@MainActor
private final class IsolatedMathPreviewSpeaker: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published private(set) var isSpeaking = false
    private let synthesizer = AVSpeechSynthesizer()

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String, settings: AppSettings) {
        stop()
        let cleaned = TTSService.cleanSpokenAudio(text)
        guard !cleaned.isEmpty else { return }
        isSpeaking = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await AudioSessionManager.shared.verifyLivePlaybackRoute(
                preferGlasses: settings.preferGlassesMic,
                isMicActive: VoiceCommandService.shared.isListening
            )
            guard self.isSpeaking else { return }
            let u = AVSpeechUtterance(string: cleaned)
            u.voice = settings.selectedVietnameseVoiceIdentifier.flatMap { AVSpeechSynthesisVoice(identifier: $0) }
                ?? TTSService.bestVoice(for: "vi-VN")
            u.rate = max(0.20, min(0.60, settings.clampedEssayRate * Float(settings.clampedMathRateFactor)))
            u.postUtteranceDelay = settings.clampedPauseAfterFormula
            self.synthesizer.speak(u)
        }
    }

    func stop() {
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
        isSpeaking = false
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.isSpeaking = false
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.isSpeaking = false
        }
    }
}

struct MathSpeechTesterView: View {
    @EnvironmentObject var settingsManager: SettingsManager
    @StateObject private var previewSpeaker = IsolatedMathPreviewSpeaker()
    @State private var formulaInput: String = "$x^2 - 5x + 6 = 0$"

    private static let presets: [(title: String, formula: String)] = [
        ("1. Phương trình bậc 2", "$x^2 - 5x + 6 = 0$"),
        ("2. Phân số tổng & phạm vi", #"$\frac{1}{x+1} + 2$"#),
        ("3. Căn thức & ngoài căn", #"$\sqrt{x^2+1} - x$"#),
        ("4. Tích phân xác định", #"$\int_0^1 |x^2 - x|\,dx = \frac{1}{6}$"#),
        ("5. Giới hạn", #"$\lim_{x \to 0} \frac{\sin x}{x} = 1$"#),
        ("6. Lô-ga-rít", #"$\log_2 8 = 3$"#),
        ("7. Đạo hàm riêng (ĐH)", #"$\frac{\partial f}{\partial x} + \frac{\partial^2 z}{\partial x \partial y}$"#),
        ("8. Hình học Oxyz & tích có hướng", #"$(Oxy): z = 0$, $d(A;(P))$, $[\vec{u}, \vec{v}]$"#),
        ("9. Số phức & liên hợp", #"$z = x + yi$, $z + \overline{z} = 4$"#),
        ("10. Tập nghiệm & ngoặc nhọn", #"$S = \{\frac{1}{2}; 2\}$, $x \not\in \{0\}$"#),
        ("11. Thập phân & đơn vị", "2,05 cm"),
        ("12. Ma trận chuyển vị & hạng (ĐH)", #"$A^T A^{-1}$, $\text{rank}(A) = 2$"#),
        ("13. Hệ phương trình căn chỉnh", #"$\begin{cases} x &= 1 + 2t \\ y &= -1 + t \end{cases}$"#),
        ("14. Xác suất điều kiện (ĐH)", #"$P(A|B) = 1 - P(\overline{A})$"#),
        ("15. Bất đẳng thức & số âm", #"$-3 < x \le 2$"#),
        ("16. Phân biệt (-5)² và -5²", "$(-5)^2 = 25$ còn $-5^2 = -25$"),
    ]

    private var rendered: VietMathSpeech.Rendering {
        VietMathSpeech.renderWithDiagnostics(formulaInput, vietnamese: true, style: settingsManager.settings.mathReadingStyle)
    }

    var body: some View {
        Form {
            Section("Thử đọc trực tiếp") {
                TextField("Nhập công thức LaTeX hoặc lời văn…", text: $formulaInput, axis: .vertical)
                    .font(.body.monospaced())
                    .lineLimit(2...5)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Hiển thị: \(MathPrettyText.format(formulaInput))").font(.subheadline).foregroundColor(Theme.heading)
                    Text("Văn bản sẽ đọc:").font(.caption).foregroundColor(.secondary)
                    Text(VietMathSpeech.spokenText(rendered.pieces)).font(.callout.weight(.medium))
                    if !rendered.warnings.isEmpty {
                        Text("Cảnh báo lệnh lạ: \(rendered.warnings.joined(separator: ", "))").font(.caption).foregroundColor(Theme.warning)
                    }
                }
                .padding(.vertical, 4)

                Button {
                    if previewSpeaker.isSpeaking {
                        previewSpeaker.stop()
                    } else {
                        speakCurrentFormula()
                    }
                } label: {
                    HStack {
                        Spacer()
                        Image(systemName: previewSpeaker.isSpeaking ? "stop.fill" : "speaker.wave.2.fill")
                        Text(previewSpeaker.isSpeaking ? "Dừng đọc" : "Nghe thử ngay").fontWeight(.semibold)
                        Spacer()
                    }
                    .foregroundColor(previewSpeaker.isSpeaking ? Theme.danger : Theme.accent)
                }
            }

            Section("16 mẫu chuẩn THPT & Đại học") {
                ForEach(Self.presets, id: \.title) { preset in
                    Button {
                        formulaInput = preset.formula
                        speakCurrentFormula()
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(preset.title).font(.subheadline.weight(.medium)).foregroundColor(.primary)
                            Text(MathPrettyText.format(preset.formula)).font(.caption).foregroundColor(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("Thử đọc công thức")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { previewSpeaker.stop() }
    }

    private func speakCurrentFormula() {
        let spoken = VietMathSpeech.spokenText(rendered.pieces)
        previewSpeaker.speak(spoken, settings: settingsManager.settings)
    }
}

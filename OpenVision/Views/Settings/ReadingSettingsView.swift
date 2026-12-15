// OpenVision - ReadingSettingsView.swift
// Separate MCQ & Essay speeds/pauses, dictation mode, statusCueMode, voice pickers, hideTextSpeakOnly,
// and an isolated local AVSpeechSynthesizer demo runner that NEVER overwrites active `ReadingEngine.shared.plan`.

import SwiftUI
import AVFoundation

@MainActor
private final class IsolatedDemoSpeaker: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published private(set) var isPlaying = false

    private let synthesizer = AVSpeechSynthesizer()
    private var pendingUtterances: [AVSpeechUtterance] = []

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func play(sampleText: String, settings: AppSettings) {
        stop()
        let parsed = AnswerFormat.parse(sampleText)
        let assembler = ReplyAssembler(languageCode: "vi", readLineNumbers: settings.readLineNumbers)
        let record = assembler.record(for: parsed)
        let voice = settings.selectedVietnameseVoiceIdentifier.flatMap { AVSpeechSynthesisVoice(identifier: $0) }
            ?? TTSService.bestVoice(for: "vi-VN")

        var utterances: [AVSpeechUtterance] = []
        for segment in record.segments {
            let isMCQ: Bool
            if case .mcq = segment.kind { isMCQ = true } else { isMCQ = false }
            let rendered = VietMathSpeech.render(segment.speechText, vietnamese: true, style: settings.mathReadingStyle)
            let spoken = VietMathSpeech.spokenText(rendered)
            let cleaned = TTSService.cleanSpokenAudio(spoken)
            guard !cleaned.isEmpty else { continue }
            let u = AVSpeechUtterance(string: cleaned)
            u.voice = voice
            let baseRate = isMCQ ? settings.clampedMcqRate : settings.clampedEssayRate
            u.rate = segment.speechText.contains("$")
                ? max(0.20, min(0.60, baseRate * Float(settings.clampedMathRateFactor)))
                : baseRate
            u.postUtteranceDelay = isMCQ ? settings.clampedPauseBetweenAnswers : settings.clampedPauseBetweenLines
            utterances.append(u)
        }

        guard !utterances.isEmpty else { return }
        pendingUtterances = utterances
        isPlaying = true

        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await AudioSessionManager.shared.verifyLivePlaybackRoute(
                preferGlasses: settings.preferGlassesMic,
                isMicActive: VoiceCommandService.shared.isListening
            )
            guard self.isPlaying else { return }
            for u in self.pendingUtterances {
                self.synthesizer.speak(u)
            }
        }
    }

    func stop() {
        pendingUtterances.removeAll()
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
        isPlaying = false
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if !self.synthesizer.isSpeaking {
                self.isPlaying = false
            }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.isPlaying = false
        }
    }
}

struct ReadingSettingsView: View {
    @EnvironmentObject var settingsManager: SettingsManager
    @StateObject private var demoSpeaker = IsolatedDemoSpeaker()

    private func voiceName(_ identifier: String?, language: String) -> String {
        if let identifier, let voice = AVSpeechSynthesisVoice(identifier: identifier) { return voice.name }
        return TTSService.bestVoice(for: language).map { "Tự động · \($0.name)" } ?? "Tự động"
    }

    private func percent(_ rate: Float) -> String {
        String(format: "%.0f%%", rate / 0.5 * 100)
    }

    var body: some View {
        Form {
            Section("Thông báo quy trình qua tai nghe") {
                Picker("Mức thông báo quy trình", selection: $settingsManager.settings.statusCueMode) {
                    ForEach(StatusCueMode.allCases) { mode in
                        Text(mode.displayName).tag(mode.rawValue)
                    }
                }
                .onChange(of: settingsManager.settings.statusCueMode) { _, newValue in
                    settingsManager.settings.spokenStatusUpdates = (newValue != StatusCueMode.off.rawValue)
                }
                Text(settingsManager.settings.resolvedStatusCueMode.subtitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("Trắc nghiệm") {
                sliderRow("Tốc độ trắc nghiệm", value: $settingsManager.settings.mcqRate, range: 0.35...0.6, step: 0.025, label: percent(settingsManager.settings.mcqRate))
                doubleSliderRow("Nghỉ giữa các câu", value: $settingsManager.settings.pauseBetweenAnswers, range: 0...2.0, step: 0.1, label: String(format: "%.1f giây", settingsManager.settings.pauseBetweenAnswers))
            }

            Section("Tự luận") {
                sliderRow("Tốc độ tự luận", value: $settingsManager.settings.essayRate, range: 0.25...0.6, step: 0.025, label: percent(settingsManager.settings.essayRate))
                doubleSliderRow("Hệ số tốc độ công thức", value: $settingsManager.settings.mathRateFactor, range: 0.6...1.0, step: 0.05, label: String(format: "%.0f%%", settingsManager.settings.mathRateFactor * 100))
                doubleSliderRow("Nghỉ giữa các dòng", value: $settingsManager.settings.pauseBetweenLines, range: 0...5.0, step: 0.2, label: String(format: "%.1f giây", settingsManager.settings.pauseBetweenLines))
                doubleSliderRow("Nghỉ sau công thức", value: $settingsManager.settings.pauseAfterFormula, range: 0...1.5, step: 0.1, label: String(format: "%.1f giây", settingsManager.settings.pauseAfterFormula))
                Toggle("Đọc số dòng (\"Dòng 1\", \"Dòng 2\")", isOn: $settingsManager.settings.readLineNumbers)
                Toggle("Chế độ đọc chép (dừng sau mỗi dòng)", isOn: $settingsManager.settings.dictationMode)
                if settingsManager.settings.dictationMode {
                    doubleSliderRow("Tự đi tiếp sau", value: $settingsManager.settings.dictationAutoContinue, range: 0...30, step: 1,
                                    label: settingsManager.settings.dictationAutoContinue <= 0 ? "Chờ lệnh" : "\(Int(settingsManager.settings.dictationAutoContinue)) giây")
                    Toggle("Đọc công thức hai lần khi đọc chép", isOn: $settingsManager.settings.repeatFormulaInDictation)
                }
            }

            Section("Chung") {
                NavigationLink {
                    VoiceSelectionView(
                        languagePrefix: "vi",
                        title: "Giọng tiếng Việt",
                        sample: "Câu 1: A. Dòng 1: ích bình phương trừ 5 ích cộng 6 bằng 0.",
                        selection: $settingsManager.settings.selectedVietnameseVoiceIdentifier
                    )
                } label: {
                    HStack {
                        Text("Giọng tiếng Việt")
                        Spacer()
                        Text(voiceName(settingsManager.settings.selectedVietnameseVoiceIdentifier, language: "vi-VN")).foregroundColor(.secondary)
                    }
                }
                NavigationLink {
                    VoiceSelectionView(
                        languagePrefix: "en",
                        title: "Giọng tiếng Anh",
                        sample: "Question 1: C. Line 1: x squared minus 5 x plus 6 equals 0.",
                        selection: $settingsManager.settings.selectedVoiceIdentifier
                    )
                } label: {
                    HStack {
                        Text("Giọng tiếng Anh")
                        Spacer()
                        Text(voiceName(settingsManager.settings.selectedVoiceIdentifier, language: "en-US")).foregroundColor(.secondary)
                    }
                }
                sliderRow("Tốc độ câu trả lời thường", value: $settingsManager.settings.speechRate, range: 0.35...0.6, step: 0.025, label: percent(settingsManager.settings.speechRate))
                Toggle("Ẩn chữ, chỉ nghe", isOn: $settingsManager.settings.hideTextSpeakOnly)
            }

            Section {
                Button {
                    if demoSpeaker.isPlaying {
                        demoSpeaker.stop()
                    } else {
                        playDemoSample()
                    }
                } label: {
                    HStack {
                        Spacer()
                        Image(systemName: demoSpeaker.isPlaying ? "stop.fill" : "play.circle.fill")
                        Text(demoSpeaker.isPlaying ? "Dừng nghe thử" : "Nghe thử với cài đặt hiện tại")
                            .fontWeight(.semibold)
                        Spacer()
                    }
                    .foregroundColor(demoSpeaker.isPlaying ? Theme.danger : Theme.accent)
                }
            } footer: {
                Text("Đọc mẫu biệt lập 3 câu trắc nghiệm và 1 bài tự luận 4 dòng theo cài đặt hiện tại — không bao giờ ghi đè bài thi đang mở.")
            }
        }
        .navigationTitle("Đọc câu trả lời")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: settingsManager.settings) { _, _ in ReadingEngine.shared.refreshConfigFromSettings() }
        .onDisappear { demoSpeaker.stop() }
    }

    private func sliderRow(_ title: String, value: Binding<Float>, range: ClosedRange<Float>, step: Float, label: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack { Text(title); Spacer(); Text(label).foregroundColor(.secondary).monospacedDigit() }
            Slider(value: value, in: range, step: step).tint(Theme.accent)
        }
    }

    private func doubleSliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double, label: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack { Text(title); Spacer(); Text(label).foregroundColor(.secondary).monospacedDigit() }
            Slider(value: value, in: range, step: step).tint(Theme.accent)
        }
    }

    private func playDemoSample() {
        let sample = #"""
        TYPE: MIXED
        Q1: A
        Q2: a Đ, b S, c Đ, d S
        Q3: 2,5
        P1: Bài 1
        L1: Ta có phương trình $x^2 - 5x + 6 = 0$.
        L2: Tính $\Delta = (-5)^2 - 4 \cdot 6 = 1$.
        L3: Vì $\Delta > 0$ nên phương trình có hai nghiệm phân biệt.
        L4: $x_1 = 2$, $x_2 = 3$.
        FINAL: Vậy tập nghiệm là $S = \{2; 3\}$.
        """#
        demoSpeaker.play(sampleText: sample, settings: settingsManager.settings)
    }
}

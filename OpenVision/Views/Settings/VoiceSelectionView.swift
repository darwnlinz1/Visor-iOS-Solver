// OpenVision - VoiceSelectionView.swift
// Apple voice picker for one language (Vietnamese or English answers).
// Fixes §3 audit bugs: removes nested Buttons inside List rows, activates audio route via
// AudioSessionManager, tracks real preview completion via delegate, and stops preview on `.onDisappear`.

import SwiftUI
import AVFoundation
import UIKit

@MainActor
private final class VoicePreviewPlayer: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published private(set) var activeVoiceKey: String?

    private let synthesizer = AVSpeechSynthesizer()

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func preview(sample: String, identifier: String?, languagePrefix: String) {
        let key = identifier ?? "__auto__"
        if activeVoiceKey == key {
            stop()
            return
        }
        stop()
        activeVoiceKey = key
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await AudioSessionManager.shared.verifyLivePlaybackRoute(
                preferGlasses: SettingsManager.shared.settings.preferGlassesMic,
                isMicActive: VoiceCommandService.shared.isListening
            )
            guard self.activeVoiceKey == key else { return }
            let utterance = AVSpeechUtterance(string: sample)
            utterance.voice = identifier.flatMap { AVSpeechSynthesisVoice(identifier: $0) }
                ?? TTSService.bestVoice(for: languagePrefix == "vi" ? "vi-VN" : "en-US")
            utterance.rate = SettingsManager.shared.settings.clampedSpeechRate
            self.synthesizer.speak(utterance)
        }
    }

    func stop() {
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
        activeVoiceKey = nil
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.activeVoiceKey = nil
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.activeVoiceKey = nil
        }
    }
}

struct VoiceSelectionView: View {
    /// "vi" or "en".
    let languagePrefix: String
    let title: String
    let sample: String
    @Binding var selection: String?

    @State private var voices: [AVSpeechSynthesisVoice] = []
    @StateObject private var previewPlayer = VoicePreviewPlayer()

    var body: some View {
        List {
            Section {
                voiceRow(name: "Tự động (giọng tốt nhất đã cài)", quality: nil, identifier: nil)
            } footer: {
                Text("Tự chọn giọng chất lượng cao nhất (Premium › Enhanced › Default) có trên máy.")
            }

            ForEach([AVSpeechSynthesisVoiceQuality.premium, .enhanced, .default], id: \.rawValue) { quality in
                let group = voices.filter { $0.quality == quality }
                if !group.isEmpty {
                    Section {
                        ForEach(group, id: \.identifier) { voice in
                            voiceRow(name: voice.name, quality: voice.quality, identifier: voice.identifier)
                        }
                    } header: {
                        Text(TTSService.qualityDisplayName(quality))
                    }
                }
            }

            Section {
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    HStack {
                        Label("Mở Cài đặt iOS", systemImage: "gear")
                        Spacer()
                        Image(systemName: "arrow.up.right.square")
                            .foregroundColor(.secondary)
                    }
                }
            } footer: {
                Text("Giọng Enhanced/Premium phát âm tự nhiên hơn nhiều. Tải trong Cài đặt iOS → Trợ năng → Nội dung được đọc → Giọng nói.")
            }
        }
        .navigationTitle(title)
        .onAppear {
            voices = TTSService.availableVoices(for: languagePrefix)
        }
        .onDisappear {
            previewPlayer.stop()
        }
    }

    // MARK: - Voice Row (Sibling buttons — zero nested Buttons in List!)

    @ViewBuilder
    private func voiceRow(name: String, quality: AVSpeechSynthesisVoiceQuality?, identifier: String?) -> some View {
        let previewKey = identifier ?? "__auto__"
        let isPreviewing = previewPlayer.activeVoiceKey == previewKey

        HStack(spacing: 12) {
            Button {
                selection = identifier
                ReadingEngine.shared.refreshConfigFromSettings()
                HapticFeedback.selection()
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(name)
                            .foregroundColor(.primary)
                        if let quality {
                            Text(TTSService.qualityDisplayName(quality))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    Spacer()
                    if selection == identifier {
                        Image(systemName: "checkmark")
                            .foregroundColor(Theme.accent)
                            .fontWeight(.semibold)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                previewPlayer.preview(sample: sample, identifier: identifier, languagePrefix: languagePrefix)
            } label: {
                Image(systemName: isPreviewing ? "stop.circle.fill" : "play.circle")
                    .font(.title3)
                    .foregroundColor(isPreviewing ? Theme.danger : Theme.accent)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isPreviewing ? "Dừng nghe thử \(name)" : "Nghe thử \(name)")
        }
    }
}

#Preview {
    NavigationStack {
        VoiceSelectionView(languagePrefix: "vi", title: "Giọng tiếng Việt",
                           sample: "Xin chào, đáp án là x bằng 2.", selection: .constant(nil))
    }
}

// OpenVision - GeminiSettingsView.swift
// Gemini API key configuration, configurable Dec 2026 model fallback chain editor, and EssayWireV3 toggle.
// Saves explicitly ONLY when tapping "Lưu" (fixes §3 silent save on `.onDisappear` bug!).

import SwiftUI

struct GeminiSettingsView: View {
    @EnvironmentObject var settingsManager: SettingsManager
    @Environment(\.dismiss) private var dismiss

    @State private var apiKey: String = ""
    @State private var modelChainDraft: [String] = []
    @State private var newModelName: String = ""
    @State private var preferEssayWireV3: Bool = true
    @State private var loaded = false

    private var effectiveDraftChain: [String] {
        modelChainDraft.isEmpty ? GeminiLiveService.defaultModelChain : modelChainDraft
    }

    var body: some View {
        Form {
            // API Key
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text("API key")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    SecureField("AQ.… hoặc AIza…  (nhiều key: cách nhau bằng dấu phẩy)", text: $apiKey)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                }
            } header: {
                Text("Xác thực")
            } footer: {
                let count = GeminiLiveService.parseKeys(apiKey).count
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 4) {
                        Image(systemName: count > 0 ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundColor(count > 0 ? Theme.success : Theme.warning)
                        Text(count > 0 ? "\(count) key — lưu trong Keychain của máy, không nằm trong mã nguồn" : "Chưa có key: app không thể gọi Gemini")
                            .foregroundColor(count > 0 ? Theme.success : Theme.warning)
                    }
                    Text("Quota tính theo PROJECT và theo model, không theo key: chỉ thêm key từ các project Google Cloud khác nhau mới tăng quota.")
                        .foregroundColor(.secondary)
                }
                .font(.caption)
            }

            // Dec 2026 Configurable Model Chain
            Section {
                ForEach(Array(effectiveDraftChain.enumerated()), id: \.offset) { index, model in
                    HStack {
                        Text("#\(index + 1)")
                            .font(.caption.monospacedDigit().weight(.bold))
                            .foregroundColor(index == 0 ? Theme.accent : .secondary)
                            .frame(width: 24, alignment: .leading)
                        Text(model)
                            .font(.subheadline.monospaced())
                        Spacer()
                        if index == 0 {
                            Text("Ưu tiên")
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(Theme.accent)
                        }
                    }
                }
                .onDelete { offsets in
                    var working = effectiveDraftChain
                    working.remove(atOffsets: offsets)
                    modelChainDraft = working
                }
                .onMove { source, destination in
                    var working = effectiveDraftChain
                    working.move(fromOffsets: source, toOffset: destination)
                    modelChainDraft = working
                }

                HStack {
                    TextField("Thêm model (vd: gemini-4-hydrogen)", text: $newModelName)
                        .font(.subheadline.monospaced())
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                    Button {
                        addModelToChain()
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .foregroundColor(Theme.accent)
                    }
                    .disabled(newModelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                Button("Khôi phục chuỗi mặc định (12/2026)") {
                    modelChainDraft = []
                    HapticFeedback.selection()
                }
                .font(.caption.weight(.semibold))
                .foregroundColor(Theme.accent)
            } header: {
                Text("Chuỗi model dự phòng (Tháng 12/2026)")
            } footer: {
                Text("Mặc định: \(GeminiLiveService.defaultModelChain.joined(separator: " → ")). Khi gặp lỗi 429/503, app tự xoay vòng thông minh giữ nguyên ảnh đã tải.")
            }

            // EssayWireV3 protocol toggle
            Section {
                Toggle(isOn: $preferEssayWireV3) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Giao thức Tự luận Toán EssayWireV3")
                        Text("Chống vỡ LaTeX, hỗ trợ bảng biến thiên và thẻ phát âm chuẩn THPT & Đại học")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            } header: {
                Text("Định dạng giải toán")
            }

            // Help
            Section {
                Link(destination: URL(string: "https://aistudio.google.com/app/apikey")!) {
                    HStack {
                        Text("Lấy API key (Google AI Studio)")
                        Spacer()
                        Image(systemName: "arrow.up.right.square")
                            .foregroundColor(.secondary)
                    }
                }
            } header: {
                Text("Trợ giúp")
            } footer: {
                Text("Thay đổi chỉ được lưu khi bạn bấm \"Lưu\" ở góc trên bên phải.")
            }
        }
        .navigationTitle("Gemini")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            guard !loaded else { return }
            loaded = true
            apiKey = settingsManager.settings.geminiAPIKey
            modelChainDraft = settingsManager.settings.customModelChain
            preferEssayWireV3 = settingsManager.settings.preferEssayWireV3
        }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Lưu") {
                    saveSettings()
                    dismiss()
                }
                .fontWeight(.semibold)
            }
        }
    }

    private func addModelToChain() {
        let trimmed = newModelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var working = effectiveDraftChain
        if !working.contains(trimmed) {
            working.append(trimmed)
        }
        modelChainDraft = working
        newModelName = ""
        HapticFeedback.light()
    }

    private func saveSettings() {
        settingsManager.settings.geminiAPIKey = GeminiLiveService.parseKeys(apiKey).joined(separator: ", ")
        let normalizedChain = modelChainDraft
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        settingsManager.settings.customModelChain = (normalizedChain == GeminiLiveService.defaultModelChain) ? [] : normalizedChain
        settingsManager.settings.preferEssayWireV3 = preferEssayWireV3
        GeminiLiveService.modelChain = settingsManager.settings.customModelChain
        settingsManager.saveNow()
        HapticFeedback.success()
    }
}

#Preview {
    NavigationStack {
        GeminiSettingsView()
            .environmentObject(SettingsManager.shared)
    }
}

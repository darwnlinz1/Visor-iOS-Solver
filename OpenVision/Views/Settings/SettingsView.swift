// OpenVision - SettingsView.swift
// Settings organized for v4.0 with Liquid Glass obsidian chrome, SettingsIconBadge, and quick Health Check.

import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var settingsManager: SettingsManager
    @EnvironmentObject var glassesManager: GlassesManager
    @ObservedObject private var healthCheck = ConnectionHealthCheckService.shared

    var body: some View {
        NavigationStack {
            Form {
                // 0. Quick End-to-End Connection Health Check
                Section {
                    Button {
                        Task { await healthCheck.runHealthCheck() }
                    } label: {
                        HStack(spacing: 12) {
                            SettingsIconBadge(icon: "waveform.path.ecg", tint: healthTint)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Kiểm tra kết nối (Kính · Mạng · Loa)")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundColor(Theme.textPrimary)
                                if let report = healthCheck.lastReport {
                                    Text("\(report.overallStatus.displayName) · \(report.elapsedMs) ms · \(report.networkAndAPI.connectionKind.vietnameseLabel)")
                                        .font(.caption)
                                        .foregroundColor(Theme.textSecondary)
                                } else {
                                    Text("Chạy thử 3 đầu dò và tự đọc kiểm chứng ra loa kính")
                                        .font(.caption)
                                        .foregroundColor(Theme.textSecondary)
                                }
                            }
                            Spacer()
                            if healthCheck.isChecking {
                                ProgressView().tint(Theme.accent)
                            } else {
                                Image(systemName: "play.circle.fill")
                                    .foregroundColor(Theme.accent)
                            }
                        }
                    }
                    .disabled(healthCheck.isChecking)
                    .openVisionSettingsRow()
                } header: {
                    Text("Chẩn đoán nhanh")
                }

                // 1. Phần cứng & Độ ổn định kết nối
                Section {
                    NavigationLink {
                        GlassesSettingsView()
                    } label: {
                        HStack(spacing: 12) {
                            SettingsIconBadge(icon: "eyeglasses", tint: glassesManager.isRegistered ? Theme.success : Theme.warning)
                            Text("Kính Ray-Ban Meta")
                            Spacer()
                            Image(systemName: glassesManager.isRegistered ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                                .foregroundColor(glassesManager.isRegistered ? Theme.success : Theme.warning)
                        }
                    }
                    .openVisionSettingsRow()

                    NavigationLink {
                        WorkflowModeSettingsView()
                    } label: {
                        HStack(spacing: 12) {
                            SettingsIconBadge(icon: "bolt.shield.fill", tint: Theme.accent)
                            Text("Ổn định kết nối & Thông báo")
                            Spacer()
                            Text(settingsManager.settings.usageMode.shortLabel)
                                .foregroundColor(.secondary)
                        }
                    }
                    .openVisionSettingsRow()
                } header: {
                    Text("Kính & Độ ổn định")
                }

                // 2. Gemini
                Section {
                    NavigationLink {
                        GeminiSettingsView()
                    } label: {
                        HStack(spacing: 12) {
                            SettingsIconBadge(icon: "sparkles", tint: Theme.iridescentViolet)
                            Text("Gemini")
                            Spacer()
                            if settingsManager.settings.isGeminiConfigured {
                                Text("\(GeminiLiveService.parseKeys(settingsManager.settings.geminiAPIKey).count) key")
                                    .foregroundColor(.secondary)
                            } else {
                                Text("Chưa có key")
                                    .foregroundColor(Theme.warning)
                                Image(systemName: "exclamationmark.circle.fill")
                                    .foregroundColor(Theme.warning)
                            }
                        }
                    }
                    .openVisionSettingsRow()
                } header: {
                    Text("AI")
                }

                // 3. Nghe & Đọc
                Section {
                    NavigationLink {
                        VoiceSettingsView()
                    } label: {
                        HStack(spacing: 12) {
                            SettingsIconBadge(icon: "mic.fill", tint: Theme.info)
                            Text("Nghe giọng nói")
                            Spacer()
                            Text(settingsManager.settings.buttonFirstA2DPMode && settingsManager.settings.usageMode == .study
                                 ? "Nút kính (A2DP)"
                                 : (settingsManager.settings.wakeWordEnabled ? settingsManager.settings.wakeWord : "Tắt"))
                                .foregroundColor(.secondary)
                        }
                    }
                    .openVisionSettingsRow()

                    NavigationLink {
                        ReadingSettingsView()
                    } label: {
                        HStack(spacing: 12) {
                            SettingsIconBadge(icon: "speaker.wave.3.fill", tint: Theme.success)
                            Text("Đọc câu trả lời")
                            Spacer()
                            Text(settingsManager.settings.dictationMode ? "Đọc chép" : "Liên tục")
                                .foregroundColor(.secondary)
                        }
                    }
                    .openVisionSettingsRow()

                    NavigationLink {
                        MathSpeechSettingsView()
                    } label: {
                        HStack(spacing: 12) {
                            SettingsIconBadge(icon: "function", tint: Theme.accentBright)
                            Text("Đọc toán tiếng Việt")
                            Spacer()
                            Text(settingsManager.settings.mathEducationLevel.displayName)
                                .foregroundColor(.secondary)
                        }
                    }
                    .openVisionSettingsRow()
                } header: {
                    Text("Âm thanh & Giọng đọc")
                }

                // 4. Trợ lý
                Section {
                    NavigationLink {
                        AdditionalInstructionsView()
                    } label: {
                        HStack(spacing: 12) {
                            SettingsIconBadge(icon: "text.quote", tint: Theme.heading)
                            Text("Hướng dẫn riêng")
                        }
                    }
                    .openVisionSettingsRow()

                    NavigationLink {
                        MemoriesView()
                    } label: {
                        HStack(spacing: 12) {
                            SettingsIconBadge(icon: "brain", tint: Theme.iridescentMagenta)
                            Text("Ghi nhớ")
                            Spacer()
                            Text("\(settingsManager.settings.memories.count)")
                                .foregroundColor(.secondary)
                        }
                    }
                    .openVisionSettingsRow()
                } header: {
                    Text("Trợ lý")
                }

                // 5. Gỡ lỗi
                Section {
                    NavigationLink {
                        DebugSettingsView()
                    } label: {
                        HStack(spacing: 12) {
                            SettingsIconBadge(icon: "ladybug.fill", tint: Theme.warning)
                            Text("Gỡ lỗi & Nhật ký")
                        }
                    }
                    .openVisionSettingsRow()
                } header: {
                    Text("Chẩn đoán")
                }

                // 6. Giới thiệu
                Section {
                    HStack {
                        Label("Phiên bản", systemImage: "info.circle")
                        Spacer()
                        Text("\(Config.appVersion) (\(Config.buildNumber))")
                            .foregroundColor(.secondary)
                    }
                    .openVisionSettingsRow()
                    HStack {
                        Label("Meta DAT SDK", systemImage: "cpu")
                        Spacer()
                        Text("1.1.0")
                            .foregroundColor(.secondary)
                    }
                    .openVisionSettingsRow()
                    HStack {
                        Label("Model", systemImage: "sparkles")
                        Spacer()
                        Text(GeminiLiveService.modelChain.joined(separator: " → "))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .openVisionSettingsRow()
                    Link(destination: URL(string: "https://github.com/darwnlinz1/Visor-iOS-Solver")!) {
                        Label("Mã nguồn trên GitHub", systemImage: "link")
                    }
                    .openVisionSettingsRow()
                } header: {
                    Text("Giới thiệu")
                } footer: {
                    Text("OpenVision v4.0 — Mã nguồn mở (MIT).")
                }
            }
            .openVisionSettingsCanvas()
            .navigationTitle("Cài đặt")
        }
    }

    private var healthTint: Color {
        switch healthCheck.lastReport?.overallStatus {
        case .green: return Theme.success
        case .yellow: return Theme.warning
        case .red: return Theme.danger
        case .none: return Theme.accent
        }
    }
}

#Preview {
    SettingsView()
        .environmentObject(SettingsManager.shared)
        .environmentObject(GlassesManager.shared)
        .preferredColorScheme(.dark)
}

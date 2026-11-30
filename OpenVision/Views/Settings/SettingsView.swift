// OpenVision - SettingsView.swift
// Settings organized per PLAN.md §4.5 & §14.2:
// Kính Ray-Ban Meta, Chế độ & Độ ổn định / Thông báo tiến trình, Gemini, Nghe, Đọc câu trả lời,
// Đọc toán tiếng Việt, Trợ lý, Gỡ lỗi, Giới thiệu (correct GitHub link).

import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var settingsManager: SettingsManager
    @EnvironmentObject var glassesManager: GlassesManager

    var body: some View {
        NavigationStack {
            Form {
                // 1. Phần cứng & Độ ổn định kết nối
                Section {
                    NavigationLink {
                        GlassesSettingsView()
                    } label: {
                        HStack {
                            Label("Kính Ray-Ban Meta", systemImage: "eyeglasses")
                            Spacer()
                            Image(systemName: glassesManager.isRegistered ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                                .foregroundColor(glassesManager.isRegistered ? Theme.success : Theme.warning)
                        }
                    }

                    NavigationLink {
                        WorkflowModeSettingsView()
                    } label: {
                        HStack {
                            Label("Ổn định kết nối & Thông báo", systemImage: "bolt.shield.fill")
                            Spacer()
                            Text(settingsManager.settings.usageMode.shortLabel)
                                .foregroundColor(.secondary)
                        }
                    }
                } header: {
                    Text("Kính & Độ ổn định")
                }

                // 2. Gemini
                Section {
                    NavigationLink {
                        GeminiSettingsView()
                    } label: {
                        HStack {
                            Label("Gemini", systemImage: "sparkles")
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
                } header: {
                    Text("AI")
                }

                // 3. Nghe & Đọc
                Section {
                    NavigationLink {
                        VoiceSettingsView()
                    } label: {
                        HStack {
                            Label("Nghe giọng nói", systemImage: "mic.fill")
                            Spacer()
                            Text(settingsManager.settings.buttonFirstA2DPMode && settingsManager.settings.usageMode == .study
                                 ? "Nút kính (A2DP)"
                                 : (settingsManager.settings.wakeWordEnabled ? settingsManager.settings.wakeWord : "Tắt"))
                                .foregroundColor(.secondary)
                        }
                    }

                    NavigationLink {
                        ReadingSettingsView()
                    } label: {
                        HStack {
                            Label("Đọc câu trả lời", systemImage: "speaker.wave.3.fill")
                            Spacer()
                            Text(settingsManager.settings.dictationMode ? "Đọc chép" : "Liên tục")
                                .foregroundColor(.secondary)
                        }
                    }

                    NavigationLink {
                        MathSpeechSettingsView()
                    } label: {
                        Label("Đọc toán tiếng Việt", systemImage: "function")
                    }
                } header: {
                    Text("Âm thanh & Giọng đọc")
                }

                // 4. Trợ lý
                Section {
                    NavigationLink {
                        AdditionalInstructionsView()
                    } label: {
                        Label("Hướng dẫn riêng", systemImage: "text.quote")
                    }

                    NavigationLink {
                        MemoriesView()
                    } label: {
                        HStack {
                            Label("Ghi nhớ", systemImage: "brain")
                            Spacer()
                            Text("\(settingsManager.settings.memories.count)")
                                .foregroundColor(.secondary)
                        }
                    }
                } header: {
                    Text("Trợ lý")
                }

                // 5. Gỡ lỗi
                Section {
                    NavigationLink {
                        DebugSettingsView()
                    } label: {
                        Label("Gỡ lỗi & Nhật ký", systemImage: "ladybug.fill")
                    }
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
                    HStack {
                        Label("Meta DAT SDK", systemImage: "cpu")
                        Spacer()
                        Text("1.1.0")
                            .foregroundColor(.secondary)
                    }
                    HStack {
                        Label("Model", systemImage: "sparkles")
                        Spacer()
                        Text(GeminiLiveService.modelChain.joined(separator: " → "))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Link(destination: URL(string: "https://github.com/darwnlinz1/Visor-iOS-Solver")!) {
                        Label("Mã nguồn trên GitHub", systemImage: "link")
                    }
                } header: {
                    Text("Giới thiệu")
                } footer: {
                    Text("OpenVision — Mã nguồn mở (MIT).")
                }
            }
            .navigationTitle("Cài đặt")
        }
    }
}

#Preview {
    SettingsView()
        .environmentObject(SettingsManager.shared)
        .environmentObject(GlassesManager.shared)
}

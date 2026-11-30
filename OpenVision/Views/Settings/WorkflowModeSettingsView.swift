// OpenVision - WorkflowModeSettingsView.swift
// Connection stability, live spoken/visual progress announcements, Button-First A2DP mode,
// Glasses-Only delivery protection, Background KeepAlive, and Study/General operating modes.

import SwiftUI

struct WorkflowModeSettingsView: View {
    @EnvironmentObject var settingsManager: SettingsManager

    private var selectedMode: UsageMode {
        settingsManager.settings.usageMode
    }

    var body: some View {
        Form {
            connectionStabilitySection
            statusAnnouncementsSection
            modeSelectionSection
            studyPromptSection
            activeButtonSummarySection
        }
        .navigationTitle("Ổn định & Thông báo")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - Connection & Audio Delivery Ultra-Stability (v3.0)

    private var connectionStabilitySection: some View {
        Section {
            Toggle(isOn: $settingsManager.settings.buttonFirstA2DPMode) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Chế độ Nút kính A2DP (ổn định nhất)")
                    Text("Tắt mic HFP chạy ngầm khi ở chế độ Giải bài: ảnh truyền nhanh hơn, loa kính stereo rõ hơn, tránh xung đột Bluetooth")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Toggle(isOn: $settingsManager.settings.keepSessionAliveInBackground) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Giữ kết nối âm thanh khi khoá máy")
                    Text("Chống iOS ngắt nền sau 30 giây và chống lỗi 561015905 khiến loa kính câm tiếng khi để iPhone trong túi")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Toggle(isOn: $settingsManager.settings.glassesOnlyPlayback) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Chỉ phát qua loa kính (khi kính đang nối)")
                    Text("Nếu loa kính tạm rớt, app thử nối lại rồi giữ đáp án chờ phát bù — không rò tiếng ra loa iPhone")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Toggle(isOn: $settingsManager.settings.perPhotoCleanContext) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Gửi gọn 1 ảnh/lượt (tăng tốc 4×)")
                    Text("Không gửi kèm lại ảnh của các câu cũ khi chụp câu mới — tiết kiệm mạng 4G và hạn mức API")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Picker("Chất lượng nén gửi AI", selection: $settingsManager.settings.photoUploadProfile) {
                ForEach(PhotoUploadProfile.allCases) { profile in
                    Text(profile.displayName).tag(profile.rawValue)
                }
            }
        } header: {
            Text("Độ ổn định kết nối & Loa kính")
        } footer: {
            Text("Cấu hình mặc định đã tối ưu cho 60+ câu liên tục: chụp nhanh ~1–2s, gửi ~250–350 KB, tự khôi phục AVSpeechSynthesizer nếu bị treo.")
        }
    }

    // MARK: - Live Pipeline Status Announcements

    private var statusAnnouncementsSection: some View {
        Section {
            Picker("Thông báo tiến trình qua kính", selection: $settingsManager.settings.statusCueMode) {
                ForEach(StatusCueMode.allCases) { mode in
                    Text(mode.displayName).tag(mode.rawValue)
                }
            }
            .onChange(of: settingsManager.settings.statusCueMode) { _, newValue in
                settingsManager.settings.spokenStatusUpdates = (newValue != StatusCueMode.off.rawValue)
            }

            if settingsManager.settings.resolvedStatusCueMode == .full {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Nhắc khi Agent đang giải lâu")
                        Spacer()
                        Text(settingsManager.settings.thinkingHeartbeatSeconds <= 0
                             ? "Tắt"
                             : "Mỗi \(Int(settingsManager.settings.thinkingHeartbeatSeconds)) giây")
                            .foregroundColor(.secondary)
                            .monospacedDigit()
                    }
                    Slider(value: $settingsManager.settings.thinkingHeartbeatSeconds, in: 0...30, step: 2)
                        .tint(Theme.accent)
                }
            }

            Toggle(isOn: $settingsManager.settings.pauseWakeWordDuringMusic) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Nhả mic kính khi đang nghe nhạc")
                    Text("Giữ nhạc A2DP mượt và không phát tiếng bíp HFP")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        } header: {
            Text("Thông báo tiến trình trực tiếp")
        } footer: {
            Text(settingsManager.settings.resolvedStatusCueMode.subtitle + " Mọi thông báo chạy trên làn ưu tiên thấp nên không bao giờ cắt ngang đáp án.")
        }
    }

    // MARK: - Usage Mode & Study Prompt

    private var modeSelectionSection: some View {
        Section {
            ForEach(UsageMode.allCases) { mode in
                Button {
                    HapticFeedback.light()
                    settingsManager.settings.usageMode = mode
                } label: {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: mode.systemImage)
                            .font(.title3)
                            .foregroundColor(selectedMode == mode ? Theme.accent : .secondary)
                            .frame(width: 28)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(mode.displayName).font(.headline).foregroundColor(.primary)
                            Text(mode.summary).font(.caption).foregroundColor(.secondary)
                        }
                        Spacer(minLength: 8)
                        if selectedMode == mode {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.title3)
                                .foregroundColor(Theme.accent)
                        }
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        } header: {
            Text("Chế độ hoạt động")
        }
    }

    private var studyPromptSection: some View {
        Section {
            TextField("Giải bài trong ảnh này.", text: $settingsManager.settings.studySolvePrompt, axis: .vertical)
                .lineLimit(2...4)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(UsageMode.studyPromptPresets, id: \.self) { preset in
                        let isSelected = effectiveStudyPrompt == preset
                        Button {
                            HapticFeedback.light()
                            settingsManager.settings.studySolvePrompt = preset
                        } label: {
                            Text(preset)
                                .font(.caption)
                                .lineLimit(1)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Capsule().fill(isSelected ? Theme.accent.opacity(0.22) : Color.secondary.opacity(0.16)))
                                .overlay(Capsule().stroke(isSelected ? Theme.accent : Color.clear, lineWidth: 1))
                                .foregroundColor(isSelected ? Theme.accent : .primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("Prompt tự động khi nhấn nút kính")
        }
    }

    private var activeButtonSummarySection: some View {
        Section {
            row("Nhấn 1 lần", GlassesWorkflowPolicy.action(for: .shortPress, settings: settingsManager.settings).displayName)
            row("Nhấn 2 lần", GlassesWorkflowPolicy.action(for: .doublePress, settings: settingsManager.settings).displayName)
            row("Giữ nút", GlassesWorkflowPolicy.action(for: .hold, settings: settingsManager.settings).displayName)
        } header: {
            Text("Thao tác nút kính hiện tại")
        }
    }

    private var effectiveStudyPrompt: String {
        UsageMode.resolvedSolvePrompt(customPrompt: settingsManager.settings.studySolvePrompt, speaksVietnamese: true)
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).font(.caption).foregroundColor(.secondary).multilineTextAlignment(.trailing)
        }
    }
}

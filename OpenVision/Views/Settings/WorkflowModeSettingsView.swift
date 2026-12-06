// OpenVision - WorkflowModeSettingsView.swift
// v4.0 Connection stability, Zero-Quality-Loss binary upload note, Continuous Spoken Pipeline Telemetry,
// Button-First A2DP mode, Glasses-Only delivery protection, Background KeepAlive, and Mode-Aware controls.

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

    // MARK: - Connection & Audio Delivery Ultra-Stability (v4.0)

    private var connectionStabilitySection: some View {
        Section {
            Toggle(isOn: $settingsManager.settings.buttonFirstA2DPMode) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Chế độ Nút kính A2DP (ổn định nhất)")
                    Text("Tắt mic HFP chạy ngầm khi rảnh ở chế độ Giải bài: ảnh truyền nhanh hơn, loa kính stereo rõ hơn, 0% bóp tiếng Spotify/nhạc")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Toggle(isOn: $settingsManager.settings.keepSessionAliveInBackground) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Giữ kết nối âm thanh khi khoá máy")
                    Text("Cấp BackgroundExecutionLease không bóp tiếng nhạc, tự nhả sau 3 phút gập kính và chống lỗi 561015905 trong túi")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Toggle(isOn: $settingsManager.settings.glassesOnlyPlayback) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Chỉ phát qua loa kính (khi kính đang nối)")
                    Text("Nếu loa kính tạm rớt, app giữ đáp án và tự đọc bù ngay khi Bluetooth kính kết nối lại — không rò ra loa iPhone")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Toggle(isOn: $settingsManager.settings.perPhotoCleanContext) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Gửi gọn ngữ cảnh 1 bộ ảnh/lượt")
                    Text("Không lặp lại ảnh của câu cũ khi chụp câu mới — tiết kiệm mạng 4G và hạn mức API")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Toggle(isOn: $settingsManager.settings.allowLosslessMarginCrop) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Cắt viền nền không suy hao (tuỳ chọn)")
                    Text("Mặc định Tắt: giữ 100% ảnh gốc bit-for-bit, truyền nhị phân nối tiếp 256 KiB/mảnh qua Resumable Files API")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        } header: {
            Text("Độ ổn định kết nối & Ảnh 0% Suy Hao")
        } footer: {
            Text("v4.0 tuyệt đối không nén lossy hay hạ độ phân giải ảnh kính. Rớt sóng giữa chừng tự nối đúng mảnh 256 KiB và tự nối dòng SSE bằng last_event_id.")
        }
    }

    // MARK: - Live Pipeline Status Announcements (§3E)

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
                        Text("Nhắc khi AI đang giải lâu")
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
                    Text("Giữ nhạc A2DP 100% âm lượng và không phát tiếng bíp HFP")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        } header: {
            Text("Thông báo quy trình liên tục qua tai nghe")
        } footer: {
            Text(settingsManager.settings.resolvedStatusCueMode.subtitle + " Cơ chế Dual-Lane coalesceLatest không bao giờ cắt ngang đáp án đang đọc.")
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
            row("Khi rảnh · Nhấn 1 lần", settingsManager.settings.usageMode == .general ? "Chụp ảnh & mở mic" : "Chụp & giải bài")
            row("Khi rảnh · Nhấn 2 lần", "Đánh thức loa & đọc lại đáp án gần nhất")
            row("Khi rảnh · Nhấn giữ (~1.2s)", "Kiểm tra kết nối (Kính · Mạng · Loa)")
            row("Đang đọc · Nhấn 1 lần", "Tạm dừng ↔ Tiếp tục đúng điểm dừng")
            row("Đang đọc · Nhấn 2 lần", "Đọc lại bước (2 lần liên tiếp: chậm 0.7×)")
            row("Đang đọc · Nhấn giữ", "Mở 6s mic PTT lệnh offline")
        } header: {
            Text("Điều khiển gọng kính theo chế độ (v4.0)")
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

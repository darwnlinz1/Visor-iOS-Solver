// OpenVision - GlassesSettingsView.swift
// Ray-Ban Meta DAT 1.1.0 settings: registration, MWDAT config diagnostics, live device health
// (battery/thermal/hinge), Mode-Aware capture button link & reconnect, Zero-Quality-Loss photo test,
// writable alert binding (§3 fix), and End-to-End Health Check trigger.

import SwiftUI
import MWDATCore

struct GlassesSettingsView: View {
    @EnvironmentObject var glassesManager: GlassesManager
    @EnvironmentObject var settingsManager: SettingsManager
    @ObservedObject private var healthCheck = ConnectionHealthCheckService.shared

    @State private var isRegistering: Bool = false
    @State private var errorMessage: String?
    @State private var showingUnregisterConfirmation: Bool = false
    @State private var testPhotoResult: String?
    @State private var isTestingPhoto = false

    private var glassesErrorBinding: Binding<Bool> {
        Binding(
            get: { glassesManager.errorMessage != nil },
            set: { isPresented in
                if !isPresented {
                    glassesManager.errorMessage = nil
                }
            }
        )
    }

    var body: some View {
        Form {
            registrationSection
            mwdatConfigSection

            if glassesManager.isRegistered {
                captureButtonSection
                photoSection
                statusSection
                toolsSection
            }

            Section {
                Link(destination: URL(string: "https://wearables.developer.meta.com/docs/develop/")!) {
                    HStack {
                        Text("Tài liệu Meta Wearables")
                        Spacer()
                        Image(systemName: "arrow.up.right.square")
                            .foregroundColor(.secondary)
                    }
                }
                NavigationLink {
                    TroubleshootingView()
                } label: {
                    Text("Khắc phục sự cố")
                }
            } header: {
                Text("Trợ giúp")
            }
        }
        .navigationTitle("Kính Ray-Ban Meta")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: settingsManager.settings.captureButtonEnabled) { _, _ in applyButtonLink() }
        .onChange(of: settingsManager.settings.captureButtonIncludeTouchpad) { _, _ in applyButtonLink() }
        .confirmationDialog("Huỷ đăng ký kính", isPresented: $showingUnregisterConfirmation, titleVisibility: .visible) {
            Button("Huỷ đăng ký", role: .destructive) {
                Task { await glassesManager.unregister() }
            }
            Button("Không", role: .cancel) {}
        } message: {
            Text("OpenVision sẽ ngắt khỏi kính. Bạn cần đăng ký lại qua app Meta AI để dùng tiếp.")
        }
        .alert("Lỗi", isPresented: glassesErrorBinding) {
            Button("OK") { glassesManager.errorMessage = nil }
        } message: {
            if let error = glassesManager.errorMessage { Text(error) }
        }
    }

    private var registrationSection: some View {
        Section {
            if let reason = glassesManager.sdkUnavailableReason {
                HStack(alignment: .top) {
                    Image(systemName: "exclamationmark.octagon.fill")
                        .foregroundColor(Theme.danger)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(reason).font(.subheadline).foregroundColor(Theme.danger)
                        Text("Các tính năng kính tắt cho tới khi mở lại app.").font(.caption).foregroundColor(.secondary)
                    }
                }
            }

            if glassesManager.isRegistered {
                HStack {
                    Image(systemName: "checkmark.circle.fill").foregroundColor(Theme.success)
                    Text("Đã đăng ký").foregroundColor(Theme.success)
                    Spacer()
                    Button("Huỷ đăng ký") { showingUnregisterConfirmation = true }
                        .foregroundColor(Theme.danger)
                        .font(.caption)
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Đăng ký với app Meta AI để OpenVision dùng được kính.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Button { register() } label: {
                        HStack {
                            Spacer()
                            if isRegistering {
                                ProgressView().padding(.trailing, 8)
                                Text("Đang mở Meta AI…")
                            } else {
                                Image(systemName: "person.badge.plus")
                                Text("Đăng ký app")
                            }
                            Spacer()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isRegistering || glassesManager.sdkUnavailableReason != nil || glassesManager.configurationReport.hasBlockingIssues)
                }
            }

            if let error = errorMessage {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundColor(Theme.warning)
                    Text(error).font(.caption).foregroundColor(Theme.warning)
                }
            }
        } header: {
            Text("Đăng ký")
        } footer: {
            Text("Bật Developer Mode trong app Meta AI (Cài đặt → Thiết bị → Kính → Developer Mode) trước khi đăng ký.")
        }
    }

    private var mwdatConfigSection: some View {
        let report = glassesManager.configurationReport
        return Section {
            HStack {
                Text("Chế độ MWDAT")
                Spacer()
                Text(report.uiModeLabel)
                    .font(.caption)
                    .foregroundColor(report.hasBlockingIssues ? Theme.danger : Theme.success)
            }
            HStack {
                Text("Apple Team ID")
                Spacer()
                Text(report.uiTeamIDLabel)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            HStack {
                Text("Bluetooth Classic")
                Spacer()
                Text(report.hasBluetoothClassic ? "Đã cấu hình" : "Thiếu")
                    .font(.caption)
                    .foregroundColor(report.hasBluetoothClassic ? Theme.success : Theme.danger)
            }
            ForEach(report.issues, id: \.self) { issue in
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundColor(Theme.warning)
                    Text(issue)
                        .font(.caption)
                        .foregroundColor(Theme.warning)
                }
            }
        } header: {
            Text("Kiểm tra cấu hình MWDAT")
        }
    }

    private var captureButtonSection: some View {
        Section {
            Toggle(isOn: $settingsManager.settings.captureButtonEnabled) {
                Label("Nút chụp gửi thẳng vào app", systemImage: "camera.shutter.button")
            }

            if settingsManager.settings.captureButtonEnabled {
                HStack {
                    Text("Trạng thái")
                    Spacer()
                    Circle()
                        .fill(glassesManager.isButtonLinkActive ? Theme.success : Theme.warning)
                        .frame(width: 8, height: 8)
                    Text(glassesManager.buttonLinkStatus)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.trailing)
                }

                Toggle("Tuỳ chỉnh riêng khi rảnh", isOn: $settingsManager.settings.useCustomButtonMapping)

                if settingsManager.settings.useCustomButtonMapping {
                    Picker("Bấm 1 lần", selection: $settingsManager.settings.shortPressAction) {
                        ForEach(GlassesButtonAction.allCases) { Text($0.displayName).tag($0) }
                    }
                    Picker("Giữ nút", selection: $settingsManager.settings.holdAction) {
                        ForEach(GlassesButtonAction.allCases) { Text($0.displayName).tag($0) }
                    }
                    Picker("Bấm 2 lần", selection: $settingsManager.settings.doublePressAction) {
                        ForEach(GlassesButtonAction.allCases) { Text($0.displayName).tag($0) }
                    }
                }

                Toggle(isOn: $settingsManager.settings.captureButtonIncludeTouchpad) {
                    Text("Nhận cả bàn chạm & vuốt chuyển bước")
                }

                Button {
                    Task { await glassesManager.reconnectButtonLink() }
                } label: {
                    Label("Kết nối lại nút kính ngay", systemImage: "arrow.triangle.2.circlepath")
                }
            }
        } header: {
            Text("Nút chụp trên kính (v4.0 theo chế độ)")
        } footer: {
            Text("Khi đang đọc lời giải: nhấn 1 lần = Tạm dừng ↔ Tiếp tục đúng điểm dừng; nhấn 2 lần = Đọc lại (2 lần liên tiếp đọc chậm 0.7×); giữ nút = 6 giây PTT offline.")
        }
    }

    private var photoSection: some View {
        Section {
            Toggle(isOn: $settingsManager.settings.fullResolutionPhotos) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Chụp ảnh 12 MP (Camera.photo)")
                    Text(settingsManager.settings.fullResolutionPhotos
                         ? "Ảnh 12 MP nguyên gốc truyền qua Bluetooth (~30–55s)"
                         : "Tắt (khuyên dùng): ảnh stream nhanh nguyên chất lượng (~1–2s), mát và ổn định 60+ lượt")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Toggle(isOn: $settingsManager.settings.allowLosslessMarginCrop) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Cắt viền nền không suy hao (MCU 16×16)")
                    Text("Mặc định Tắt: giữ 100% ảnh gốc bit-for-bit, tuyệt đối không nén lossy hay hạ độ phân giải")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Button { testPhoto() } label: {
                HStack {
                    Label("Chụp thử", systemImage: "camera")
                    Spacer()
                    if isTestingPhoto {
                        ProgressView()
                    } else if let testPhotoResult {
                        Text(testPhotoResult)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .disabled(isTestingPhoto || glassesManager.isTakingPhoto || glassesManager.connectedDevice == nil)
        } header: {
            Text("Ảnh Nguyên Chất Lượng (0% Suy Hao)")
        } footer: {
            Text("Mọi ảnh kính được đẩy nhị phân nguyên gốc qua Gemini Resumable Files API (256 KiB/mảnh) để bỏ phình Base64 mà không bao giờ giảm độ nét chữ.")
        }
    }

    private var statusSection: some View {
        let health = glassesManager.deviceHealth
        return Section {
            HStack {
                Text("Kính đang kết nối")
                Spacer()
                Text("\(glassesManager.connectedDeviceCount)").foregroundColor(.secondary)
            }
            if let battery = health.batteryPercent {
                HStack {
                    Text("Pin kính")
                    Spacer()
                    Text(health.isCharging ? "\(battery)% (Đang sạc)" : "\(battery)%")
                        .foregroundColor(battery <= 15 ? Theme.danger : .secondary)
                }
            }
            HStack {
                Text("Nhiệt độ kính")
                Spacer()
                Text(health.thermal.displayLabel)
                    .foregroundColor(health.thermal >= .severe ? Theme.danger : .secondary)
            }
            HStack {
                Text("Camera")
                Spacer()
                if glassesManager.isTakingPhoto {
                    Text("Đang chụp…").foregroundColor(Theme.accent)
                } else if glassesManager.isStreaming {
                    Text("Đang bật").foregroundColor(Theme.danger)
                } else {
                    Text("Tắt").foregroundColor(.secondary)
                }
            }
        } header: {
            Text("Sức khoẻ kính (DAT 1.1.0)")
        }
    }

    private var toolsSection: some View {
        Section {
            Button {
                Task { await healthCheck.runHealthCheck() }
            } label: {
                HStack {
                    Label("Kiểm tra toàn bộ kết nối (Kính · Mạng · Loa)", systemImage: "waveform.path.ecg")
                    Spacer()
                    if healthCheck.isChecking {
                        ProgressView()
                    } else if let report = healthCheck.lastReport {
                        Text(report.overallStatus.displayName)
                            .font(.caption.weight(.semibold))
                            .foregroundColor(report.overallStatus == .green ? Theme.success : (report.overallStatus == .yellow ? Theme.warning : Theme.danger))
                    }
                }
            }
            .disabled(healthCheck.isChecking)

            Button {
                Task { await glassesManager.openDATGlassesAppUpdate() }
            } label: {
                Label("Cài/cập nhật thành phần trên kính", systemImage: "arrow.down.circle")
            }

            if glassesManager.isStreaming {
                Button {
                    Task { await glassesManager.stopStreaming() }
                } label: {
                    Label("Tắt camera kính", systemImage: "video.slash")
                }
            }
        } header: {
            Text("Công cụ")
        }
    }

    private func applyButtonLink() {
        Task { await glassesManager.applySettings(settingsManager.settings) }
    }

    private func testPhoto() {
        isTestingPhoto = true
        testPhotoResult = nil
        let full = settingsManager.settings.fullResolutionPhotos
        Task {
            let started = Date()
            if let data = await glassesManager.captureFullResolutionPhoto(fullResolution: full) {
                let info = PhotoPayload.imageInfo(data)
                let dims = info.map { "\($0.width)×\($0.height)" } ?? "?"
                let src = glassesManager.lastPhotoSource ?? "?"
                testPhotoResult = String(format: "%@ (%@) · %.1f s", dims, src, Date().timeIntervalSince(started))
            } else {
                testPhotoResult = "Không chụp được"
            }
            isTestingPhoto = false
        }
    }

    private func register() {
        isRegistering = true
        errorMessage = nil
        Task {
            do {
                try await glassesManager.register()
                isRegistering = false
            } catch {
                isRegistering = false
                errorMessage = error.localizedDescription
            }
        }
    }
}

struct TroubleshootingView: View {
    var body: some View {
        List {
            Section("Độ ổn định Bluetooth & Loa kính") {
                TroubleshootingItem(
                    title: "Kiểm tra kết nối nhanh trước khi làm bài",
                    solution: "Nhấn giữ nút gọng kính (~1.2s) khi rảnh hoặc bấm thanh Kiểm tra trên màn hình Trực tiếp để đo Kính, Mạng, API và test loa thật."
                )
                TroubleshootingItem(
                    title: "Chụp nhiều câu bị mất tiếng trên loa kính",
                    solution: "Tắt chế độ 12 MP (dùng chụp nhanh ~1–2s), bật \"Chế độ Nút kính A2DP\" và \"Giữ kết nối chạy nền\" trong Cài đặt → Ổn định kết nối."
                )
                TroubleshootingItem(
                    title: "Bấm đúp nút chụp",
                    solution: "Khi rảnh: cưỡng chế đánh thức loa và đọc lại đáp án gần nhất. Khi đang đọc Tự luận: đọc lại bước hiện tại (2 lần liên tiếp đọc chậm 0.7× rõ ngoặc)."
                )
            }
            Section("Đăng ký") {
                TroubleshootingItem(title: "Đăng ký thất bại", solution: "Bật Developer Mode trong app Meta AI và kiểm tra mục Kiểm tra cấu hình MWDAT.")
            }
        }
        .navigationTitle("Khắc phục sự cố")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct TroubleshootingItem: View {
    let title: String
    let solution: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.weight(.medium))
            Text(solution).font(.caption).foregroundColor(.secondary)
        }
        .padding(.vertical, 4)
    }
}

// OpenVision - GlassesManager.swift
// Ultra-stable Meta Ray-Ban glasses manager on Meta Wearables DAT SDK 1.1.0 (v4.0 G-01..G-06):
// - G-01: Resumes `.paused` DAT 1.1.0 sessions cleanly even when `inputs != nil` (fixes permanent button deadlock).
// - G-02: Serializes `observePhoto` publisher events through a single FIFO AsyncStream so `.stopped` never races `photoData`.
// - G-03: Decodes `frame.makeUIImage()` and JPEG data off `@MainActor`, throttled to ~10 FPS for UI previews.
// - G-04: Guards `sessionErrorTask` with `sessionGeneration`, cancels `sessionStartTask`/`captureTask` in `endSession()`,
//         and explicitly calls `cam.photo.stop()` on capture timeout/cancellation.
// - G-05/G-06: 5-minute 12 MP failure cooldown, pinned `deviceID` across `devices` reorder, 150ms contact-bounce
//         deduplication, optional touchpad `.nav` swipe forwarding, and live `healthSnapshot()`.

import Foundation
import SwiftUI
import UIKit
import CoreMedia
import Synchronization
import OSLog
import MWDATCore
import MWDATCamera
import MWDATInputs

/// Outcome of `Wearables.configure()` at app start (OpenVisionApp.init).
@MainActor
enum WearablesBootstrap {
    private(set) static var configureError: String? = "Wearables.configure() chưa chạy"

    static var isConfigured: Bool { configureError == nil }

    static func configureSucceeded() {
        configureError = nil
    }

    static func configureFailed(_ reason: String) {
        configureError = reason
    }

    static var simulatesConfigureFailure: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.environment["OPENVISION_SIMULATE_DAT_CONFIG_FAILURE"] == "1"
        #else
        return false
        #endif
    }
}

@MainActor
final class GlassesManager: ObservableObject {
    // MARK: - Singleton

    static let shared = GlassesManager()

    // MARK: - Published Properties

    @Published var isRegistered: Bool = false
    @Published var connectedDevice: DeviceIdentifier?
    @Published var connectedDeviceCount: Int = 0
    @Published var isStreaming: Bool = false
    @Published var lastFrame: UIImage?
    private(set) var lastFrameTime: Date = .distantPast
    @Published var lastPhotoData: Data?
    @Published var errorMessage: String?
    @Published private(set) var isButtonLinkActive: Bool = false
    @Published private(set) var connectionPhase: GlassesConnectionPhase = .disabled
    @Published private(set) var buttonLinkStatus: String = "Tắt"
    @Published private(set) var isTakingPhoto: Bool = false
    @Published private(set) var sdkUnavailableReason: String?
    @Published private(set) var deviceHealth: GlassesDeviceHealth = GlassesDeviceHealth()
    @Published private(set) var configurationReport: MWDATConfigurationReport =
        MWDATConfigurationValidator.inspect(infoDictionary: Bundle.main.infoDictionary)

    /// Source of the last photo delivered by the glasses (T7.3 / T7.4).
    @Published private(set) var lastPhotoSource: String?
    /// Camera-on-demand telemetry (T7.9).
    @Published private(set) var cameraActivationCount: Int = 0
    @Published private(set) var totalCameraActiveSeconds: TimeInterval = 0

    static var sdkUnavailableMessage: String {
        "SDK kính chưa khởi tạo được: \(WearablesBootstrap.configureError ?? "không rõ lỗi")"
    }

    // MARK: - Internal FIFO Photo Event Pipeline (G-02)

    private enum PhotoEvent: Sendable {
        case stateStarted
        case stateStopped
        case stateOther(String)
        case data(Data)
        case error(detail: String, isHealthCritical: Bool)
        case progress(received: Int, total: Int)
    }

    // MARK: - Private Properties

    private var wearables: (any WearablesInterface)? {
        WearablesBootstrap.isConfigured ? Wearables.shared : nil
    }

    // Session
    private var deviceSession: DeviceSession?
    private var sessionStarted = false
    private var sessionPaused = false
    private var sessionGeneration = 0
    private var sessionStartTask: Task<DeviceSession?, Never>?
    private var sessionMonitorTask: Task<Void, Never>?
    private var sessionErrorTask: Task<Void, Never>?

    // Camera & shared capture task (T7.2 + G-02/G-04/G-05)
    private var camera: Camera?
    private var cameraActiveSince: Date?
    private var captureTask: Task<Data?, Never>?
    private var photoTokens: [any AnyListenerToken] = []
    private var photoEventContinuation: AsyncStream<PhotoEvent>.Continuation?
    private var photoEventTask: Task<Void, Never>?
    private var photoTimeoutTask: Task<Void, Never>?
    private var photoStarted = false
    private var pendingPhoto: CheckedContinuation<Data?, Never>?
    private var pendingPhotoID = UUID()
    private var lastTransferProgressAt: Date = .distantPast
    /// Time-boxed 5-minute 12 MP cooldown (G-05 — replaces permanent process lock).
    private var fullPhotoCooldown = FullPhotoCooldownPolicy()

    // Off-main video frame decoding & 10 FPS preview throttle (G-03, lock-free atomic timestamp)
    private nonisolated let videoFrameQueue = DispatchQueue(label: "com.openvision.glasses.video-frame", qos: .userInitiated)
    private nonisolated let previewThrottleNanos: UInt64 = 100_000_000
    private nonisolated let lastPreviewDecodeNanos = Atomic<UInt64>(0)

    // Capture / Action button link (MWDATInputs)
    private var wantsButtonLink = false
    private var linkIncludesTouchpad = false
    private var inputs: Inputs?
    private var inputsDrainTask: Task<Void, Never>?
    private var inputsStateToken: (any AnyListenerToken)?
    private var inputsErrorToken: (any AnyListenerToken)?
    private var inputsHasActivated = false
    private var inputsPermissionDenied = false
    private var inputsRevivalTask: Task<Void, Never>?
    private var linkRetryTask: Task<Void, Never>?
    private var reconnectPolicy = GlassesReconnectPolicy()
    private var inputDeduplicator = GlassesInputDeduplicator.hardwareDefault()
    private let actionButtonDetector = ActionButtonPressDetector()
    private var foregroundObserver: NSObjectProtocol?

    // Listener tokens
    private var registrationTask: Task<Void, Never>?
    private var devicesTask: Task<Void, Never>?
    private var deviceStateToken: (any AnyListenerToken)?
    private var stateListenerToken: (any AnyListenerToken)?
    private var videoFrameListenerToken: (any AnyListenerToken)?
    private var photoDataListenerToken: (any AnyListenerToken)?
    private var errorListenerToken: (any AnyListenerToken)?

    // MARK: - Callbacks

    var onVideoFrame: ((UIImage) -> Void)?
    var onVideoSampleBuffer: ((CMSampleBuffer) -> Void)?
    var onPhotoCaptured: ((Data) -> Void)?
    var onPhotoProgress: ((_ bytesReceived: Int, _ totalBytes: Int) -> Void)?
    var onCaptureButton: ((GlassesButtonPress) -> Void)?
    var onTouchSwipe: ((GlassesSwipeDirection) -> Void)?
    var onReconnecting: ((_ attempt: Int) -> Void)?
    var onHealthWarning: ((_ message: String) -> Void)?

    // MARK: - Initialization

    private init() {
        AppLog.info(.glasses, "Initializing GlassesManager (DAT 1.1.0 v4.0)")
        actionButtonDetector.onPressClassified = { [weak self] press in
            AppLog.info(.glasses, "Action button classified: \(press.rawValue)")
            self?.onCaptureButton?(press)
        }
        guard let wearables else {
            sdkUnavailableReason = Self.sdkUnavailableMessage
            setConnectionPhase(.sdkUnavailable(Self.sdkUnavailableMessage))
            AppLog.warning(.glasses, "\(Self.sdkUnavailableMessage) (glasses features off until the app restarts)")
            return
        }
        setupRegistrationListener(wearables)
        setupDevicesListener(wearables)
        setupForegroundObserver()
    }

    private func setConnectionPhase(_ phase: GlassesConnectionPhase) {
        connectionPhase = phase
        buttonLinkStatus = phase.displayText
        isButtonLinkActive = phase.isReady
    }

    private func setupForegroundObserver() {
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.configurationReport = MWDATConfigurationValidator.inspect(infoDictionary: Bundle.main.infoDictionary)
                let needsResume = self.sessionPaused || self.deviceSession?.state == .paused
                guard self.wantsButtonLink, (!self.isButtonLinkActive || needsResume), !self.inputsPermissionDenied else { return }
                guard self.isRegistered, self.connectedDevice != nil, !self.isTakingPhoto else { return }
                AppLog.info(.glasses, "App active — verifying/resuming glasses button link (paused=\(needsResume))")
                self.reconnectPolicy.reset()
                Task { await self.startButtonLink() }
            }
        }
    }

    private func requireSDK(reportError: Bool = true) -> (any WearablesInterface)? {
        if let wearables { return wearables }
        AppLog.warning(.glasses, Self.sdkUnavailableMessage)
        if reportError { errorMessage = Self.sdkUnavailableMessage }
        return nil
    }

    // MARK: - Diagnostics & Health Snapshot (G-06 / ConnectionHealthCheckService)

    /// Returns a live DAT 1.1.0 health snapshot, automatically waking a `.paused` session if requested.
    func healthSnapshot(autoResumeIfPaused: Bool = true) async -> GlassesHealthSnapshot {
        var didAutoResume = false
        if autoResumeIfPaused,
           connectedDevice != nil,
           isRegistered,
           (sessionPaused || deviceSession?.state == .paused) {
            didAutoResume = await resumeSessionIfPaused()
        }
        return GlassesHealthSnapshot(
            connectionState: connectionPhase,
            isRegistered: isRegistered,
            isConnected: connectedDevice != nil,
            isButtonLinkActive: isButtonLinkActive,
            batteryPercent: deviceHealth.batteryPercent,
            isCharging: deviceHealth.isCharging,
            thermalState: deviceHealth.thermal,
            hingeClosed: deviceHealth.isHingeOpen.map { !$0 },
            didAutoResume: didAutoResume,
            deviceID: connectedDevice.map { String(describing: $0) }
        )
    }

    /// Explicitly resumes a `.paused` DAT 1.1.0 session and restores `MWDATInputs` readiness (`G-01`).
    @discardableResult
    func resumeSessionIfPaused() async -> Bool {
        guard let session = deviceSession else { return false }
        guard sessionPaused || session.state == .paused else {
            return sessionStarted && session.state == .started
        }
        AppLog.info(.glasses, "Resuming paused DAT 1.1.0 DeviceSession (inputsAttached=\(inputs != nil))")
        session.resume()
        if await waitUntil(seconds: 6.0, { session.state == .started }) {
            sessionStarted = true
            sessionPaused = false
            if wantsButtonLink && !inputsPermissionDenied {
                if inputs != nil && inputsHasActivated {
                    setConnectionPhase(.ready)
                } else {
                    attachInputs(to: session)
                }
            }
            AppLog.info(.glasses, "Paused DAT 1.1.0 DeviceSession resumed cleanly")
            return true
        }
        AppLog.warning(.glasses, "Paused DAT 1.1.0 session did not resume within 6s — rebuilding")
        endSession()
        if wantsButtonLink && !inputsPermissionDenied {
            await startButtonLink()
        }
        return sessionStarted
    }

    // MARK: - Registration

    func register() async throws {
        AppLog.info(.glasses, "Starting registration")
        guard let wearables = requireSDK() else { return }

        for await state in wearables.registrationStateStream() {
            if case .registered = state {
                AppLog.info(.glasses, "Already registered")
                isRegistered = true
                return
            }
            break
        }

        do {
            try await wearables.startRegistration()
            AppLog.info(.glasses, "Registration initiated, waiting for Meta AI callback")
        } catch let regError as RegistrationError {
            let message = Self.userMessage(for: regError)
            errorMessage = message
            AppLog.error(.glasses, "Registration failed (\(regError)): \(message)")
            throw regError
        }
    }

    private static func userMessage(for error: RegistrationError) -> String {
        switch error {
        case .unauthorized:
            return "Meta chưa cho phép app này đăng ký. Kiểm tra App ID, Bundle ID và Team ID trong Wearables Developer Center (hoặc bật Developer Mode trong Meta AI)."
        case .metaAINotInstalled:
            return "Chưa cài ứng dụng Meta AI trên iPhone."
        case .configurationInvalid:
            return "Cấu hình MWDAT trong Info.plist chưa hợp lệ."
        case .networkUnavailable:
            return "Không có kết nối mạng để đăng ký với Meta AI."
        case .alreadyRegistered:
            return "App đã được đăng ký với Meta AI."
        case .unknown:
            return "Đăng ký với Meta AI thất bại (không rõ lỗi)."
        @unknown default:
            return error.description
        }
    }

    func unregister() async {
        AppLog.info(.glasses, "Starting unregistration")
        guard let wearables = requireSDK() else { return }
        wantsButtonLink = false
        linkRetryTask?.cancel()
        linkRetryTask = nil
        inputsRevivalTask?.cancel()
        inputsRevivalTask = nil
        reconnectPolicy.reset()
        endSession()

        do {
            try await wearables.startUnregistration()
            isRegistered = false
            connectedDevice = nil
            connectedDeviceCount = 0
            deviceHealth = GlassesDeviceHealth()
            deviceStateToken = nil
            errorMessage = nil
            setConnectionPhase(.unregistered)
            AppLog.info(.glasses, "Unregistration successful")
        } catch {
            errorMessage = "Huỷ đăng ký thất bại: \(error.localizedDescription)"
            AppLog.error(.glasses, "Unregistration error: \(error.localizedDescription)")
        }
    }

    func openDATGlassesAppUpdate() async {
        guard let wearables = requireSDK() else { return }
        do {
            try await wearables.openDATGlassesAppUpdate()
        } catch {
            errorMessage = "Không mở được cập nhật: \(error.localizedDescription)"
            AppLog.error(.glasses, "openDATGlassesAppUpdate error: \(error.localizedDescription)")
        }
    }

    // MARK: - Session (DAT 1.1.0 pause/resume + warm reuse)

    private func ensureSession(reportErrors: Bool = true) async -> DeviceSession? {
        if let session = deviceSession {
            if sessionStarted && session.state == .started {
                return session
            }
            if sessionPaused || session.state == .paused {
                AppLog.info(.glasses, "Resuming paused DAT 1.1.0 DeviceSession")
                session.resume()
                if await waitUntil(seconds: 6.0, { session.state == .started }) {
                    sessionStarted = true
                    sessionPaused = false
                    if wantsButtonLink && inputs != nil && inputsHasActivated {
                        setConnectionPhase(.ready)
                    }
                    return session
                }
                AppLog.warning(.glasses, "Paused session did not resume in time — rebuilding")
            }
        }
        if let task = sessionStartTask { return await task.value }
        let task = Task { @MainActor [weak self] () -> DeviceSession? in
            guard let self else { return nil }
            return await self.startSession(reportErrors: reportErrors)
        }
        sessionStartTask = task
        let session = await task.value
        if sessionStartTask == task {
            sessionStartTask = nil
        }
        return session
    }

    private func startSession(reportErrors: Bool) async -> DeviceSession? {
        func report(_ message: String) {
            AppLog.warning(.glasses, message)
            if reportErrors { errorMessage = message }
        }
        guard let wearables = requireSDK(reportError: reportErrors) else { return nil }
        guard isRegistered else {
            report("Chưa đăng ký với Meta AI")
            return nil
        }
        guard let deviceId = connectedDevice else {
            report("Chưa kết nối kính")
            return nil
        }

        if let device = wearables.deviceForIdentifier(deviceId) {
            AppLog.info(.glasses, "Device \(device.nameOrId()): type=\(device.deviceType()) link=\(device.linkState) compatibility=\(device.compatibility()) battery=\(device.batteryLevel.map(String.init) ?? "?") thermal=\(device.thermalLevel)")
            if device.compatibility() == .deviceUpdateRequired {
                report("Kính cần cập nhật firmware — cập nhật trong app Meta AI")
            } else if device.compatibility() == .sdkUpdateRequired {
                report("Kính mới hơn phiên bản SDK của app")
            }
        }

        endSession(cancelStartTask: false)

        do {
            let session = try wearables.createSession(deviceSelector: SpecificDeviceSelector(device: deviceId))
            sessionGeneration += 1
            let generation = sessionGeneration
            deviceSession = session
            sessionStarted = false
            sessionPaused = false

            let stateStream = session.stateStream()
            sessionMonitorTask = Task { @MainActor [weak self] in
                for await state in stateStream {
                    AppLog.info(.glasses, "Device session state: \(state)")
                    guard let self, generation == self.sessionGeneration else { return }
                    switch state {
                    case .started:
                        self.sessionStarted = true
                        self.sessionPaused = false
                        if self.wantsButtonLink && self.inputs != nil && self.inputsHasActivated {
                            self.setConnectionPhase(.ready)
                        }
                    case .paused:
                        self.sessionStarted = false
                        self.sessionPaused = true
                        if self.wantsButtonLink && !self.isTakingPhoto {
                            self.setConnectionPhase(.paused)
                        }
                    case .stopped:
                        self.sessionDidStop(generation: generation)
                        return
                    default:
                        break
                    }
                }
            }

            let errorStream = session.errorStream()
            sessionErrorTask = Task { @MainActor [weak self] in
                for await error in errorStream {
                    guard let self, generation == self.sessionGeneration else { return }
                    AppLog.error(.glasses, "Device session error: \(error) — \(error.description)")
                    switch error {
                    case .notRegistered:
                        self.isRegistered = false
                        self.setConnectionPhase(.unregistered)
                        if reportErrors { self.errorMessage = "App chưa được đăng ký với Meta AI. Hãy đăng ký lại trong Cài đặt → Kính." }
                    case .thermalCritical, .thermalEmergency:
                        self.onHealthWarning?("Kính đang quá nhiệt. Đã tạm hạ chế độ chụp để giữ kết nối.")
                    case .batteryCritical, .peakPowerShutdown:
                        self.onHealthWarning?("Pin kính đang yếu. Hãy sạc kính sớm để tránh ngắt kết nối.")
                    default:
                        if reportErrors, UIApplication.shared.applicationState == .active {
                            self.errorMessage = "Lỗi phiên kính: \(error.description)"
                        }
                    }
                }
            }

            AppLog.info(.glasses, "Starting DAT 1.1.0 device session...")
            try session.start()
            if session.state == .started {
                sessionStarted = true
            }

            let deadline = Date().addingTimeInterval(15)
            while !sessionStarted, Date() < deadline, deviceSession != nil, generation == sessionGeneration, !Task.isCancelled {
                if session.state == .started {
                    sessionStarted = true
                    break
                }
                if session.state == .stopped { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard sessionStarted, generation == sessionGeneration, !Task.isCancelled else {
                if !Task.isCancelled {
                    report("Không mở được phiên kết nối kính (hết thời gian)")
                    dumpSDKLogs(since: 30)
                }
                if generation == sessionGeneration { endSession(cancelStartTask: false) }
                return nil
            }
            AppLog.info(.glasses, "Device session started")
            return session
        } catch let sessionErr as DeviceSessionError {
            if case .notRegistered = sessionErr {
                isRegistered = false
                setConnectionPhase(.unregistered)
                report("Chưa đăng ký với Meta AI. Vào Cài đặt → Kính → Đăng ký app.")
            } else {
                report("Không mở được phiên kết nối kính: \(sessionErr.description)")
            }
            endSession(cancelStartTask: false)
            return nil
        } catch {
            report("Không mở được phiên kết nối kính: \(error.localizedDescription)")
            endSession(cancelStartTask: false)
            return nil
        }
    }

    private func sessionDidStop(generation: Int) {
        guard generation == sessionGeneration else { return }
        AppLog.warning(.glasses, "Device session stopped by the device")
        endSession()
        scheduleLinkRetry()
    }

    private func endSession(cancelStartTask: Bool = true) {
        recordCameraStopped(reason: "endSession")
        sessionGeneration += 1
        if cancelStartTask {
            sessionStartTask?.cancel()
            sessionStartTask = nil
        }
        captureTask?.cancel()
        captureTask = nil
        teardownPhotoObserver()
        resolvePendingPhoto(nil)
        teardownInputs(removeFromSession: false)
        actionButtonDetector.reset()
        inputDeduplicator.reset()
        if photoStarted {
            camera?.photo.stop()
            photoStarted = false
        }
        camera?.stop()
        deviceSession?.stop()
        sessionMonitorTask?.cancel()
        sessionErrorTask?.cancel()
        sessionMonitorTask = nil
        sessionErrorTask = nil
        cleanupStreamListeners()
        camera = nil
        deviceSession = nil
        sessionStarted = false
        sessionPaused = false
        isStreaming = false
        lastFrame = nil
        lastFrameTime = .distantPast
    }

    private func ensureCameraPermission() async -> Bool {
        guard let wearables = requireSDK() else { return false }
        do {
            var status = try await wearables.checkPermissionStatus(.camera)
            if status != .granted {
                AppLog.info(.glasses, "Requesting camera permission...")
                status = try await wearables.requestPermission(.camera)
            }
            guard status == .granted else {
                errorMessage = "Chưa cấp quyền camera kính"
                return false
            }
            return true
        } catch {
            errorMessage = "Lỗi quyền camera kính: \(error.localizedDescription)"
            AppLog.error(.glasses, "Permission error: \(error.localizedDescription)")
            return false
        }
    }

    private func cameraForSession(_ session: DeviceSession) -> Camera? {
        if let camera { return camera }
        do {
            let config = StreamConfiguration(videoCodec: .raw, resolution: .high, frameRate: 24)
            guard let cam = try session.addCamera(config: config) else {
                errorMessage = "Không gắn được camera vào phiên kính"
                AppLog.error(.glasses, "addCamera returned nil")
                return nil
            }
            camera = cam
            observePhoto(cam)
            return cam
        } catch {
            errorMessage = "Không gắn được camera: \(error.localizedDescription)"
            AppLog.error(.glasses, "addCamera error: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Camera Telemetry (T7.9)

    private func recordCameraStarted(reason: String) {
        guard cameraActiveSince == nil else { return }
        cameraActiveSince = Date()
        cameraActivationCount += 1
        AppLog.info(.glasses, "Camera start (reason: \(reason), count: \(cameraActivationCount))")
    }

    private func recordCameraStopped(reason: String) {
        guard let started = cameraActiveSince else { return }
        let elapsed = Date().timeIntervalSince(started)
        totalCameraActiveSeconds += elapsed
        cameraActiveSince = nil
        AppLog.info(.glasses, "Camera stop (reason: \(reason), active: \(String(format: "%.1f", elapsed))s)")
    }

    // MARK: - Streaming

    func startStreaming(reason: String = "pov_recording") async {
        guard !isStreaming else { return }
        guard !isTakingPhoto else {
            AppLog.info(.glasses, "Not starting stream — a photo capture is in progress")
            return
        }
        guard requireSDK() != nil else { return }
        guard isRegistered else {
            errorMessage = "Chưa đăng ký với Meta AI"
            return
        }
        guard await ensureCameraPermission() else { return }
        AppLog.info(.glasses, "Starting camera stream (reason: \(reason))")
        isStreaming = await wakeCamera(reason: reason) != nil
        reviveInputsIfNeeded()
    }

    private func acquireCamera(reason: String) async -> Camera? {
        for attempt in 1...2 {
            guard let session = await ensureSession() else { return nil }
            if let cam = cameraForSession(session) {
                return cam
            }
            AppLog.warning(.glasses, "Could not attach camera (reason: \(reason), attempt \(attempt)) — rebuilding session")
            endSession()
        }
        errorMessage = "Không gắn được camera kính"
        return nil
    }

    private func wakeCamera(reason: String) async -> Camera? {
        for attempt in 1...2 {
            guard let session = await ensureSession(), let cam = cameraForSession(session) else {
                if attempt == 1 {
                    AppLog.warning(.glasses, "Camera attach failed before stream (attempt 1) — rebuilding session")
                    endSession()
                    continue
                }
                return nil
            }
            if cam.stream.state == .streaming { return cam }
            setupStreamListeners(stream: cam.stream)
            recordCameraStarted(reason: reason)
            cam.stream.start()
            if await waitUntil(seconds: 5, { cam.stream.state == .streaming }) { return cam }
            AppLog.warning(.glasses, "Camera stream did not start (attempt \(attempt)) — rebuilding session")
            endSession()
        }
        errorMessage = "Camera kính không khởi động được"
        return nil
    }

    func stopStreaming() async {
        guard isStreaming || camera != nil || deviceSession != nil else { return }
        AppLog.info(.glasses, "Stopping camera stream")
        guard !isTakingPhoto else { return }

        if wantsButtonLink, deviceSession != nil {
            releaseCameraPreservingSession(reason: "stopStreaming")
        } else if SettingsManager.shared.settings.pauseDeviceSessionWhenIdle, let session = deviceSession, session.state == .started {
            releaseCameraPreservingSession(reason: "stopStreaming_pause")
            session.pause()
        } else {
            endSession()
        }
    }

    /// Always drops `camera = nil` after `camera?.stop()` (fixes Zombie Camera 8s timeout bug!).
    private func releaseCameraPreservingSession(reason: String) {
        recordCameraStopped(reason: reason)
        teardownPhotoObserver()
        resolvePendingPhoto(nil)
        if photoStarted {
            camera?.photo.stop()
            photoStarted = false
        }
        camera?.stream.stop()
        camera?.stop()
        camera = nil
        cleanupStreamListeners()
        isStreaming = false
        lastFrame = nil
        lastFrameTime = .distantPast
    }

    func capturePhotoFromActiveStream(timeout: TimeInterval = 8.0) async -> Data? {
        guard requireSDK() != nil, isStreaming, let stream = camera?.stream else { return nil }
        let startedAt = Date()
        lastPhotoData = nil
        if stream.capturePhoto(format: .jpeg) {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if let photo = lastPhotoData, !photo.isEmpty {
                    lastPhotoData = nil
                    recordCapturedPhoto(photo, source: "stream-still", startedAt: startedAt)
                    return photo
                }
                try? await Task.sleep(nanoseconds: 80_000_000)
            }
        }
        if let frameImage = lastFrame,
           let frameData = await Self.encodeJPEGOffMain(frameImage, quality: 0.90) {
            recordCapturedPhoto(frameData, source: "video-frame", startedAt: startedAt)
            return frameData
        }
        return nil
    }

    func capturePhoto() async {
        guard requireSDK() != nil else { return }
        guard isStreaming, let stream = camera?.stream else {
            errorMessage = "Camera kính phải đang bật để chụp"
            return
        }
        AppLog.info(.glasses, "Capturing photo from stream")
        if !stream.capturePhoto(format: .jpeg) {
            errorMessage = "Không chụp được ảnh"
            AppLog.warning(.glasses, "capturePhoto returned false")
        }
    }

    // MARK: - Unified Photo Capture (T7.2 shared captureTask + T7.3 source order + Thermal Guard + G-05 Cooldown)

    func resetPhotoFailures() {
        fullPhotoCooldown.reset()
    }

    /// Single shared capture entrypoint (T7.2): concurrent callers join the in-flight `captureTask`.
    /// Default (`fullResolution == false`): Fast Stream Still (~1.2–2.2s, cool & stable for 60+ turns).
    /// Automatic thermal/battery guard downgrades 12 MP to Fast Stream Still when glasses heat up.
    func captureFullResolutionPhoto(fullResolution: Bool, timeout: TimeInterval = 65) async -> Data? {
        if let existing = captureTask {
            AppLog.info(.glasses, "Joining in-flight glasses photo capture")
            return await existing.value
        }
        let task = Task { @MainActor [weak self] () -> Data? in
            guard let self else { return nil }
            return await self.performPhotoCapture(fullResolution: fullResolution, timeout: timeout)
        }
        captureTask = task
        let data = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if captureTask == task {
            captureTask = nil
        }
        return data
    }

    private func performPhotoCapture(fullResolution: Bool, timeout: TimeInterval) async -> Data? {
        guard requireSDK() != nil else { return nil }
        guard isRegistered, connectedDevice != nil else {
            AppLog.warning(.glasses, "Direct photo skipped: registered=\(isRegistered), connected=\(connectedDevice != nil)")
            return nil
        }
        if isStreaming {
            return await capturePhotoFromActiveStream(timeout: 8.0)
        }

        // Automatic thermal / low-battery protection: never trigger heavy 49s BT 12MP transfer on hot glasses!
        var use12MP = fullResolution
        if use12MP && deviceHealth.shouldPreferFastCapture {
            use12MP = false
            let msg = "Kính đang nóng hoặc pin yếu, đã tự chuyển sang chế độ chụp nhanh."
            AppLog.warning(.glasses, "Thermal/battery guard downgraded 12 MP to fast stream still (thermal=\(deviceHealth.thermal), battery=\(deviceHealth.batteryPercent.map(String.init) ?? "?"))")
            onHealthWarning?(msg)
        }

        isTakingPhoto = true
        let startedAt = Date()
        let fullAllowed = fullPhotoCooldown.isAllowed()
        AppLog.info(.glasses, "Starting glasses photo capture (use12MP=\(use12MP), fullAllowed=\(fullAllowed), failures=\(fullPhotoCooldown.failureCount), sessionStarted=\(sessionStarted), sessionPaused=\(sessionPaused))")
        defer {
            isTakingPhoto = false
            reviveInputsIfNeeded()
        }

        guard await ensureCameraPermission() else { return nil }

        // Path 1: Explicit 12 MP standalone capture (only when requested, thermally safe, and outside 5m cooldown)
        if use12MP && fullAllowed {
            if let cam = await acquireCamera(reason: "photo_capture_12mp") {
                recordCameraStarted(reason: "photo_capture_12mp")
                if let full = await captureStandalonePhoto(cam: cam, fullResolution: true, maxDuration: timeout, stallTimeout: 12.0) {
                    fullPhotoCooldown.recordSuccess()
                    stopCameraAfterPhoto()
                    recordCapturedPhoto(full, source: "camera-photo-12mp", startedAt: startedAt)
                    return full
                }
                noteFullPhotoFailure()
                AppLog.warning(.glasses, "12 MP standalone capture failed — falling back to fast stream still")
                releaseCameraPreservingSession(reason: "photo_capture_12mp_fallback")
            } else {
                AppLog.warning(.glasses, "Direct 12 MP photo: could not acquire camera")
                stopCameraAfterPhoto()
                return nil
            }
        }

        guard !Task.isCancelled else {
            stopCameraAfterPhoto()
            return nil
        }

        // Path 2 (Default Fast-Path): Stream still (1440×1080, ~1.2–2.2s, 6s cap)
        guard let cam = await wakeCamera(reason: use12MP ? "photo_capture_fallback" : "photo_capture_fast") else {
            AppLog.warning(.glasses, "Direct photo: camera stream never woke")
            stopCameraAfterPhoto()
            return nil
        }

        lastPhotoData = nil
        if cam.stream.capturePhoto(format: .jpeg) {
            let streamDeadline = Date().addingTimeInterval(6.0)
            while Date() < streamDeadline && !Task.isCancelled {
                if let photo = lastPhotoData, !photo.isEmpty {
                    lastPhotoData = nil
                    stopCameraAfterPhoto()
                    recordCapturedPhoto(photo, source: "stream-still", startedAt: startedAt)
                    return photo
                }
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
        }

        // Path 3: Freshest live video frame from the active sensor (encoded off-MainActor — G-03)
        if let frameImage = lastFrame,
           let liveFrame = await Self.encodeJPEGOffMain(frameImage, quality: 0.90) {
            stopCameraAfterPhoto()
            recordCapturedPhoto(liveFrame, source: "video-frame", startedAt: startedAt)
            return liveFrame
        }

        // Path 4: Secondary fallback for fast mode: Camera.photo .large (if stream still failed)
        if !use12MP && fullPhotoCooldown.isAllowed() && !deviceHealth.shouldPreferFastCapture && !Task.isCancelled {
            if let large = await captureStandalonePhoto(cam: cam, fullResolution: false, maxDuration: 25.0, stallTimeout: 12.0) {
                fullPhotoCooldown.recordSuccess()
                stopCameraAfterPhoto()
                recordCapturedPhoto(large, source: "camera-photo-large", startedAt: startedAt)
                return large
            }
            noteFullPhotoFailure()
        }

        stopCameraAfterPhoto()
        return nil
    }

    private func captureStandalonePhoto(
        cam: Camera,
        fullResolution: Bool,
        maxDuration: TimeInterval,
        stallTimeout: TimeInterval
    ) async -> Data? {
        if cam.stream.state != .stopped {
            AppLog.info(.glasses, "Stopping active stream before starting Camera.photo")
            cam.stream.stop()
            _ = await waitUntil(seconds: 2.0, { cam.stream.state == .stopped })
        }

        let startRequestedAt = Date()
        if !photoStarted {
            AppLog.info(.glasses, "Starting Camera.photo (resolution=\(fullResolution ? "full" : "large"))")
            cam.photo.start()
        }
        guard await waitUntil(seconds: 5.0, { [weak self] in self?.photoStarted == true }) else {
            AppLog.warning(.glasses, "Camera.photo did not reach .started within 5s — stopping photo session")
            cam.photo.stop()
            photoStarted = false
            return nil
        }
        let startMs = Int(Date().timeIntervalSince(startRequestedAt) * 1000)
        AppLog.info(.glasses, "Camera.photo started in \(startMs)ms — triggering shutter")

        let captureID = UUID()
        pendingPhotoID = captureID
        lastTransferProgressAt = Date()
        let started = Date()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                pendingPhoto = continuation
                cam.photo.capturePhoto(resolution: fullResolution ? .full : .large, quality: .high)
                photoTimeoutTask?.cancel()
                photoTimeoutTask = Task { @MainActor [weak self] in
                    while let self, self.pendingPhotoID == captureID, !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 500_000_000)
                        guard !Task.isCancelled, self.pendingPhotoID == captureID else { return }
                        let totalElapsed = Date().timeIntervalSince(started)
                        let stallElapsed = Date().timeIntervalSince(self.lastTransferProgressAt)
                        if totalElapsed >= maxDuration || stallElapsed >= stallTimeout {
                            AppLog.warning(.glasses, "Camera.photo timed out (total=\(Int(totalElapsed))s, stall=\(Int(stallElapsed))s) — stopping cam.photo")
                            cam.photo.stop()
                            self.photoStarted = false
                            self.resolvePendingPhoto(nil)
                            return
                        }
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelPendingStandalonePhoto(captureID: captureID)
            }
        }
    }

    private func cancelPendingStandalonePhoto(captureID: UUID) {
        guard pendingPhotoID == captureID else { return }
        AppLog.info(.glasses, "Camera.photo capture cancelled — stopping cam.photo")
        camera?.photo.stop()
        photoStarted = false
        resolvePendingPhoto(nil)
    }

    private nonisolated static func encodeJPEGOffMain(_ image: UIImage, quality: CGFloat) async -> Data? {
        await Task.detached(priority: .userInitiated) {
            image.jpegData(compressionQuality: quality)
        }.value
    }

    private func recordCapturedPhoto(_ data: Data, source: String, startedAt: Date) {
        lastPhotoSource = source
        let elapsed = String(format: "%.1f", Date().timeIntervalSince(startedAt))
        let dims: String
        if let info = PhotoPayload.imageInfo(data) {
            dims = "\(info.width)x\(info.height)"
        } else {
            dims = "?x?"
        }
        AppLog.info(.photo, "Photo: \(source) \(dims) \(data.count) bytes in \(elapsed) s")
    }

    private func noteFullPhotoFailure() {
        let enteredCooldown = fullPhotoCooldown.recordFailure()
        if enteredCooldown {
            let mins = Int(fullPhotoCooldown.cooldownDuration / 60)
            AppLog.warning(.glasses, "Full 12 MP photo paused for \(mins) minutes after repeated failures (will auto-retry after cooldown)")
        }
    }

    private func stopCameraAfterPhoto() {
        releaseCameraPreservingSession(reason: "stopCameraAfterPhoto")
        if !wantsButtonLink {
            if SettingsManager.shared.settings.pauseDeviceSessionWhenIdle, let session = deviceSession, session.state == .started {
                session.pause()
            } else {
                endSession()
            }
        }
    }

    private func resolvePendingPhoto(_ data: Data?) {
        photoTimeoutTask?.cancel()
        photoTimeoutTask = nil
        guard let continuation = pendingPhoto else { return }
        pendingPhoto = nil
        pendingPhotoID = UUID()
        continuation.resume(returning: data)
    }

    // MARK: - FIFO Photo Event Observer (G-02)

    private func teardownPhotoObserver() {
        photoTokens = []
        photoEventContinuation?.finish()
        photoEventContinuation = nil
        photoEventTask?.cancel()
        photoEventTask = nil
    }

    private func observePhoto(_ cam: Camera) {
        teardownPhotoObserver()
        let photo = cam.photo
        photoStarted = false

        let (stream, continuation) = AsyncStream<PhotoEvent>.makeStream()
        photoEventContinuation = continuation

        photoEventTask = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { return }
                switch event {
                case .stateStarted:
                    AppLog.info(.glasses, "Photo state: started")
                    self.photoStarted = true
                case .stateStopped:
                    AppLog.info(.glasses, "Photo state: stopped")
                    self.photoStarted = false
                    self.resolvePendingPhoto(nil)
                case .stateOther(let label):
                    AppLog.info(.glasses, "Photo state: \(label)")
                case .data(let data):
                    self.resolvePendingPhoto(data)
                case .error(let detail, let isHealthCritical):
                    AppLog.error(.glasses, "Photo error: \(detail)")
                    if isHealthCritical {
                        self.onHealthWarning?("Kính đang nóng hoặc pin yếu, chuyển sang chụp nhanh.")
                    }
                    self.resolvePendingPhoto(nil)
                case .progress(let received, let total):
                    self.lastTransferProgressAt = Date()
                    self.onPhotoProgress?(received, total)
                    AppLog.debug(.glasses, "Photo transfer: \(received)/\(total) bytes")
                }
            }
        }

        // Synchronous FIFO yield preserves exact SDK emission order (photoData ALWAYS before .stopped).
        photoTokens.append(photo.statePublisher.listen { state in
            if case .started = state {
                continuation.yield(.stateStarted)
            } else if case .stopped = state {
                continuation.yield(.stateStopped)
            } else {
                continuation.yield(.stateOther(String(describing: state)))
            }
        })
        photoTokens.append(photo.photoDataPublisher.listen { capture in
            continuation.yield(.data(capture.imageData))
        })
        photoTokens.append(photo.errorPublisher.listen { error in
            let isCritical: Bool
            if case .deviceHealthCritical = error {
                isCritical = true
            } else {
                isCritical = false
            }
            continuation.yield(.error(detail: String(describing: error), isHealthCritical: isCritical))
        })
        photoTokens.append(photo.transferProgressPublisher.listen { progress in
            let received = Int(clamping: progress.bytesReceived)
            let total = Int(clamping: progress.totalBytes)
            continuation.yield(.progress(received: received, total: total))
        })
    }

    private func waitUntil(seconds: TimeInterval, _ condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline && !Task.isCancelled {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }

    // MARK: - Capture & Action button link (MWDATInputs)

    func applySettings(_ settings: AppSettings) async {
        await configureButtonLink(enabled: settings.captureButtonEnabled,
                                  includeTouchpad: settings.captureButtonIncludeTouchpad)
    }

    func reconnectButtonLink() async {
        guard wantsButtonLink else { return }
        AppLog.info(.glasses, "Manual reconnect of glasses button link requested")
        linkRetryTask?.cancel()
        linkRetryTask = nil
        inputsRevivalTask?.cancel()
        inputsRevivalTask = nil
        inputsPermissionDenied = false
        reconnectPolicy.reset()
        resetPhotoFailures()
        if !isStreaming && !isTakingPhoto {
            endSession()
        } else {
            teardownInputs(removeFromSession: true)
        }
        await startButtonLink()
    }

    func configureButtonLink(enabled: Bool, includeTouchpad: Bool) async {
        let changed = includeTouchpad != linkIncludesTouchpad
        wantsButtonLink = enabled
        linkIncludesTouchpad = includeTouchpad
        linkRetryTask?.cancel()
        linkRetryTask = nil
        inputsRevivalTask?.cancel()
        inputsRevivalTask = nil
        reconnectPolicy.reset()

        guard enabled else {
            teardownInputs(removeFromSession: true)
            setConnectionPhase(.disabled)
            if !isStreaming && !isTakingPhoto { endSession() }
            return
        }
        inputsPermissionDenied = false
        if changed { teardownInputs(removeFromSession: true) }
        await startButtonLink()
    }

    private var canReconnectInCurrentAppState: Bool {
        UIApplication.shared.applicationState != .background || SessionBackgroundKeepAlive.shared.isRunning
    }

    private func startButtonLink() async {
        guard wantsButtonLink, !inputsPermissionDenied else { return }

        // G-01: When the DAT 1.1.0 session is `.paused`, `inputs` is STILL non-nil!
        // Never early-return leaving button presses deadlocked; resume the session and re-verify inputs.
        if inputs != nil {
            let isPausedOrStale = sessionPaused
                || deviceSession?.state == .paused
                || !sessionStarted
                || !isButtonLinkActive
            guard isPausedOrStale else { return }

            if sessionPaused || deviceSession?.state == .paused {
                let resumed = await resumeSessionIfPaused()
                if resumed && inputs != nil && isButtonLinkActive {
                    return
                }
            }
            if inputs != nil && !isButtonLinkActive {
                teardownInputs(removeFromSession: true)
            }
        }

        guard requireSDK(reportError: false) != nil else {
            setConnectionPhase(.sdkUnavailable(Self.sdkUnavailableMessage))
            return
        }
        guard isRegistered else {
            setConnectionPhase(.unregistered)
            return
        }
        guard connectedDevice != nil else {
            setConnectionPhase(.waitingForGlasses)
            return
        }
        guard canReconnectInCurrentAppState else {
            AppLog.info(.glasses, "App idle in background without active session — deferring button link until foreground")
            setConnectionPhase(.waitingForGlasses)
            return
        }

        setConnectionPhase(.connectingSession)
        guard let session = await ensureSession(reportErrors: false) else {
            scheduleLinkRetry()
            return
        }
        try? await Task.sleep(nanoseconds: 800_000_000)
        guard wantsButtonLink, inputs == nil, deviceSession != nil, sessionStarted else { return }
        attachInputs(to: session)
    }

    private func attachInputs(to session: DeviceSession) {
        if inputs != nil { teardownInputs(removeFromSession: true) }

        let configuration = linkIncludesTouchpad
            ? InputsConfiguration(sources: [.captouch, .captureButton, .actionButton], consumeBack: false)
            : InputsConfiguration(sources: [.captureButton, .actionButton], consumeBack: false)

        let attached: Inputs?
        do {
            attached = try session.addInputs(configuration: configuration)
        } catch {
            AppLog.warning(.glasses, "addInputs failed: \(error.localizedDescription)")
            try? session.removeInputs()
            scheduleLinkRetry()
            return
        }
        guard let attached else {
            AppLog.warning(.glasses, "addInputs returned nil")
            setConnectionPhase(.sdkUnavailable("Kính này không gửi nút bấm cho app"))
            return
        }

        inputs = attached
        inputsHasActivated = false
        setConnectionPhase(.attachingInputs)

        let events = attached.events
        inputsDrainTask = Task { @MainActor [weak self] in
            for await event in events {
                self?.receive(event)
            }
            AppLog.info(.glasses, "Inputs event stream ended")
            guard let self, !Task.isCancelled else { return }
            if self.wantsButtonLink && !self.inputsPermissionDenied && self.inputs != nil {
                self.isButtonLinkActive = false
                self.reviveInputsIfNeeded()
            }
        }

        inputsStateToken = attached.statePublisher.listen { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                AppLog.info(.glasses, "Inputs state: \(state)")
                if case .active = state {
                    self.inputsHasActivated = true
                    self.reconnectPolicy.reset()
                    self.setConnectionPhase(.ready)
                } else if case .inactive = state {
                    guard self.inputsHasActivated else { return }
                    self.setConnectionPhase(.attachingInputs)
                    self.reviveInputsIfNeeded()
                }
            }
        }
        inputsErrorToken = attached.errorPublisher.listen { [weak self] error in
            let detail = String(describing: error)
            Task { @MainActor in
                guard let self else { return }
                AppLog.error(.glasses, "Inputs error: \(detail)")
                if detail.localizedCaseInsensitiveContains("permissionDenied") {
                    self.inputsPermissionDenied = true
                    self.teardownInputs(removeFromSession: true)
                    self.setConnectionPhase(.permissionDenied)
                } else {
                    self.teardownInputs(removeFromSession: true)
                    self.reviveInputsIfNeeded()
                }
            }
        }
    }

    private func receive(_ event: InputEvent) {
        switch event {
        case let .capture(pressType, source, timestampMs):
            guard inputDeduplicator.shouldAccept(channel: "capture-\(source)", timestampMs: timestampMs) else {
                AppLog.debug(.glasses, "Deduplicated capture event at \(timestampMs)ms")
                return
            }
            let press: GlassesButtonPress
            switch pressType {
            case .shortPress: press = .shortPress
            case .hold: press = .hold
            case .doublePress: press = .doublePress
            @unknown default: return
            }
            SessionBackgroundKeepAlive.shared.recordActivity()
            AppLog.info(.glasses, "Capture button: \(press.rawValue) from \(source)")
            onCaptureButton?(press)

        case let .button(buttonType, source, timestampMs):
            guard inputDeduplicator.shouldAccept(channel: "button-\(source)", timestampMs: timestampMs) else {
                return
            }
            SessionBackgroundKeepAlive.shared.recordActivity()
            AppLog.info(.glasses, "Hardware button: \(buttonType) from \(source) — classifying single/double press")
            actionButtonDetector.registerPress()

        case let .nav(direction, source, timestampMs):
            guard inputDeduplicator.shouldAccept(channel: "nav-\(source)", timestampMs: timestampMs) else {
                return
            }
            let swipe: GlassesSwipeDirection
            switch direction {
            case .right, .up: swipe = .forward
            case .left, .down: swipe = .backward
            @unknown default: return
            }
            SessionBackgroundKeepAlive.shared.recordActivity()
            AppLog.info(.glasses, "Touchpad swipe: \(swipe.rawValue) from \(source)")
            onTouchSwipe?(swipe)

        default:
            AppLog.debug(.glasses, "Ignored input \(event)")
        }
    }

    private func reviveInputsIfNeeded() {
        let isBg = UIApplication.shared.applicationState == .background
        guard reconnectPolicy.canAttemptReconnect(
            wantsLink: wantsButtonLink,
            isSDKAvailable: wearables != nil,
            isRegistered: isRegistered,
            hasConnectedDevice: connectedDevice != nil,
            permissionDenied: inputsPermissionDenied,
            isAppInBackground: isBg,
            allowBackgroundReconnect: SessionBackgroundKeepAlive.shared.isRunning
        ) else { return }
        guard inputsRevivalTask == nil else { return }
        guard inputs == nil || !isButtonLinkActive || sessionPaused else { return }

        inputsRevivalTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.inputsRevivalTask = nil }
            while self.isTakingPhoto {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled, self.wantsButtonLink, (!self.isButtonLinkActive || self.sessionPaused), !self.inputsPermissionDenied else { return }
            if self.sessionPaused || self.deviceSession?.state == .paused {
                if await self.resumeSessionIfPaused() {
                    return
                }
            }
            self.teardownInputs(removeFromSession: true)
            if let session = self.deviceSession, self.sessionStarted, session.state == .started {
                self.attachInputs(to: session)
            } else {
                await self.startButtonLink()
            }
        }
    }

    private func teardownInputs(removeFromSession: Bool) {
        inputsDrainTask?.cancel()
        inputsDrainTask = nil
        inputsStateToken = nil
        inputsErrorToken = nil
        actionButtonDetector.reset()
        if removeFromSession, inputs != nil {
            try? deviceSession?.removeInputs()
        }
        inputs = nil
        inputsHasActivated = false
        isButtonLinkActive = false
    }

    private func scheduleLinkRetry() {
        let isBg = UIApplication.shared.applicationState == .background
        guard reconnectPolicy.canAttemptReconnect(
            wantsLink: wantsButtonLink,
            isSDKAvailable: wearables != nil,
            isRegistered: isRegistered,
            hasConnectedDevice: connectedDevice != nil,
            permissionDenied: inputsPermissionDenied,
            isAppInBackground: isBg,
            allowBackgroundReconnect: SessionBackgroundKeepAlive.shared.isRunning
        ) else {
            if isBg { setConnectionPhase(.waitingForGlasses) }
            return
        }
        linkRetryTask?.cancel()
        let delay = reconnectPolicy.nextDelaySeconds()
        let attempt = reconnectPolicy.attemptCount
        setConnectionPhase(.reconnecting(attempt: attempt, delaySeconds: delay))
        onReconnecting?(attempt)
        AppLog.info(.glasses, "Scheduling glasses link retry #\(attempt) in \(delay)s (bg=\(isBg))")
        linkRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            guard let self, !Task.isCancelled, self.wantsButtonLink, (self.inputs == nil || !self.isButtonLinkActive) else { return }
            await self.startButtonLink()
        }
    }

    // MARK: - Device State & SDK Listeners

    private func observeDeviceHealth(deviceId: DeviceIdentifier, wearables: any WearablesInterface) {
        deviceStateToken = nil
        guard let device = wearables.deviceForIdentifier(deviceId) else { return }
        deviceStateToken = device.addDeviceStateListener { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                let previous = self.deviceHealth
                let updated = Self.mapDeviceState(state)
                self.deviceHealth = updated
                if updated.thermal != previous.thermal || updated.isLinkConnected != previous.isLinkConnected || updated.isHingeOpen != previous.isHingeOpen {
                    AppLog.info(.glasses, "DeviceState: link=\(updated.isLinkConnected) battery=\(updated.batteryPercent.map(String.init) ?? "?")% thermal=\(updated.thermal.displayLabel) hingeOpen=\(updated.isHingeOpen.map(String.init) ?? "?")")
                }
                if updated.isHingeOpen != previous.isHingeOpen, let hingeOpen = updated.isHingeOpen {
                    SessionBackgroundKeepAlive.shared.notifyGlassesHingeState(isClosed: !hingeOpen)
                }
                if updated.thermal >= .severe && previous.thermal < .severe {
                    self.onHealthWarning?("Kính đang nóng, tự động ưu tiên chế độ chụp nhanh.")
                }
                // Auto-reconnect or resume when glasses link comes back online!
                if !previous.isLinkConnected && updated.isLinkConnected && self.wantsButtonLink && !self.isTakingPhoto {
                    if self.inputs == nil || !self.isButtonLinkActive || self.sessionPaused {
                        self.reconnectPolicy.reset()
                        Task { await self.startButtonLink() }
                    }
                }
            }
        }
    }

    private static func mapDeviceState(_ state: DeviceState) -> GlassesDeviceHealth {
        let thermal: GlassesDeviceHealth.ThermalSeverity
        switch state.thermalLevel {
        case .unknown: thermal = .unknown
        case .none: thermal = .nominal
        case .light: thermal = .light
        case .moderate: thermal = .moderate
        case .severe: thermal = .severe
        case .critical, .emergency, .shutdown: thermal = .critical
        @unknown default: thermal = .unknown
        }
        let isDonned: Bool?
        switch state.donState {
        case .donned: isDonned = true
        case .doffed: isDonned = false
        default: isDonned = nil
        }
        let isHingeOpen: Bool?
        switch state.hingeState {
        case .open: isHingeOpen = true
        case .closed: isHingeOpen = false
        default: isHingeOpen = nil
        }
        return GlassesDeviceHealth(
            batteryPercent: state.batteryLevel,
            isCharging: state.chargingState == .charging,
            isDonned: isDonned,
            isHingeOpen: isHingeOpen,
            isLinkConnected: state.linkState == .connected,
            thermal: thermal
        )
    }

    private func setupRegistrationListener(_ wearables: any WearablesInterface) {
        registrationTask = Task {
            for await state in wearables.registrationStateStream() {
                await MainActor.run {
                    let wasRegistered = self.isRegistered
                    if case .registered = state {
                        self.isRegistered = true
                        AppLog.info(.glasses, "Registration state: registered")
                        if !wasRegistered && self.wantsButtonLink && self.connectedDevice != nil && !self.isButtonLinkActive {
                            self.reconnectPolicy.reset()
                            Task { await self.startButtonLink() }
                        }
                    } else {
                        self.isRegistered = false
                        AppLog.info(.glasses, "Registration state: \(state)")
                        if wasRegistered {
                            self.linkRetryTask?.cancel()
                            self.inputsRevivalTask?.cancel()
                            self.endSession()
                            self.setConnectionPhase(.unregistered)
                        }
                    }
                }
            }
        }
    }

    private func setupDevicesListener(_ wearables: any WearablesInterface) {
        devicesTask = Task {
            for await devices in wearables.devicesStream() {
                await MainActor.run {
                    let previousDevice = self.connectedDevice
                    // G-06: Pin the currently active deviceID if it is still connected so array reorder
                    // does NOT tear down an active DAT session or button link.
                    let newDevice: DeviceIdentifier?
                    if let existing = previousDevice, devices.contains(existing) {
                        newDevice = existing
                    } else {
                        newDevice = devices.first
                    }
                    self.connectedDeviceCount = devices.count
                    self.connectedDevice = newDevice
                    AppLog.info(.glasses, "Devices updated: \(devices.count) connected")
                    if newDevice == nil {
                        self.deviceStateToken = nil
                        self.deviceHealth = GlassesDeviceHealth()
                        self.linkRetryTask?.cancel()
                        self.linkRetryTask = nil
                        self.inputsRevivalTask?.cancel()
                        self.inputsRevivalTask = nil
                        if self.deviceSession != nil { self.endSession() }
                        self.setConnectionPhase(self.wantsButtonLink ? .waitingForGlasses : .disabled)
                    } else if newDevice != previousDevice {
                        if previousDevice != nil { self.endSession() }
                        self.resetPhotoFailures()
                        self.reconnectPolicy.reset()
                        if let newDevice {
                            self.observeDeviceHealth(deviceId: newDevice, wearables: wearables)
                        }
                        if self.wantsButtonLink, !self.isButtonLinkActive {
                            Task { await self.startButtonLink() }
                        }
                    }
                }
            }
        }
    }

    private func setupStreamListeners(stream: MWDATCamera.Stream) {
        stateListenerToken = stream.statePublisher.listen { [weak self] state in
            Task { @MainActor in
                guard let self, !self.isTakingPhoto else { return }
                switch state {
                case .streaming: self.isStreaming = true
                case .stopped: self.isStreaming = false
                default: break
                }
            }
        }

        // G-03: Forward CMSampleBuffer immediately for SessionRecorder, decode UIImage OFF @MainActor,
        // and throttle UI previews to ~10 FPS to keep the main thread responsive.
        videoFrameListenerToken = stream.videoFramePublisher.listen { [weak self] frame in
            guard let self else { return }
            let sampleBuffer = frame.sampleBuffer
            Task { @MainActor [weak self] in
                self?.onVideoSampleBuffer?(sampleBuffer)
            }
            let nowNanos = DispatchTime.now().uptimeNanoseconds
            let prevNanos = self.lastPreviewDecodeNanos.load(ordering: .relaxed)
            guard nowNanos &- prevNanos >= self.previewThrottleNanos else { return }
            self.lastPreviewDecodeNanos.store(nowNanos, ordering: .relaxed)
            self.videoFrameQueue.async { [weak self] in
                guard let self, let image = frame.makeUIImage() else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.lastFrame = image
                    self.lastFrameTime = Date()
                    self.onVideoFrame?(image)
                }
            }
        }

        photoDataListenerToken = stream.photoDataPublisher.listen { [weak self] photoData in
            let data = photoData.data
            Task { @MainActor in
                self?.lastPhotoData = data
                self?.onPhotoCaptured?(data)
                AppLog.info(.glasses, "Stream photo captured: \(data.count) bytes")
            }
        }

        errorListenerToken = stream.errorPublisher.listen { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                AppLog.error(.glasses, "Stream error: \(error)")
                switch error {
                case .thermalHot:
                    self.onHealthWarning?("Kính đang quá nhiệt, camera tạm dừng để hạ nhiệt.")
                case .batteryLow, .peakPowerLimit:
                    self.onHealthWarning?("Pin kính yếu hoặc chạm giới hạn công suất.")
                case .hingesClosed:
                    AppLog.info(.glasses, "Glasses hinges closed during stream")
                default:
                    if UIApplication.shared.applicationState == .active {
                        self.errorMessage = error.localizedDescription
                    }
                }
            }
        }
    }

    private func dumpSDKLogs(since seconds: TimeInterval) {
        let lines = AppLogStore.fetchSDKLogs(since: seconds)
        AppLog.info(.glasses, "SDK log dump (\(lines.count) entries in last \(Int(seconds))s)")
        for line in lines.prefix(40) {
            AppLog.debug(.glasses, line)
        }
    }

    private func cleanupStreamListeners() {
        stateListenerToken = nil
        videoFrameListenerToken = nil
        photoDataListenerToken = nil
        errorListenerToken = nil
    }
}

// OpenVision - GlassesConnectionCoordinator.swift
// Pure state machine, hardware health snapshot, 5-minute 12MP cooldown policy, and exponential
// backoff policy for Ray-Ban Meta DAT 1.1.0 session & button-link stability.

import Foundation

/// High-level connection phase for the Ray-Ban Meta DAT session + input link.
enum GlassesConnectionPhase: Equatable, Sendable {
    case sdkUnavailable(String)
    case disabled
    case unregistered
    case waitingForGlasses
    case connectingSession
    case attachingInputs
    case ready
    case paused
    case permissionDenied
    case reconnecting(attempt: Int, delaySeconds: UInt64)

    var isReady: Bool {
        self == .ready
    }

    var displayText: String {
        switch self {
        case .sdkUnavailable(let reason): return reason
        case .disabled: return "Tắt"
        case .unregistered: return "Chưa đăng ký kính"
        case .waitingForGlasses: return "Chờ kính kết nối…"
        case .connectingSession: return "Đang mở phiên kính…"
        case .attachingInputs: return "Đang kích hoạt nút kính…"
        case .ready: return "Đang hoạt động"
        case .paused: return "Tạm nghỉ (giữ ấm)"
        case .permissionDenied: return "Meta chưa cho phép app nhận nút kính — bật Developer Mode trong Meta AI"
        case .reconnecting(let attempt, let delaySeconds):
            return "Đang thử kết nối lại (#\(attempt), \(delaySeconds)s)…"
        }
    }
}

/// Live device health snapshot from DAT 1.1.0 `Device.addDeviceStateListener` (thermal, battery, hinge, don).
struct GlassesDeviceHealth: Equatable, Sendable {
    enum ThermalSeverity: Int, Comparable, Equatable, Sendable {
        case unknown = 0
        case nominal = 1
        case light = 2
        case moderate = 3
        case severe = 4
        case critical = 5

        static func < (lhs: ThermalSeverity, rhs: ThermalSeverity) -> Bool {
            lhs.rawValue < rhs.rawValue
        }

        var displayLabel: String {
            switch self {
            case .unknown: return "Không rõ"
            case .nominal: return "Bình thường"
            case .light: return "Hơi ấm"
            case .moderate: return "Ấm"
            case .severe: return "Nóng"
            case .critical: return "Quá nhiệt"
            }
        }
    }

    var batteryPercent: Int? = nil
    var isCharging: Bool = false
    var isDonned: Bool? = nil
    var isHingeOpen: Bool? = nil
    var isLinkConnected: Bool = false
    var thermal: ThermalSeverity = .unknown

    /// When true, the app automatically avoids heavy 12 MP Bluetooth transfers to prevent thermal shutdown.
    var shouldPreferFastCapture: Bool {
        thermal >= .severe || (batteryPercent.map { $0 <= 15 && !isCharging } ?? false)
    }

    var summaryChipText: String? {
        var parts: [String] = []
        if let battery = batteryPercent {
            parts.append(isCharging ? "\(battery)%⚡" : "\(battery)%")
        }
        if thermal >= .moderate {
            parts.append(thermal.displayLabel)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// Point-in-time diagnostic snapshot returned by `GlassesManager.healthSnapshot()` for
/// `ConnectionHealthCheckService` (Hold-when-idle / Settings).
struct GlassesHealthSnapshot: Equatable, Sendable {
    let connectionState: GlassesConnectionPhase
    let isRegistered: Bool
    let isConnected: Bool
    let isButtonLinkActive: Bool
    let batteryPercent: Int?
    let isCharging: Bool
    let thermalState: GlassesDeviceHealth.ThermalSeverity
    let hingeClosed: Bool?
    let didAutoResume: Bool
    let deviceID: String?
}

/// Time-boxed 5-minute cooldown replacing the old permanent `fullPhotoFailures >= 2` process lock (`G-05`).
struct FullPhotoCooldownPolicy: Equatable, Sendable {
    static let defaultMaxFailures: Int = 2
    static let defaultCooldownSeconds: TimeInterval = 5 * 60

    let maxFailuresBeforeCooldown: Int
    let cooldownDuration: TimeInterval

    private(set) var failureCount: Int = 0
    private(set) var cooldownUntil: Date? = nil

    init(
        maxFailuresBeforeCooldown: Int = FullPhotoCooldownPolicy.defaultMaxFailures,
        cooldownDuration: TimeInterval = FullPhotoCooldownPolicy.defaultCooldownSeconds
    ) {
        self.maxFailuresBeforeCooldown = max(1, maxFailuresBeforeCooldown)
        self.cooldownDuration = max(1.0, cooldownDuration)
    }

    /// Returns true if 12 MP standalone capture is allowed at `now`, clearing any expired cooldown.
    mutating func isAllowed(now: Date = Date()) -> Bool {
        if let until = cooldownUntil {
            if now < until {
                return false
            }
            // Cooldown expired — allow retrying 12 MP again cleanly.
            cooldownUntil = nil
            failureCount = 0
        }
        return failureCount < maxFailuresBeforeCooldown
    }

    func remainingCooldownSeconds(now: Date = Date()) -> TimeInterval {
        guard let until = cooldownUntil, now < until else { return 0 }
        return until.timeIntervalSince(now)
    }

    /// Records a standalone 12 MP failure. Returns true when entering cooldown.
    @discardableResult
    mutating func recordFailure(now: Date = Date()) -> Bool {
        failureCount += 1
        if failureCount >= maxFailuresBeforeCooldown {
            cooldownUntil = now.addingTimeInterval(cooldownDuration)
            return true
        }
        return false
    }

    mutating func recordSuccess() {
        failureCount = 0
        cooldownUntil = nil
    }

    mutating func reset() {
        failureCount = 0
        cooldownUntil = nil
    }
}

/// Deterministic exponential backoff policy for rebuilding a dropped DAT session/inputs link.
/// Unlike v2, allows controlled reconnects while in background whenever an Active Session keepalive is running.
struct GlassesReconnectPolicy: Equatable, Sendable {
    static let schedule: [UInt64] = [2, 4, 8, 15, 30, 60]

    private(set) var attemptCount: Int = 0

    mutating func reset() {
        attemptCount = 0
    }

    mutating func nextDelaySeconds() -> UInt64 {
        let idx = min(attemptCount, Self.schedule.count - 1)
        let delay = Self.schedule[idx]
        attemptCount += 1
        return delay
    }

    func canAttemptReconnect(
        wantsLink: Bool,
        isSDKAvailable: Bool,
        isRegistered: Bool,
        hasConnectedDevice: Bool,
        permissionDenied: Bool,
        isAppInBackground: Bool = false,
        allowBackgroundReconnect: Bool = false
    ) -> Bool {
        guard wantsLink, isSDKAvailable, isRegistered, hasConnectedDevice, !permissionDenied else {
            return false
        }
        if isAppInBackground && !allowBackgroundReconnect {
            return false
        }
        return true
    }
}

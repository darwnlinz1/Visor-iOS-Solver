// OpenVision - GlassesButtonRouter.swift
// Pure button gesture classification, deduplication, and mode-aware action routing
// for Ray-Ban Meta Capture Button and Action Button (MWDATInputs).

import Foundation

enum GlassesButtonPress: String, Equatable, Sendable {
    case shortPress
    case hold
    case doublePress
}

enum GlassesWorkflowPolicy {
    static func action(for press: GlassesButtonPress, settings: AppSettings) -> GlassesButtonAction {
        if settings.useCustomButtonMapping {
            switch press {
            case .shortPress: return settings.shortPressAction
            case .hold: return settings.holdAction
            case .doublePress: return settings.doublePressAction
            }
        }
        switch press {
        case .shortPress: return settings.usageMode.defaultShortPressAction
        case .hold: return settings.usageMode.defaultHoldAction
        case .doublePress: return settings.usageMode.defaultDoublePressAction
        }
    }
}

struct GlassesInputDeduplicator: Sendable {
    private var lastTimestamps: [String: Int64] = [:]

    mutating func shouldAccept(channel: String, timestampMs: Int64) -> Bool {
        guard timestampMs > 0 else { return true }
        if let previous = lastTimestamps[channel], previous == timestampMs {
            return false
        }
        lastTimestamps[channel] = timestampMs
        return true
    }

    mutating func reset() {
        lastTimestamps.removeAll()
    }
}

@MainActor
final class ActionButtonPressDetector {
    let doublePressWindow: TimeInterval
    var onPressClassified: ((GlassesButtonPress) -> Void)?

    private var pendingSingleTask: Task<Void, Never>?
    private var lastPressAt: Date?

    init(doublePressWindow: TimeInterval = 0.38) {
        self.doublePressWindow = doublePressWindow
    }

    func registerPress(at now: Date = Date()) {
        if let previous = lastPressAt, now.timeIntervalSince(previous) <= doublePressWindow {
            pendingSingleTask?.cancel()
            pendingSingleTask = nil
            lastPressAt = nil
            onPressClassified?(.doublePress)
            return
        }

        lastPressAt = now
        pendingSingleTask?.cancel()
        let waitNanos = UInt64(max(0.05, doublePressWindow) * 1_000_000_000)
        pendingSingleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: waitNanos)
            guard !Task.isCancelled, let self else { return }
            self.pendingSingleTask = nil
            self.lastPressAt = nil
            self.onPressClassified?(.shortPress)
        }
    }

    func reset() {
        pendingSingleTask?.cancel()
        pendingSingleTask = nil
        lastPressAt = nil
    }
}

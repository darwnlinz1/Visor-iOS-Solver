// OpenVision - AppLog.swift
// Centralised logger (v4.0 — fixes C-05):
// - OSLog + 2000-line in-memory ring buffer with 100ms batched MainActor coalescing (eliminates
//   per-line Task spawning & SwiftUI @Published storms).
// - Persistent async FileHandle on a dedicated utility serial queue with
//   `FileProtectionType.completeUntilFirstUserAuthentication` (zero open/seek/close per line).
// - Zero synchronous `FileHandle.standardError.write` on caller threads (all stderr/file I/O async).
// - Never log API keys, client tokens, team IDs, or sensitive user text unless `verboseLogging` is enabled.

import Foundation
import OSLog

enum LogCategory: String, CaseIterable, Identifiable, Sendable {
    case app
    case glasses
    case gemini
    case voice
    case tts
    case reading
    case audio
    case photo
    case pipeline
    case settings
    case history

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .app: return "Ứng dụng"
        case .glasses: return "Kính"
        case .gemini: return "Gemini"
        case .voice: return "Giọng nói"
        case .tts: return "TTS"
        case .reading: return "Đọc bài"
        case .audio: return "Âm thanh"
        case .photo: return "Ảnh"
        case .pipeline: return "Tiến trình"
        case .settings: return "Cài đặt"
        case .history: return "Lịch sử"
        }
    }
}

enum LogLevel: Int, Comparable, CaseIterable, Identifiable, Sendable {
    case debug = 0
    case info = 1
    case warning = 2
    case error = 3

    var id: Int { rawValue }

    static func < (lhs: LogLevel, rhs: LogLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var shortLabel: String {
        switch self {
        case .debug: return "DEBUG"
        case .info: return "INFO"
        case .warning: return "WARN"
        case .error: return "ERROR"
        }
    }
}

struct LogEntry: Identifiable, Equatable, Sendable {
    let id: UUID
    let timestamp: Date
    let level: LogLevel
    let category: LogCategory
    let message: String

    init(id: UUID = UUID(), timestamp: Date = Date(), level: LogLevel, category: LogCategory, message: String) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.category = category
        self.message = message
    }

    var formattedLine: String {
        let time = AppLogFormatter.timeString(timestamp)
        return "[\(time)] [\(level.shortLabel)] [\(category.rawValue)] \(message)"
    }
}

/// Persistent async log file writer running exclusively on a dedicated `.utility` serial queue.
/// Keeps a single open `FileHandle` across writes, rotates at 512 KiB, and enforces
/// `FileProtectionType.completeUntilFirstUserAuthentication` on all log files.
private final class AppLogFileWriter: @unchecked Sendable {
    static let shared = AppLogFileWriter()

    private let queue = DispatchQueue(label: "com.openvision.applog.file", qos: .utility)
    private let maxBytes: UInt64 = 512 * 1024
    private var openHandle: FileHandle?
    private var currentBytes: UInt64 = 0

    var logFileURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return docs.appendingPathComponent("openvision.log")
    }

    private var previousLogFileURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return docs.appendingPathComponent("openvision.prev.log")
    }

    private init() {}

    func appendLine(_ line: String) {
        guard let data = line.data(using: .utf8), !data.isEmpty else { return }
        queue.async { [self] in
            #if DEBUG
            try? FileHandle.standardError.write(contentsOf: data)
            #endif
            self.writeLocked(data)
        }
    }

    func clear() {
        queue.async { [self] in
            self.closeHandleLocked()
            let fm = FileManager.default
            try? fm.removeItem(at: self.logFileURL)
            try? fm.removeItem(at: self.previousLogFileURL)
            self.currentBytes = 0
        }
    }

    private func writeLocked(_ data: Data) {
        let url = logFileURL
        let fm = FileManager.default

        if openHandle == nil {
            openOrCreateHandleLocked(at: url, fm: fm)
        }

        if currentBytes + UInt64(data.count) >= maxBytes {
            closeHandleLocked()
            let prev = previousLogFileURL
            try? fm.removeItem(at: prev)
            try? fm.moveItem(at: url, to: prev)
            if fm.fileExists(atPath: prev.path) {
                try? fm.setAttributes(
                    [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                    ofItemAtPath: prev.path
                )
            }
            openOrCreateHandleLocked(at: url, fm: fm)
        }

        guard let handle = openHandle else { return }
        do {
            try handle.write(contentsOf: data)
            currentBytes += UInt64(data.count)
        } catch {
            // Re-open cleanly once if the descriptor became invalid.
            closeHandleLocked()
            openOrCreateHandleLocked(at: url, fm: fm)
            if let reopened = openHandle {
                try? reopened.write(contentsOf: data)
                currentBytes += UInt64(data.count)
            }
        }
    }

    private func openOrCreateHandleLocked(at url: URL, fm: FileManager) {
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(
                atPath: url.path,
                contents: nil,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
            )
            currentBytes = 0
        } else {
            try? fm.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: url.path
            )
            if let attrs = try? fm.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? UInt64 {
                currentBytes = size
            } else {
                currentBytes = 0
            }
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            _ = try? handle.seekToEnd()
            openHandle = handle
        }
    }

    private func closeHandleLocked() {
        if let handle = openHandle {
            try? handle.close()
            openHandle = nil
        }
    }
}

/// Coalesces incoming `LogEntry` items into 100ms batches before waking `@MainActor AppLogStore`.
private final class AppLogStoreBatcher: @unchecked Sendable {
    static let shared = AppLogStoreBatcher()

    private let lock = NSLock()
    private let timerQueue = DispatchQueue(label: "com.openvision.applog.batch", qos: .utility)
    private let coalesceIntervalSeconds: TimeInterval = 0.10
    private var pending: [LogEntry] = []
    private var flushScheduled = false

    private init() {}

    func enqueue(_ entry: LogEntry) {
        let shouldSchedule: Bool = lock.withLock {
            pending.append(entry)
            if pending.count > AppLogStore.maxEntries {
                pending.removeFirst(pending.count - AppLogStore.maxEntries)
            }
            if flushScheduled { return false }
            flushScheduled = true
            return true
        }
        if shouldSchedule {
            timerQueue.asyncAfter(deadline: .now() + coalesceIntervalSeconds) { [self] in
                self.flushNow()
            }
        }
    }

    func flushNow() {
        let batch: [LogEntry] = lock.withLock {
            flushScheduled = false
            guard !pending.isEmpty else { return [] }
            let copy = pending
            pending.removeAll(keepingCapacity: true)
            return copy
        }
        guard !batch.isEmpty else { return }
        Task { @MainActor in
            AppLogStore.shared.appendBatch(batch)
        }
    }

    func drainImmediately() -> [LogEntry] {
        lock.withLock {
            flushScheduled = false
            let copy = pending
            pending.removeAll(keepingCapacity: true)
            return copy
        }
    }
}

private enum AppLogFormatter {
    private static let lock = NSLock()
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    static func timeString(_ date: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        return formatter.string(from: date)
    }
}

@MainActor
final class AppLogStore: ObservableObject {
    static let shared = AppLogStore()

    nonisolated static let maxEntries = 2000

    @Published private(set) var entries: [LogEntry] = []

    private init() {}

    func append(_ entry: LogEntry) {
        entries.append(entry)
        if entries.count > Self.maxEntries {
            entries.removeFirst(entries.count - Self.maxEntries)
        }
    }

    func appendBatch(_ batch: [LogEntry]) {
        guard !batch.isEmpty else { return }
        entries.append(contentsOf: batch)
        if entries.count > Self.maxEntries {
            entries.removeFirst(entries.count - Self.maxEntries)
        }
    }

    /// Flushes any coalesced entries immediately (useful before exporting logs or in unit tests).
    func flushPending() {
        let pending = AppLogStoreBatcher.shared.drainImmediately()
        appendBatch(pending)
    }

    func clear() {
        _ = AppLogStoreBatcher.shared.drainImmediately()
        entries.removeAll()
        AppLogFileWriter.shared.clear()
    }

    func filtered(category: LogCategory?, minLevel: LogLevel, query: String) -> [LogEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.filter { entry in
            if let category, entry.category != category { return false }
            if entry.level < minLevel { return false }
            if !trimmed.isEmpty {
                let matchesMessage = entry.message.localizedCaseInsensitiveContains(trimmed)
                let matchesCategory = entry.category.rawValue.localizedCaseInsensitiveContains(trimmed)
                if !matchesMessage && !matchesCategory { return false }
            }
            return true
        }
    }

    func exportText(category: LogCategory? = nil, minLevel: LogLevel = .debug, query: String = "", includeSDKLogs: Bool = false) -> String {
        flushPending()
        var lines = [
            "OpenVision Log Export — \(ISO8601DateFormatter().string(from: Date()))",
            "App: \(Config.appVersion) (\(Config.buildNumber)) | Model chain: \(GeminiLiveService.modelChain.joined(separator: " -> "))",
            String(repeating: "-", count: 60),
        ]
        let items = filtered(category: category, minLevel: minLevel, query: query)
        lines.append(contentsOf: items.map(\.formattedLine))
        if includeSDKLogs {
            lines.append("")
            lines.append("===== Meta Wearables SDK Logs (last 10m) =====")
            lines.append(contentsOf: Self.fetchSDKLogs(since: 600))
        }
        return lines.joined(separator: "\n")
    }

    nonisolated static func fetchSDKLogs(since seconds: TimeInterval) -> [String] {
        do {
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            let position = store.position(date: Date().addingTimeInterval(-seconds))
            let entries = try store.getEntries(at: position)
            var out: [String] = []
            for entry in entries {
                guard let log = entry as? OSLogEntryLog else { continue }
                let sub = log.subsystem
                guard !sub.isEmpty, !sub.hasPrefix("com.apple") else { continue }
                out.append("[SDKLOG] \(sub)/\(log.category) [\(log.level.rawValue)] \(log.composedMessage)")
            }
            return out
        } catch {
            return ["[SDKLOG] OSLogStore unavailable: \(error.localizedDescription)"]
        }
    }
}

enum AppLog {
    private static let subsystem = Bundle.main.bundleIdentifier ?? "com.openvision"
    private static let lock = NSLock()
    private static var _verboseLogging = false
    private static var loggers: [LogCategory: Logger] = [:]

    static var isVerboseLoggingEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _verboseLogging
    }

    static func setVerboseLogging(_ enabled: Bool) {
        lock.lock()
        _verboseLogging = enabled
        lock.unlock()
    }

    static func debug(_ category: LogCategory, _ message: @autoclosure () -> String, sensitive: Bool = false) {
        log(level: .debug, category: category, message: message, sensitive: sensitive)
    }

    static func info(_ category: LogCategory, _ message: @autoclosure () -> String, sensitive: Bool = false) {
        log(level: .info, category: category, message: message, sensitive: sensitive)
    }

    static func warning(_ category: LogCategory, _ message: @autoclosure () -> String, sensitive: Bool = false) {
        log(level: .warning, category: category, message: message, sensitive: sensitive)
    }

    static func error(_ category: LogCategory, _ message: @autoclosure () -> String, sensitive: Bool = false) {
        log(level: .error, category: category, message: message, sensitive: sensitive)
    }

    private static func logger(for category: LogCategory) -> Logger {
        lock.lock()
        defer { lock.unlock() }
        if let existing = loggers[category] { return existing }
        let created = Logger(subsystem: subsystem, category: category.rawValue)
        loggers[category] = created
        return created
    }

    private static func log(level: LogLevel, category: LogCategory, message: () -> String, sensitive: Bool) {
        if sensitive && !isVerboseLoggingEnabled { return }
        let resolvedMessage = message()
        let entry = LogEntry(level: level, category: category, message: resolvedMessage)
        let osLogger = logger(for: category)
        if sensitive {
            switch level {
            case .debug: osLogger.debug("\(resolvedMessage, privacy: .private)")
            case .info: osLogger.info("\(resolvedMessage, privacy: .private)")
            case .warning: osLogger.warning("\(resolvedMessage, privacy: .private)")
            case .error: osLogger.error("\(resolvedMessage, privacy: .private)")
            }
        } else {
            switch level {
            case .debug: osLogger.debug("\(resolvedMessage, privacy: .public)")
            case .info: osLogger.info("\(resolvedMessage, privacy: .public)")
            case .warning: osLogger.warning("\(resolvedMessage, privacy: .public)")
            case .error: osLogger.error("\(resolvedMessage, privacy: .public)")
            }
        }
        let line = entry.formattedLine + "\n"
        AppLogFileWriter.shared.appendLine(line)
        AppLogStoreBatcher.shared.enqueue(entry)
    }
}

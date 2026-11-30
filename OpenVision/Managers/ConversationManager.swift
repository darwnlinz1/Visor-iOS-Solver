// OpenVision - ConversationManager.swift
// High-endurance conversation history persistence (PLAN.md N11, T6.3, §14.2 Pillar 5):
// - External JPEG photo store in `HistoryPhotos/<uuid>.jpg` (zero Base64 bloat in conversations.json).
// - All image resizing, JSON encoding, and disk I/O run asynchronously off the main thread with debounce,
//   eliminating the 30-turn main-thread freeze & RAM spike.
// - Corrupt conversations.json is backed up to `.bak` before any subsequent write.

import Foundation
import UIKit

@MainActor
final class ConversationManager: ObservableObject {
    // MARK: - Singleton

    static let shared = ConversationManager()

    // MARK: - Published State

    @Published var conversations: [Conversation] = []
    @Published var currentConversation: Conversation?

    // MARK: - Storage

    let storageDirectory: URL
    private let fileURL: URL
    let photosDirectoryURL: URL

    /// Dedicated background queue for all JSON encoding, JPEG downscaling, and file I/O.
    private let ioQueue = DispatchQueue(label: "com.openvision.history-io", qos: .utility)

    /// Bounded in-memory cache of loaded/recent history photos (keyed by filename).
    private let photoCache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.countLimit = 40
        cache.totalCostLimit = 24 * 1024 * 1024 // 24 MB cap
        return cache
    }()

    /// Fingerprints of raw photos already stored in each conversation (dedup follow-up questions).
    private var storedPhotoFingerprints: [UUID: Set<Int>] = [:]
    private var saveWorkItem: DispatchWorkItem?
    private let saveDebounceSeconds: TimeInterval = 0.8

    private let inactivityTimeout: TimeInterval = Constants.Storage.conversationInactivityTimeout
    private let maxConversations: Int = Constants.Storage.maxConversations
    private static let historyThumbnailMaxDimension = 1024

    // MARK: - Initialization

    private convenience init() {
        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.init(storageDirectory: documentsURL)
    }

    /// Designated initializer allowing isolated temporary directories in unit/stress tests.
    init(storageDirectory: URL) {
        self.storageDirectory = storageDirectory
        self.fileURL = storageDirectory.appendingPathComponent(Constants.Storage.conversationsFileName)
        self.photosDirectoryURL = storageDirectory.appendingPathComponent("HistoryPhotos", isDirectory: true)
        try? FileManager.default.createDirectory(at: photosDirectoryURL, withIntermediateDirectories: true)
        loadConversations()
    }

    // MARK: - Photo Loading

    /// Resolves a message's photo bytes from memory cache, external file, or legacy inline `photoData`.
    func photoData(for message: Message) -> Data? {
        if let filename = message.photoFilename {
            if let cached = photoCache.object(forKey: filename as NSString) {
                return cached as Data
            }
            let url = photosDirectoryURL.appendingPathComponent(filename)
            if let loaded = try? Data(contentsOf: url) {
                photoCache.setObject(loaded as NSData, forKey: filename as NSString, cost: loaded.count)
                return loaded
            }
        }
        return message.photoData
    }

    // MARK: - Conversation Management

    func startNewConversation() {
        let conversation = Conversation()
        currentConversation = conversation
        conversations.insert(conversation, at: 0)
        scheduleSave()
        AppLog.info(.history, "Started new conversation: \(conversation.id.uuidString.prefix(8))")
    }

    func getOrCreateCurrentConversation() -> Conversation {
        if let current = currentConversation {
            if Date().timeIntervalSince(current.lastActivityAt) < inactivityTimeout {
                return current
            }
        }
        startNewConversation()
        return currentConversation!
    }

    var isCurrentConversationFresh: Bool {
        guard let current = currentConversation else { return false }
        return Date().timeIntervalSince(current.lastActivityAt) < inactivityTimeout
    }

    func addMessage(_ message: Message) {
        var conversation = getOrCreateCurrentConversation()
        conversation.addMessage(message)

        if let index = conversations.firstIndex(where: { $0.id == conversation.id }) {
            conversations[index] = conversation
        } else {
            conversations.insert(conversation, at: 0)
        }

        currentConversation = conversation
        scheduleSave()
    }

    /// Add user message; deduplicates identical photos in the same conversation and writes the
    /// <=1024px JPEG asynchronously to `HistoryPhotos/<uuid>.jpg` off the main thread.
    func addUserMessage(_ text: String, photoData: Data? = nil) {
        let conversation = getOrCreateCurrentConversation()
        var photoFilename: String? = nil
        if let photoData {
            let fp = PhotoPayload.fingerprint(photoData)
            var seen = storedPhotoFingerprints[conversation.id] ?? []
            if seen.insert(fp).inserted {
                storedPhotoFingerprints[conversation.id] = seen
                photoFilename = enqueueExternalPhotoSave(photoData)
            }
        }
        let message = Message.user(text, photoData: nil, photoFilename: photoFilename)
        addMessage(message)
    }

    /// Attaches a photo captured mid-turn (e.g. via Gemini `[[CAPTURE]]`) to the latest user message.
    func attachPhotoToLatestUserMessage(_ photoData: Data) {
        guard var conversation = currentConversation,
              let msgIdx = conversation.messages.lastIndex(where: { $0.role == .user }),
              !conversation.messages[msgIdx].hasPhoto else {
            return
        }
        let fp = PhotoPayload.fingerprint(photoData)
        var seen = storedPhotoFingerprints[conversation.id] ?? []
        guard seen.insert(fp).inserted else { return }
        storedPhotoFingerprints[conversation.id] = seen

        let filename = enqueueExternalPhotoSave(photoData)
        conversation.messages[msgIdx].photoFilename = filename
        conversation.messages[msgIdx].photoData = nil
        conversation.lastActivityAt = Date()

        if let index = conversations.firstIndex(where: { $0.id == conversation.id }) {
            conversations[index] = conversation
        }
        currentConversation = conversation
        scheduleSave()
    }

    func addAssistantMessage(_ text: String, reading: ReadingRecord? = nil) {
        let message = Message.assistant(text, reading: reading)
        addMessage(message)
    }

    func addToolMessage(name: String, result: String) {
        let message = Message.tool(name: name, result: result)
        addMessage(message)
    }

    func deleteConversation(_ conversation: Conversation) {
        let doomedPhotos = conversation.messages.compactMap(\.photoFilename)
        conversations.removeAll { $0.id == conversation.id }
        storedPhotoFingerprints.removeValue(forKey: conversation.id)

        if currentConversation?.id == conversation.id {
            currentConversation = nil
        }

        removeExternalPhotos(doomedPhotos)
        scheduleSave(immediate: true)
        AppLog.info(.history, "Deleted conversation: \(conversation.id.uuidString.prefix(8))")
    }

    func deleteAllConversations() {
        let doomedPhotos = conversations.flatMap { $0.messages.compactMap(\.photoFilename) }
        conversations.removeAll()
        storedPhotoFingerprints.removeAll()
        currentConversation = nil
        removeExternalPhotos(doomedPhotos)
        scheduleSave(immediate: true)
        AppLog.info(.history, "Deleted all conversations")
    }

    func resumeConversation(_ conversation: Conversation) {
        var resumed = conversation
        resumed.lastActivityAt = Date()
        currentConversation = resumed

        if let index = conversations.firstIndex(where: { $0.id == conversation.id }) {
            conversations.remove(at: index)
            conversations.insert(resumed, at: 0)
        }

        scheduleSave()
        AppLog.info(.history, "Resumed conversation: \(conversation.id.uuidString.prefix(8))")
    }

    /// Flushes any pending debounced write and waits until all background disk I/O has finished.
    func flushPendingSaves() async {
        saveWorkItem?.cancel()
        saveWorkItem = nil
        let snapshot = trimmedSnapshot()
        let url = fileURL
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            ioQueue.async {
                Self.writeSnapshot(snapshot, to: url)
                continuation.resume()
            }
        }
    }

    // MARK: - Persistence

    private func enqueueExternalPhotoSave(_ rawData: Data) -> String {
        let filename = "\(UUID().uuidString).jpg"
        // Seed memory cache immediately so UI previews render right away while the JPEG compresses in background.
        photoCache.setObject(rawData as NSData, forKey: filename as NSString, cost: rawData.count)
        let targetURL = photosDirectoryURL.appendingPathComponent(filename)
        let cache = photoCache
        ioQueue.async {
            let compressed = PhotoPayload.renderJPEG(
                from: rawData,
                maxPixelSize: Self.historyThumbnailMaxDimension,
                quality: 0.75
            ) ?? rawData
            try? compressed.write(to: targetURL, options: .atomic)
            cache.setObject(compressed as NSData, forKey: filename as NSString, cost: compressed.count)
        }
        return filename
    }

    private func removeExternalPhotos(_ filenames: [String]) {
        guard !filenames.isEmpty else { return }
        for name in filenames {
            photoCache.removeObject(forKey: name as NSString)
        }
        let dir = photosDirectoryURL
        ioQueue.async {
            let fm = FileManager.default
            for name in filenames {
                try? fm.removeItem(at: dir.appendingPathComponent(name))
            }
        }
    }

    private func loadConversations() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            AppLog.info(.history, "No conversations file found")
            return
        }

        do {
            let data = try Data(contentsOf: fileURL)
            let decoded = try JSONDecoder().decode([Conversation].self, from: data)
            var migrated = decoded
            var didMigrateInlinePhotos = false
            for cIdx in migrated.indices {
                for mIdx in migrated[cIdx].messages.indices {
                    if let inline = migrated[cIdx].messages[mIdx].photoData,
                       migrated[cIdx].messages[mIdx].photoFilename == nil {
                        let filename = enqueueExternalPhotoSave(inline)
                        migrated[cIdx].messages[mIdx].photoFilename = filename
                        migrated[cIdx].messages[mIdx].photoData = nil
                        didMigrateInlinePhotos = true
                    }
                }
            }
            conversations = migrated
            currentConversation = conversations.first
            AppLog.info(.history, "Loaded \(conversations.count) conversations (migratedInline=\(didMigrateInlinePhotos))")
            if didMigrateInlinePhotos {
                scheduleSave()
            }
        } catch {
            AppLog.error(.history, "Error loading conversations: \(error.localizedDescription) — backing up file to .bak")
            backupCorruptedFile()
        }
    }

    private func backupCorruptedFile() {
        let fm = FileManager.default
        let baseBak = fileURL.appendingPathExtension("bak")
        let target: URL
        if fm.fileExists(atPath: baseBak.path) {
            let stamp = Int(Date().timeIntervalSince1970)
            target = fileURL.deletingLastPathComponent()
                .appendingPathComponent("\(fileURL.lastPathComponent).\(stamp).bak")
        } else {
            target = baseBak
        }
        do {
            try fm.moveItem(at: fileURL, to: target)
            AppLog.warning(.history, "Moved unreadable conversations file to \(target.lastPathComponent)")
        } catch {
            AppLog.error(.history, "Failed to move unreadable conversations file: \(error.localizedDescription)")
        }
    }

    private func trimmedSnapshot() -> [Conversation] {
        if conversations.count > maxConversations {
            let evicted = Array(conversations.dropFirst(maxConversations))
            let evictedPhotos = evicted.flatMap { $0.messages.compactMap(\.photoFilename) }
            conversations = Array(conversations.prefix(maxConversations))
            removeExternalPhotos(evictedPhotos)
        }
        return conversations
    }

    private func scheduleSave(immediate: Bool = false) {
        saveWorkItem?.cancel()
        let snapshot = trimmedSnapshot()
        let url = fileURL
        let work = DispatchWorkItem { [ioQueue] in
            ioQueue.async {
                Self.writeSnapshot(snapshot, to: url)
            }
        }
        saveWorkItem = work
        if immediate {
            work.perform()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + saveDebounceSeconds, execute: work)
        }
    }

    private nonisolated static func writeSnapshot(_ snapshot: [Conversation], to url: URL) {
        do {
            let encoder = JSONEncoder()
            // Compact JSON (no prettyPrinted): faster encode & smaller disk writes during 60+ turn sessions.
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(snapshot)
            try data.write(to: url, options: .atomic)
            AppLog.debug(.history, "Saved \(snapshot.count) conversations (\(max(1, data.count / 1024)) KB)")
        } catch {
            AppLog.error(.history, "Error saving conversations: \(error.localizedDescription)")
        }
    }

    // MARK: - Search & Statistics

    func search(_ query: String) -> [Conversation] {
        guard !query.isEmpty else { return conversations }
        return conversations.filter { conversation in
            conversation.title.localizedCaseInsensitiveContains(query) ||
            conversation.messages.contains { message in
                message.content.localizedCaseInsensitiveContains(query)
            }
        }
    }

    var totalMessageCount: Int {
        conversations.reduce(0) { $0 + $1.messages.count }
    }

    var totalPhotoCount: Int {
        conversations.reduce(0) { sum, conversation in
            sum + conversation.messages.filter { $0.hasPhoto }.count
        }
    }
}

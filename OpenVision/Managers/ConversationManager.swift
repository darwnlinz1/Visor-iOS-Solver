// OpenVision - ConversationManager.swift
// High-endurance conversation history persistence (v4.0 — fixes C-03):
// - Zero synchronous `@MainActor` `Data(contentsOf:)` in `photoData(for:)` (uses bounded NSCache +
//   async background prefetch + explicit `loadPhotoData(for:) async -> Data?`).
// - Initial production load runs completely off `@MainActor` on `ioQueue` (never stalls cold launch).
// - Persists per-conversation photo SHA-256 index across app launches (`photo_index.json`).
// - Preserves full-quality photos losslessly (`LosslessJPEGMetadataStripper`) with
//   `FileProtectionType.completeUntilFirstUserAuthentication`.
// - Optional `LocalStoring` (`LocalStoreActor`) SQLite WAL + FTS5 background sync & search.

import Foundation
import UIKit

/// Thread-safe Sendable wrapper around `NSCache<NSString, NSData>` (Apple documents `NSCache` as thread-safe).
private final class ThreadSafePhotoCache: @unchecked Sendable {
    private let cache: NSCache<NSString, NSData> = {
        let c = NSCache<NSString, NSData>()
        c.countLimit = 40
        c.totalCostLimit = 24 * 1024 * 1024 // 24 MB cap
        return c
    }()

    func data(forKey key: String) -> Data? {
        cache.object(forKey: key as NSString) as Data?
    }

    func store(_ data: Data, forKey key: String) {
        cache.setObject(data as NSData, forKey: key as NSString, cost: data.count)
    }

    func remove(forKey key: String) {
        cache.removeObject(forKey: key as NSString)
    }
}

@MainActor
final class ConversationManager: ObservableObject {
    // MARK: - Singleton

    static let shared = ConversationManager()

    // MARK: - Published State

    @Published var conversations: [Conversation] = []
    @Published var currentConversation: Conversation?
    @Published private(set) var isLoaded: Bool = false
    /// Incremented when background photo prefetches populate `photoCache` so SwiftUI views refresh smoothly.
    @Published private(set) var photoCacheRevision: Int = 0

    // MARK: - Storage

    let storageDirectory: URL
    private let fileURL: URL
    let photosDirectoryURL: URL
    private let photoIndexURL: URL

    /// Optional v4.0 SQLite WAL + FTS5 local store mirror.
    private let localStore: (any LocalStoring)?

    /// Dedicated background queue for all JSON encoding, photo index persistence, and disk I/O.
    private let ioQueue = DispatchQueue(label: "com.openvision.history-io", qos: .utility)

    /// Bounded in-memory cache of loaded/recent history photos (keyed by filename).
    private let photoCache = ThreadSafePhotoCache()

    /// Filenames currently being prefetched asynchronously so duplicate disk reads coalesce.
    private var inFlightPrefetches: Set<String> = []

    /// Persisted SHA-256 hex set of photos already stored per conversation (dedup across launches).
    private var storedPhotoSHA256Index: [UUID: Set<String>] = [:]
    private var saveWorkItem: DispatchWorkItem?
    private let saveDebounceSeconds: TimeInterval = 0.8
    private var initialLoadTask: Task<Void, Never>?

    private let inactivityTimeout: TimeInterval = Constants.Storage.conversationInactivityTimeout
    private let maxConversations: Int = Constants.Storage.maxConversations

    // MARK: - Initialization

    private convenience init() {
        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.init(
            storageDirectory: documentsURL,
            localStore: LocalStoreActor.shared,
            loadAsynchronously: true
        )
    }

    /// Designated initializer allowing isolated temporary directories in unit/stress tests.
    /// Production `.shared` loads off `@MainActor` (`loadAsynchronously: true`); isolated test instances
    /// default to synchronous hydration while still keeping `photoData(for:)` free of MainActor disk reads.
    init(
        storageDirectory: URL,
        localStore: (any LocalStoring)? = nil,
        loadAsynchronously: Bool = false
    ) {
        self.storageDirectory = storageDirectory
        self.fileURL = storageDirectory.appendingPathComponent(Constants.Storage.conversationsFileName)
        self.photosDirectoryURL = storageDirectory.appendingPathComponent("HistoryPhotos", isDirectory: true)
        self.photoIndexURL = storageDirectory.appendingPathComponent("photo_index.json")
        self.localStore = localStore

        try? FileManager.default.createDirectory(at: photosDirectoryURL, withIntermediateDirectories: true)

        if loadAsynchronously {
            startAsyncInitialLoad()
        } else {
            loadConversationsSynchronously()
        }
    }

    /// Awaits completion of the background initial load (no-op if already loaded).
    func waitForInitialLoad() async {
        if let task = initialLoadTask {
            await task.value
        }
    }

    // MARK: - Photo Loading (Zero Synchronous MainActor Disk I/O)

    /// Non-blocking photo lookup from in-memory `photoCache` (or legacy inline `photoData`).
    /// Never performs synchronous `Data(contentsOf:)` on `@MainActor`; on cache miss it triggers
    /// an asynchronous background prefetch on `ioQueue` and increments `photoCacheRevision`.
    func photoData(for message: Message) -> Data? {
        if let filename = message.photoFilename {
            if let cached = photoCache.data(forKey: filename) {
                return cached
            }
            prefetchPhotoInBackground(filename: filename)
            return message.photoData
        }
        return message.photoData
    }

    /// Asynchronous photo loader reading from `photoCache` or `HistoryPhotos/` off `@MainActor`.
    func loadPhotoData(for message: Message) async -> Data? {
        if let filename = message.photoFilename {
            if let cached = photoCache.data(forKey: filename) {
                return cached
            }
            let url = photosDirectoryURL.appendingPathComponent(filename)
            let cache = photoCache
            let loaded: Data? = await withCheckedContinuation { continuation in
                ioQueue.async {
                    if let data = try? Data(contentsOf: url) {
                        cache.store(data, forKey: filename)
                        continuation.resume(returning: data)
                    } else {
                        continuation.resume(returning: nil)
                    }
                }
            }
            if let loaded {
                return loaded
            }
        }
        return message.photoData
    }

    private func prefetchPhotoInBackground(filename: String) {
        guard !inFlightPrefetches.contains(filename) else { return }
        inFlightPrefetches.insert(filename)
        let url = photosDirectoryURL.appendingPathComponent(filename)
        let cache = photoCache
        ioQueue.async { [weak self] in
            let loaded = try? Data(contentsOf: url)
            if let loaded {
                cache.store(loaded, forKey: filename)
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.inFlightPrefetches.remove(filename)
                if loaded != nil {
                    self.photoCacheRevision &+= 1
                }
            }
        }
    }

    // MARK: - Conversation Management

    func startNewConversation() {
        let conversation = Conversation()
        currentConversation = conversation
        conversations.insert(conversation, at: 0)
        scheduleSave()
        mirrorConversationToLocalStore(conversation)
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
        mirrorConversationToLocalStore(conversation)
        mirrorMessageToLocalStore(message, conversationID: conversation.id)
    }

    /// Adds a user message, deduplicating identical photos in the same conversation via persistent
    /// SHA-256 index and saving the full-quality losslessly-stripped image asynchronously off MainActor.
    func addUserMessage(_ text: String, photoData: Data? = nil) {
        let conversation = getOrCreateCurrentConversation()
        var photoFilename: String? = nil
        if let photoData {
            let sha = ImagePrepActor.sha256Hex(photoData)
            var seen = storedPhotoSHA256Index[conversation.id] ?? []
            if seen.insert(sha).inserted {
                storedPhotoSHA256Index[conversation.id] = seen
                photoFilename = enqueueExternalPhotoSave(photoData, sha256: sha)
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
        let sha = ImagePrepActor.sha256Hex(photoData)
        var seen = storedPhotoSHA256Index[conversation.id] ?? []
        guard seen.insert(sha).inserted else { return }
        storedPhotoSHA256Index[conversation.id] = seen

        let filename = enqueueExternalPhotoSave(photoData, sha256: sha)
        conversation.messages[msgIdx].photoFilename = filename
        conversation.messages[msgIdx].photoData = nil
        conversation.lastActivityAt = Date()

        if let index = conversations.firstIndex(where: { $0.id == conversation.id }) {
            conversations[index] = conversation
        }
        currentConversation = conversation
        scheduleSave()
        mirrorConversationToLocalStore(conversation)
        mirrorMessageToLocalStore(conversation.messages[msgIdx], conversationID: conversation.id)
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
        storedPhotoSHA256Index.removeValue(forKey: conversation.id)

        if currentConversation?.id == conversation.id {
            currentConversation = nil
        }

        let stillReferenced = Set(conversations.flatMap { $0.messages.compactMap(\.photoFilename) })
        let unreferenced = doomedPhotos.filter { !stillReferenced.contains($0) }
        removeExternalPhotos(unreferenced)
        scheduleSave(immediate: true)
        if let localStore {
            let convID = conversation.id
            Task { try? await localStore.deleteConversation(id: convID) }
        }
        AppLog.info(.history, "Deleted conversation: \(conversation.id.uuidString.prefix(8))")
    }

    func deleteAllConversations() {
        let doomedPhotos = conversations.flatMap { $0.messages.compactMap(\.photoFilename) }
        let doomedIDs = conversations.map(\.id)
        conversations.removeAll()
        storedPhotoSHA256Index.removeAll()
        currentConversation = nil
        removeExternalPhotos(doomedPhotos)
        scheduleSave(immediate: true)
        if let localStore {
            Task {
                for id in doomedIDs {
                    try? await localStore.deleteConversation(id: id)
                }
            }
        }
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
        mirrorConversationToLocalStore(resumed)
        AppLog.info(.history, "Resumed conversation: \(conversation.id.uuidString.prefix(8))")
    }

    /// Flushes any pending debounced write and waits until all background disk I/O has finished.
    func flushPendingSaves() async {
        saveWorkItem?.cancel()
        saveWorkItem = nil
        let snapshot = trimmedSnapshot()
        let indexSnapshot = serializedPhotoIndex()
        let url = fileURL
        let idxURL = photoIndexURL
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            ioQueue.async {
                Self.writeSnapshot(snapshot, to: url)
                Self.writePhotoIndex(indexSnapshot, to: idxURL)
                continuation.resume()
            }
        }
    }

    // MARK: - Persistence

    private func enqueueExternalPhotoSave(_ rawData: Data, sha256: String) -> String {
        let mime = ImagePrepActor.detectMIMEType(for: rawData)
        let ext = ImagePrepActor.fileExtension(for: mime)
        let filename = "\(sha256.prefix(24))_\(UUID().uuidString.prefix(8)).\(ext)"
        // Seed memory cache immediately so UI previews render without touching disk.
        photoCache.store(rawData, forKey: filename)
        let targetURL = photosDirectoryURL.appendingPathComponent(filename)
        let cache = photoCache
        ioQueue.async {
            // Zero-Quality-Loss: preserve original resolution & DCT scan; strip EXIF/COM losslessly for JPEGs.
            let storedBytes: Data
            if mime == "image/jpeg" {
                storedBytes = LosslessJPEGMetadataStripper.strip(rawData, preserveOrientationTag: true)
            } else {
                storedBytes = rawData
            }
            try? SettingsSecrets.writeProtectedFile(storedBytes, to: targetURL)
            cache.store(storedBytes, forKey: filename)
        }
        return filename
    }

    private func removeExternalPhotos(_ filenames: [String]) {
        guard !filenames.isEmpty else { return }
        for name in filenames {
            photoCache.remove(forKey: name)
        }
        let dir = photosDirectoryURL
        ioQueue.async {
            let fm = FileManager.default
            for name in filenames {
                try? fm.removeItem(at: dir.appendingPathComponent(name))
            }
        }
    }

    // MARK: - Off-MainActor Initial Load

    private struct LoadedHistoryPayload: @unchecked Sendable {
        let conversations: [Conversation]
        let photoIndex: [UUID: Set<String>]
        let didMigrateInlinePhotos: Bool
        let didBackupCorruptFile: Bool
        let warmedPhotos: [(filename: String, data: Data)]
    }

    private func startAsyncInitialLoad() {
        let jsonURL = fileURL
        let photosDir = photosDirectoryURL
        let idxURL = photoIndexURL
        let queue = ioQueue

        initialLoadTask = Task { [weak self] in
            let payload: LoadedHistoryPayload = await withCheckedContinuation { continuation in
                queue.async {
                    let result = Self.readAndPrepareFromDisk(
                        fileURL: jsonURL,
                        photosDirectoryURL: photosDir,
                        photoIndexURL: idxURL
                    )
                    continuation.resume(returning: result)
                }
            }
            guard let self else { return }
            self.applyLoadedPayload(payload)
        }
    }

    private func loadConversationsSynchronously() {
        let payload = Self.readAndPrepareFromDisk(
            fileURL: fileURL,
            photosDirectoryURL: photosDirectoryURL,
            photoIndexURL: photoIndexURL
        )
        applyLoadedPayload(payload)
    }

    private func applyLoadedPayload(_ payload: LoadedHistoryPayload) {
        for item in payload.warmedPhotos {
            photoCache.store(item.data, forKey: item.filename)
        }

        // Merge with any conversations created while async load was in flight.
        if conversations.isEmpty {
            conversations = payload.conversations
            currentConversation = payload.conversations.first
        } else {
            let existingIDs = Set(conversations.map(\.id))
            let mergedTail = payload.conversations.filter { !existingIDs.contains($0.id) }
            conversations.append(contentsOf: mergedTail)
            if currentConversation == nil {
                currentConversation = conversations.first
            }
        }

        for (convID, shas) in payload.photoIndex {
            var existing = storedPhotoSHA256Index[convID] ?? []
            existing.formUnion(shas)
            storedPhotoSHA256Index[convID] = existing
        }

        isLoaded = true
        if !payload.warmedPhotos.isEmpty {
            photoCacheRevision &+= 1
        }

        if payload.didMigrateInlinePhotos {
            scheduleSave()
        }
    }

    private nonisolated static func readAndPrepareFromDisk(
        fileURL: URL,
        photosDirectoryURL: URL,
        photoIndexURL: URL
    ) -> LoadedHistoryPayload {
        let fm = FileManager.default
        let persistedIndex = readPhotoIndex(from: photoIndexURL)

        guard fm.fileExists(atPath: fileURL.path) else {
            AppLog.info(.history, "No conversations file found")
            return LoadedHistoryPayload(
                conversations: [],
                photoIndex: persistedIndex,
                didMigrateInlinePhotos: false,
                didBackupCorruptFile: false,
                warmedPhotos: []
            )
        }

        do {
            let data = try Data(contentsOf: fileURL)
            var migrated = try JSONDecoder().decode([Conversation].self, from: data)
            var didMigrateInlinePhotos = false
            var index = persistedIndex

            for cIdx in migrated.indices {
                let convID = migrated[cIdx].id
                var shaSet = index[convID] ?? []
                for mIdx in migrated[cIdx].messages.indices {
                    if let inline = migrated[cIdx].messages[mIdx].photoData,
                       migrated[cIdx].messages[mIdx].photoFilename == nil {
                        let sha = ImagePrepActor.sha256Hex(inline)
                        let mime = ImagePrepActor.detectMIMEType(for: inline)
                        let ext = ImagePrepActor.fileExtension(for: mime)
                        let filename = "\(sha.prefix(24))_\(UUID().uuidString.prefix(8)).\(ext)"
                        let targetURL = photosDirectoryURL.appendingPathComponent(filename)
                        let bytes = (mime == "image/jpeg")
                            ? LosslessJPEGMetadataStripper.strip(inline, preserveOrientationTag: true)
                            : inline
                        try? SettingsSecrets.writeProtectedFile(bytes, to: targetURL)
                        migrated[cIdx].messages[mIdx].photoFilename = filename
                        migrated[cIdx].messages[mIdx].photoData = nil
                        shaSet.insert(sha)
                        didMigrateInlinePhotos = true
                    }
                }
                if !shaSet.isEmpty {
                    index[convID] = shaSet
                }
            }

            // Warm bounded head+tail photo cache for the active conversation off MainActor so initial
            // renders and cache lookups never touch disk on the main thread.
            var warmed: [(filename: String, data: Data)] = []
            if let activeConv = migrated.first {
                let filenames = activeConv.messages.compactMap(\.photoFilename)
                let head = filenames.prefix(6)
                let tail = filenames.suffix(12)
                var uniqueOrder: [String] = []
                var seenNames = Set<String>()
                for name in Array(head) + Array(tail) {
                    if seenNames.insert(name).inserted {
                        uniqueOrder.append(name)
                    }
                }
                var totalBytes = 0
                let budgetBytes = 16 * 1024 * 1024
                for name in uniqueOrder {
                    let photoURL = photosDirectoryURL.appendingPathComponent(name)
                    if let photoBytes = try? Data(contentsOf: photoURL),
                       totalBytes + photoBytes.count <= budgetBytes {
                        warmed.append((name, photoBytes))
                        totalBytes += photoBytes.count
                    }
                }
            }

            AppLog.info(.history, "Loaded \(migrated.count) conversations off-main (migratedInline=\(didMigrateInlinePhotos), warmedPhotos=\(warmed.count))")
            return LoadedHistoryPayload(
                conversations: migrated,
                photoIndex: index,
                didMigrateInlinePhotos: didMigrateInlinePhotos,
                didBackupCorruptFile: false,
                warmedPhotos: warmed
            )
        } catch {
            AppLog.error(.history, "Error loading conversations: \(error.localizedDescription) — backing up file to .bak")
            backupCorruptedFile(at: fileURL)
            return LoadedHistoryPayload(
                conversations: [],
                photoIndex: persistedIndex,
                didMigrateInlinePhotos: false,
                didBackupCorruptFile: true,
                warmedPhotos: []
            )
        }
    }

    private nonisolated static func backupCorruptedFile(at fileURL: URL) {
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
            SettingsSecrets.applyFileProtection(to: target)
            AppLog.warning(.history, "Moved unreadable conversations file to \(target.lastPathComponent)")
        } catch {
            AppLog.error(.history, "Failed to move unreadable conversations file: \(error.localizedDescription)")
        }
    }

    private func trimmedSnapshot() -> [Conversation] {
        if conversations.count > maxConversations {
            let evicted = Array(conversations.dropFirst(maxConversations))
            let evictedPhotos = evicted.flatMap { $0.messages.compactMap(\.photoFilename) }
            for conv in evicted {
                storedPhotoSHA256Index.removeValue(forKey: conv.id)
            }
            conversations = Array(conversations.prefix(maxConversations))
            let stillReferenced = Set(conversations.flatMap { $0.messages.compactMap(\.photoFilename) })
            removeExternalPhotos(evictedPhotos.filter { !stillReferenced.contains($0) })
        }
        return conversations
    }

    private func serializedPhotoIndex() -> [String: [String]] {
        var dict: [String: [String]] = [:]
        for (convID, shas) in storedPhotoSHA256Index where !shas.isEmpty {
            dict[convID.uuidString] = shas.sorted()
        }
        return dict
    }

    private func scheduleSave(immediate: Bool = false) {
        saveWorkItem?.cancel()
        let snapshot = trimmedSnapshot()
        let indexSnapshot = serializedPhotoIndex()
        let url = fileURL
        let idxURL = photoIndexURL
        let work = DispatchWorkItem { [ioQueue] in
            ioQueue.async {
                Self.writeSnapshot(snapshot, to: url)
                Self.writePhotoIndex(indexSnapshot, to: idxURL)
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
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(snapshot)
            try SettingsSecrets.writeProtectedFile(data, to: url)
            AppLog.debug(.history, "Saved \(snapshot.count) conversations (\(max(1, data.count / 1024)) KB)")
        } catch {
            AppLog.error(.history, "Error saving conversations: \(error.localizedDescription)")
        }
    }

    private nonisolated static func writePhotoIndex(_ index: [String: [String]], to url: URL) {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(index)
            try SettingsSecrets.writeProtectedFile(data, to: url)
        } catch {
            AppLog.warning(.history, "Error saving photo SHA-256 index: \(error.localizedDescription)")
        }
    }

    private nonisolated static func readPhotoIndex(from url: URL) -> [UUID: Set<String>] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) else {
            return [:]
        }
        var out: [UUID: Set<String>] = [:]
        for (key, values) in decoded {
            if let uuid = UUID(uuidString: key) {
                out[uuid] = Set(values)
            }
        }
        return out
    }

    // MARK: - Optional SQLite LocalStoreActor Sync

    private func mirrorConversationToLocalStore(_ conversation: Conversation) {
        guard let localStore else { return }
        let record = StoredConversationRecord(
            id: conversation.id,
            title: conversation.title,
            createdAt: conversation.createdAt,
            lastActivityAt: conversation.lastActivityAt
        )
        Task {
            try? await localStore.upsertConversation(record)
        }
    }

    private func mirrorMessageToLocalStore(_ message: Message, conversationID: UUID) {
        guard let localStore else { return }
        let readingJSON: String? = message.reading.flatMap { rec in
            (try? JSONEncoder().encode(rec)).flatMap { String(data: $0, encoding: .utf8) }
        }
        let turn = StoredTurnRecord(
            id: message.id,
            conversationID: conversationID,
            epoch: 0,
            role: message.role.rawValue,
            promptText: message.role == .user ? message.content : "",
            essayIRJSON: nil,
            readingRecordJSON: readingJSON,
            modelUsed: nil,
            createdAt: message.timestamp
        )
        let solutionText = message.role == .assistant ? message.content : ""
        Task {
            try? await localStore.upsertTurn(turn, pages: [], plainSolutionText: solutionText)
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

    /// Full-text Vietnamese + LaTeX-safe search powered by `LocalStoreActor` SQLite FTS5.
    func searchFTS(_ query: String, limit: Int = 25) async -> [TurnSearchHit] {
        guard let localStore else { return [] }
        return (try? await localStore.searchTurns(query: query, limit: limit)) ?? []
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

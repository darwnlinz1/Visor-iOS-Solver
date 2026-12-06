// OpenVision - LocalStoreActor.swift
// Native SQLite3 WAL + FTS5 persistence engine (v4.0) behind `protocol LocalStoring: Actor`.
// Stores 8 tables: conversations, turns, turn_pages, outbox_requests, circuit_breakers,
// file_uri_cache, perceptual_cache, and turns_fts (`unicode61 remove_diacritics 2`).
// Enforces `FileProtectionType.completeUntilFirstUserAuthentication` on DB + WAL/SHM files.

import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public enum LocalStoreError: LocalizedError, Sendable {
    case openFailed(String)
    case prepareFailed(String)
    case stepFailed(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let msg): return "SQLite open failed: \(msg)"
        case .prepareFailed(let msg): return "SQLite prepare failed: \(msg)"
        case .stepFailed(let msg): return "SQLite step failed: \(msg)"
        }
    }
}

// MARK: - Stored Record Models

public struct StoredConversationRecord: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var title: String
    public let createdAt: Date
    public var lastActivityAt: Date

    public init(id: UUID, title: String, createdAt: Date, lastActivityAt: Date) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.lastActivityAt = lastActivityAt
    }
}

public struct StoredTurnRecord: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let conversationID: UUID
    public let epoch: UInt64
    public let role: String
    public let promptText: String
    public let essayIRJSON: String?
    public let readingRecordJSON: String?
    public let modelUsed: String?
    public let createdAt: Date

    public init(
        id: UUID,
        conversationID: UUID,
        epoch: UInt64 = 0,
        role: String,
        promptText: String,
        essayIRJSON: String? = nil,
        readingRecordJSON: String? = nil,
        modelUsed: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.conversationID = conversationID
        self.epoch = epoch
        self.role = role
        self.promptText = promptText
        self.essayIRJSON = essayIRJSON
        self.readingRecordJSON = readingRecordJSON
        self.modelUsed = modelUsed
        self.createdAt = createdAt
    }
}

public struct StoredTurnPageRecord: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let turnID: UUID
    public let pageIndex: Int
    public let sha256: String
    public let fileName: String
    public let width: Int
    public let height: Int
    public let qualityScore: Double
    public let ocrText: String?

    public init(
        id: UUID = UUID(),
        turnID: UUID,
        pageIndex: Int,
        sha256: String,
        fileName: String,
        width: Int = 0,
        height: Int = 0,
        qualityScore: Double = 0,
        ocrText: String? = nil
    ) {
        self.id = id
        self.turnID = turnID
        self.pageIndex = pageIndex
        self.sha256 = sha256
        self.fileName = fileName
        self.width = width
        self.height = height
        self.qualityScore = qualityScore
        self.ocrText = ocrText
    }
}

public enum OutboxStatus: String, Codable, Equatable, Sendable {
    case pending
    case uploading
    case streaming
    case completed
    case failedPermanent = "failed_permanent"
}

public struct OutboxRecord: Identifiable, Codable, Equatable, Sendable {
    public let idempotencyKey: String
    public let turnID: UUID
    public let conversationID: UUID
    public var status: OutboxStatus
    public var originKeyHash: String?
    public var payloadManifestJSON: String
    public var uploadSessionURL: String?
    public var uploadedBytes: Int64
    public var fileURI: String?
    public var fileURIExpiresAt: Date?
    public var interactionID: String?
    public var lastEventID: String?
    public var partialWireText: String
    public var lastCompleteLineID: String?
    public var transportMode: String
    public var attemptCount: Int
    public var nextRetryAt: Date
    public let createdAt: Date

    public var id: String { idempotencyKey }

    public init(
        idempotencyKey: String,
        turnID: UUID,
        conversationID: UUID,
        status: OutboxStatus = .pending,
        originKeyHash: String? = nil,
        payloadManifestJSON: String = "{}",
        uploadSessionURL: String? = nil,
        uploadedBytes: Int64 = 0,
        fileURI: String? = nil,
        fileURIExpiresAt: Date? = nil,
        interactionID: String? = nil,
        lastEventID: String? = nil,
        partialWireText: String = "",
        lastCompleteLineID: String? = nil,
        transportMode: String = "interactions",
        attemptCount: Int = 0,
        nextRetryAt: Date = Date(),
        createdAt: Date = Date()
    ) {
        self.idempotencyKey = idempotencyKey
        self.turnID = turnID
        self.conversationID = conversationID
        self.status = status
        self.originKeyHash = originKeyHash
        self.payloadManifestJSON = payloadManifestJSON
        self.uploadSessionURL = uploadSessionURL
        self.uploadedBytes = uploadedBytes
        self.fileURI = fileURI
        self.fileURIExpiresAt = fileURIExpiresAt
        self.interactionID = interactionID
        self.lastEventID = lastEventID
        self.partialWireText = partialWireText
        self.lastCompleteLineID = lastCompleteLineID
        self.transportMode = transportMode
        self.attemptCount = attemptCount
        self.nextRetryAt = nextRetryAt
        self.createdAt = createdAt
    }
}

public struct CircuitBreakerRecord: Codable, Equatable, Sendable {
    public let scopeType: String
    public let scopeID: String
    public var state: String
    public var failCount: Int
    public var openUntil: Date

    public init(scopeType: String, scopeID: String, state: String, failCount: Int, openUntil: Date) {
        self.scopeType = scopeType
        self.scopeID = scopeID
        self.state = state
        self.failCount = failCount
        self.openUntil = openUntil
    }
}

public struct FileURICacheRecord: Codable, Equatable, Sendable {
    public let sha256: String
    public let keyHash: String
    public let fileURI: String
    public let expiresAt: Date

    public init(sha256: String, keyHash: String, fileURI: String, expiresAt: Date) {
        self.sha256 = sha256
        self.keyHash = keyHash
        self.fileURI = fileURI
        self.expiresAt = expiresAt
    }
}

public struct PerceptualCacheRecord: Codable, Equatable, Sendable {
    public let dHash: String
    public let ocrHash: String
    public let turnID: UUID
    public let essayIRJSON: String
    public let updatedAt: Date

    public init(dHash: String, ocrHash: String, turnID: UUID, essayIRJSON: String, updatedAt: Date = Date()) {
        self.dHash = dHash
        self.ocrHash = ocrHash
        self.turnID = turnID
        self.essayIRJSON = essayIRJSON
        self.updatedAt = updatedAt
    }
}

public struct TurnSearchHit: Identifiable, Codable, Equatable, Sendable {
    public let turnID: UUID
    public let conversationID: UUID
    public let promptText: String
    public let ocrText: String
    public let plainSolutionText: String
    public let rank: Double

    public var id: UUID { turnID }

    public init(
        turnID: UUID,
        conversationID: UUID,
        promptText: String,
        ocrText: String,
        plainSolutionText: String,
        rank: Double
    ) {
        self.turnID = turnID
        self.conversationID = conversationID
        self.promptText = promptText
        self.ocrText = ocrText
        self.plainSolutionText = plainSolutionText
        self.rank = rank
    }
}

// MARK: - LocalStoring Protocol

public protocol LocalStoring: Actor {
    func upsertConversation(_ record: StoredConversationRecord) async throws
    func fetchConversations(limit: Int) async throws -> [StoredConversationRecord]
    func deleteConversation(id: UUID) async throws

    func upsertTurn(
        _ turn: StoredTurnRecord,
        pages: [StoredTurnPageRecord],
        plainSolutionText: String
    ) async throws
    func fetchTurns(conversationID: UUID) async throws -> [StoredTurnRecord]
    func searchTurns(query: String, limit: Int) async throws -> [TurnSearchHit]

    func upsertOutbox(_ record: OutboxRecord) async throws
    func fetchOutbox(idempotencyKey: String) async throws -> OutboxRecord?
    func updateUploadOffset(
        idempotencyKey: String,
        sessionURL: String?,
        uploadedBytes: Int64,
        fileURI: String?,
        fileURIExpiresAt: Date?
    ) async throws
    func updateStreamCursor(
        idempotencyKey: String,
        interactionID: String?,
        lastEventID: String?,
        partialWireText: String,
        lastCompleteLineID: String?,
        originKeyHash: String?
    ) async throws
    func pendingOutboxRequests(asOf: Date) async throws -> [OutboxRecord]
    func markOutboxCompleted(idempotencyKey: String) async throws
    func markOutboxFailed(
        idempotencyKey: String,
        attemptCount: Int,
        nextRetryAt: Date,
        permanent: Bool
    ) async throws

    func upsertCircuitBreaker(_ record: CircuitBreakerRecord) async throws
    func fetchAllCircuitBreakers() async throws -> [CircuitBreakerRecord]
    func deleteCircuitBreaker(scopeType: String, scopeID: String) async throws
    func clearAllCircuitBreakers() async throws

    func upsertFileURI(sha256: String, keyHash: String, fileURI: String, expiresAt: Date) async throws
    func lookupFileURI(sha256: String, keyHash: String, now: Date) async throws -> FileURICacheRecord?
    func deleteFileURI(sha256: String, keyHash: String) async throws
    func purgeExpiredFileURIs(now: Date) async throws

    func upsertPerceptualCache(_ record: PerceptualCacheRecord) async throws
    func lookupPerceptualCache(dHash: String, maxHammingDistance: Int) async throws -> PerceptualCacheRecord?
}

/// Holds the raw SQLite connection pointer so cleanup runs safely on deallocation
/// without referencing actor-isolated mutable state from a nonisolated `deinit`.
private final class SQLiteHandleBox: @unchecked Sendable {
    var pointer: OpaquePointer?

    deinit {
        if let pointer {
            sqlite3_close_v2(pointer)
        }
    }
}

// MARK: - LocalStoreActor (Native SQLite3 WAL + FTS5)

public actor LocalStoreActor: LocalStoring {
    public static let shared: LocalStoreActor = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dbURL = docs.appendingPathComponent("openvision_v4.sqlite")
        return LocalStoreActor(databaseURL: dbURL)
    }()

    public let databaseURL: URL
    private let handleBox = SQLiteHandleBox()
    private var isInitialized = false

    public init(databaseURL: URL) {
        self.databaseURL = databaseURL
    }

    /// Sanitizes raw math/LaTeX/Vietnamese queries so FTS5 never throws `fts5: syntax error`
    /// on characters like `\`, `^`, `*`, `"`, `(`, `)`, `:`, `-` or boolean keywords (`AND`, `OR`, `NOT`, `NEAR`).
    public static func sanitizeFTS5Query(_ raw: String) -> String {
        let cleaned = raw.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) {
                return Character(scalar)
            }
            return " "
        }
        let tokens = String(cleaned)
            .split(whereSeparator: { $0.isWhitespace })
            .map { token -> String in
                let escaped = String(token).replacingOccurrences(of: "\"", with: "\"\"")
                return "\"\(escaped)\""
            }
        return tokens.joined(separator: " ")
    }

    /// Returns the active SQLite journal mode (expected `"wal"` on disk databases).
    public func currentJournalMode() async throws -> String {
        let handle = try ensureOpen()
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA journal_mode;", -1, &stmt, nil) == SQLITE_OK else {
            throw LocalStoreError.prepareFailed(lastErrorMessage(handle))
        }
        defer { sqlite3_finalize(stmt) }
        if sqlite3_step(stmt) == SQLITE_ROW, let mode = columnText(stmt, index: 0) {
            return mode.lowercased()
        }
        return "unknown"
    }

    // MARK: - Conversations

    public func upsertConversation(_ record: StoredConversationRecord) async throws {
        let handle = try ensureOpen()
        let sql = """
        INSERT INTO conversations (id, title, created_at, last_activity_at)
        VALUES (?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            title = excluded.title,
            last_activity_at = excluded.last_activity_at;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw LocalStoreError.prepareFailed(lastErrorMessage(handle))
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: record.id.uuidString)
        bindText(stmt, index: 2, value: record.title)
        sqlite3_bind_double(stmt, 3, record.createdAt.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 4, record.lastActivityAt.timeIntervalSince1970)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw LocalStoreError.stepFailed(lastErrorMessage(handle))
        }
    }

    public func fetchConversations(limit: Int = 100) async throws -> [StoredConversationRecord] {
        let handle = try ensureOpen()
        let sql = """
        SELECT id, title, created_at, last_activity_at
        FROM conversations
        ORDER BY last_activity_at DESC
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw LocalStoreError.prepareFailed(lastErrorMessage(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))

        var rows: [StoredConversationRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idStr = columnText(stmt, index: 0),
                  let id = UUID(uuidString: idStr),
                  let title = columnText(stmt, index: 1) else {
                continue
            }
            let created = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))
            let activity = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
            rows.append(StoredConversationRecord(id: id, title: title, createdAt: created, lastActivityAt: activity))
        }
        return rows
    }

    public func deleteConversation(id: UUID) async throws {
        let handle = try ensureOpen()
        try executeInTransaction(handle) {
            try execPrepared(handle, sql: "DELETE FROM turns_fts WHERE conversation_id = ?;") { stmt in
                bindText(stmt, index: 1, value: id.uuidString)
            }
            try execPrepared(handle, sql: "DELETE FROM conversations WHERE id = ?;") { stmt in
                bindText(stmt, index: 1, value: id.uuidString)
            }
        }
    }

    // MARK: - Turns, Pages & FTS5

    public func upsertTurn(
        _ turn: StoredTurnRecord,
        pages: [StoredTurnPageRecord] = [],
        plainSolutionText: String = ""
    ) async throws {
        let handle = try ensureOpen()
        try executeInTransaction(handle) {
            let turnSQL = """
            INSERT INTO turns (id, conversation_id, epoch, role, prompt_text, essay_ir_json, reading_record_json, model_used, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                epoch = excluded.epoch,
                role = excluded.role,
                prompt_text = excluded.prompt_text,
                essay_ir_json = excluded.essay_ir_json,
                reading_record_json = excluded.reading_record_json,
                model_used = excluded.model_used;
            """
            try execPrepared(handle, sql: turnSQL) { stmt in
                bindText(stmt, index: 1, value: turn.id.uuidString)
                bindText(stmt, index: 2, value: turn.conversationID.uuidString)
                sqlite3_bind_int64(stmt, 3, Int64(bitPattern: turn.epoch))
                bindText(stmt, index: 4, value: turn.role)
                bindText(stmt, index: 5, value: turn.promptText)
                bindText(stmt, index: 6, value: turn.essayIRJSON)
                bindText(stmt, index: 7, value: turn.readingRecordJSON)
                bindText(stmt, index: 8, value: turn.modelUsed)
                sqlite3_bind_double(stmt, 9, turn.createdAt.timeIntervalSince1970)
            }

            if !pages.isEmpty {
                try execPrepared(handle, sql: "DELETE FROM turn_pages WHERE turn_id = ?;") { stmt in
                    bindText(stmt, index: 1, value: turn.id.uuidString)
                }
                let pageSQL = """
                INSERT INTO turn_pages (id, turn_id, page_index, sha256, file_name, width, height, quality_score, ocr_text)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
                """
                for page in pages {
                    try execPrepared(handle, sql: pageSQL) { stmt in
                        bindText(stmt, index: 1, value: page.id.uuidString)
                        bindText(stmt, index: 2, value: turn.id.uuidString)
                        sqlite3_bind_int(stmt, 3, Int32(page.pageIndex))
                        bindText(stmt, index: 4, value: page.sha256)
                        bindText(stmt, index: 5, value: page.fileName)
                        sqlite3_bind_int(stmt, 6, Int32(page.width))
                        sqlite3_bind_int(stmt, 7, Int32(page.height))
                        sqlite3_bind_double(stmt, 8, page.qualityScore)
                        bindText(stmt, index: 9, value: page.ocrText)
                    }
                }
            }

            let combinedOCR = pages.compactMap(\.ocrText).joined(separator: "\n")
            try execPrepared(handle, sql: "DELETE FROM turns_fts WHERE turn_id = ?;") { stmt in
                bindText(stmt, index: 1, value: turn.id.uuidString)
            }
            let ftsSQL = """
            INSERT INTO turns_fts (turn_id, conversation_id, prompt_text, ocr_text, plain_solution_text)
            VALUES (?, ?, ?, ?, ?);
            """
            try execPrepared(handle, sql: ftsSQL) { stmt in
                bindText(stmt, index: 1, value: turn.id.uuidString)
                bindText(stmt, index: 2, value: turn.conversationID.uuidString)
                bindText(stmt, index: 3, value: turn.promptText)
                bindText(stmt, index: 4, value: combinedOCR)
                bindText(stmt, index: 5, value: plainSolutionText)
            }
        }
    }

    public func fetchTurns(conversationID: UUID) async throws -> [StoredTurnRecord] {
        let handle = try ensureOpen()
        let sql = """
        SELECT id, conversation_id, epoch, role, prompt_text, essay_ir_json, reading_record_json, model_used, created_at
        FROM turns
        WHERE conversation_id = ?
        ORDER BY created_at ASC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw LocalStoreError.prepareFailed(lastErrorMessage(handle))
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: conversationID.uuidString)

        var turns: [StoredTurnRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idStr = columnText(stmt, index: 0), let id = UUID(uuidString: idStr),
                  let convStr = columnText(stmt, index: 1), let convID = UUID(uuidString: convStr) else {
                continue
            }
            turns.append(StoredTurnRecord(
                id: id,
                conversationID: convID,
                epoch: UInt64(bitPattern: sqlite3_column_int64(stmt, 2)),
                role: columnText(stmt, index: 3) ?? "user",
                promptText: columnText(stmt, index: 4) ?? "",
                essayIRJSON: columnText(stmt, index: 5),
                readingRecordJSON: columnText(stmt, index: 6),
                modelUsed: columnText(stmt, index: 7),
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 8))
            ))
        }
        return turns
    }

    public func searchTurns(query: String, limit: Int = 25) async throws -> [TurnSearchHit] {
        let safeQuery = Self.sanitizeFTS5Query(query)
        guard !safeQuery.isEmpty else { return [] }

        let handle = try ensureOpen()
        let sql = """
        SELECT turn_id, conversation_id, prompt_text, ocr_text, plain_solution_text, bm25(turns_fts) AS rank
        FROM turns_fts
        WHERE turns_fts MATCH ?
        ORDER BY rank ASC
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw LocalStoreError.prepareFailed(lastErrorMessage(handle))
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: safeQuery)
        sqlite3_bind_int(stmt, 2, Int32(max(1, limit)))

        var hits: [TurnSearchHit] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let turnStr = columnText(stmt, index: 0), let turnID = UUID(uuidString: turnStr),
                  let convStr = columnText(stmt, index: 1), let convID = UUID(uuidString: convStr) else {
                continue
            }
            hits.append(TurnSearchHit(
                turnID: turnID,
                conversationID: convID,
                promptText: columnText(stmt, index: 2) ?? "",
                ocrText: columnText(stmt, index: 3) ?? "",
                plainSolutionText: columnText(stmt, index: 4) ?? "",
                rank: sqlite3_column_double(stmt, 5)
            ))
        }
        return hits
    }

    // MARK: - Outbox CRUD

    public func upsertOutbox(_ record: OutboxRecord) async throws {
        let handle = try ensureOpen()
        let sql = """
        INSERT INTO outbox_requests (
            idempotency_key, turn_id, conversation_id, status, origin_key_hash,
            payload_manifest_json, upload_session_url, uploaded_bytes, file_uri,
            file_uri_expires_at, interaction_id, last_event_id, partial_wire_text,
            last_complete_line_id, transport_mode, attempt_count, next_retry_at, created_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(idempotency_key) DO UPDATE SET
            status = excluded.status,
            origin_key_hash = excluded.origin_key_hash,
            payload_manifest_json = excluded.payload_manifest_json,
            upload_session_url = excluded.upload_session_url,
            uploaded_bytes = excluded.uploaded_bytes,
            file_uri = excluded.file_uri,
            file_uri_expires_at = excluded.file_uri_expires_at,
            interaction_id = excluded.interaction_id,
            last_event_id = excluded.last_event_id,
            partial_wire_text = excluded.partial_wire_text,
            last_complete_line_id = excluded.last_complete_line_id,
            transport_mode = excluded.transport_mode,
            attempt_count = excluded.attempt_count,
            next_retry_at = excluded.next_retry_at;
        """
        try execPrepared(handle, sql: sql) { stmt in
            bindText(stmt, index: 1, value: record.idempotencyKey)
            bindText(stmt, index: 2, value: record.turnID.uuidString)
            bindText(stmt, index: 3, value: record.conversationID.uuidString)
            bindText(stmt, index: 4, value: record.status.rawValue)
            bindText(stmt, index: 5, value: record.originKeyHash)
            bindText(stmt, index: 6, value: record.payloadManifestJSON)
            bindText(stmt, index: 7, value: record.uploadSessionURL)
            sqlite3_bind_int64(stmt, 8, record.uploadedBytes)
            bindText(stmt, index: 9, value: record.fileURI)
            bindOptionalDate(stmt, index: 10, value: record.fileURIExpiresAt)
            bindText(stmt, index: 11, value: record.interactionID)
            bindText(stmt, index: 12, value: record.lastEventID)
            bindText(stmt, index: 13, value: record.partialWireText)
            bindText(stmt, index: 14, value: record.lastCompleteLineID)
            bindText(stmt, index: 15, value: record.transportMode)
            sqlite3_bind_int(stmt, 16, Int32(record.attemptCount))
            sqlite3_bind_double(stmt, 17, record.nextRetryAt.timeIntervalSince1970)
            sqlite3_bind_double(stmt, 18, record.createdAt.timeIntervalSince1970)
        }
    }

    public func fetchOutbox(idempotencyKey: String) async throws -> OutboxRecord? {
        let handle = try ensureOpen()
        let sql = """
        SELECT idempotency_key, turn_id, conversation_id, status, origin_key_hash,
               payload_manifest_json, upload_session_url, uploaded_bytes, file_uri,
               file_uri_expires_at, interaction_id, last_event_id, partial_wire_text,
               last_complete_line_id, transport_mode, attempt_count, next_retry_at, created_at
        FROM outbox_requests
        WHERE idempotency_key = ?
        LIMIT 1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw LocalStoreError.prepareFailed(lastErrorMessage(handle))
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: idempotencyKey)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return decodeOutboxRow(stmt)
    }

    public func updateUploadOffset(
        idempotencyKey: String,
        sessionURL: String?,
        uploadedBytes: Int64,
        fileURI: String?,
        fileURIExpiresAt: Date?
    ) async throws {
        let handle = try ensureOpen()
        let sql = """
        UPDATE outbox_requests
        SET status = ?,
            upload_session_url = COALESCE(?, upload_session_url),
            uploaded_bytes = ?,
            file_uri = COALESCE(?, file_uri),
            file_uri_expires_at = COALESCE(?, file_uri_expires_at)
        WHERE idempotency_key = ?;
        """
        try execPrepared(handle, sql: sql) { stmt in
            bindText(stmt, index: 1, value: OutboxStatus.uploading.rawValue)
            bindText(stmt, index: 2, value: sessionURL)
            sqlite3_bind_int64(stmt, 3, max(0, uploadedBytes))
            bindText(stmt, index: 4, value: fileURI)
            bindOptionalDate(stmt, index: 5, value: fileURIExpiresAt)
            bindText(stmt, index: 6, value: idempotencyKey)
        }
    }

    public func updateStreamCursor(
        idempotencyKey: String,
        interactionID: String?,
        lastEventID: String?,
        partialWireText: String,
        lastCompleteLineID: String?,
        originKeyHash: String?
    ) async throws {
        let handle = try ensureOpen()
        let sql = """
        UPDATE outbox_requests
        SET status = ?,
            interaction_id = COALESCE(?, interaction_id),
            last_event_id = COALESCE(?, last_event_id),
            partial_wire_text = ?,
            last_complete_line_id = COALESCE(?, last_complete_line_id),
            origin_key_hash = COALESCE(?, origin_key_hash)
        WHERE idempotency_key = ?;
        """
        try execPrepared(handle, sql: sql) { stmt in
            bindText(stmt, index: 1, value: OutboxStatus.streaming.rawValue)
            bindText(stmt, index: 2, value: interactionID)
            bindText(stmt, index: 3, value: lastEventID)
            bindText(stmt, index: 4, value: partialWireText)
            bindText(stmt, index: 5, value: lastCompleteLineID)
            bindText(stmt, index: 6, value: originKeyHash)
            bindText(stmt, index: 7, value: idempotencyKey)
        }
    }

    public func pendingOutboxRequests(asOf: Date = Date()) async throws -> [OutboxRecord] {
        let handle = try ensureOpen()
        let sql = """
        SELECT idempotency_key, turn_id, conversation_id, status, origin_key_hash,
               payload_manifest_json, upload_session_url, uploaded_bytes, file_uri,
               file_uri_expires_at, interaction_id, last_event_id, partial_wire_text,
               last_complete_line_id, transport_mode, attempt_count, next_retry_at, created_at
        FROM outbox_requests
        WHERE status IN ('pending', 'uploading', 'streaming')
          AND next_retry_at <= ?
        ORDER BY created_at ASC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw LocalStoreError.prepareFailed(lastErrorMessage(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, asOf.timeIntervalSince1970)

        var records: [OutboxRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let decoded = decodeOutboxRow(stmt) {
                records.append(decoded)
            }
        }
        return records
    }

    public func markOutboxCompleted(idempotencyKey: String) async throws {
        let handle = try ensureOpen()
        try execPrepared(handle, sql: "UPDATE outbox_requests SET status = ? WHERE idempotency_key = ?;") { stmt in
            bindText(stmt, index: 1, value: OutboxStatus.completed.rawValue)
            bindText(stmt, index: 2, value: idempotencyKey)
        }
    }

    public func markOutboxFailed(
        idempotencyKey: String,
        attemptCount: Int,
        nextRetryAt: Date,
        permanent: Bool
    ) async throws {
        let handle = try ensureOpen()
        let nextStatus: OutboxStatus = permanent ? .failedPermanent : .pending
        let sql = """
        UPDATE outbox_requests
        SET status = ?, attempt_count = ?, next_retry_at = ?
        WHERE idempotency_key = ?;
        """
        try execPrepared(handle, sql: sql) { stmt in
            bindText(stmt, index: 1, value: nextStatus.rawValue)
            sqlite3_bind_int(stmt, 2, Int32(attemptCount))
            sqlite3_bind_double(stmt, 3, nextRetryAt.timeIntervalSince1970)
            bindText(stmt, index: 4, value: idempotencyKey)
        }
    }

    // MARK: - Circuit Breakers CRUD

    public func upsertCircuitBreaker(_ record: CircuitBreakerRecord) async throws {
        let handle = try ensureOpen()
        let sql = """
        INSERT INTO circuit_breakers (scope_type, scope_id, state, fail_count, open_until)
        VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(scope_type, scope_id) DO UPDATE SET
            state = excluded.state,
            fail_count = excluded.fail_count,
            open_until = excluded.open_until;
        """
        try execPrepared(handle, sql: sql) { stmt in
            bindText(stmt, index: 1, value: record.scopeType)
            bindText(stmt, index: 2, value: record.scopeID)
            bindText(stmt, index: 3, value: record.state)
            sqlite3_bind_int(stmt, 4, Int32(record.failCount))
            sqlite3_bind_double(stmt, 5, record.openUntil.timeIntervalSince1970)
        }
    }

    public func fetchAllCircuitBreakers() async throws -> [CircuitBreakerRecord] {
        let handle = try ensureOpen()
        let sql = "SELECT scope_type, scope_id, state, fail_count, open_until FROM circuit_breakers;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw LocalStoreError.prepareFailed(lastErrorMessage(handle))
        }
        defer { sqlite3_finalize(stmt) }
        var out: [CircuitBreakerRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let scopeType = columnText(stmt, index: 0),
                  let scopeID = columnText(stmt, index: 1),
                  let state = columnText(stmt, index: 2) else {
                continue
            }
            out.append(CircuitBreakerRecord(
                scopeType: scopeType,
                scopeID: scopeID,
                state: state,
                failCount: Int(sqlite3_column_int(stmt, 3)),
                openUntil: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
            ))
        }
        return out
    }

    public func deleteCircuitBreaker(scopeType: String, scopeID: String) async throws {
        let handle = try ensureOpen()
        try execPrepared(
            handle,
            sql: "DELETE FROM circuit_breakers WHERE scope_type = ? AND scope_id = ?;"
        ) { stmt in
            bindText(stmt, index: 1, value: scopeType)
            bindText(stmt, index: 2, value: scopeID)
        }
    }

    public func clearAllCircuitBreakers() async throws {
        let handle = try ensureOpen()
        try execSimple(handle, sql: "DELETE FROM circuit_breakers;")
    }

    // MARK: - File URI Cache CRUD (47h TTL)

    public func upsertFileURI(sha256: String, keyHash: String, fileURI: String, expiresAt: Date) async throws {
        let handle = try ensureOpen()
        let sql = """
        INSERT INTO file_uri_cache (sha256, key_hash, file_uri, expires_at)
        VALUES (?, ?, ?, ?)
        ON CONFLICT(sha256, key_hash) DO UPDATE SET
            file_uri = excluded.file_uri,
            expires_at = excluded.expires_at;
        """
        try execPrepared(handle, sql: sql) { stmt in
            bindText(stmt, index: 1, value: sha256)
            bindText(stmt, index: 2, value: keyHash)
            bindText(stmt, index: 3, value: fileURI)
            sqlite3_bind_double(stmt, 4, expiresAt.timeIntervalSince1970)
        }
    }

    public func lookupFileURI(sha256: String, keyHash: String, now: Date = Date()) async throws -> FileURICacheRecord? {
        let handle = try ensureOpen()
        let sql = """
        SELECT sha256, key_hash, file_uri, expires_at
        FROM file_uri_cache
        WHERE sha256 = ? AND key_hash = ? AND expires_at > ?
        LIMIT 1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw LocalStoreError.prepareFailed(lastErrorMessage(handle))
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: sha256)
        bindText(stmt, index: 2, value: keyHash)
        sqlite3_bind_double(stmt, 3, now.timeIntervalSince1970)

        guard sqlite3_step(stmt) == SQLITE_ROW,
              let sha = columnText(stmt, index: 0),
              let kh = columnText(stmt, index: 1),
              let uri = columnText(stmt, index: 2) else {
            return nil
        }
        return FileURICacheRecord(
            sha256: sha,
            keyHash: kh,
            fileURI: uri,
            expiresAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
        )
    }

    public func deleteFileURI(sha256: String, keyHash: String) async throws {
        let handle = try ensureOpen()
        try execPrepared(
            handle,
            sql: "DELETE FROM file_uri_cache WHERE sha256 = ? AND key_hash = ?;"
        ) { stmt in
            bindText(stmt, index: 1, value: sha256)
            bindText(stmt, index: 2, value: keyHash)
        }
    }

    public func purgeExpiredFileURIs(now: Date = Date()) async throws {
        let handle = try ensureOpen()
        try execPrepared(handle, sql: "DELETE FROM file_uri_cache WHERE expires_at <= ?;") { stmt in
            sqlite3_bind_double(stmt, 1, now.timeIntervalSince1970)
        }
    }

    // MARK: - Perceptual Cache CRUD

    public func upsertPerceptualCache(_ record: PerceptualCacheRecord) async throws {
        let handle = try ensureOpen()
        let sql = """
        INSERT INTO perceptual_cache (dhash, ocr_hash, turn_id, essay_ir_json, updated_at)
        VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(dhash, ocr_hash) DO UPDATE SET
            turn_id = excluded.turn_id,
            essay_ir_json = excluded.essay_ir_json,
            updated_at = excluded.updated_at;
        """
        try execPrepared(handle, sql: sql) { stmt in
            bindText(stmt, index: 1, value: record.dHash)
            bindText(stmt, index: 2, value: record.ocrHash)
            bindText(stmt, index: 3, value: record.turnID.uuidString)
            bindText(stmt, index: 4, value: record.essayIRJSON)
            sqlite3_bind_double(stmt, 5, record.updatedAt.timeIntervalSince1970)
        }
    }

    public func lookupPerceptualCache(dHash: String, maxHammingDistance: Int = 6) async throws -> PerceptualCacheRecord? {
        let handle = try ensureOpen()
        // Fast exact-match path first.
        let exactSQL = """
        SELECT dhash, ocr_hash, turn_id, essay_ir_json, updated_at
        FROM perceptual_cache
        WHERE dhash = ?
        ORDER BY updated_at DESC
        LIMIT 1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, exactSQL, -1, &stmt, nil) == SQLITE_OK else {
            throw LocalStoreError.prepareFailed(lastErrorMessage(handle))
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: dHash)
        if sqlite3_step(stmt) == SQLITE_ROW, let exact = decodePerceptualRow(stmt) {
            return exact
        }

        guard maxHammingDistance > 0 else { return nil }

        // Bounded scan of recent entries for near-identical captures (Hamming distance <= threshold).
        let scanSQL = """
        SELECT dhash, ocr_hash, turn_id, essay_ir_json, updated_at
        FROM perceptual_cache
        ORDER BY updated_at DESC
        LIMIT 200;
        """
        var scanStmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, scanSQL, -1, &scanStmt, nil) == SQLITE_OK else {
            throw LocalStoreError.prepareFailed(lastErrorMessage(handle))
        }
        defer { sqlite3_finalize(scanStmt) }

        var best: (record: PerceptualCacheRecord, distance: Int)?
        while sqlite3_step(scanStmt) == SQLITE_ROW {
            guard let row = decodePerceptualRow(scanStmt) else { continue }
            let dist = ImagePrepActor.dHashHammingDistance(dHash, row.dHash)
            if dist <= maxHammingDistance {
                if best == nil || dist < best!.distance {
                    best = (row, dist)
                }
            }
        }
        return best?.record
    }

    // MARK: - SQLite Lifecycle & Schema

    private func ensureOpen() throws -> OpaquePointer {
        if let db = handleBox.pointer, isInitialized {
            return db
        }

        let parentDir = databaseURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(databaseURL.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let opened = handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "rc=\(rc)"
            if let handle { sqlite3_close_v2(handle) }
            throw LocalStoreError.openFailed(msg)
        }

        handleBox.pointer = opened
        try configurePragmasAndSchema(opened)
        applyDatabaseFileProtection()
        isInitialized = true
        return opened
    }

    private func configurePragmasAndSchema(_ handle: OpaquePointer) throws {
        try execSimple(handle, sql: "PRAGMA journal_mode=WAL;")
        try execSimple(handle, sql: "PRAGMA synchronous=NORMAL;")
        try execSimple(handle, sql: "PRAGMA busy_timeout=5000;")
        try execSimple(handle, sql: "PRAGMA foreign_keys=ON;")

        let schemaStatements: [String] = [
            """
            CREATE TABLE IF NOT EXISTS conversations (
                id TEXT PRIMARY KEY NOT NULL,
                title TEXT NOT NULL,
                created_at REAL NOT NULL,
                last_activity_at REAL NOT NULL
            );
            """,
            """
            CREATE TABLE IF NOT EXISTS turns (
                id TEXT PRIMARY KEY NOT NULL,
                conversation_id TEXT NOT NULL,
                epoch INTEGER NOT NULL DEFAULT 0,
                role TEXT NOT NULL,
                prompt_text TEXT NOT NULL DEFAULT '',
                essay_ir_json TEXT,
                reading_record_json TEXT,
                model_used TEXT,
                created_at REAL NOT NULL,
                FOREIGN KEY (conversation_id) REFERENCES conversations(id) ON DELETE CASCADE
            );
            """,
            "CREATE INDEX IF NOT EXISTS idx_turns_conv_created ON turns(conversation_id, created_at);",
            """
            CREATE TABLE IF NOT EXISTS turn_pages (
                id TEXT PRIMARY KEY NOT NULL,
                turn_id TEXT NOT NULL,
                page_index INTEGER NOT NULL,
                sha256 TEXT NOT NULL,
                file_name TEXT NOT NULL,
                width INTEGER NOT NULL DEFAULT 0,
                height INTEGER NOT NULL DEFAULT 0,
                quality_score REAL NOT NULL DEFAULT 0,
                ocr_text TEXT,
                FOREIGN KEY (turn_id) REFERENCES turns(id) ON DELETE CASCADE
            );
            """,
            "CREATE INDEX IF NOT EXISTS idx_turn_pages_turn ON turn_pages(turn_id, page_index);",
            "CREATE INDEX IF NOT EXISTS idx_turn_pages_sha ON turn_pages(sha256);",
            """
            CREATE TABLE IF NOT EXISTS outbox_requests (
                idempotency_key TEXT PRIMARY KEY NOT NULL,
                turn_id TEXT NOT NULL,
                conversation_id TEXT NOT NULL,
                status TEXT NOT NULL,
                origin_key_hash TEXT,
                payload_manifest_json TEXT NOT NULL,
                upload_session_url TEXT,
                uploaded_bytes INTEGER NOT NULL DEFAULT 0,
                file_uri TEXT,
                file_uri_expires_at REAL,
                interaction_id TEXT,
                last_event_id TEXT,
                partial_wire_text TEXT NOT NULL DEFAULT '',
                last_complete_line_id TEXT,
                transport_mode TEXT NOT NULL DEFAULT 'interactions',
                attempt_count INTEGER NOT NULL DEFAULT 0,
                next_retry_at REAL NOT NULL DEFAULT 0,
                created_at REAL NOT NULL
            );
            """,
            "CREATE INDEX IF NOT EXISTS idx_outbox_status_retry ON outbox_requests(status, next_retry_at);",
            """
            CREATE TABLE IF NOT EXISTS circuit_breakers (
                scope_type TEXT NOT NULL,
                scope_id TEXT NOT NULL,
                state TEXT NOT NULL,
                fail_count INTEGER NOT NULL DEFAULT 0,
                open_until REAL NOT NULL DEFAULT 0,
                PRIMARY KEY (scope_type, scope_id)
            );
            """,
            """
            CREATE TABLE IF NOT EXISTS file_uri_cache (
                sha256 TEXT NOT NULL,
                key_hash TEXT NOT NULL,
                file_uri TEXT NOT NULL,
                expires_at REAL NOT NULL,
                PRIMARY KEY (sha256, key_hash)
            );
            """,
            "CREATE INDEX IF NOT EXISTS idx_file_uri_expires ON file_uri_cache(expires_at);",
            """
            CREATE TABLE IF NOT EXISTS perceptual_cache (
                dhash TEXT NOT NULL,
                ocr_hash TEXT NOT NULL DEFAULT '',
                turn_id TEXT NOT NULL,
                essay_ir_json TEXT NOT NULL,
                updated_at REAL NOT NULL,
                PRIMARY KEY (dhash, ocr_hash)
            );
            """,
            "CREATE INDEX IF NOT EXISTS idx_perceptual_updated ON perceptual_cache(updated_at);",
            """
            CREATE VIRTUAL TABLE IF NOT EXISTS turns_fts USING fts5(
                turn_id UNINDEXED,
                conversation_id UNINDEXED,
                prompt_text,
                ocr_text,
                plain_solution_text,
                tokenize = 'unicode61 remove_diacritics 2'
            );
            """
        ]

        for sql in schemaStatements {
            try execSimple(handle, sql: sql)
        }
    }

    private func applyDatabaseFileProtection() {
        let basePath = databaseURL.path
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            let path = basePath + suffix
            if fm.fileExists(atPath: path) {
                SettingsSecrets.applyFileProtection(to: URL(fileURLWithPath: path))
            }
        }
    }

    // MARK: - Low-Level SQLite Helpers

    private func execSimple(_ handle: OpaquePointer, sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let message = errMsg.map { String(cString: $0) } ?? lastErrorMessage(handle)
            sqlite3_free(errMsg)
            throw LocalStoreError.stepFailed(message)
        }
    }

    private func execPrepared(
        _ handle: OpaquePointer,
        sql: String,
        bind: (OpaquePointer?) -> Void
    ) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw LocalStoreError.prepareFailed(lastErrorMessage(handle))
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw LocalStoreError.stepFailed(lastErrorMessage(handle))
        }
    }

    private func executeInTransaction(_ handle: OpaquePointer, body: () throws -> Void) throws {
        try execSimple(handle, sql: "BEGIN IMMEDIATE;")
        do {
            try body()
            try execSimple(handle, sql: "COMMIT;")
        } catch {
            _ = try? execSimple(handle, sql: "ROLLBACK;")
            throw error
        }
    }

    private func bindText(_ stmt: OpaquePointer?, index: Int32, value: String?) {
        if let value {
            _ = value.withCString { cStr in
                sqlite3_bind_text(stmt, index, cStr, -1, SQLITE_TRANSIENT)
            }
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindOptionalDate(_ stmt: OpaquePointer?, index: Int32, value: Date?) {
        if let value {
            sqlite3_bind_double(stmt, index, value.timeIntervalSince1970)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func columnText(_ stmt: OpaquePointer?, index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, index) else {
            return nil
        }
        return String(cString: ptr)
    }

    private func columnOptionalDate(_ stmt: OpaquePointer?, index: Int32) -> Date? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return Date(timeIntervalSince1970: sqlite3_column_double(stmt, index))
    }

    private func decodeOutboxRow(_ stmt: OpaquePointer?) -> OutboxRecord? {
        guard let key = columnText(stmt, index: 0),
              let turnStr = columnText(stmt, index: 1), let turnID = UUID(uuidString: turnStr),
              let convStr = columnText(stmt, index: 2), let convID = UUID(uuidString: convStr),
              let statusRaw = columnText(stmt, index: 3) else {
            return nil
        }
        return OutboxRecord(
            idempotencyKey: key,
            turnID: turnID,
            conversationID: convID,
            status: OutboxStatus(rawValue: statusRaw) ?? .pending,
            originKeyHash: columnText(stmt, index: 4),
            payloadManifestJSON: columnText(stmt, index: 5) ?? "{}",
            uploadSessionURL: columnText(stmt, index: 6),
            uploadedBytes: sqlite3_column_int64(stmt, 7),
            fileURI: columnText(stmt, index: 8),
            fileURIExpiresAt: columnOptionalDate(stmt, index: 9),
            interactionID: columnText(stmt, index: 10),
            lastEventID: columnText(stmt, index: 11),
            partialWireText: columnText(stmt, index: 12) ?? "",
            lastCompleteLineID: columnText(stmt, index: 13),
            transportMode: columnText(stmt, index: 14) ?? "interactions",
            attemptCount: Int(sqlite3_column_int(stmt, 15)),
            nextRetryAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 16)),
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 17))
        )
    }

    private func decodePerceptualRow(_ stmt: OpaquePointer?) -> PerceptualCacheRecord? {
        guard let dHash = columnText(stmt, index: 0),
              let ocrHash = columnText(stmt, index: 1),
              let turnStr = columnText(stmt, index: 2), let turnID = UUID(uuidString: turnStr),
              let json = columnText(stmt, index: 3) else {
            return nil
        }
        return PerceptualCacheRecord(
            dHash: dHash,
            ocrHash: ocrHash,
            turnID: turnID,
            essayIRJSON: json,
            updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
        )
    }

    private func lastErrorMessage(_ handle: OpaquePointer) -> String {
        String(cString: sqlite3_errmsg(handle))
    }
}

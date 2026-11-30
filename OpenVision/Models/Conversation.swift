// OpenVision - Conversation.swift
// Conversation and message data models with v2.1 ReadingRecord and v3.0 external photo storage.

import Foundation

/// A conversation with the AI assistant
struct Conversation: Identifiable, Codable, Equatable {
    let id: UUID
    var title: String
    var messages: [Message]
    let createdAt: Date
    var lastActivityAt: Date

    init(
        id: UUID = UUID(),
        title: String = "Hội thoại mới",
        messages: [Message] = [],
        createdAt: Date = Date(),
        lastActivityAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.messages = messages
        self.createdAt = createdAt
        self.lastActivityAt = lastActivityAt
    }

    var hasPhotos: Bool {
        messages.contains { $0.hasPhoto }
    }

    mutating func generateTitle() {
        if let firstUserMessage = messages.first(where: { $0.role == .user }) {
            let content = firstUserMessage.content
            let words = content.split(separator: " ").prefix(6)
            title = words.joined(separator: " ")
            if content.split(separator: " ").count > 6 {
                title += "..."
            }
        }
    }

    mutating func addMessage(_ message: Message) {
        messages.append(message)
        lastActivityAt = Date()

        if (title == "New Conversation" || title == "Hội thoại mới") && message.role == .user {
            generateTitle()
        }
    }
}

/// A single message in a conversation.
/// v3.0 stores history photos as standalone files under `Documents/HistoryPhotos/<photoFilename>`
/// so `conversations.json` stays tiny (<200 KB even after 100 turns) and never blocks the main thread.
/// `photoData` stays Optional for backward compatibility with legacy JSON files.
struct Message: Identifiable, Codable, Equatable {
    let id: UUID
    let role: Role
    let content: String
    let timestamp: Date
    var photoData: Data?
    var photoFilename: String?
    var toolName: String?
    var toolResult: String?
    var reading: ReadingRecord?

    enum Role: String, Codable {
        case user
        case assistant
        case system
        case tool
    }

    init(
        id: UUID = UUID(),
        role: Role,
        content: String,
        timestamp: Date = Date(),
        photoData: Data? = nil,
        photoFilename: String? = nil,
        toolName: String? = nil,
        toolResult: String? = nil,
        reading: ReadingRecord? = nil
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.timestamp = timestamp
        self.photoData = photoData
        self.photoFilename = photoFilename
        self.toolName = toolName
        self.toolResult = toolResult
        self.reading = reading
    }

    var hasPhoto: Bool {
        photoFilename != nil || photoData != nil
    }

    var isToolCall: Bool {
        toolName != nil
    }

    // MARK: - Factory Methods

    static func user(_ content: String, photoData: Data? = nil, photoFilename: String? = nil) -> Message {
        Message(role: .user, content: content, photoData: photoData, photoFilename: photoFilename)
    }

    static func assistant(_ content: String, reading: ReadingRecord? = nil) -> Message {
        Message(role: .assistant, content: content, reading: reading)
    }

    static func system(_ content: String) -> Message {
        Message(role: .system, content: content)
    }

    static func tool(name: String, result: String) -> Message {
        Message(role: .tool, content: result, toolName: name, toolResult: result)
    }
}

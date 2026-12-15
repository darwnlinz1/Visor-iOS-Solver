// OpenVision - ConversationListView.swift
// Vietnamese History tab (v4.0 — fixes §3 audit findings):
// - Live `conversationManager` observation in `ConversationDetailView` (no stale `let conversation` copy).
// - Resuming a conversation preserves problem photos via async `loadPhotoData(for:)` and skips `.system`/`.tool`.
// - `MessageBubble` uses off-main `AsyncTurnPhotoView` and never observes `ReadingEngine.shared` per row.
// - `ConversationRow` formats structured reading previews cleanly (never exposes raw `TYPE: ESSAY` tags).

import SwiftUI

struct ConversationListView: View {
    @EnvironmentObject var settingsManager: SettingsManager
    @ObservedObject private var conversationManager = ConversationManager.shared
    @Binding var selectedTab: MainTabView.Tab

    @State private var searchText: String = ""

    init(selectedTab: Binding<MainTabView.Tab> = .constant(.history)) {
        _selectedTab = selectedTab
    }

    var body: some View {
        NavigationStack {
            Group {
                if conversationManager.conversations.isEmpty {
                    emptyState
                } else {
                    conversationList
                }
            }
            .navigationTitle("Lịch sử")
            .searchable(text: $searchText, prompt: "Tìm trong lịch sử")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        conversationManager.startNewConversation()
                        GeminiLiveService.shared.clearConversationHistory()
                        selectedTab = .live
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Bắt đầu hội thoại mới")
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.system(size: 56))
                .foregroundColor(.secondary)
            Text("Chưa có hội thoại nào")
                .font(.headline)
            Text("Bấm nút chụp trên kính hoặc hỏi trong mục Trực tiếp để lưu lại lời giải tại đây.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
    }

    private var conversationList: some View {
        List {
            ForEach(filteredConversations) { conversation in
                NavigationLink {
                    ConversationDetailView(
                        conversationID: conversation.id,
                        fallbackConversation: conversation,
                        selectedTab: $selectedTab
                    )
                } label: {
                    ConversationRow(conversation: conversation)
                }
                .openVisionSettingsRow()
            }
            .onDelete(perform: deleteConversations)
        }
        .listStyle(.plain)
        .openVisionSettingsCanvas()
    }

    private var filteredConversations: [Conversation] {
        conversationManager.search(searchText)
    }

    private func deleteConversations(at offsets: IndexSet) {
        let targets = offsets.map { filteredConversations[$0] }
        for conversation in targets {
            conversationManager.deleteConversation(conversation)
        }
    }
}

struct ConversationRow: View {
    let conversation: Conversation

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(conversation.title)
                    .font(.headline)
                    .foregroundColor(Theme.textPrimary)
                    .lineLimit(1)
                Spacer()
                Text(conversation.lastActivityAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundColor(Theme.textSecondary)
            }
            if let preview = previewText {
                FormattedMathText(raw: preview)
                    .equatable()
                    .font(.subheadline)
                    .foregroundColor(Theme.textSecondary)
                    .lineLimit(2)
            }
            HStack(spacing: 10) {
                Label("\(conversation.messages.count)", systemImage: "bubble.left")
                    .font(.caption)
                    .foregroundColor(Theme.textSecondary)
                if conversation.hasPhotos {
                    Label("Có ảnh", systemImage: "photo")
                        .font(.caption)
                        .foregroundColor(Theme.accentBright)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var previewText: String? {
        guard let last = conversation.messages.last(where: { $0.role == .assistant || $0.role == .user }) else {
            return nil
        }
        if let segments = last.reading?.segments, !segments.isEmpty {
            return segments.prefix(2).map(\.displayText).joined(separator: " · ")
        }
        let trimmed = last.content.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.uppercased().hasPrefix("TYPE:") || EssayWireV3Parser.isEssayWireV3(trimmed) {
            let plan = EssayWireV3Parser.parseToReadingPlan(trimmed)
            let cleaned = plan.segments.prefix(2).map(\.displayText).joined(separator: " · ")
            return cleaned.isEmpty ? trimmed : cleaned
        }
        return trimmed.isEmpty ? nil : trimmed
    }
}

struct ConversationDetailView: View {
    let conversationID: UUID
    let fallbackConversation: Conversation
    @Binding var selectedTab: MainTabView.Tab

    @ObservedObject private var conversationManager = ConversationManager.shared
    @State private var isResuming = false
    @State private var resumed = false

    init(
        conversationID: UUID,
        fallbackConversation: Conversation,
        selectedTab: Binding<MainTabView.Tab>
    ) {
        self.conversationID = conversationID
        self.fallbackConversation = fallbackConversation
        _selectedTab = selectedTab
    }

    init(conversation: Conversation, selectedTab: Binding<MainTabView.Tab>) {
        self.init(conversationID: conversation.id, fallbackConversation: conversation, selectedTab: selectedTab)
    }

    private var liveConversation: Conversation {
        conversationManager.conversations.first(where: { $0.id == conversationID }) ?? fallbackConversation
    }

    var body: some View {
        let conversation = liveConversation
        ScrollView {
            LazyVStack(spacing: 12) {
                ForEach(conversation.messages.filter { $0.role == .user || $0.role == .assistant }) { message in
                    MessageBubble(message: message)
                }
            }
            .padding()
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle(conversation.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    resumeConversation(conversation)
                } label: {
                    if isResuming {
                        ProgressView()
                    } else {
                        Label(
                            resumed ? "Đã mở lại" : "Tiếp tục",
                            systemImage: resumed ? "checkmark.circle" : "arrow.right.circle"
                        )
                    }
                }
                .disabled(resumed || isResuming)
            }
        }
    }

    /// Resumes conversation into Live while skipping `.system`/`.tool` messages and preserving photos!
    private func resumeConversation(_ conversation: Conversation) {
        isResuming = true
        Task { @MainActor in
            let eligible = conversation.messages.filter { $0.role == .user || $0.role == .assistant }
            var seeded: [(isUser: Bool, text: String, reading: ReadingRecord?, photoData: Data?)] = []
            seeded.reserveCapacity(eligible.count)

            for msg in eligible {
                let photo: Data?
                if msg.role == .user && msg.hasPhoto {
                    photo = await ConversationManager.shared.loadPhotoData(for: msg)
                } else {
                    photo = nil
                }
                seeded.append((
                    isUser: msg.role == .user,
                    text: msg.content,
                    reading: msg.reading,
                    photoData: photo
                ))
            }

            ConversationManager.shared.resumeConversation(conversation)
            GeminiLiveService.shared.seedHistory(from: seeded)
            isResuming = false
            resumed = true
            selectedTab = .live
        }
    }
}

/// History message bubble — never observes `ReadingEngine.shared` per row and loads photos off-main.
struct MessageBubble: View {
    let message: Message

    var body: some View {
        if message.role == .assistant, let reading = message.reading, !reading.segments.isEmpty {
            SegmentCardView(
                record: reading,
                cardID: "hist-\(message.id.uuidString)-",
                onSelectSegment: { idx in
                    ReadingEngine.shared.replay(record: reading, startingAt: idx)
                },
                onReplay: { ReadingEngine.shared.replay(record: reading) }
            )
        } else {
            HStack {
                if message.role == .user { Spacer(minLength: 40) }
                VStack(alignment: message.role == .user ? .trailing : .leading, spacing: 6) {
                    if message.hasPhoto {
                        AsyncTurnPhotoView(message: message, inlineData: nil, width: 220, height: 160)
                    }
                    FormattedMathText(raw: message.content)
                        .equatable()
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(message.role == .user ? AnyShapeStyle(Theme.userBubbleGradient) : AnyShapeStyle(Theme.bgCard))
                        .foregroundColor(Theme.textPrimary)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

                    HStack(spacing: 10) {
                        Text(message.timestamp.formatted(date: .omitted, time: .shortened))
                            .font(.caption2)
                            .foregroundColor(Theme.textSecondary)
                        if message.role == .assistant {
                            Button {
                                Task { @MainActor in
                                    _ = await AudioSessionManager.shared.verifyLivePlaybackRoute(
                                        preferGlasses: SettingsManager.shared.settings.preferGlassesMic,
                                        isMicActive: VoiceCommandService.shared.isListening
                                    )
                                    TTSService.shared.speak(message.content)
                                }
                            } label: {
                                Label("Đọc lại", systemImage: "speaker.wave.2.fill")
                                    .font(.caption2.weight(.semibold))
                            }
                            .foregroundColor(Theme.accent)
                        }
                    }
                }
                if message.role == .assistant { Spacer(minLength: 40) }
            }
        }
    }
}

#Preview {
    ConversationListView()
        .environmentObject(SettingsManager.shared)
        .preferredColorScheme(.dark)
}

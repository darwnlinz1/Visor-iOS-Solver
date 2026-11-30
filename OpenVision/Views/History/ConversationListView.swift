// OpenVision - ConversationListView.swift
// Vietnamese History tab (PLAN.md §4.5, T5.5, T6.3):
// External photo loading, native `SegmentCardView` math rendering (no KaTeX), offline "Đọc lại",
// and v2.1 "Tiếp tục hội thoại" (`seedHistory`).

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
                    ConversationDetailView(conversation: conversation, selectedTab: $selectedTab)
                } label: {
                    ConversationRow(conversation: conversation)
                }
            }
            .onDelete(perform: deleteConversations)
        }
        .listStyle(.plain)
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
                    .lineLimit(1)
                Spacer()
                Text(conversation.lastActivityAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            if let lastMessage = conversation.messages.last {
                Text(MathPrettyText.format(lastMessage.content))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
            HStack(spacing: 10) {
                Label("\(conversation.messages.count)", systemImage: "bubble.left")
                    .font(.caption)
                    .foregroundColor(.secondary)
                if conversation.hasPhotos {
                    Label("Có ảnh", systemImage: "photo")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

struct ConversationDetailView: View {
    let conversation: Conversation
    @Binding var selectedTab: MainTabView.Tab
    @ObservedObject private var readingEngine = ReadingEngine.shared
    @State private var resumed = false

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                ForEach(conversation.messages) { message in
                    MessageBubble(message: message)
                }
            }
            .padding()
        }
        .navigationTitle(conversation.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    ConversationManager.shared.resumeConversation(conversation)
                    GeminiLiveService.shared.seedHistory(
                        from: conversation.messages.map { ($0.role == .user, $0.content, $0.reading) }
                    )
                    resumed = true
                    selectedTab = .live
                } label: {
                    Label(resumed ? "Đã mở lại" : "Tiếp tục", systemImage: resumed ? "checkmark.circle" : "arrow.right.circle")
                }
                .disabled(resumed)
            }
        }
    }
}

struct MessageBubble: View {
    let message: Message
    @ObservedObject private var readingEngine = ReadingEngine.shared

    var body: some View {
        if message.role == .assistant, let reading = message.reading, !reading.segments.isEmpty {
            let isCurrent = readingEngine.plan?.record == reading
            SegmentCardView(
                record: reading,
                cardID: "hist-\(message.id.uuidString)-",
                activeSegmentIndex: isCurrent ? readingEngine.currentSegmentIndex : nil,
                activeSpokenPiece: isCurrent ? readingEngine.currentPieceText : nil,
                activeWordRange: isCurrent ? readingEngine.currentWordRange : nil,
                isReadingActive: isCurrent && readingEngine.state == .reading,
                onSelectSegment: { idx in
                    if isCurrent {
                        readingEngine.jump(to: idx)
                    } else {
                        readingEngine.replay(record: reading, startingAt: idx)
                    }
                },
                onReplay: { readingEngine.replay(record: reading) }
            )
        } else {
            HStack {
                if message.role == .user { Spacer(minLength: 40) }
                VStack(alignment: message.role == .user ? .trailing : .leading, spacing: 6) {
                    if let data = ConversationManager.shared.photoData(for: message), let uiImage = UIImage(data: data) {
                        Image(uiImage: uiImage)
                            .resizable()
                            .scaledToFill()
                            .frame(maxWidth: 220, maxHeight: 160)
                            .cornerRadius(12)
                            .clipped()
                    }
                    Text(MathPrettyText.format(message.content))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(message.role == .user ? AnyShapeStyle(Theme.buttonGradient) : AnyShapeStyle(Color(.systemGray5)))
                        .foregroundColor(message.role == .user ? Color.black.opacity(0.9) : .primary)
                        .cornerRadius(16)

                    HStack(spacing: 10) {
                        Text(message.timestamp.formatted(date: .omitted, time: .shortened))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        if message.role == .assistant {
                            Button {
                                Task { @MainActor in
                                    await AudioSessionManager.shared.ensurePlaybackRouteAsync(
                                        preferGlasses: SettingsManager.shared.settings.preferGlassesMic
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
}

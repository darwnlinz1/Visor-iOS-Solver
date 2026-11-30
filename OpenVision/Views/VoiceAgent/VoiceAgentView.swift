// OpenVision - VoiceAgentView.swift
// Live ("Trực tiếp") screen for OpenVision v3.0:
// - Status chips: Glasses (+ battery/thermal), Audio Output route, Background KeepAlive toggle, Gemini, Photo countdown.
// - Real-time 5-step `LiveActivityCard` (Chụp -> Gửi ảnh -> Phân tích -> Phản hồi -> Đọc kính).
// - Full structured conversation feed (`SegmentCardView` + `MathPrettyText`), `PlaybackBar`, and composer bar.

import SwiftUI

struct VoiceAgentView: View {
    @EnvironmentObject var settingsManager: SettingsManager
    @EnvironmentObject var glassesManager: GlassesManager
    @EnvironmentObject var conversationManager: ConversationManager
    @Environment(\.scenePhase) private var scenePhase

    @Binding var selectedTab: MainTabView.Tab

    @StateObject private var viewModel = VoiceAgentViewModel()
    @StateObject private var voiceCommandService = VoiceCommandService.shared
    @StateObject private var ttsService = TTSService.shared
    @StateObject private var readingEngine = ReadingEngine.shared
    @StateObject private var keepAlive = SessionBackgroundKeepAlive.shared

    @State private var typedPrompt: String = ""
    @State private var zoomedPhoto: IdentifiableImage?
    @FocusState private var isPromptFocused: Bool

    init(selectedTab: Binding<MainTabView.Tab> = .constant(.live)) {
        _selectedTab = selectedTab
    }

    var body: some View {
        ZStack {
            AnimatedBackground()

            VStack(spacing: 0) {
                topStatusStrip
                    .padding(.top, 6)

                if settingsManager.settings.debugOverlay {
                    liveDebugOverlay
                        .padding(.horizontal, 12)
                        .padding(.top, 6)
                }

                if let pending = viewModel.pendingUndeliveredPlan {
                    pendingDeliveryBanner(pending)
                        .padding(.horizontal, 12)
                        .padding(.top, 6)
                }

                if let activity = viewModel.liveActivity {
                    LiveActivityCard(
                        activity: activity,
                        outputLabel: viewModel.currentOutputLabel,
                        turnStartedAt: viewModel.thinkingStartedAt
                    )
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }

                if settingsManager.settings.hideTextSpeakOnly {
                    speakOnlyCenter
                } else {
                    liveFeedArea
                }

                if readingEngine.plan != nil {
                    PlaybackBar(engine: readingEngine, settingsManager: settingsManager)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 6)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                promptComposerBar
                    .padding(.bottom, 8)
            }

            if let status = viewModel.statusMessage {
                VStack {
                    Text(status)
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Color.black.opacity(0.85)).overlay(Capsule().stroke(Theme.accent.opacity(0.6), lineWidth: 1)))
                        .padding(.top, 56)
                    Spacer()
                }
                .transition(.opacity)
            }

            if let error = viewModel.errorMessage {
                errorOverlay(error)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: viewModel.liveActivity != nil)
        .animation(.easeInOut(duration: 0.25), value: readingEngine.plan != nil)
        .sheet(item: $zoomedPhoto) { item in
            ZoomablePhotoSheet(image: item.image)
        }
        .onAppear { viewModel.onAppear() }
        .onDisappear { viewModel.onDisappear() }
        .task { await viewModel.requestSpeechAuthorization() }
        .onChange(of: scenePhase) { _, phase in viewModel.handleScenePhaseChanged(phase) }
        .onChange(of: ttsService.isSpeaking) { _, isSpeaking in viewModel.ttsSpeakingChanged(isSpeaking) }
        .onChange(of: viewModel.agentState) { _, newState in viewModel.agentStateChanged(newState) }
        .onChange(of: voiceCommandService.state) { _, newState in viewModel.voiceStateChanged(newState) }
    }

    // MARK: - Top Status Strip

    private var topStatusStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                StatusChip(
                    icon: "eyeglasses",
                    label: glassesChipLabel,
                    tint: glassesChipColor,
                    isEmphasized: glassesManager.isButtonLinkActive
                ) {
                    selectedTab = .settings
                }

                StatusChip(
                    icon: AudioSessionManager.shared.currentDeliveryTarget.isBluetooth ? "headphones" : "speaker.wave.2.fill",
                    label: viewModel.currentOutputLabel,
                    tint: AudioSessionManager.shared.currentDeliveryTarget.isBluetooth ? Theme.success : Theme.warning,
                    isEmphasized: AudioSessionManager.shared.currentDeliveryTarget.isBluetooth
                ) {
                    selectedTab = .settings
                }

                StatusChip(
                    icon: keepAlive.isRunning ? "lock.open.fill" : "lock.fill",
                    label: keepAlive.isRunning ? "Giữ nền: Bật" : "Giữ nền: Tắt",
                    tint: keepAlive.isRunning ? Theme.accent : Theme.inactive,
                    isEmphasized: keepAlive.isRunning
                ) {
                    viewModel.toggleBackgroundKeepAliveSession()
                }

                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    photoChip(now: ctx.date)
                }

                StatusChip(
                    icon: "sparkles",
                    label: settingsManager.settings.isGeminiConfigured
                        ? "\(GeminiLiveService.parseKeys(settingsManager.settings.geminiAPIKey).count) key"
                        : "Chưa có key",
                    tint: settingsManager.settings.isGeminiConfigured ? Theme.accent : Theme.warning
                ) {
                    selectedTab = .settings
                }

                if glassesManager.isRegistered {
                    Button {
                        viewModel.toggleRecording()
                    } label: {
                        Image(systemName: viewModel.isRecording ? "stop.circle.fill" : "record.circle")
                            .font(.title3)
                            .foregroundColor(viewModel.isRecording ? Theme.danger : Theme.textSecondary)
                            .padding(.horizontal, 4)
                    }
                    .accessibilityLabel(viewModel.isRecording ? "Dừng ghi hình" : "Ghi hình góc nhìn kính")
                }

                Button {
                    HapticFeedback.light()
                    viewModel.startNewConversation()
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(Theme.textSecondary)
                        .padding(6)
                        .background(Circle().fill(Theme.bgElevated))
                }
                .accessibilityLabel("Cuộc hội thoại mới")
            }
            .padding(.horizontal, 12)
        }
    }

    private var glassesChipLabel: String {
        if glassesManager.sdkUnavailableReason != nil { return "SDK kính lỗi" }
        if !glassesManager.isRegistered { return "Chưa đăng ký" }
        if glassesManager.connectedDevice == nil { return "Chờ kính…" }
        if let health = glassesManager.deviceHealth.summaryChipText {
            return "Kính · \(health)"
        }
        return glassesManager.isButtonLinkActive ? "Kính: Sẵn sàng" : glassesManager.buttonLinkStatus
    }

    private var glassesChipColor: Color {
        if glassesManager.sdkUnavailableReason != nil { return Theme.danger }
        if glassesManager.deviceHealth.thermal >= .severe { return Theme.danger }
        if glassesManager.isButtonLinkActive { return Theme.success }
        if glassesManager.connectedDevice != nil { return Theme.warning }
        return Theme.inactive
    }

    @ViewBuilder
    private func photoChip(now: Date) -> some View {
        let contextRemaining = viewModel.activePhotoContext.map { $0.isFresh(at: now) ? $0.remainingSeconds(at: now) : 0 } ?? 0
        let ready = contextRemaining > 0
        StatusChip(
            icon: ready ? "camera.fill" : "camera",
            label: ready ? "Ảnh \(contextRemaining)s" : "Chụp kính",
            tint: ready ? Theme.success : Theme.textSecondary,
            isEmphasized: ready
        ) {
            Task { await viewModel.snapPhotoFromGlasses() }
        }
    }

    // MARK: - Pending Buffered Answer Banner

    private func pendingDeliveryBanner(_ plan: ReadingPlan) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "speaker.slash.fill")
                .foregroundColor(Theme.warning)
            VStack(alignment: .leading, spacing: 2) {
                Text("Đã có đáp án (\(plan.segments.count) mục) — chờ loa kính")
                    .font(.caption.weight(.bold))
                    .foregroundColor(Theme.textPrimary)
                Text("Kết nối lại Bluetooth kính hoặc bấm nút để đọc ngay.")
                    .font(.caption2)
                    .foregroundColor(Theme.textSecondary)
            }
            Spacer()
            Button("Đọc ngay") {
                viewModel.replayFromHistory(plan.record)
            }
            .font(.caption.weight(.bold))
            .foregroundColor(.black.opacity(0.9))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Capsule().fill(Theme.buttonGradient))
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
                .fill(Theme.warning.opacity(0.14))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous).stroke(Theme.warning.opacity(0.55), lineWidth: 1))
        )
    }

    // MARK: - Live Feed / Empty State

    private var currentTurns: [LiveTurn] {
        let messages = conversationManager.currentConversation?.messages ?? []
        return LiveTurnGrouper.turns(
            from: messages,
            pendingUserText: viewModel.userTranscript,
            pendingPhotoData: viewModel.currentTranscriptPhotoData,
            activePlan: viewModel.activePlan,
            isThinking: viewModel.agentState == .thinking,
            photoResolver: { conversationManager.photoData(for: $0) }
        )
    }

    private var liveFeedArea: some View {
        let turns = currentTurns
        return Group {
            if turns.isEmpty && viewModel.currentTranscriptPhotoData == nil {
                emptyOnboardingChecklist
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            if turns.isEmpty, let attached = viewModel.currentTranscriptPhotoData, let img = UIImage(data: attached) {
                                attachedPhotoPreview(img)
                            }

                            ForEach(turns) { turn in
                                turnView(turn)
                                    .id(turn.id)
                            }

                            Color.clear.frame(height: 12).id("feed-bottom")
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                    }
                    .onChange(of: turns.count) { _, _ in
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo("feed-bottom", anchor: .bottom)
                        }
                    }
                    .onChange(of: readingEngine.currentSegmentIndex) { _, idx in
                        if let activePlan = viewModel.activePlan,
                           activePlan.segments.indices.contains(idx) {
                            let segID = activePlan.segments[idx].id
                            withAnimation(.easeOut(duration: 0.25)) {
                                proxy.scrollTo("active-seg-\(segID)", anchor: .center)
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func turnView(_ turn: LiveTurn) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !turn.userText.isEmpty || turn.photoData != nil {
                HStack {
                    Spacer(minLength: 40)
                    VStack(alignment: .trailing, spacing: 6) {
                        if let data = turn.photoData, let img = UIImage(data: data) {
                            Button {
                                zoomedPhoto = IdentifiableImage(image: img)
                            } label: {
                                Image(uiImage: img)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 170, height: 120)
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Theme.accent.opacity(0.45), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                        if !turn.userText.isEmpty {
                            Text(turn.userText)
                                .font(.callout)
                                .foregroundColor(.black.opacity(0.92))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.buttonGradient))
                        }
                    }
                }
            }

            if let record = turn.readingRecord, !record.segments.isEmpty {
                let isCurrentPlan = readingEngine.plan?.record == record
                SegmentCardView(
                    record: record,
                    cardID: isCurrentPlan ? "active-" : "\(turn.id.uuidString)-",
                    activeSegmentIndex: isCurrentPlan ? readingEngine.currentSegmentIndex : nil,
                    activeSpokenPiece: isCurrentPlan ? readingEngine.currentPieceText : nil,
                    activeWordRange: isCurrentPlan ? readingEngine.currentWordRange : nil,
                    isReadingActive: isCurrentPlan && readingEngine.state == .reading,
                    onSelectSegment: { idx in
                        if isCurrentPlan {
                            readingEngine.jump(to: idx)
                        } else {
                            readingEngine.replay(record: record, startingAt: idx)
                        }
                    },
                    onReplay: { viewModel.replayFromHistory(record) }
                )
            } else if let text = turn.assistantText, !text.isEmpty {
                Text(MathPrettyText.format(text))
                    .font(.callout)
                    .foregroundColor(Theme.textPrimary)
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.bgCard))
            } else if turn.isActiveTurn {
                TypingIndicator()
            }
        }
    }

    private func attachedPhotoPreview(_ img: UIImage) -> some View {
        HStack {
            Spacer()
            VStack(alignment: .trailing, spacing: 6) {
                HStack(spacing: 6) {
                    Circle().fill(Theme.success).frame(width: 8, height: 8)
                    Text("ẢNH TỪ KÍNH ĐÃ SẴN SÀNG")
                        .font(.caption2.weight(.bold))
                        .foregroundColor(Theme.accent)
                    Button { viewModel.detachPhoto() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundColor(Theme.textSecondary)
                    }
                }
                Button { zoomedPhoto = IdentifiableImage(image: img) } label: {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 180, height: 130)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Theme.accent, lineWidth: 1.5))
                }
                .buttonStyle(.plain)
                Text("Gõ hoặc nói câu hỏi cho ảnh này…")
                    .font(.caption2)
                    .foregroundColor(Theme.textSecondary)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.bgCard))
        }
    }

    private var emptyOnboardingChecklist: some View {
        ScrollView {
            VStack(spacing: 20) {
                SwirlOrb(mode: orbMode, size: 150)
                    .onTapGesture { viewModel.toggleSession() }
                    .padding(.top, 16)

                VStack(spacing: 6) {
                    Text(viewModel.agentState.displayText)
                        .font(.headline)
                        .foregroundColor(Theme.textPrimary)
                    Text(settingsManager.settings.buttonFirstA2DPMode && settingsManager.settings.usageMode == .study
                         ? "Chế độ Nút kính A2DP siêu ổn định: bấm 1 lần trên kính để chụp & giải, bấm 2 lần để đọc lại."
                         : "Bấm nút chụp trên kính, nói \"\(settingsManager.settings.wakeWord)\" hoặc gõ câu hỏi bên dưới.")
                        .font(.caption)
                        .foregroundColor(Theme.textSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }

                VStack(alignment: .leading, spacing: 10) {
                    checklistRow(
                        ok: settingsManager.settings.isGeminiConfigured,
                        title: "API key Gemini",
                        detail: settingsManager.settings.isGeminiConfigured ? "Đã cấu hình" : "Chưa có key — chạm để dán"
                    )
                    checklistRow(
                        ok: glassesManager.isRegistered && glassesManager.connectedDevice != nil,
                        title: "Kính Ray-Ban Meta",
                        detail: glassesManager.isButtonLinkActive ? "Nút chụp đã sẵn sàng" : glassesManager.buttonLinkStatus
                    )
                    checklistRow(
                        ok: AudioSessionManager.shared.currentDeliveryTarget.isBluetooth,
                        title: "Loa kính Bluetooth",
                        detail: "Đầu ra hiện tại: \(viewModel.currentOutputLabel)"
                    )
                }
                .padding(14)
                .background(
                    RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                        .fill(Theme.bgCard.opacity(0.9))
                        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).stroke(Theme.bgElevatedStroke, lineWidth: 1))
                )
                .padding(.horizontal, 16)
            }
        }
    }

    private func checklistRow(ok: Bool, title: String, detail: String) -> some View {
        Button {
            selectedTab = .settings
        } label: {
            HStack(spacing: 10) {
                Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .foregroundColor(ok ? Theme.success : Theme.warning)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(Theme.textPrimary)
                    Text(detail)
                        .font(.caption)
                        .foregroundColor(Theme.textSecondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundColor(Theme.textSecondary)
            }
        }
        .buttonStyle(.plain)
    }

    private var speakOnlyCenter: some View {
        VStack(spacing: 20) {
            Spacer()
            SwirlOrb(mode: orbMode, size: 220)
                .onTapGesture { viewModel.toggleSession() }
            Text(viewModel.agentState.displayText)
                .font(.title3.weight(.semibold))
                .foregroundColor(Theme.textPrimary)
            Text("Chế độ ẩn chữ, chỉ nghe đang bật")
                .font(.caption)
                .foregroundColor(Theme.textSecondary)
            Spacer()
        }
    }

    private var orbMode: SwirlOrb.Mode {
        switch viewModel.agentState {
        case .listening: return .listening
        case .speaking: return .speaking
        case .thinking, .connecting: return .thinking
        case .idle: return .idle
        }
    }

    // MARK: - Debug Overlay

    private var liveDebugOverlay: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Agent: \(String(describing: viewModel.agentState)) | Voice: \(String(describing: voiceCommandService.state)) | Read: \(String(describing: readingEngine.state))")
            Text("Out: \(viewModel.currentOutputLabel) | KeepAlive: \(keepAlive.isRunning ? "ON" : "OFF") | TTS rebuilds: \(ttsService.synthesizerRebuildCount)")
            Text("BT: \(glassesManager.buttonLinkStatus) | Thermal: \(glassesManager.deviceHealth.thermal.displayLabel) | Bat: \(glassesManager.deviceHealth.batteryPercent.map { "\($0)%" } ?? "?")")
        }
        .font(.caption2.monospaced())
        .foregroundColor(Theme.accentBright)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.75)))
    }

    // MARK: - Prompt Composer Bar

    private var promptComposerBar: some View {
        HStack(spacing: 10) {
            Button {
                viewModel.toggleSession()
            } label: {
                Image(systemName: viewModel.isSessionActive ? "mic.fill" : "mic")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(viewModel.isSessionActive ? .black : Theme.textPrimary)
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(viewModel.isSessionActive ? AnyShapeStyle(Theme.buttonGradient) : AnyShapeStyle(Theme.bgElevated)))
            }
            .accessibilityLabel(viewModel.isSessionActive ? "Tắt phiên mic" : "Bắt đầu nghe giọng nói")

            Button {
                Task { await viewModel.snapPhotoFromGlasses() }
            } label: {
                Image(systemName: viewModel.currentTranscriptPhotoData != nil ? "camera.fill" : "camera")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundColor(viewModel.currentTranscriptPhotoData != nil ? Theme.accent : Theme.textPrimary)
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(Theme.bgElevated))
                    .overlay(Circle().stroke(Theme.accent.opacity(viewModel.currentTranscriptPhotoData != nil ? 0.8 : 0.2), lineWidth: 1))
            }
            .accessibilityLabel("Chụp ảnh bằng kính")

            TextField("Gõ câu hỏi hoặc bấm nút chụp trên kính…", text: $typedPrompt)
                .font(.subheadline)
                .foregroundColor(Theme.textPrimary)
                .focused($isPromptFocused)
                .submitLabel(.send)
                .onSubmit { submitPrompt() }

            if !typedPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button { submitPrompt() } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 28))
                        .foregroundColor(Theme.accent)
                }
                .accessibilityLabel("Gửi câu hỏi")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.composer, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.composer, style: .continuous).stroke(Color.white.opacity(0.12), lineWidth: 1))
                .shadow(color: .black.opacity(0.35), radius: 10, y: 3)
        )
        .padding(.horizontal, 12)
    }

    private func submitPrompt() {
        let text = typedPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        typedPrompt = ""
        isPromptFocused = false
        viewModel.sendTypedCommand(text)
    }

    private func errorOverlay(_ message: String) -> some View {
        VStack {
            Spacer()
            HStack {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(Theme.warning)
                Text(message)
                    .font(.subheadline)
                    .foregroundColor(.white)
                Spacer()
                Button { viewModel.errorMessage = nil } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.white.opacity(0.7))
                }
            }
            .padding()
            .background(
                RoundedRectangle(cornerRadius: 16)
                    .fill(Theme.danger.opacity(0.88))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.2), lineWidth: 1))
            )
            .padding(.horizontal)
            .padding(.bottom, 120)
        }
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

private struct IdentifiableImage: Identifiable {
    let id = UUID()
    let image: UIImage
}

private struct ZoomablePhotoSheet: View {
    let image: UIImage
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .padding()
            }
            .navigationTitle("Ảnh đã chụp")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Đóng") { dismiss() }
                        .foregroundColor(Theme.accent)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

#Preview {
    VoiceAgentView()
        .environmentObject(SettingsManager.shared)
        .environmentObject(GlassesManager.shared)
        .environmentObject(ConversationManager.shared)
        .preferredColorScheme(.dark)
}

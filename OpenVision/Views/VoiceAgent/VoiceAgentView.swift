// OpenVision - VoiceAgentView.swift
// Live ("Trực tiếp") screen for Visor-iOS-Solver v4.0:
// - iOS 26 Liquid Glass chrome (0fps when idle), Connection Health Check strip (3 dots: Kính · Mạng · Loa),
//   low-volume warning banner (§3D), multi-page CaptureBundle controls, and live AudioRouteObserver.
// - Leaf-isolated `WordHighlightStore` + off-main `AsyncTurnPhotoView` so 10-20x/sec TTS word ticks
//   NEVER re-decode images or re-run `MathPrettyText.format`.
// - Real pinch-to-zoom + pan (`MagnificationGesture` + `DragGesture`) on `ZoomablePhotoSheet`.

import SwiftUI

struct VoiceAgentView: View {
    @EnvironmentObject var settingsManager: SettingsManager
    @EnvironmentObject var glassesManager: GlassesManager
    @EnvironmentObject var conversationManager: ConversationManager
    @Environment(\.scenePhase) private var scenePhase

    @Binding var selectedTab: MainTabView.Tab

    @StateObject private var viewModel = VoiceAgentViewModel()
    @ObservedObject private var voiceCommandService = VoiceCommandService.shared
    @ObservedObject private var ttsService = TTSService.shared
    @ObservedObject private var keepAlive = SessionBackgroundKeepAlive.shared
    @ObservedObject private var audioRoute = AudioRouteObserver.shared
    @ObservedObject private var healthCheck = ConnectionHealthCheckService.shared

    @State private var typedPrompt: String = ""
    @State private var zoomedPhoto: IdentifiableImage?
    @State private var showHealthDetails: Bool = false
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

                connectionHealthStrip
                    .padding(.horizontal, 12)
                    .padding(.top, 6)

                if let volPct = viewModel.lowVolumeWarningPercent {
                    lowVolumeBanner(percent: volPct)
                        .padding(.horizontal, 12)
                        .padding(.top, 6)
                }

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

                if !viewModel.pendingCapturePages.isEmpty {
                    multiPageBundleBanner
                        .padding(.horizontal, 12)
                        .padding(.top, 6)
                }

                if let activity = viewModel.liveActivity {
                    LiveActivityCard(
                        activity: activity,
                        outputLabel: audioRoute.outputLabel,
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

                if viewModel.hasActiveReadingPlan {
                    PlaybackBar(engine: ReadingEngine.shared, settingsManager: settingsManager)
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
                        .foregroundColor(Theme.textPrimary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .liquidGlassPill(tint: Theme.accent)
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
        .animation(.easeInOut(duration: 0.25), value: viewModel.hasActiveReadingPlan)
        .animation(.easeInOut(duration: 0.2), value: viewModel.lowVolumeWarningPercent != nil)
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
                    icon: audioRoute.currentDeliveryTarget.isBluetooth ? "headphones" : "speaker.wave.2.fill",
                    label: audioRoute.outputLabel,
                    tint: audioRoute.currentDeliveryTarget.isBluetooth ? Theme.success : Theme.warning,
                    isEmphasized: audioRoute.currentDeliveryTarget.isBluetooth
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

                // Only mount a 1-second TimelineView when a photo countdown is actually active (0fps when idle!).
                if let context = viewModel.activePhotoContext {
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        photoChip(context: context, now: ctx.date)
                    }
                } else {
                    StatusChip(
                        icon: "camera",
                        label: "Chụp kính",
                        tint: Theme.textSecondary,
                        isEmphasized: false
                    ) {
                        Task { await viewModel.snapPhotoFromGlasses() }
                    }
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

    // MARK: - End-to-End Connection Health Check Strip (3 Dots: Kính · Mạng · Loa)

    private var connectionHealthStrip: some View {
        let report = healthCheck.lastReport
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Button {
                    viewModel.runConnectionHealthCheck()
                } label: {
                    HStack(spacing: 8) {
                        if healthCheck.isChecking {
                            ProgressView()
                                .progressViewStyle(CircularProgressViewStyle(tint: Theme.accent))
                                .scaleEffect(0.75)
                        } else {
                            Image(systemName: "waveform.path.ecg")
                                .font(.caption.weight(.bold))
                                .foregroundColor(healthStatusColor(report?.overallStatus))
                        }

                        healthDot(
                            label: "Kính",
                            status: report?.glassesAndAudio.status ?? (glassesManager.connectedDevice != nil ? .green : .yellow)
                        )
                        healthDot(
                            label: "Mạng",
                            status: report?.networkAndAPI.status ?? (viewModel.currentNetworkTier == .offline ? .red : (viewModel.currentNetworkTier >= .poor ? .yellow : .green))
                        )
                        healthDot(
                            label: "Loa",
                            status: report?.speakerAndTTS.status ?? (audioRoute.currentDeliveryTarget.isBluetooth ? .green : .yellow)
                        )

                        Spacer(minLength: 4)

                        Text(healthCheck.isChecking ? "Đang đo…" : "Kiểm tra")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(Theme.accentBright)
                    }
                }
                .buttonStyle(.plain)
                .disabled(healthCheck.isChecking)
                .accessibilityLabel("Kiểm tra toàn bộ kết nối kính, mạng và loa")

                if report != nil {
                    Button {
                        withAnimation(Theme.Motion.gentle) {
                            showHealthDetails.toggle()
                        }
                    } label: {
                        Image(systemName: showHealthDetails ? "chevron.up" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(Theme.textSecondary)
                            .padding(.horizontal, 4)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Xem chi tiết kết quả kiểm tra kết nối")
                }
            }

            if showHealthDetails, let report {
                VStack(alignment: .leading, spacing: 4) {
                    healthDetailLine(title: "Kính & Loa", detail: report.glassesAndAudio.detail, status: report.glassesAndAudio.status)
                    healthDetailLine(title: "Mạng & API", detail: report.networkAndAPI.detail, status: report.networkAndAPI.status)
                    healthDetailLine(title: "Giọng đọc", detail: report.speakerAndTTS.detail, status: report.speakerAndTTS.status)
                }
                .padding(.top, 2)
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .liquidGlassCard(cornerRadius: Theme.Radius.row, style: .surface)
    }

    private func healthDot(label: String, status: HealthIndicatorStatus) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(healthStatusColor(status))
                .frame(width: 7, height: 7)
            Text(label)
                .font(.caption2.weight(.semibold))
                .foregroundColor(Theme.textPrimary)
        }
    }

    private func healthDetailLine(title: String, detail: String, status: HealthIndicatorStatus) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Circle()
                .fill(healthStatusColor(status))
                .frame(width: 6, height: 6)
                .padding(.top, 4)
            Text("\(title): ")
                .font(.caption2.weight(.semibold))
                .foregroundColor(Theme.textPrimary)
            + Text(detail)
                .font(.caption2)
                .foregroundColor(Theme.textSecondary)
        }
    }

    private func healthStatusColor(_ status: HealthIndicatorStatus?) -> Color {
        switch status {
        case .green: return Theme.success
        case .yellow: return Theme.warning
        case .red: return Theme.danger
        case .none: return Theme.accent
        }
    }

    // MARK: - Low-Volume Warning Banner (§3D)

    private func lowVolumeBanner(percent: Int) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "speaker.slash.circle.fill")
                .font(.title3)
                .foregroundColor(Theme.danger)
            VStack(alignment: .leading, spacing: 2) {
                Text("Âm lượng đang rất nhỏ (\(percent)%)")
                    .font(.caption.weight(.bold))
                    .foregroundColor(Theme.textPrimary)
                Text("Hãy vuốt tăng âm lượng trên gọng kính hoặc nút âm lượng iPhone để nghe đáp án.")
                    .font(.caption2)
                    .foregroundColor(Theme.textSecondary)
            }
            Spacer()
            Button {
                viewModel.lowVolumeWarningPercent = nil
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(Theme.textSecondary)
            }
            .buttonStyle(.plain)
        }
        .padding(10)
        .liquidGlassCard(cornerRadius: Theme.Radius.row, style: .tinted(Theme.danger))
    }

    // MARK: - Multi-Page CaptureBundle Banner

    private var multiPageBundleBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.on.doc.fill")
                .foregroundColor(Theme.accentBright)
            VStack(alignment: .leading, spacing: 2) {
                Text("Đã chuẩn bị \(viewModel.pendingCapturePages.count) trang ảnh gốc (0% nén)")
                    .font(.caption.weight(.bold))
                    .foregroundColor(Theme.textPrimary)
                Text("Có thể chụp thêm tới \(CaptureBundle.maxPages) trang hoặc giải ngay.")
                    .font(.caption2)
                    .foregroundColor(Theme.textSecondary)
            }
            Spacer()
            if viewModel.pendingCapturePages.count < CaptureBundle.maxPages {
                Button("+ Trang") {
                    Task { await viewModel.captureNextPage() }
                }
                .font(.caption2.weight(.semibold))
                .foregroundColor(Theme.accentBright)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Capsule().fill(Theme.accentMuted))
            }
            Button("Giải") {
                viewModel.solvePendingCaptureBundle()
            }
            .font(.caption2.weight(.bold))
            .foregroundColor(Theme.ctaForeground)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(Theme.buttonGradient))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .liquidGlassCard(cornerRadius: Theme.Radius.row, style: .tinted(Theme.accent))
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
    private func photoChip(context: CapturedPhotoContext, now: Date) -> some View {
        let contextRemaining = context.isFresh(at: now) ? context.remainingSeconds(at: now) : 0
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
                Text("Tự phát ngay khi kính nối lại, hoặc bấm để đọc ngay.")
                    .font(.caption2)
                    .foregroundColor(Theme.textSecondary)
            }
            Spacer()
            Button("Đọc ngay") {
                viewModel.replayFromHistory(plan.record)
            }
            .font(.caption.weight(.bold))
            .foregroundColor(Theme.ctaForeground)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Capsule().fill(Theme.buttonGradient))
        }
        .padding(10)
        .liquidGlassCard(cornerRadius: Theme.Radius.row, style: .tinted(Theme.warning))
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
            photoResolver: nil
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
                            if turns.isEmpty, let attached = viewModel.currentTranscriptPhotoData {
                                attachedPhotoPreview(data: attached)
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
                    .onChange(of: viewModel.activeReadingSegmentIndex) { _, idx in
                        if let idx, let activePlan = viewModel.activePlan,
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
            if !turn.userText.isEmpty || turn.photoMessage != nil || turn.photoData != nil {
                HStack {
                    Spacer(minLength: 40)
                    VStack(alignment: .trailing, spacing: 6) {
                        if turn.photoMessage != nil || turn.photoData != nil {
                            AsyncTurnPhotoView(
                                message: turn.photoMessage,
                                inlineData: turn.photoData,
                                width: 170,
                                height: 120
                            ) { img in
                                zoomedPhoto = IdentifiableImage(image: img)
                            }
                        }
                        if !turn.userText.isEmpty {
                            Text(turn.userText)
                                .font(.callout)
                                .foregroundColor(Theme.textPrimary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.userBubbleGradient))
                                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.specularTop.opacity(0.4), lineWidth: 0.75))
                        }
                    }
                }
            }

            if let record = turn.readingRecord, !record.segments.isEmpty {
                let isCurrentPlan = (turn.isActiveTurn && viewModel.hasActiveReadingPlan)
                    || (viewModel.activePlan?.record == record && viewModel.hasActiveReadingPlan)
                SegmentCardView(
                    record: record,
                    cardID: isCurrentPlan ? "active-" : "\(turn.id.uuidString)-",
                    activeSegmentIndex: isCurrentPlan ? viewModel.activeReadingSegmentIndex : nil,
                    wordHighlightStore: isCurrentPlan ? viewModel.wordHighlightStore : nil,
                    isReadingActive: isCurrentPlan && viewModel.isReadingActivelySpeaking,
                    onSelectSegment: { idx in
                        if isCurrentPlan {
                            ReadingEngine.shared.jump(to: idx)
                        } else {
                            ReadingEngine.shared.replay(record: record, startingAt: idx)
                        }
                    },
                    onReplay: { viewModel.replayFromHistory(record) }
                )
            } else if let text = turn.assistantText, !text.isEmpty {
                FormattedMathText(raw: text)
                    .equatable()
                    .font(.callout)
                    .foregroundColor(Theme.textPrimary)
                    .padding(12)
                    .liquidGlassCard(cornerRadius: 14, style: .surface)
            } else if turn.isActiveTurn {
                TypingIndicator()
            }
        }
    }

    private func attachedPhotoPreview(data: Data) -> some View {
        HStack {
            Spacer()
            VStack(alignment: .trailing, spacing: 6) {
                HStack(spacing: 6) {
                    Circle().fill(Theme.success).frame(width: 8, height: 8)
                    Text("ẢNH GỐC TỪ KÍNH ĐÃ SẴN SÀNG")
                        .font(.caption2.weight(.bold))
                        .foregroundColor(Theme.accent)
                    Button { viewModel.detachPhoto() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundColor(Theme.textSecondary)
                    }
                }
                AsyncTurnPhotoView(message: nil, inlineData: data, width: 180, height: 130) { img in
                    zoomedPhoto = IdentifiableImage(image: img)
                }
                Text("Gõ, nói câu hỏi hoặc nhấn + Trang để ghép nhiều trang…")
                    .font(.caption2)
                    .foregroundColor(Theme.textSecondary)
            }
            .padding(10)
            .liquidGlassCard(cornerRadius: 16, style: .surface)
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
                         ? "Nhấn 1 lần kính: chụp & giải · Nhấn 2 lần: đọc lại · Nhấn giữ khi rảnh: kiểm tra kết nối."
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
                        detail: settingsManager.settings.isGeminiConfigured ? "Đã cấu hình (\(GeminiLiveService.modelName))" : "Chưa có key — chạm để dán"
                    )
                    checklistRow(
                        ok: glassesManager.isRegistered && glassesManager.connectedDevice != nil,
                        title: "Kính Ray-Ban Meta",
                        detail: glassesManager.isButtonLinkActive ? "Nút chụp đã sẵn sàng" : glassesManager.buttonLinkStatus
                    )
                    checklistRow(
                        ok: audioRoute.currentDeliveryTarget.isBluetooth,
                        title: "Loa kính Bluetooth",
                        detail: "Đầu ra hiện tại: \(audioRoute.outputLabel)"
                    )
                }
                .padding(14)
                .liquidGlassCard(cornerRadius: Theme.Radius.card, style: .surface)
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
            Text("Agent: \(String(describing: viewModel.agentState)) | Voice: \(String(describing: voiceCommandService.state)) | Epoch: #\(viewModel.turnEpoch.value)")
            Text("Out: \(audioRoute.outputLabel) | Net: \(viewModel.currentNetworkTier.shortCode) | KeepAlive: \(keepAlive.isRunning ? "ON(\(keepAlive.activeLeases.count))" : "OFF") | Rebuilds: \(ttsService.synthesizerRebuildCount)")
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
        let isGlowActive = viewModel.agentState == .listening || viewModel.agentState == .thinking || voiceCommandService.isPTTActive
        return HStack(spacing: 10) {
            Button {
                viewModel.toggleSession()
            } label: {
                Image(systemName: viewModel.isSessionActive ? "mic.fill" : "mic")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(viewModel.isSessionActive ? Theme.ctaForeground : Theme.textPrimary)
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
        .liquidGlassCard(cornerRadius: Theme.Radius.composer, style: .chrome, interactive: true)
        .appleIntelligenceGlow(isActive: isGlowActive, cornerRadius: Theme.Radius.composer)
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
                    .fill(Theme.danger.opacity(0.90))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.22), lineWidth: 1))
            )
            .padding(.horizontal)
            .padding(.bottom, 120)
        }
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

// MARK: - Off-Main Async Photo Thumbnail (Zero MainActor Disk Reads, Zero Word-Tick Re-Decodes)

struct AsyncTurnPhotoView: View {
    let message: Message?
    let inlineData: Data?
    var width: CGFloat = 170
    var height: CGFloat = 120
    var onTap: ((UIImage) -> Void)? = nil

    @State private var loadedImage: UIImage?

    private var taskKey: String {
        if let msg = message {
            return "\(msg.id.uuidString)-\(msg.photoFilename ?? "inline")-\(msg.photoData?.count ?? 0)"
        }
        return "inline-\(inlineData?.count ?? 0)-\(inlineData.map { PhotoPayload.fingerprint($0) } ?? 0)"
    }

    var body: some View {
        Group {
            if let img = loadedImage {
                if let onTap {
                    Button {
                        onTap(img)
                    } label: {
                        photoImage(img)
                    }
                    .buttonStyle(.plain)
                } else {
                    photoImage(img)
                }
            } else {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Theme.bgElevated)
                    .frame(width: width, height: height)
                    .overlay(ProgressView().tint(Theme.accent))
            }
        }
        .task(id: taskKey) {
            let rawData: Data?
            if let msg = message {
                rawData = await ConversationManager.shared.loadPhotoData(for: msg)
            } else {
                rawData = inlineData
            }
            guard let rawData, !Task.isCancelled else { return }
            let decoded: UIImage? = await Task.detached(priority: .userInitiated) {
                UIImage(data: rawData)
            }.value
            guard !Task.isCancelled else { return }
            loadedImage = decoded
        }
    }

    private func photoImage(_ img: UIImage) -> some View {
        Image(uiImage: img)
            .resizable()
            .scaledToFill()
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Theme.accent.opacity(0.45), lineWidth: 1))
    }
}

private struct IdentifiableImage: Identifiable {
    let id = UUID()
    let image: UIImage
}

/// Real pinch-to-zoom (1×–5×) + pan + double-tap reset photo inspector so students can check tiny math subscripts (§3).
private struct ZoomablePhotoSheet: View {
    let image: UIImage
    @Environment(\.dismiss) private var dismiss

    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                ZStack {
                    Color.black.ignoresSafeArea()

                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .scaleEffect(scale)
                        .offset(offset)
                        .gesture(
                            MagnificationGesture()
                                .onChanged { value in
                                    let proposed = lastScale * value
                                    scale = min(max(proposed, 1.0), 5.0)
                                }
                                .onEnded { _ in
                                    if scale <= 1.02 {
                                        resetZoom()
                                    } else {
                                        lastScale = scale
                                        clampOffset(in: geo.size)
                                    }
                                }
                        )
                        .simultaneousGesture(
                            DragGesture()
                                .onChanged { value in
                                    guard scale > 1.02 else { return }
                                    offset = CGSize(
                                        width: lastOffset.width + value.translation.width,
                                        height: lastOffset.height + value.translation.height
                                    )
                                }
                                .onEnded { _ in
                                    if scale <= 1.02 {
                                        resetZoom()
                                    } else {
                                        clampOffset(in: geo.size)
                                        lastOffset = offset
                                    }
                                }
                        )
                        .onTapGesture(count: 2) {
                            withAnimation(Theme.Motion.snappy) {
                                if scale > 1.05 {
                                    resetZoom()
                                } else {
                                    scale = 2.5
                                    lastScale = 2.5
                                }
                            }
                        }
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
            .navigationTitle("Ảnh đã chụp (\(Int((scale * 100).rounded()))%)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Đóng") { dismiss() }
                        .foregroundColor(Theme.accent)
                }
                if scale > 1.05 {
                    ToolbarItem(placement: .primaryAction) {
                        Button("100%") {
                            withAnimation(Theme.Motion.snappy) { resetZoom() }
                        }
                        .foregroundColor(Theme.accent)
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func resetZoom() {
        scale = 1.0
        lastScale = 1.0
        offset = .zero
        lastOffset = .zero
    }

    private func clampOffset(in size: CGSize) {
        let maxX = max(0, (size.width * (scale - 1)) / 2)
        let maxY = max(0, (size.height * (scale - 1)) / 2)
        offset = CGSize(
            width: min(max(offset.width, -maxX), maxX),
            height: min(max(offset.height, -maxY), maxY)
        )
    }
}

#Preview {
    VoiceAgentView()
        .environmentObject(SettingsManager.shared)
        .environmentObject(GlassesManager.shared)
        .environmentObject(ConversationManager.shared)
        .preferredColorScheme(.dark)
}

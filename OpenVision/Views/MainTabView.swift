// OpenVision - MainTabView.swift
// Main tab navigation shell with iOS 26 Liquid Glass floating dock (Trực tiếp | Lịch sử | Cài đặt).
// Isolates live-session badge observation in a tiny leaf view so parent tab hierarchy never redraws on TTS ticks.

import SwiftUI

struct MainTabView: View {
    @EnvironmentObject var settingsManager: SettingsManager
    @EnvironmentObject var glassesManager: GlassesManager
    @EnvironmentObject var conversationManager: ConversationManager

    @State private var selectedTab: Tab = .live

    enum Tab: String, CaseIterable {
        case live = "Trực tiếp"
        case history = "Lịch sử"
        case settings = "Cài đặt"

        var icon: String {
            switch self {
            case .live: return "waveform.circle.fill"
            case .history: return "clock.fill"
            case .settings: return "gearshape.fill"
            }
        }
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            VoiceAgentView(selectedTab: $selectedTab)
                .toolbar(.hidden, for: .tabBar)
                .tag(Tab.live)

            ConversationListView(selectedTab: $selectedTab)
                .toolbar(.hidden, for: .tabBar)
                .tag(Tab.history)

            SettingsView()
                .toolbar(.hidden, for: .tabBar)
                .tag(Tab.settings)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            FloatingDockBridge(selectedTab: $selectedTab)
        }
        .tint(Theme.accent)
        .background(Theme.bg.ignoresSafeArea())
    }
}

/// Tiny leaf view observing only low-frequency voice/TTS active flags (never `ReadingEngine.currentWordRange`).
private struct FloatingDockBridge: View {
    @Binding var selectedTab: MainTabView.Tab
    @ObservedObject private var voiceCommandService = VoiceCommandService.shared
    @ObservedObject private var ttsService = TTSService.shared

    var body: some View {
        LiquidGlassFloatingTabBar(
            selectedTab: $selectedTab,
            isLiveActive: voiceCommandService.isListening || ttsService.isSpeaking
        )
    }
}

#Preview {
    MainTabView()
        .environmentObject(SettingsManager.shared)
        .environmentObject(GlassesManager.shared)
        .environmentObject(ConversationManager.shared)
        .preferredColorScheme(.dark)
}

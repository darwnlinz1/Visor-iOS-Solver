// OpenVision - MainTabView.swift
// Main tab navigation (Vietnamese labels per PLAN.md §4.5 / N16): Trực tiếp | Lịch sử | Cài đặt.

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
                .tabItem { Label(Tab.live.rawValue, systemImage: Tab.live.icon) }
                .tag(Tab.live)

            ConversationListView(selectedTab: $selectedTab)
                .tabItem { Label(Tab.history.rawValue, systemImage: Tab.history.icon) }
                .tag(Tab.history)

            SettingsView()
                .tabItem { Label(Tab.settings.rawValue, systemImage: Tab.settings.icon) }
                .tag(Tab.settings)
        }
        .tint(Theme.accent)
        .onAppear {
            let appearance = UITabBarAppearance()
            appearance.configureWithOpaqueBackground()
            appearance.backgroundColor = UIColor(white: 0.05, alpha: 0.95)
            appearance.stackedLayoutAppearance.normal.iconColor = .gray
            appearance.stackedLayoutAppearance.normal.titleTextAttributes = [.foregroundColor: UIColor.gray]
            let accent = UIColor(Theme.accent)
            appearance.stackedLayoutAppearance.selected.iconColor = accent
            appearance.stackedLayoutAppearance.selected.titleTextAttributes = [.foregroundColor: accent]
            UITabBar.appearance().standardAppearance = appearance
            UITabBar.appearance().scrollEdgeAppearance = appearance
        }
    }
}

#Preview {
    MainTabView()
        .environmentObject(SettingsManager.shared)
        .environmentObject(GlassesManager.shared)
        .environmentObject(ConversationManager.shared)
        .preferredColorScheme(.dark)
}

// OpenVision - OpenVisionApp.swift
// App entry point with MWDAT configuration diagnostics, redacted callback handling,
// and background history flushing.

import SwiftUI
import MWDATCore

@main
struct OpenVisionApp: App {
    // MARK: - State Objects

    @StateObject private var settingsManager = SettingsManager.shared
    @StateObject private var glassesManager = GlassesManager.shared
    @StateObject private var conversationManager = ConversationManager.shared

    @Environment(\.scenePhase) private var scenePhase

    // MARK: - App Storage

    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false

    // MARK: - Initialization

    init() {
        let report = MWDATConfigurationValidator.inspect(infoDictionary: Bundle.main.infoDictionary)
        AppLog.info(.app, "MWDAT config: \(report.logSummary)")

        if WearablesBootstrap.simulatesConfigureFailure {
            WearablesBootstrap.configureFailed("mô phỏng lỗi (OPENVISION_SIMULATE_DAT_CONFIG_FAILURE=1)")
            AppLog.warning(.app, "Debug: Wearables.configure() skipped (OPENVISION_SIMULATE_DAT_CONFIG_FAILURE=1)")
        } else {
            do {
                try Wearables.configure()
                WearablesBootstrap.configureSucceeded()
                AppLog.info(.app, "Wearables SDK 1.1.0 configured")
            } catch {
                WearablesBootstrap.configureFailed(error.localizedDescription)
                AppLog.error(.app, "Failed to configure Wearables SDK: \(String(describing: error)) | \(report.logSummary)")
            }
        }
        AppLog.info(.app, "OpenVision initialized")
    }

    // MARK: - Body

    var body: some Scene {
        WindowGroup {
            Group {
                if hasCompletedOnboarding {
                    MainTabView()
                        .environmentObject(settingsManager)
                        .environmentObject(glassesManager)
                        .environmentObject(conversationManager)
                } else {
                    OnboardingView(hasCompletedOnboarding: $hasCompletedOnboarding)
                }
            }
            .preferredColorScheme(.dark)
            .onOpenURL { url in
                handleURL(url)
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background {
                    settingsManager.saveNow()
                    Task { await conversationManager.flushPendingSaves() }
                }
            }
        }
    }

    // MARK: - URL Handling (Redacted — never logs tokens or raw query values)

    private func handleURL(_ url: URL) {
        let summary = MWDATConfigurationValidator.redactedURLSummary(url)
        AppLog.info(.app, "Received callback URL (\(summary))")
        guard WearablesBootstrap.isConfigured else {
            AppLog.warning(.app, "Ignoring callback URL: \(GlassesManager.sdkUnavailableMessage)")
            return
        }
        let report = MWDATConfigurationValidator.inspect(infoDictionary: Bundle.main.infoDictionary)
        guard MWDATConfigurationValidator.shouldForwardToWearablesSDK(url, registeredSchemes: report.registeredURLSchemes) else {
            AppLog.debug(.app, "Callback URL not targeted at Wearables SDK (\(summary))")
            return
        }

        Task {
            do {
                _ = try await Wearables.shared.handleUrl(url)
                AppLog.info(.app, "Meta AI callback URL handled successfully")
            } catch {
                AppLog.error(.app, "Error handling Meta AI callback URL: \(error.localizedDescription)")
            }
        }
    }
}

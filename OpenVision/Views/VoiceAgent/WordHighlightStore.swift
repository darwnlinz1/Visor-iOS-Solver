// OpenVision - WordHighlightStore.swift
// Leaf-level observable stores isolating high-frequency TTS word ticks (10-20x/sec) and live
// AVAudioSession route updates from heavy SwiftUI views (image decoding, MathPrettyText formatting).

import AVFoundation
import Combine
import Foundation

/// High-frequency spoken-word highlight state observed ONLY by the tiny spoken-line leaf view.
/// Keeping 10-20x/sec `currentWordRange` mutations out of `VoiceAgentView` eliminates main-thread
/// `UIImage(data:)` re-decodes and `MathPrettyText.format(...)` churn on every spoken word.
@MainActor
final class WordHighlightStore: ObservableObject {
    static let shared = WordHighlightStore()

    @Published var currentWordRange: NSRange?
    @Published var activeSegmentID: UUID?
    @Published var activeSegmentIndex: Int?
    @Published var currentPieceText: String = ""

    private var cancellables = Set<AnyCancellable>()
    private var isBound = false

    init() {}

    /// Binds to `ReadingEngine` word-range and piece-text publishers once.
    func bind(to engine: ReadingEngine? = nil) {
        let engine = engine ?? .shared
        guard !isBound else { return }
        isBound = true

        engine.$currentWordRange
            .sink { [weak self] range in
                self?.currentWordRange = range
            }
            .store(in: &cancellables)

        engine.$currentPieceText
            .removeDuplicates()
            .sink { [weak self] text in
                self?.currentPieceText = text
            }
            .store(in: &cancellables)

        engine.$currentSegmentIndex
            .combineLatest(engine.$plan, engine.$state)
            .sink { [weak self] index, plan, state in
                guard let self else { return }
                if let plan, state.isActive {
                    self.activeSegmentID = plan.turnID
                    self.activeSegmentIndex = index
                } else {
                    self.activeSegmentID = nil
                    self.activeSegmentIndex = nil
                    self.currentWordRange = nil
                }
            }
            .store(in: &cancellables)
    }

    func reset() {
        currentWordRange = nil
        activeSegmentID = nil
        activeSegmentIndex = nil
        currentPieceText = ""
    }
}

/// Reactive SwiftUI observer over `AudioSessionManager.shared` and `AVAudioSession` notifications
/// so Live chips and Debug diagnostics stay up to date whenever Bluetooth routes change.
@MainActor
final class AudioRouteObserver: ObservableObject {
    static let shared = AudioRouteObserver()

    @Published private(set) var currentDeliveryTarget: AudioDeliveryTarget
    @Published private(set) var outputLabel: String
    @Published private(set) var outputVolume: Float
    @Published private(set) var lastActivationErrorCode: Int?

    private var tokens: [NSObjectProtocol] = []

    private init() {
        let manager = AudioSessionManager.shared
        self.currentDeliveryTarget = manager.currentDeliveryTarget
        self.outputLabel = manager.outputLabel
        self.outputVolume = AVAudioSession.sharedInstance().outputVolume
        self.lastActivationErrorCode = manager.lastActivationErrorCode
        observeNotifications()
    }

    deinit {
        for token in tokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    func refresh() {
        let manager = AudioSessionManager.shared
        let target = manager.currentDeliveryTarget
        let label = target.shortLabel
        let vol = AVAudioSession.sharedInstance().outputVolume
        let err = manager.lastActivationErrorCode

        if currentDeliveryTarget != target { currentDeliveryTarget = target }
        if outputLabel != label { outputLabel = label }
        if abs(outputVolume - vol) > 0.01 { outputVolume = vol }
        if lastActivationErrorCode != err { lastActivationErrorCode = err }
    }

    private func observeNotifications() {
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            AVAudioSession.routeChangeNotification,
            AVAudioSession.interruptionNotification,
            AVAudioSession.mediaServicesWereResetNotification,
        ]
        for name in names {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refresh()
                }
            }
            tokens.append(token)
        }
    }
}

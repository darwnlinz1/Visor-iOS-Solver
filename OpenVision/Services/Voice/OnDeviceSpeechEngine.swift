// OpenVision - OnDeviceSpeechEngine.swift
// Low-latency (<250ms) strictly offline command recognition engine (v4.0 A-03):
// - Primary (iOS 26.0+): Apple `SpeechAnalyzer` + `DictationTranscriber` (`vi-VN` / `en-US`),
//   verified `AssetInventory` status & download support, `SpeechAnalyzer.bestAvailableAudioFormat`,
//   and lock-free `LockFreeAudioRingBuffer` -> `AVAudioConverter` -> `AnalyzerInput` pipeline.
// - Fallback (iOS 18–25 or uninstalled iOS 26 assets): `SFSpeechRecognizer` with explicit
//   `requiresOnDeviceRecognition = true` (never silently falls back to cloud without surfacing warning).
// - Lesson 1 compliant: NEVER installs an `AVAudioEngine` mic tap; receives buffers via `appendAudioBuffer(_:)`.

@preconcurrency import AVFoundation
import Foundation
import Speech
import Synchronization

private final class OnDeviceSpeechOnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var didTrigger = false
    func takeOnce() -> Bool {
        lock.withLock {
            if didTrigger { return false }
            didTrigger = true
            return true
        }
    }
}

/// On-device speech asset & engine readiness status for UI diagnostics and offline command gating.
enum OnDeviceSpeechAssetStatus: String, Equatable, Sendable {
    case installed
    case downloading
    case needsDownload
    case unsupported
    case legacyOnDeviceReady
    case legacyCloudOnly
}

/// Real-time transcript update emitted by `OnDeviceSpeechEngine`.
struct OnDeviceTranscriptEvent: Equatable, Sendable {
    let text: String
    let isFinal: Bool
    let isStrictlyOnDevice: Bool
    let engineName: String
}

/// Unified offline speech recognition engine supporting iOS 26 `SpeechAnalyzer` / `DictationTranscriber`
/// and iOS 18–25 `SFSpeechRecognizer(requiresOnDeviceRecognition: true)`.
final class OnDeviceSpeechEngine: @unchecked Sendable {
    // MARK: - Callbacks (delivered on @MainActor)

    var onTranscript: (@MainActor (OnDeviceTranscriptEvent) -> Void)?
    var onError: (@MainActor (String) -> Void)?
    var onOfflineCapabilityWarning: (@MainActor (String) -> Void)?

    // MARK: - Public State

    private let ringBuffer = LockFreeAudioRingBuffer(requestedCapacity: 32_768)
    private let isRunningAtomic = Atomic<Bool>(false)
    private let isStrictlyOnDeviceAtomic = Atomic<Bool>(false)

    var isRunning: Bool { isRunningAtomic.load(ordering: .acquiring) }
    var isStrictlyOnDevice: Bool { isStrictlyOnDeviceAtomic.load(ordering: .acquiring) }

    @MainActor private(set) var activeEngineName: String = "idle"
    @MainActor private(set) var lastAssetStatus: OnDeviceSpeechAssetStatus = .unsupported

    // MARK: - Private Runtime State

    @MainActor private var sessionGeneration: UInt64 = 0
    @MainActor private var pumpTask: Task<Void, Never>?
    @MainActor private var resultsTask: Task<Void, Never>?
    @MainActor private var stopBackendAction: (@MainActor () async -> Void)?

    // Legacy fallback state (iOS 18–25)
    private let legacySinkLock = NSLock()
    private var legacyRequest: SFSpeechAudioBufferRecognitionRequest?
    @MainActor private var legacyTask: SFSpeechRecognitionTask?

    init() {}

    // MARK: - Asset Readiness Check (AssetInventory on iOS 26, SFSpeechRecognizer on iOS 18–25)

    /// Checks whether offline on-device assets are installed for `localeIdentifier` (e.g. `"vi-VN"`).
    func checkAssetStatus(localeIdentifier: String = "vi-VN") async -> OnDeviceSpeechAssetStatus {
        let status: OnDeviceSpeechAssetStatus
        if #available(iOS 26.0, *) {
            status = await checkIOS26AssetStatus(localeIdentifier: localeIdentifier)
        } else {
            status = checkLegacyOnDeviceStatus(localeIdentifier: localeIdentifier)
        }
        await MainActor.run {
            self.lastAssetStatus = status
        }
        return status
    }

    /// Downloads and installs missing iOS 26 `DictationTranscriber` assets via `AssetInventory`.
    @discardableResult
    func prepareAssetsIfNeeded(localeIdentifier: String = "vi-VN") async -> OnDeviceSpeechAssetStatus {
        if #available(iOS 26.0, *) {
            let target = Locale(identifier: localeIdentifier)
            guard let supported = await DictationTranscriber.supportedLocale(equivalentTo: target) else {
                await MainActor.run { self.lastAssetStatus = .unsupported }
                return .unsupported
            }
            let transcriber = DictationTranscriber(locale: supported, preset: .progressiveShortDictation)
            let current = await AssetInventory.status(forModules: [transcriber])
            if current == .installed {
                await MainActor.run { self.lastAssetStatus = .installed }
                return .installed
            }
            if current == .supported {
                do {
                    if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                        AppLog.info(.voice, "Downloading iOS 26 DictationTranscriber assets for \(supported.identifier)...")
                        try await request.downloadAndInstall()
                        let updated = await AssetInventory.status(forModules: [transcriber])
                        let mapped = Self.mapInventoryStatus(updated)
                        await MainActor.run { self.lastAssetStatus = mapped }
                        return mapped
                    }
                } catch {
                    AppLog.warning(.voice, "iOS 26 Speech asset install failed: \(error.localizedDescription)")
                }
            }
            let mapped = Self.mapInventoryStatus(current)
            await MainActor.run { self.lastAssetStatus = mapped }
            return mapped
        }
        return await checkAssetStatus(localeIdentifier: localeIdentifier)
    }

    // MARK: - Start / Stop Session

    /// Starts an offline recognition session for `localeIdentifier`.
    /// Uses iOS 26 `SpeechAnalyzer` + `DictationTranscriber` when installed, falling back cleanly
    /// to `SFSpeechRecognizer(requiresOnDeviceRecognition: true)`.
    @MainActor
    func start(
        localeIdentifier: String = "vi-VN",
        contextualPhrases: [String] = []
    ) async -> Bool {
        await stop()

        sessionGeneration &+= 1
        let generation = sessionGeneration
        ringBuffer.reset()

        if #available(iOS 26.0, *) {
            if await startIOS26SpeechAnalyzer(localeIdentifier: localeIdentifier, generation: generation) {
                return true
            }
        }

        return startLegacyOnDeviceRecognizer(
            localeIdentifier: localeIdentifier,
            contextualPhrases: contextualPhrases,
            generation: generation
        )
    }

    /// Stops any active `SpeechAnalyzer` or `SFSpeechRecognizer` session cleanly.
    @MainActor
    func stop() async {
        sessionGeneration &+= 1
        isRunningAtomic.store(false, ordering: .releasing)
        isStrictlyOnDeviceAtomic.store(false, ordering: .releasing)

        pumpTask?.cancel()
        pumpTask = nil
        resultsTask?.cancel()
        resultsTask = nil

        if let stopAction = stopBackendAction {
            stopBackendAction = nil
            await stopAction()
        }

        legacyTask?.cancel()
        legacyTask = nil
        let req: SFSpeechAudioBufferRecognitionRequest? = legacySinkLock.withLock {
            let existing = legacyRequest
            legacyRequest = nil
            return existing
        }
        req?.endAudio()

        ringBuffer.reset()
        activeEngineName = "idle"
    }

    // MARK: - Lock-Free Audio Input (Called from VoiceCommandService's Shared Tap — Lesson 1)

    /// Feeds raw audio from the shared microphone tap.
    /// In iOS 26 mode, copies O(1) lock-free into `LockFreeAudioRingBuffer` (zero allocations on render thread).
    func appendAudioBuffer(_ buffer: AVAudioPCMBuffer) {
        guard isRunningAtomic.load(ordering: .acquiring) else { return }
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return }

        legacySinkLock.lock()
        let activeLegacy = legacyRequest
        legacySinkLock.unlock()
        if let activeLegacy {
            activeLegacy.append(buffer)
            return
        }

        ringBuffer.updateSampleRate(buffer.format.sampleRate)
        if let floatData = buffer.floatChannelData?[0] {
            ringBuffer.write(from: floatData, count: frames)
        } else if let int16Data = buffer.int16ChannelData?[0] {
            ringBuffer.write(fromInt16: int16Data, count: frames)
        }
    }

    // MARK: - iOS 26 SpeechAnalyzer + DictationTranscriber Backend

    @available(iOS 26.0, *)
    private func checkIOS26AssetStatus(localeIdentifier: String) async -> OnDeviceSpeechAssetStatus {
        let locale = Locale(identifier: localeIdentifier)
        guard let supported = await DictationTranscriber.supportedLocale(equivalentTo: locale) else {
            return .unsupported
        }
        let transcriber = DictationTranscriber(locale: supported, preset: .progressiveShortDictation)
        let status = await AssetInventory.status(forModules: [transcriber])
        return Self.mapInventoryStatus(status)
    }

    @available(iOS 26.0, *)
    private static func mapInventoryStatus(_ status: AssetInventory.Status) -> OnDeviceSpeechAssetStatus {
        switch status {
        case .installed: return .installed
        case .downloading: return .downloading
        case .supported: return .needsDownload
        case .unsupported: return .unsupported
        @unknown default: return .unsupported
        }
    }

    @available(iOS 26.0, *)
    @MainActor
    private func startIOS26SpeechAnalyzer(localeIdentifier: String, generation: UInt64) async -> Bool {
        let requestedLocale = Locale(identifier: localeIdentifier)
        guard let supportedLocale = await DictationTranscriber.supportedLocale(equivalentTo: requestedLocale) else {
            AppLog.info(.voice, "iOS 26 DictationTranscriber does not support \(localeIdentifier) — falling back to SFSpeechRecognizer")
            lastAssetStatus = .unsupported
            return false
        }

        let transcriber = DictationTranscriber(locale: supportedLocale, preset: .progressiveShortDictation)
        let status = await AssetInventory.status(forModules: [transcriber])
        lastAssetStatus = Self.mapInventoryStatus(status)

        guard status == .installed else {
            AppLog.warning(.voice, "iOS 26 DictationTranscriber assets for \(supportedLocale.identifier) not installed (status=\(status)) — falling back")
            return false
        }

        guard let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            AppLog.warning(.voice, "SpeechAnalyzer.bestAvailableAudioFormat returned nil — falling back")
            return false
        }

        guard generation == sessionGeneration else { return false }

        let (inputSequence, inputContinuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
        let analyzer = SpeechAnalyzer(modules: [transcriber])

        resultsTask = Task { @MainActor [weak self] in
            do {
                for try await result in transcriber.results {
                    guard let self, generation == self.sessionGeneration, !Task.isCancelled else { break }
                    let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    let event = OnDeviceTranscriptEvent(
                        text: text,
                        isFinal: result.isFinal,
                        isStrictlyOnDevice: true,
                        engineName: "SpeechAnalyzer"
                    )
                    self.onTranscript?(event)
                }
            } catch {
                guard let self, generation == self.sessionGeneration, !Task.isCancelled else { return }
                AppLog.warning(.voice, "SpeechAnalyzer results error: \(error.localizedDescription)")
                self.onError?(error.localizedDescription)
            }
        }

        do {
            try await analyzer.start(inputSequence: inputSequence)
        } catch {
            AppLog.warning(.voice, "SpeechAnalyzer.start failed: \(error.localizedDescription) — falling back")
            resultsTask?.cancel()
            resultsTask = nil
            inputContinuation.finish()
            return false
        }

        isStrictlyOnDeviceAtomic.store(true, ordering: .releasing)
        isRunningAtomic.store(true, ordering: .releasing)
        activeEngineName = "SpeechAnalyzer (\(supportedLocale.identifier))"

        pumpTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else {
                inputContinuation.finish()
                return
            }
            await self.pumpRingBufferToAnalyzer(
                targetFormat: targetFormat,
                continuation: inputContinuation
            )
        }

        stopBackendAction = {
            inputContinuation.finish()
            await analyzer.cancelAndFinishNow()
        }

        AppLog.info(.voice, "OnDeviceSpeechEngine started with iOS 26 SpeechAnalyzer (\(supportedLocale.identifier), targetRate=\(Int(targetFormat.sampleRate))Hz)")
        return true
    }

    @available(iOS 26.0, *)
    private func pumpRingBufferToAnalyzer(
        targetFormat: AVAudioFormat,
        continuation: AsyncStream<AnalyzerInput>.Continuation
    ) async {
        let blockSize = 2048
        var scratch = [Float](repeating: 0, count: blockSize)
        var converter: AVAudioConverter?
        var converterSourceRate: Int = 0
        var sourceFormat: AVAudioFormat?

        while !Task.isCancelled && isRunningAtomic.load(ordering: .acquiring) {
            let count = scratch.withUnsafeMutableBufferPointer { ptr -> Int in
                guard let base = ptr.baseAddress else { return 0 }
                return ringBuffer.read(into: base, maxCount: blockSize)
            }
            guard count > 0 else {
                try? await Task.sleep(nanoseconds: 15_000_000)
                continue
            }

            let sourceRate = ringBuffer.sampleRateHz
            guard sourceRate > 0 else { continue }

            if sourceFormat == nil || converterSourceRate != sourceRate {
                sourceFormat = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: Double(sourceRate),
                    channels: 1,
                    interleaved: false
                )
                converterSourceRate = sourceRate
                if let sf = sourceFormat {
                    converter = AVAudioConverter(from: sf, to: targetFormat)
                }
            }

            guard let sf = sourceFormat,
                  let inBuffer = AVAudioPCMBuffer(pcmFormat: sf, frameCapacity: AVAudioFrameCount(count)),
                  let inPtr = inBuffer.floatChannelData?[0] else { continue }

            inBuffer.frameLength = AVAudioFrameCount(count)
            scratch.withUnsafeBufferPointer { src in
                if let base = src.baseAddress {
                    inPtr.update(from: base, count: count)
                }
            }

            if sf == targetFormat {
                continuation.yield(AnalyzerInput(buffer: inBuffer))
                continue
            }

            guard let converter else { continue }
            let ratio = targetFormat.sampleRate / max(1.0, sf.sampleRate)
            let outCapacity = AVAudioFrameCount(Double(count) * ratio) + 256
            guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else { continue }

            let once = OnDeviceSpeechOnceFlag()
            var convError: NSError?
            converter.convert(to: outBuffer, error: &convError) { _, status in
                guard once.takeOnce() else {
                    status.pointee = .noDataNow
                    return nil
                }
                status.pointee = .haveData
                return inBuffer
            }
            if convError == nil && outBuffer.frameLength > 0 {
                continuation.yield(AnalyzerInput(buffer: outBuffer))
            }
        }
        continuation.finish()
    }

    // MARK: - iOS 18–25 Fallback: SFSpeechRecognizer(requiresOnDeviceRecognition: true)

    private func checkLegacyOnDeviceStatus(localeIdentifier: String) -> OnDeviceSpeechAssetStatus {
        let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier))
        guard let recognizer else { return .unsupported }
        return recognizer.supportsOnDeviceRecognition ? .legacyOnDeviceReady : .legacyCloudOnly
    }

    @MainActor
    private func startLegacyOnDeviceRecognizer(
        localeIdentifier: String,
        contextualPhrases: [String],
        generation: UInt64
    ) -> Bool {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier))
            ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")) else {
            lastAssetStatus = .unsupported
            return false
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        if !contextualPhrases.isEmpty {
            request.contextualStrings = contextualPhrases
        }

        let supportsOffline = recognizer.supportsOnDeviceRecognition
        if supportsOffline {
            request.requiresOnDeviceRecognition = true
            lastAssetStatus = .legacyOnDeviceReady
            isStrictlyOnDeviceAtomic.store(true, ordering: .releasing)
            activeEngineName = "SFSpeechRecognizer (On-Device)"
        } else {
            lastAssetStatus = .legacyCloudOnly
            isStrictlyOnDeviceAtomic.store(false, ordering: .releasing)
            activeEngineName = "SFSpeechRecognizer (Cloud Fallback)"
            let msg = "Chưa tải gói giọng nói ngoại tuyến (\(localeIdentifier)). Lệnh giọng nói khi mất mạng có thể cần nút gọng kính."
            AppLog.warning(.voice, msg)
            onOfflineCapabilityWarning?(msg)
        }

        legacySinkLock.lock()
        legacyRequest = request
        legacySinkLock.unlock()

        isRunningAtomic.store(true, ordering: .releasing)

        legacyTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self, generation == self.sessionGeneration else { return }
                if let result {
                    let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        self.onTranscript?(OnDeviceTranscriptEvent(
                            text: text,
                            isFinal: result.isFinal,
                            isStrictlyOnDevice: supportsOffline,
                            engineName: self.activeEngineName
                        ))
                    }
                } else if let error {
                    let desc = error.localizedDescription
                    if !desc.localizedCaseInsensitiveContains("cancel") && !desc.localizedCaseInsensitiveContains("no speech") {
                        self.onError?(desc)
                    }
                }
            }
        }

        AppLog.info(.voice, "OnDeviceSpeechEngine started with \(activeEngineName) (locale=\(localeIdentifier))")
        return true
    }
}

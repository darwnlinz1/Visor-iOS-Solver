// OpenVision - AudioGlassesHealthV4Tests.swift
// Unit tests for v4.0 Wave 1+2 Audio, Glasses DAT 1.1.0, Mode-Aware Controls, Lock-Free SPSC Ring Buffer,
// Zero-Silent-Answer Watchdog, Dual-Lane `coalesceLatest` Status Cues, True Bookmark Pause/Resume,
// BackgroundExecutionLease, and ConnectionHealthCheckService.

import XCTest
import AVFoundation
@testable import OpenVision

// MARK: - Deterministic Mock Speech Drivers

@MainActor
private final class ScriptedSpeechDriver: SpeechBackendDriver {
    weak var delegate: AVSpeechSynthesizerDelegate?
    let driverIndex: Int
    let shouldStall: Bool
    let finishDelayNs: UInt64
    let shouldFailContinue: Bool
    let autoFireDidContinue: Bool

    private(set) var spokenUtterances: [AVSpeechUtterance] = []
    private(set) var spokenTexts: [String] = []
    private(set) var stopCount: Int = 0
    private(set) var pauseCount: Int = 0
    private(set) var continueCount: Int = 0
    private let syntheticSynthesizer = AVSpeechSynthesizer()

    init(
        index: Int,
        shouldStall: Bool = false,
        finishDelayNs: UInt64 = 25_000_000,
        shouldFailContinue: Bool = false,
        autoFireDidContinue: Bool = true
    ) {
        self.driverIndex = index
        self.shouldStall = shouldStall
        self.finishDelayNs = finishDelayNs
        self.shouldFailContinue = shouldFailContinue
        self.autoFireDidContinue = autoFireDidContinue
    }

    func speak(_ utterance: AVSpeechUtterance) {
        spokenUtterances.append(utterance)
        spokenTexts.append(utterance.speechString)
        guard !shouldStall else { return }

        let del = delegate
        let synth = syntheticSynthesizer
        let delay = finishDelayNs
        Task { @MainActor in
            del?.speechSynthesizer?(synth, didStart: utterance)
            try? await Task.sleep(nanoseconds: delay)
            del?.speechSynthesizer?(synth, didFinish: utterance)
        }
    }

    @discardableResult func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        stopCount += 1
        return true
    }

    @discardableResult func pauseSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        pauseCount += 1
        return true
    }

    @discardableResult func continueSpeaking() -> Bool {
        continueCount += 1
        guard !shouldFailContinue else { return false }
        if autoFireDidContinue, let last = spokenUtterances.last {
            delegate?.speechSynthesizer?(syntheticSynthesizer, didContinue: last)
        }
        return true
    }
}

@MainActor
private final class MockReadingSynthesizer: SpeechSynthesizing {
    var isSpeaking: Bool = false
    var isPaused: Bool = false
    var onUtteranceFinished: (() -> Void)?
    var onWordRange: ((NSRange, String) -> Void)?
    var onPauseChanged: ((Bool) -> Void)?

    var simulateHungContinue: Bool = false
    private(set) var spokenPieces: [ScheduledUtterance] = []
    private(set) var pauseCalls: Int = 0
    private(set) var continueCalls: Int = 0
    private(set) var stopCalls: Int = 0

    func speakPiece(_ utterance: ScheduledUtterance) {
        spokenPieces.append(utterance)
        isSpeaking = true
        isPaused = false
    }

    func pause() {
        pauseCalls += 1
        isPaused = true
        onPauseChanged?(true)
    }

    func continueSpeaking() {
        continueCalls += 1
        guard !simulateHungContinue else { return }
        isPaused = false
        onPauseChanged?(false)
    }

    func stop() {
        stopCalls += 1
        isSpeaking = false
        isPaused = false
    }
}

// MARK: - Tests

final class AudioGlassesHealthV4Tests: XCTestCase {

    // MARK: - 1. Mode-Aware GlassesButtonRouter (§3C)

    func testModeAwareRouterIdleActions() {
        var router = ModeAwareGlassesRouter()
        var settings = AppSettings()
        settings.usageMode = .study
        settings.useCustomButtonMapping = false

        XCTAssertEqual(router.route(press: .shortPress, context: .idle, settings: settings), .captureAndSolve)
        XCTAssertEqual(router.route(press: .doublePress, context: .idle, settings: settings), .forceReplayLastAnswer)
        XCTAssertEqual(router.route(press: .hold, context: .idle, settings: settings), .runConnectionHealthCheck)
        XCTAssertEqual(router.routeSwipe(.forward, context: .idle), .none)
        XCTAssertEqual(router.routeSwipe(.backward, context: .idle), .none)

        settings.usageMode = .general
        XCTAssertEqual(router.route(press: .shortPress, context: .idle, settings: settings), .captureAndListen)
        XCTAssertEqual(router.route(press: .doublePress, context: .idle, settings: settings), .forceReplayLastAnswer)
        XCTAssertEqual(router.route(press: .hold, context: .idle, settings: settings), .runConnectionHealthCheck)
    }

    func testModeAwareRouterMCQActiveReadingControls() {
        var router = ModeAwareGlassesRouter()
        let settings = AppSettings()

        XCTAssertEqual(router.route(press: .shortPress, context: .readingMCQ, settings: settings), .togglePauseResume)
        XCTAssertEqual(router.route(press: .doublePress, context: .readingMCQ, settings: settings), .replayCurrent)
        XCTAssertEqual(router.route(press: .doublePress, context: .readingMCQ, settings: settings), .replayCurrent)
        XCTAssertEqual(router.route(press: .hold, context: .readingMCQ, settings: settings), .startVoiceCommandPTT(seconds: 6.0))
        XCTAssertEqual(router.routeSwipe(.forward, context: .readingMCQ), .nextStep)
        XCTAssertEqual(router.routeSwipe(.backward, context: .readingMCQ), .previousStep)
    }

    func testModeAwareRouterEssayActiveReadingAndConsecutiveDoubleTapSlowExplicit() {
        var router = ModeAwareGlassesRouter(pttSeconds: 6.0, consecutiveDoubleTapWindow: 4.5)
        let settings = AppSettings()
        let t0 = Date(timeIntervalSince1970: 1_000)

        XCTAssertEqual(router.route(press: .shortPress, context: .readingEssay, settings: settings, now: t0), .togglePauseResume)
        XCTAssertEqual(router.route(press: .hold, context: .readingEssay, settings: settings, now: t0), .startVoiceCommandPTT(seconds: 6.0))

        // First double-tap -> replayCurrent; second consecutive double-tap within 4.5s -> replaySlowExplicit!
        XCTAssertEqual(router.route(press: .doublePress, context: .readingEssay, settings: settings, now: t0), .replayCurrent)
        XCTAssertEqual(router.route(press: .doublePress, context: .readingEssay, settings: settings, now: t0.addingTimeInterval(2.0)), .replaySlowExplicit)

        // Third double-tap starts a fresh chain -> replayCurrent again.
        XCTAssertEqual(router.route(press: .doublePress, context: .readingEssay, settings: settings, now: t0.addingTimeInterval(3.0)), .replayCurrent)
        // After window expires (>4.5s), next double-tap is replayCurrent (not slowExplicit).
        XCTAssertEqual(router.route(press: .doublePress, context: .readingEssay, settings: settings, now: t0.addingTimeInterval(9.0)), .replayCurrent)

        // Waiting for Dictation Next: single press -> dictationNext.
        XCTAssertEqual(router.route(press: .shortPress, context: .waitingForDictationNext, settings: settings, now: t0.addingTimeInterval(10.0)), .dictationNext)
        XCTAssertEqual(router.routeSwipe(.forward, context: .readingEssay), .nextStep)
        XCTAssertEqual(router.routeSwipe(.backward, context: .readingEssay), .previousStep)
    }

    // MARK: - 2. GlassesInputDeduplicator 150ms Contact-Bounce Window & FullPhotoCooldownPolicy

    func testInputDeduplicator150msHardwareBounceWindow() {
        var dedup = GlassesInputDeduplicator.hardwareDefault()
        XCTAssertEqual(dedup.debounceWindowMs, 150)

        XCTAssertTrue(dedup.shouldAccept(channel: "capture-temple", timestampMs: 1_000))
        XCTAssertFalse(dedup.shouldAccept(channel: "capture-temple", timestampMs: 1_000), "exact duplicate rejected")
        XCTAssertFalse(dedup.shouldAccept(channel: "capture-temple", timestampMs: 1_050), "50ms bounce rejected")
        XCTAssertFalse(dedup.shouldAccept(channel: "capture-temple", timestampMs: 1_149), "149ms bounce rejected")
        XCTAssertTrue(dedup.shouldAccept(channel: "capture-temple", timestampMs: 1_150), "150ms boundary accepted")

        // Independent channel is not blocked by another channel's bounce window.
        XCTAssertTrue(dedup.shouldAccept(channel: "button-action", timestampMs: 1_160))
        // Non-positive timestamps pass through cleanly.
        XCTAssertTrue(dedup.shouldAccept(channel: "capture-temple", timestampMs: 0))
    }

    func testFullPhotoCooldownPolicyExpiresAfterFiveMinutes() {
        var policy = FullPhotoCooldownPolicy(maxFailuresBeforeCooldown: 2, cooldownDuration: 300)
        let t0 = Date(timeIntervalSince1970: 5_000)

        XCTAssertTrue(policy.isAllowed(now: t0))
        XCTAssertFalse(policy.recordFailure(now: t0))
        XCTAssertTrue(policy.isAllowed(now: t0.addingTimeInterval(10)))

        XCTAssertTrue(policy.recordFailure(now: t0.addingTimeInterval(20)), "2nd consecutive failure triggers 5-min cooldown")
        XCTAssertFalse(policy.isAllowed(now: t0.addingTimeInterval(319)), "still inside 300s cooldown")
        XCTAssertTrue(policy.isAllowed(now: t0.addingTimeInterval(320)), "cooldown expires after 5 minutes")
        XCTAssertEqual(policy.failureCount, 0)
    }

    // MARK: - 3. LockFreeAudioRingBuffer SPSC Integrity (A-02)

    func testLockFreeRingBufferWrapAroundOverflowAndInt16Conversion() {
        let ring = LockFreeAudioRingBuffer(requestedCapacity: 1024)
        XCTAssertEqual(ring.capacity, 1024)

        // Write 700, read 500, write 700 (forces wrap-around past index 1024).
        let firstBatch = (0..<700).map { Float($0) }
        XCTAssertEqual(ring.write(firstBatch), 700)
        XCTAssertEqual(ring.availableToRead, 700)

        let read1 = ring.read(maxCount: 500)
        XCTAssertEqual(read1, Array(firstBatch.prefix(500)))
        XCTAssertEqual(ring.availableToRead, 200)

        let secondBatch = (1000..<1700).map { Float($0) }
        XCTAssertEqual(ring.write(secondBatch), 700)
        XCTAssertEqual(ring.availableToRead, 900)

        let read2 = ring.read(maxCount: 900)
        XCTAssertEqual(Array(read2.prefix(200)), Array(firstBatch.suffix(200)))
        XCTAssertEqual(Array(read2.suffix(700)), secondBatch)
        XCTAssertEqual(ring.availableToRead, 0)

        // Verify overflow counting when producer writes beyond capacity.
        let oversized = [Float](repeating: 0.5, count: 1200)
        XCTAssertEqual(ring.write(oversized), 1024)
        XCTAssertEqual(ring.droppedCount, 176)

        // Verify Int16 zero-allocation conversion path.
        ring.reset()
        let pcm16: [Int16] = [0, 16_384, -16_384, Int16.max]
        pcm16.withUnsafeBufferPointer { ptr in
            XCTAssertEqual(ring.write(fromInt16: ptr.baseAddress!, count: ptr.count), 4)
        }
        let converted = ring.read(maxCount: 4)
        XCTAssertEqual(converted.count, 4)
        XCTAssertEqual(converted[0], 0.0, accuracy: 0.0001)
        XCTAssertEqual(converted[1], 0.5, accuracy: 0.0001)
        XCTAssertEqual(converted[2], -0.5, accuracy: 0.0001)
        XCTAssertEqual(converted[3], 32767.0 / 32768.0, accuracy: 0.0001)
    }

    func testLockFreeRingBufferConcurrentSPSCStressIntegrity() async {
        let ring = LockFreeAudioRingBuffer(requestedCapacity: 4096)
        let totalSamples = 40_000

        let consumer = Task.detached(priority: .userInitiated) { () -> [Float] in
            var received: [Float] = []
            received.reserveCapacity(totalSamples)
            var scratch = [Float](repeating: 0, count: 256)
            while received.count < totalSamples {
                let n = scratch.withUnsafeMutableBufferPointer { ptr in
                    ring.read(into: ptr.baseAddress!, maxCount: 256)
                }
                if n > 0 {
                    received.append(contentsOf: scratch[0..<n])
                } else {
                    await Task.yield()
                }
            }
            return received
        }

        let producer = Task.detached(priority: .userInitiated) {
            var sent = 0
            var chunk = [Float](repeating: 0, count: 128)
            while sent < totalSamples {
                let batch = min(128, totalSamples - sent)
                for i in 0..<batch {
                    chunk[i] = Float(sent + i)
                }
                var offset = 0
                while offset < batch {
                    let written = chunk.withUnsafeBufferPointer { ptr in
                        ring.write(from: ptr.baseAddress!.advanced(by: offset), count: batch - offset)
                    }
                    if written > 0 {
                        offset += written
                    } else {
                        await Task.yield()
                    }
                }
                sent += batch
            }
        }

        await producer.value
        let output = await consumer.value
        XCTAssertEqual(output.count, totalSamples)
        for i in 0..<totalSamples {
            if output[i] != Float(i) {
                XCTFail("SPSC FIFO corruption at index \(i): expected \(Float(i)), got \(output[i])")
                break
            }
        }
    }

    // MARK: - 4. VoiceCommandService Stop Phrase Isolation (A-06)

    func testStopPhraseMatchesOnlyPostWakeWordCommand() {
        XCTAssertTrue(VoiceCommandService.isStopPhrase("dừng lại"))
        XCTAssertTrue(VoiceCommandService.isStopPhrase("thôi đi"))
        XCTAssertTrue(VoiceCommandService.isStopPhrase("stop"))
        XCTAssertFalse(VoiceCommandService.isStopPhrase("tiếp tục đọc bài toán này giúp mình"))
        XCTAssertFalse(VoiceCommandService.isStopPhrase("dừng video"))
        XCTAssertFalse(VoiceCommandService.isStopPhrase(""))
        XCTAssertTrue(VoiceCommandService.isHealthCheckPhrase("kiểm tra kết nối"))
    }

    // MARK: - 5. SessionBackgroundKeepAlive Reference-Counted Leases (A-01)

    @MainActor
    func testBackgroundExecutionLeaseConfiguresCategoryBeforeStartAndAutoReleases() async {
        var categoryPrepCalls = 0
        let keepAlive = SessionBackgroundKeepAlive(
            usesSystemAudioPlayer: false,
            prepareIdleAudioCategory: {
                categoryPrepCalls += 1
                return true
            }
        )
        keepAlive.hingeClosedAutoReleaseSeconds = 0.08
        keepAlive.idleAutoReleaseSeconds = 60

        let leaseA = keepAlive.acquireLease(reason: .activeTurn)
        let leaseB = keepAlive.acquireLease(reason: .uploadingResumable)
        XCTAssertTrue(keepAlive.isRunning)
        XCTAssertEqual(keepAlive.activeLeases.count, 2)
        XCTAssertGreaterThanOrEqual(categoryPrepCalls, 1)

        keepAlive.releaseLease(id: leaseA.id)
        XCTAssertTrue(keepAlive.isRunning, "must stay alive while leaseB is still held")
        keepAlive.releaseLease(id: leaseB.id)
        XCTAssertFalse(keepAlive.isRunning, "must stop cleanly once last lease is released")

        // Verify hinge-closed auto-release timer fires cleanly.
        _ = keepAlive.acquireLease(reason: .activeSession)
        XCTAssertTrue(keepAlive.isRunning)
        keepAlive.notifyGlassesHingeState(isClosed: true)
        try? await Task.sleep(nanoseconds: 160_000_000)
        XCTAssertFalse(keepAlive.isRunning, "hinge-closed timeout must auto-release background leases")
    }

    // MARK: - 6. ConnectionHealthCheckService Vietnamese Spoken Reports & Haptics

    func testConnectionHealthCheckSpokenReportGoodPoorCaptiveAndLowVolumeCases() {
        let goodGlasses = GlassesAudioHealthCheckResult.evaluate(
            glasses: GlassesHealthSnapshot(
                connectionState: .ready, isRegistered: true, isConnected: true, isButtonLinkActive: true,
                batteryPercent: 82, isCharging: false, thermalState: .nominal, hingeClosed: false,
                didAutoResume: false, deviceID: "rb-meta-1"
            ),
            audio: LivePlaybackRouteStatus(
                target: .glassesBluetooth(portName: "Ray-Ban Meta", isA2DP: true),
                outputVolume: 0.70, isLowVolume: false, isSessionActive: true,
                activationErrorCode: nil, isBluetoothOutput: true, routeDescription: "Ray-Ban Meta"
            )
        )
        let goodNet = NetworkProbeResult(
            connectionKind: .cellular4G, tier: .t2Fair, rttMs: 280, httpProtocol: .http3,
            healthyAPIKeyCount: 2, totalAPIKeyCount: 2
        )
        let goodReport = ConnectionHealthCheckService.formatSpokenReport(glasses: goodGlasses, network: goodNet)
        XCTAssertEqual(goodGlasses.status, .green)
        XCTAssertEqual(goodNet.status, .green)
        XCTAssertTrue(goodReport.contains("Kính ổn"))
        XCTAssertTrue(goodReport.contains("pin 82 phần trăm"))
        XCTAssertTrue(goodReport.contains("loa kính A2DP"))
        XCTAssertTrue(goodReport.contains("âm lượng 70 phần trăm"))
        XCTAssertTrue(goodReport.contains("4G"))
        XCTAssertTrue(goodReport.contains("280 mili-giây"))
        XCTAssertTrue(goodReport.contains("2 khóa Gemini sẵn sàng"))
        XCTAssertTrue(goodReport.contains("Giọng đọc ổn định"))

        // Captive portal case
        let captiveNet = NetworkProbeResult(
            connectionKind: .captivePortal, tier: .t5Offline, rttMs: 120, httpProtocol: .http1,
            healthyAPIKeyCount: 1, totalAPIKeyCount: 1, isCaptivePortal: true
        )
        let captiveReport = ConnectionHealthCheckService.formatSpokenReport(glasses: goodGlasses, network: captiveNet)
        XCTAssertEqual(captiveNet.status, .red)
        XCTAssertTrue(captiveReport.contains("Wi-Fi đang chặn mạng"))
        XCTAssertTrue(captiveReport.contains("4G"))

        // Poor network + 0 healthy keys + auto-resumed glasses + low volume (<10%)
        let lowVolGlasses = GlassesAudioHealthCheckResult.evaluate(
            glasses: GlassesHealthSnapshot(
                connectionState: .ready, isRegistered: true, isConnected: true, isButtonLinkActive: true,
                batteryPercent: 45, isCharging: false, thermalState: .nominal, hingeClosed: false,
                didAutoResume: true, deviceID: "rb-meta-1"
            ),
            audio: LivePlaybackRouteStatus(
                target: .glassesBluetooth(portName: "Ray-Ban Meta", isA2DP: true),
                outputVolume: 0.04, isLowVolume: true, isSessionActive: true,
                activationErrorCode: nil, isBluetoothOutput: true, routeDescription: "Ray-Ban Meta"
            )
        )
        let poorNet = NetworkProbeResult(
            connectionKind: .cellular3G, tier: .t3Poor, rttMs: 1150, httpProtocol: .http2,
            healthyAPIKeyCount: 0, totalAPIKeyCount: 2
        )
        let poorLowVolReport = ConnectionHealthCheckService.formatSpokenReport(glasses: lowVolGlasses, network: poorNet)
        XCTAssertTrue(lowVolGlasses.isLowVolume)
        XCTAssertEqual(lowVolGlasses.status, .yellow)
        XCTAssertEqual(poorNet.status, .red)
        XCTAssertTrue(poorLowVolReport.contains("Kính vừa đánh thức ổn định"))
        XCTAssertTrue(poorLowVolReport.contains("cảnh báo âm lượng rất nhỏ 4 phần trăm"))
        XCTAssertTrue(poorLowVolReport.contains("chưa có khóa Gemini sẵn sàng"))
        XCTAssertTrue(poorLowVolReport.contains("Hãy tăng âm lượng ngay"))
    }

    @MainActor
    func testConnectionHealthCheckServiceTriggersThreePulseHapticOnSilentTTS() async {
        var hapticPulses: [Int] = []
        let service = ConnectionHealthCheckService(
            glassesProbe: {
                GlassesHealthSnapshot(
                    connectionState: .ready, isRegistered: true, isConnected: true, isButtonLinkActive: true,
                    batteryPercent: 90, isCharging: false, thermalState: .nominal, hingeClosed: false,
                    didAutoResume: false, deviceID: "rb-meta-1"
                )
            },
            audioRouteProbe: {
                LivePlaybackRouteStatus(
                    target: .glassesBluetooth(portName: "Ray-Ban Meta", isA2DP: true),
                    outputVolume: 0.75, isLowVolume: false, isSessionActive: true,
                    activationErrorCode: nil, isBluetoothOutput: true, routeDescription: "Ray-Ban Meta"
                )
            },
            networkProbe: {
                NetworkProbeResult(
                    connectionKind: .wifi, tier: .t1Optimal, rttMs: 65, httpProtocol: .http3,
                    healthyAPIKeyCount: 2, totalAPIKeyCount: 2
                )
            },
            ttsSelfTest: { _ in
                SpeechSelfTestOutcome(
                    didStartAudio: false,
                    rebuildAttempts: 2,
                    usedDefaultVoiceFallback: true,
                    outputVolume: 0.75
                )
            },
            warningHapticTrigger: { pulses in
                hapticPulses.append(pulses)
            }
        )

        let report = await service.runHealthCheck()
        XCTAssertEqual(report.glassesAndAudio.status, .green)
        XCTAssertEqual(report.networkAndAPI.status, .green)
        XCTAssertEqual(report.speakerAndTTS.status, .red)
        XCTAssertEqual(report.overallStatus, .red)
        XCTAssertTrue(report.speakerAndTTS.triggeredWarningHaptic)
        XCTAssertEqual(hapticPulses, [3], "silent TTS self-test must trigger 3-pulse warning haptic")
    }

    // MARK: - 7. TTSService Dual-Lane `coalesceLatest`, Non-Preemption, `deliveryEpoch`, & Default Voice Fallback

    @MainActor
    func testTTSDualLaneCoalesceLatestReplacesStaleMilestonesWithoutBacklog() async {
        var driverRef: ScriptedSpeechDriver?
        let tts = TTSService(driverFactory: {
            let d = ScriptedSpeechDriver(index: 0, shouldStall: false, finishDelayNs: 60_000_000)
            driverRef = d
            return d
        }, observeSystemNotifications: false)
        tts.outputVolumeProvider = { 0.8 }

        let allDone = expectation(description: "coalesced status cues finished")
        tts.onSpeechEnded = { allDone.fulfill() }

        XCTAssertTrue(tts.speakStatusCue("Đã tải 25 phần trăm.", coalesceKey: "upload"))
        // Allow didStart to fire for 25% cue so it is actively speaking.
        try? await Task.sleep(nanoseconds: 15_000_000)

        // Rapid milestones arrive while 25% is speaking: 50% -> 75% -> Done.
        XCTAssertTrue(tts.speakStatusCue("Đã tải 50 phần trăm.", coalesceKey: "upload"))
        XCTAssertTrue(tts.speakStatusCue("Đã tải 75 phần trăm.", coalesceKey: "upload"))
        XCTAssertTrue(tts.speakStatusCue("Đã tải ảnh xong.", coalesceKey: "upload"))
        XCTAssertEqual(tts.pendingCoalescedStatusCueText, "Đã tải ảnh xong.")

        await fulfillment(of: [allDone], timeout: 2.0)

        XCTAssertEqual(driverRef?.spokenTexts, ["Đã tải 25 phần trăm.", "Đã tải ảnh xong."],
                       "50% and 75% stale milestones must be coalesced away — zero backlog!")
    }

    @MainActor
    func testTTSDeferredStatusCueNeverPreemptsActiveAnswerLane() {
        var driverRef: ScriptedSpeechDriver?
        let tts = TTSService(driverFactory: {
            let d = ScriptedSpeechDriver(index: 0, shouldStall: true)
            driverRef = d
            return d
        }, observeSystemNotifications: false)
        tts.startWatchdogSeconds = 10.0
        tts.outputVolumeProvider = { 0.8 }

        let piece = ScheduledUtterance(
            segmentID: 0, segmentIndex: 0, pieceIndex: 0,
            text: "Bước 1: Xét dấu.", isMath: false, languageCode: "vi", rate: 0.45, preDelay: 0, postDelay: 0
        )
        tts.speakPiece(piece)
        XCTAssertTrue(tts.isAnswerLaneActive)

        let spokenNow = tts.speakStatusCue("Mất sóng giữa chừng, đang nối tiếp.", coalesceKey: "network", deferUntilSegmentPause: true)
        XCTAssertFalse(spokenNow, "deferred cue must not speak over active answer")
        XCTAssertEqual(driverRef?.stopCount, 0, "NEVER call stop() on active answer lane!")

        // Coalesce newer alert with same key before next segment pause.
        _ = tts.speakStatusCue("Đã nhận xong toàn bộ lời giải.", coalesceKey: "network", deferUntilSegmentPause: true)
        XCTAssertEqual(tts.deferredStatusCueCount, 1)
        XCTAssertEqual(tts.consumeNextDeferredStatusCue(), "Đã nhận xong toàn bộ lời giải.")
        XCTAssertNil(tts.consumeNextDeferredStatusCue())
        tts.stop()
    }

    @MainActor
    func testTTSDeliveryEpochPreventsStaleReplayAndTwoStageDefaultVoiceFallback() async {
        // Part A: deliveryEpoch aborts recovery if stop() is called during route recovery await.
        var createdA: [ScriptedSpeechDriver] = []
        let ttsA = TTSService(driverFactory: {
            let d = ScriptedSpeechDriver(index: createdA.count, shouldStall: createdA.count == 0)
            createdA.append(d)
            return d
        }, observeSystemNotifications: false)
        ttsA.startWatchdogSeconds = 0.06
        ttsA.outputVolumeProvider = { 0.8 }

        ttsA.onNeedAudioRouteRecovery = {
            try? await Task.sleep(nanoseconds: 80_000_000)
            return AudioRouteVerification(
                target: .phoneSpeaker, isGlassesOrBluetoothOutput: false, activationErrorCode: nil, attemptsUsed: 1
            )
        }

        ttsA.speak("Đáp án cũ bị huỷ.", languageCode: "vi")
        // Wait for watchdog to enter recovery await, then call stop() to bump deliveryEpoch.
        try? await Task.sleep(nanoseconds: 100_000_000)
        ttsA.stop()
        try? await Task.sleep(nanoseconds: 120_000_000)

        XCTAssertFalse(ttsA.isSpeaking)
        if createdA.count >= 2 {
            XCTAssertTrue(createdA[1].spokenTexts.isEmpty, "deliveryEpoch guard must block stale utterance replay after stop()")
        }

        // Part B: 2-stage Answer-Silent Watchdog falls back to built-in default vi-VN voice on Attempt 2 (+3.6s).
        var createdB: [ScriptedSpeechDriver] = []
        let ttsB = TTSService(driverFactory: {
            let idx = createdB.count
            // Drivers 0 and 1 stall (simulating hung Linh Enhanced); Driver 2 succeeds on default voice!
            let d = ScriptedSpeechDriver(index: idx, shouldStall: idx < 2, finishDelayNs: 15_000_000)
            createdB.append(d)
            return d
        }, observeSystemNotifications: false)
        ttsB.startWatchdogSeconds = 0.06
        ttsB.maxRecoveryRetries = 2
        var lowVolWarnings: [Float] = []
        ttsB.outputVolumeProvider = { 0.02 }
        ttsB.onLowVolumeWarning = { lowVolWarnings.append($0) }

        let recovered = expectation(description: "recovered on default voice fallback")
        ttsB.onUtteranceFinished = { recovered.fulfill() }

        let piece = ScheduledUtterance(
            segmentID: 1, segmentIndex: 0, pieceIndex: 0,
            text: "Kết luận x bằng 2.", isMath: false, languageCode: "vi", rate: 0.45, preDelay: 0, postDelay: 0
        )
        ttsB.speakPiece(piece)

        await fulfillment(of: [recovered], timeout: 3.0)
        XCTAssertEqual(createdB.count, 3)
        XCTAssertTrue(ttsB.didFallbackToDefaultVoice, "Attempt 2 must fall back to built-in default vi-VN voice")
        XCTAssertEqual(ttsB.lastDeliveryResult, .recoveredAfterRebuild(attempts: 2))
        XCTAssertEqual(lowVolWarnings.count, 1, "volume < 0.05 must fire onLowVolumeWarning")
    }

    // MARK: - 8. ReadingEngine True Bookmark Pause/Resume 600ms Watchdog (§3C)

    @MainActor
    func testReadingEngineTrueBookmarkResumeWatchdogRecoversHungContinue() async {
        let synth = MockReadingSynthesizer()
        synth.simulateHungContinue = true
        let engine = ReadingEngine(synthesizer: synth)
        engine.resumeWatchdogSeconds = 0.08

        var routeRecoveries = 0
        engine.onNeedAudioRouteRecoveryForResume = {
            routeRecoveries += 1
        }

        let plan = ReadingPlan(
            turnID: UUID(),
            languageCode: "vi",
            answerType: .essay,
            segments: [
                ReadingSegment(id: 0, kind: .line(1), title: "Dòng 1", displayText: "Bước một.", speechText: "Bước một."),
                ReadingSegment(id: 1, kind: .line(2), title: "Dòng 2", displayText: "Bước hai.", speechText: "Bước hai.")
            ],
            isComplete: true
        )
        engine.start(plan: plan)
        XCTAssertEqual(engine.state, .reading)
        XCTAssertEqual(engine.interactionContext, .readingEssay)

        // Simulate word progress mid-piece, then pause to save exact bookmark.
        synth.onWordRange?(NSRange(location: 5, length: 3), synth.spokenPieces.last?.text ?? "")
        engine.pause()
        XCTAssertEqual(engine.state, .paused)
        XCTAssertEqual(engine.bookmark?.segmentIndex, 0)
        XCTAssertEqual(engine.bookmark?.pieceIndex, 0)
        XCTAssertEqual(engine.bookmark?.charOffset, 5)

        let countBeforeResume = synth.spokenPieces.count
        engine.resume()
        XCTAssertEqual(synth.continueCalls, 1)

        // Wait past the 80ms test resume watchdog; engine must recover live A2DP route & re-speak bookmarked piece!
        try? await Task.sleep(nanoseconds: 180_000_000)

        XCTAssertEqual(routeRecoveries, 1, "resume watchdog must re-activate live A2DP route")
        XCTAssertGreaterThan(synth.spokenPieces.count, countBeforeResume, "must seamlessly re-speak from bookmarked piece")
        XCTAssertEqual(synth.spokenPieces.last?.segmentIndex, 0)
        XCTAssertEqual(synth.spokenPieces.last?.pieceIndex, 0)

        // Verify localized repeat lead-in strictly matches plan.languageCode.
        XCTAssertEqual(ReadingEngine.localizedRepeatLeadIn(for: "vi"), "Đọc lại đáp án.")
        XCTAssertEqual(ReadingEngine.localizedRepeatLeadIn(for: "en"), "Repeating the answer.")
    }

    @MainActor
    func testTTSHandleMediaServicesResetReplaysAllQueuedAnswerPiecesAndIgnoresStalePause() async {
        var createdDrivers: [ScriptedSpeechDriver] = []
        let tts = TTSService(
            driverFactory: {
                let d = ScriptedSpeechDriver(index: createdDrivers.count, shouldStall: true)
                createdDrivers.append(d)
                return d
            },
            observeSystemNotifications: false
        )
        tts.startWatchdogSeconds = 10.0

        tts.speak("Câu một. Câu hai.", languageCode: "vi-VN")
        XCTAssertEqual(createdDrivers.count, 1)
        let originalUtterances = createdDrivers[0].spokenUtterances
        XCTAssertEqual(originalUtterances.count, 2)

        tts.handleMediaServicesReset()
        XCTAssertEqual(createdDrivers.count, 2, "mediaServicesWereReset must rebuild synthesizer")
        XCTAssertEqual(createdDrivers[1].spokenTexts.count, 2, "must replay head AND remaining queued answer pieces")

        // Stale didPause from a pre-reset utterance must not flip isPaused on the new active utterances.
        let dummySynth = AVSpeechSynthesizer()
        tts.speechSynthesizer(dummySynth, didPause: originalUtterances[0])
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(tts.isPaused, "stale didPause from inactive utterance must be ignored")
    }

    @MainActor
    func testConnectionHealthCheckCoalescesConcurrentCallsBeforeFirstReport() async {
        var probeInvocations = 0
        let service = ConnectionHealthCheckService(
            glassesProbe: {
                probeInvocations += 1
                try? await Task.sleep(nanoseconds: 80_000_000)
                return GlassesHealthSnapshot(
                    connectionState: .ready, isRegistered: true, isConnected: true, isButtonLinkActive: true,
                    batteryPercent: 85, isCharging: false, thermalState: .nominal, hingeClosed: false,
                    didAutoResume: false, deviceID: "rb-meta-1"
                )
            },
            audioRouteProbe: {
                LivePlaybackRouteStatus(
                    target: .glassesBluetooth(portName: "Ray-Ban Meta", isA2DP: true),
                    outputVolume: 0.7, isLowVolume: false, isSessionActive: true,
                    activationErrorCode: nil, isBluetoothOutput: true, routeDescription: "Ray-Ban Meta"
                )
            },
            networkProbe: {
                NetworkProbeResult(
                    connectionKind: .wifi,
                    tier: .t1Optimal,
                    rttMs: 42,
                    httpProtocol: .http3,
                    healthyAPIKeyCount: 1,
                    totalAPIKeyCount: 1
                )
            },
            ttsSelfTest: { _ in
                SpeechSelfTestOutcome(
                    didStartAudio: true,
                    rebuildAttempts: 0,
                    usedDefaultVoiceFallback: false,
                    outputVolume: 0.7
                )
            },
            warningHapticTrigger: { _ in }
        )

        XCTAssertNil(service.lastReport)
        async let first = service.runHealthCheck()
        async let second = service.runHealthCheck()
        let (r1, r2) = await (first, second)

        XCTAssertEqual(probeInvocations, 1, "concurrent first-run health checks must coalesce onto one in-flight task")
        XCTAssertEqual(r1, r2)
        XCTAssertFalse(service.isChecking)
    }
}

// OpenVision - SessionRecorder.swift
// Records the glasses point-of-view (video) plus the phone microphone (audio) into a single
// .mp4 and saves it to the Photos library (v4.0 C-05 concurrency-hardened, Lesson 1 preserved).
//
// Design notes:
//  • Video comes from the glasses stream as CMSampleBuffers (see GlassesManager.onVideoSampleBuffer),
//    muxed straight into an AVAssetWriter — no re-encode of the pixels beyond H.264.
//  • Audio reuses VoiceCommandService's single shared mic tap via `appendMicAudio` /
//    `isSharingVoiceCommandTap` (Lesson 1) with a guarded fallback engine only when needed.
//  • Both tracks are timestamped on ONE host clock so they stay in sync.
//  • All AVAssetWriter mutation happens on a private serial queue; mutable audio converters and
//    fallback engine state are explicitly lock-protected for SWIFT_STRICT_CONCURRENCY = targeted.

import Foundation
import AVFoundation
import Photos
import CoreMedia

enum RecorderError: LocalizedError {
    case inputUnavailable
    case tapFailed(String)

    var errorDescription: String? {
        switch self {
        case .inputUnavailable: return "Microphone input unavailable"
        case .tapFailed(let reason): return "Mic tap failed: \(reason)"
        }
    }
}

final class SessionRecorder: ObservableObject, @unchecked Sendable {

    static let shared = SessionRecorder()

    /// Whether a recording is currently in progress (published on the main thread for the UI).
    @Published private(set) var isRecording = false

    /// Thread-safe mirror for Core Audio render threads and `writerQueue` (fixes P1-7 / C-05 data races).
    private let stateLock = NSLock()
    private var _isRecordingAtomic = false
    private var _isSharingTapAtomic = false
    private var _onFinished: ((URL?) -> Void)?

    private var isRecordingSafe: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _isRecordingAtomic }
        set { stateLock.lock(); _isRecordingAtomic = newValue; stateLock.unlock() }
    }

    /// Called on the main thread after `stop()` finishes, with the saved asset URL (or nil on failure).
    var onFinished: ((URL?) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onFinished }
        set { stateLock.lock(); _onFinished = newValue; stateLock.unlock() }
    }

    // MARK: - Writer state (touched only on `writerQueue`)

    private let writerQueue = DispatchQueue(label: "com.openvision.session-recorder")
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var pixelAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioInput: AVAssetWriterInput?

    // MARK: - Playback (AI voice) track state — touched only on `writerQueue`

    private var playbackInput: AVAssetWriterInput?
    private var playbackCursor: CMTime = .zero
    private var speechIntervals: [CMTimeRange] = []
    private var didCapturePlayback = false
    private var silencePump: DispatchSourceTimer?

    private let hostClock = CMClockGetHostTimeClock()
    private var sessionStart: CMTime?
    private var outputURL: URL?
    private var finished = false
    private var videoFrameCount = 0

    // MARK: - Audio capture (shared tap or own engine)

    /// True when we are sharing the mic tap from VoiceCommandService to avoid running a conflicting second AVAudioEngine.
    private var isSharingVoiceCommandTap: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _isSharingTapAtomic }
        set { stateLock.lock(); _isSharingTapAtomic = newValue; stateLock.unlock() }
    }

    private let micConvertLock = NSLock()
    private var micConverter: AVAudioConverter?
    private var micSourceFormat: AVAudioFormat?
    private var fallbackAudioConverter: AVAudioConverter?

    private let engineLock = NSLock()
    private var audioEngine = AVAudioEngine()
    private var configObserver: NSObjectProtocol?

    private var isVoiceCommandCapturing: Bool {
        VoiceCaptureTracker.shared.get()
    }

    private var playbackConverter: AVAudioConverter?
    private var playbackSourceFormat: AVAudioFormat?
    private let playbackConvertLock = NSLock()

    /// Canonical output format we feed to the writer: mono Int16, 44.1kHz.
    private let audioOutFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                               sampleRate: 44_100,
                                               channels: 1,
                                               interleaved: true)!

    private init() {}

    // MARK: - Public API

    /// Begin recording. Video frames must then be forwarded via `appendVideoSampleBuffer(_:)`.
    func start() throws {
        guard !isRecordingSafe else { return }

        let dir = FileManager.default.temporaryDirectory
        let name = "OpenVision-\(Int(CMClockGetTime(hostClock).seconds * 1000)).mp4"
        let url = dir.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: url)

        writerQueue.sync {
            self.outputURL = url
            self.writer = nil
            self.videoInput = nil
            self.pixelAdaptor = nil
            self.audioInput = nil
            self.playbackInput = nil
            self.playbackCursor = .zero
            self.speechIntervals = []
            self.didCapturePlayback = false
            self.silencePump?.cancel()
            self.silencePump = nil
            self.sessionStart = nil
            self.finished = false
            self.videoFrameCount = 0
        }

        playbackConvertLock.lock()
        playbackConverter = nil
        playbackSourceFormat = nil
        playbackConvertLock.unlock()

        micConvertLock.lock()
        micConverter = nil
        micSourceFormat = nil
        fallbackAudioConverter = nil
        micConvertLock.unlock()

        try startMic()
        isRecordingSafe = true

        DispatchQueue.main.async {
            self.isRecording = true
        }
        AppLog.info(.audio, "[Recorder] Started -> \(url.lastPathComponent)")
    }

    /// Stop recording, finalize the file, and save it to Photos. `onFinished` fires on the main
    /// thread with the saved URL (or nil on failure).
    func stop() {
        guard isRecordingSafe else { return }
        isRecordingSafe = false

        // Tear the mic down first so no more audio is enqueued.
        if isSharingVoiceCommandTap {
            isSharingVoiceCommandTap = false
        } else {
            teardownFallbackEngine()
        }

        DispatchQueue.main.async {
            self.isRecording = false
        }

        writerQueue.async {
            guard let writer = self.writer, !self.finished else {
                self.finish(url: nil)
                return
            }
            self.finished = true
            self.silencePump?.cancel()
            self.silencePump = nil
            self.videoInput?.markAsFinished()
            self.audioInput?.markAsFinished()
            self.playbackInput?.markAsFinished()
            let intervals = self.didCapturePlayback ? self.speechIntervals : []
            let savedURL = self.outputURL
            writer.finishWriting {
                if writer.status == .completed, let url = savedURL {
                    if intervals.isEmpty {
                        self.saveToPhotos(url)
                    } else {
                        Task { await self.mergeAndSave(rawURL: url, speechIntervals: intervals) }
                    }
                } else {
                    AppLog.error(.audio, "[Recorder] finishWriting failed: \(String(describing: writer.error))")
                    self.finish(url: nil)
                }
            }
        }
    }

    private func teardownFallbackEngine() {
        engineLock.lock()
        let observer = configObserver
        configObserver = nil
        let engine = audioEngine
        engineLock.unlock()

        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()

        micConvertLock.lock()
        fallbackAudioConverter = nil
        micConvertLock.unlock()
    }

    // MARK: - Merge (mic + AI voice -> one track, mic ducked while the assistant speaks)

    private func mergeAndSave(rawURL: URL, speechIntervals: [CMTimeRange]) async {
        let asset = AVURLAsset(url: rawURL)
        do {
            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            let audioTracks = try await asset.loadTracks(withMediaType: .audio)
            let duration = try await asset.load(.duration)
            guard let videoTrack = videoTracks.first, audioTracks.count >= 2 else {
                AppLog.info(.audio, "[Recorder] Merge skipped — unexpected track layout")
                saveToPhotos(rawURL)
                return
            }
            let micTrack = audioTracks[0]
            let voiceTrack = audioTracks[1]

            let composition = AVMutableComposition()
            let fullRange = CMTimeRange(start: .zero, duration: duration)
            guard let compVideo = composition.addMutableTrack(withMediaType: .video,
                                                              preferredTrackID: kCMPersistentTrackID_Invalid),
                  let compMic = composition.addMutableTrack(withMediaType: .audio,
                                                            preferredTrackID: kCMPersistentTrackID_Invalid),
                  let compVoice = composition.addMutableTrack(withMediaType: .audio,
                                                              preferredTrackID: kCMPersistentTrackID_Invalid) else {
                saveToPhotos(rawURL)
                return
            }
            try compVideo.insertTimeRange(fullRange, of: videoTrack, at: .zero)
            try compMic.insertTimeRange(CMTimeRange(start: .zero,
                                                    duration: try await micTrack.load(.timeRange).duration),
                                        of: micTrack, at: .zero)
            try compVoice.insertTimeRange(CMTimeRange(start: .zero,
                                                      duration: try await voiceTrack.load(.timeRange).duration),
                                          of: voiceTrack, at: .zero)
            compVideo.preferredTransform = try await videoTrack.load(.preferredTransform)

            let micParams = AVMutableAudioMixInputParameters(track: compMic)
            let ramp = CMTime(seconds: 0.15, preferredTimescale: 600)
            for interval in speechIntervals {
                let rampInStart = CMTimeMaximum(.zero, CMTimeSubtract(interval.start, ramp))
                micParams.setVolumeRamp(fromStartVolume: 1.0, toEndVolume: 0.25,
                                        timeRange: CMTimeRange(start: rampInStart, end: interval.start))
                micParams.setVolumeRamp(fromStartVolume: 0.25, toEndVolume: 1.0,
                                        timeRange: CMTimeRange(start: interval.end,
                                                               end: CMTimeAdd(interval.end, ramp)))
            }
            let voiceParams = AVMutableAudioMixInputParameters(track: compVoice)
            voiceParams.setVolume(1.0, at: .zero)
            let audioMix = AVMutableAudioMix()
            audioMix.inputParameters = [micParams, voiceParams]

            guard let export = AVAssetExportSession(asset: composition,
                                                    presetName: AVAssetExportPresetHighestQuality) else {
                saveToPhotos(rawURL)
                return
            }
            export.audioMix = audioMix
            let mergedURL = rawURL.deletingPathExtension().appendingPathExtension("merged.mp4")
            try? FileManager.default.removeItem(at: mergedURL)
            try await export.export(to: mergedURL, as: .mp4)
            AppLog.info(.audio, "[Recorder] Merged \(speechIntervals.count) speech interval(s) — mic ducked")
            try? FileManager.default.removeItem(at: rawURL)
            saveToPhotos(mergedURL)
        } catch {
            AppLog.warning(.audio, "[Recorder] Merge failed (\(error.localizedDescription)) — saving raw recording")
            saveToPhotos(rawURL)
        }
    }

    // MARK: - Video

    /// Forward a glasses video frame into the recording. Safe to call from the main actor.
    func appendVideoSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard isRecordingSafe else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let now = CMClockGetTime(hostClock)
        writerQueue.async {
            self.handleVideo(pixelBuffer: pixelBuffer, now: now)
        }
    }

    private func handleVideo(pixelBuffer: CVPixelBuffer, now: CMTime) {
        if writer == nil {
            createWriter(firstPixelBuffer: pixelBuffer, firstFrameTime: now)
        }
        guard let adaptor = pixelAdaptor, let input = videoInput,
              let start = sessionStart, input.isReadyForMoreMediaData else { return }
        let pts = CMTimeSubtract(now, start)
        adaptor.append(pixelBuffer, withPresentationTime: pts)

        videoFrameCount += 1
        if videoFrameCount % 150 == 0 {
            let availableMB = os_proc_available_memory() / (1024 * 1024)
            AppLog.debug(.audio, "[Recorder] jetsam headroom: \(availableMB) MB")
        }
    }

    private func createWriter(firstPixelBuffer: CVPixelBuffer, firstFrameTime: CMTime) {
        guard let url = outputURL,
              let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else {
            AppLog.error(.audio, "[Recorder] Failed to create AVAssetWriter")
            return
        }

        let width = CVPixelBufferGetWidth(firstPixelBuffer)
        let height = CVPixelBufferGetHeight(firstPixelBuffer)

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 4_000_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ]
        ]
        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true
        let srcAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: CVPixelBufferGetPixelFormatType(firstPixelBuffer)
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vInput,
                                                           sourcePixelBufferAttributes: srcAttrs)
        if writer.canAdd(vInput) { writer.add(vInput) }

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 96_000
        ]
        let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        aInput.expectsMediaDataInRealTime = true
        if writer.canAdd(aInput) { writer.add(aInput) }

        let pInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        pInput.expectsMediaDataInRealTime = true
        if writer.canAdd(pInput) { writer.add(pInput) }

        guard writer.startWriting() else {
            AppLog.error(.audio, "[Recorder] startWriting failed: \(String(describing: writer.error))")
            return
        }
        writer.startSession(atSourceTime: .zero)

        self.writer = writer
        self.videoInput = vInput
        self.pixelAdaptor = adaptor
        self.audioInput = aInput
        self.playbackInput = pInput
        self.sessionStart = firstFrameTime
        startSilencePump()
        AppLog.info(.audio, "[Recorder] Writer ready (\(width)x\(height))")
    }

    // MARK: - Playback audio (AI voice, captured digitally)

    func appendPlaybackAudio(_ buffer: AVAudioPCMBuffer, at when: AVAudioTime?) {
        guard isRecordingSafe, buffer.frameLength > 0 else { return }
        guard peakLevel(of: buffer) > 0.002 else { return }

        let time: CMTime
        if let when, when.isHostTimeValid {
            time = CMClockMakeHostTimeFromSystemUnits(when.hostTime)
        } else {
            time = CMClockGetTime(hostClock)
        }

        playbackConvertLock.lock()
        if playbackSourceFormat != buffer.format {
            playbackConverter = AVAudioConverter(from: buffer.format, to: audioOutFormat)
            playbackSourceFormat = buffer.format
        }
        guard let converter = playbackConverter else { playbackConvertLock.unlock(); return }

        let ratio = audioOutFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: audioOutFormat, frameCapacity: capacity) else {
            playbackConvertLock.unlock(); return
        }
        var supplied = false
        var convError: NSError?
        converter.convert(to: outBuffer, error: &convError) { _, statusPtr in
            if supplied { statusPtr.pointee = .noDataNow; return nil }
            supplied = true
            statusPtr.pointee = .haveData
            return buffer
        }
        playbackConvertLock.unlock()
        guard convError == nil, outBuffer.frameLength > 0 else { return }

        writerQueue.async {
            self.appendPlayback(outBuffer, at: time)
        }
    }

    @discardableResult
    private func fillSilence(upTo pts: CMTime, input: AVAssetWriterInput) -> Bool {
        var gap = CMTimeSubtract(pts, playbackCursor)
        while gap.seconds > 0.06 {
            guard input.isReadyForMoreMediaData else { return false }
            let chunkSeconds = min(gap.seconds, 1.0)
            let frames = AVAudioFrameCount(chunkSeconds * audioOutFormat.sampleRate)
            guard let silence = AVAudioPCMBuffer(pcmFormat: audioOutFormat, frameCapacity: frames) else { return false }
            silence.frameLength = frames
            guard let sample = makeAudioSampleBuffer(silence, pts: playbackCursor) else { return false }
            input.append(sample)
            playbackCursor = CMTimeAdd(playbackCursor,
                                       CMTime(value: CMTimeValue(frames), timescale: 44_100))
            gap = CMTimeSubtract(pts, playbackCursor)
        }
        return true
    }

    private func startSilencePump() {
        let timer = DispatchSource.makeTimerSource(queue: writerQueue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            guard let self, let input = self.playbackInput, let start = self.sessionStart,
                  !self.finished else { return }
            let elapsed = CMTimeSubtract(CMClockGetTime(self.hostClock), start)
            let target = CMTimeSubtract(elapsed, CMTime(seconds: 1.0, preferredTimescale: 600))
            if target > self.playbackCursor {
                self.fillSilence(upTo: target, input: input)
            }
        }
        timer.resume()
        silencePump = timer
    }

    private func peakLevel(of buffer: AVAudioPCMBuffer) -> Float {
        guard let channels = buffer.floatChannelData else { return 0 }
        let frames = Int(buffer.frameLength)
        var peak: Float = 0
        for ch in 0..<Int(buffer.format.channelCount) {
            let data = channels[ch]
            for i in 0..<frames {
                let v = abs(data[i])
                if v > peak { peak = v }
            }
        }
        return peak
    }

    private func appendPlayback(_ buffer: AVAudioPCMBuffer, at time: CMTime) {
        guard let input = playbackInput, let start = sessionStart, !finished else { return }

        var pts = CMTimeSubtract(time, start)
        if pts < .zero { pts = .zero }
        if pts < playbackCursor { pts = playbackCursor }

        guard fillSilence(upTo: pts, input: input),
              input.isReadyForMoreMediaData,
              let sample = makeAudioSampleBuffer(buffer, pts: playbackCursor) else { return }
        input.append(sample)
        let duration = CMTime(value: CMTimeValue(buffer.frameLength), timescale: 44_100)
        let end = CMTimeAdd(playbackCursor, duration)

        if var last = speechIntervals.last,
           CMTimeSubtract(playbackCursor, last.end).seconds < 0.5 {
            last.duration = CMTimeSubtract(end, last.start)
            speechIntervals[speechIntervals.count - 1] = last
        } else {
            speechIntervals.append(CMTimeRange(start: playbackCursor, end: end))
        }
        playbackCursor = end
        didCapturePlayback = true
    }

    // MARK: - Audio (Shared Tap or Standalone Engine — Lesson 1 Preserved)

    /// Receives live microphone buffers shared from VoiceCommandService to prevent running
    /// a conflicting second AVAudioEngine on bus 0.
    func appendMicAudio(_ buffer: AVAudioPCMBuffer) {
        guard isRecordingSafe, buffer.frameLength > 0 else { return }
        let now = CMClockGetTime(hostClock)

        micConvertLock.lock()
        if micSourceFormat != buffer.format {
            micConverter = AVAudioConverter(from: buffer.format, to: audioOutFormat)
            micSourceFormat = buffer.format
        }
        guard let converter = micConverter else {
            micConvertLock.unlock()
            return
        }

        let ratio = audioOutFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: audioOutFormat, frameCapacity: capacity) else {
            micConvertLock.unlock()
            return
        }

        var supplied = false
        var convError: NSError?
        converter.convert(to: outBuffer, error: &convError) { _, statusPtr in
            if supplied {
                statusPtr.pointee = .noDataNow
                return nil
            }
            supplied = true
            statusPtr.pointee = .haveData
            return buffer
        }
        micConvertLock.unlock()
        if let convError {
            AppLog.warning(.audio, "[Recorder] mic audio convert error: \(convError.localizedDescription)")
            return
        }
        guard outBuffer.frameLength > 0 else { return }

        writerQueue.async {
            self.appendAudio(outBuffer, now: now)
        }
    }

    /// Transition to shared VoiceCommandService tap if VoiceCommandService starts while recording.
    func switchToSharedMic() {
        guard isRecordingSafe, !isSharingVoiceCommandTap else { return }
        isSharingVoiceCommandTap = true
        teardownFallbackEngine()
        AppLog.info(.audio, "[Recorder] Transitioned to shared VoiceCommandService mic tap")
    }

    private func startMic() throws {
        // VoiceCommandService already taps the mic and forwards buffers via appendMicAudio.
        isSharingVoiceCommandTap = true
        if !isVoiceCommandCapturing {
            Task { @MainActor in
                try? VoiceCommandService.shared.startListening()
            }
        }
        AppLog.info(.audio, "[Recorder] Using shared microphone tap from VoiceCommandService")
    }

    private func registerConfigObserver() {
        engineLock.lock()
        let oldObserver = configObserver
        let engine = audioEngine
        engineLock.unlock()

        if let oldObserver {
            NotificationCenter.default.removeObserver(oldObserver)
        }

        let newObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine, queue: .main) { [weak self] _ in
                self?.restartMicAfterConfigChange()
        }

        engineLock.lock()
        configObserver = newObserver
        engineLock.unlock()
    }

    private func installMicTap() throws {
        engineLock.lock()
        let engine = audioEngine
        engineLock.unlock()

        let input = engine.inputNode
        input.removeTap(onBus: 0)
        let nativeFormat = input.outputFormat(forBus: 0)

        guard nativeFormat.sampleRate > 0, nativeFormat.channelCount > 0 else {
            throw RecorderError.inputUnavailable
        }

        micConvertLock.lock()
        fallbackAudioConverter = AVAudioConverter(from: nativeFormat, to: audioOutFormat)
        micConvertLock.unlock()

        if let reason = OVCatchException({ [weak self] in
            input.installTap(onBus: 0, bufferSize: 1024, format: nativeFormat) { buffer, _ in
                self?.handleMic(buffer)
            }
        }) {
            throw RecorderError.tapFailed(reason)
        }
        engine.prepare()
        try engine.start()
    }

    private func restartMicAfterConfigChange() {
        guard isRecordingSafe, !isSharingVoiceCommandTap else { return }
        if isVoiceCommandCapturing {
            isSharingVoiceCommandTap = true
            teardownFallbackEngine()
            AppLog.info(.audio, "[Recorder] Switched to shared VoiceCommandService tap on config change")
            return
        }
        teardownFallbackEngine()
        scheduleMicRearm(attempt: 1)
    }

    private func scheduleMicRearm(attempt: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.isRecordingSafe, !self.isSharingVoiceCommandTap else { return }
            if self.isVoiceCommandCapturing {
                self.isSharingVoiceCommandTap = true
                AppLog.info(.audio, "[Recorder] Switched to shared VoiceCommandService tap during re-arm")
                return
            }
            do {
                self.engineLock.lock()
                self.audioEngine = AVAudioEngine()
                self.engineLock.unlock()
                self.registerConfigObserver()
                try self.installMicTap()
                AppLog.info(.audio, "[Recorder] Mic re-armed after audio config change (attempt \(attempt))")
            } catch {
                AppLog.warning(.audio, "[Recorder] Mic re-arm attempt \(attempt) failed: \(error.localizedDescription)")
                if attempt < 3 {
                    self.scheduleMicRearm(attempt: attempt + 1)
                }
            }
        }
    }

    private func handleMic(_ buffer: AVAudioPCMBuffer) {
        let now = CMClockGetTime(hostClock)

        micConvertLock.lock()
        guard let converter = fallbackAudioConverter else {
            micConvertLock.unlock()
            return
        }
        let ratio = audioOutFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: audioOutFormat, frameCapacity: capacity) else {
            micConvertLock.unlock()
            return
        }

        var supplied = false
        var convError: NSError?
        converter.convert(to: outBuffer, error: &convError) { _, statusPtr in
            if supplied {
                statusPtr.pointee = .noDataNow
                return nil
            }
            supplied = true
            statusPtr.pointee = .haveData
            return buffer
        }
        micConvertLock.unlock()

        if let convError {
            AppLog.warning(.audio, "[Recorder] audio convert error: \(convError.localizedDescription)")
            return
        }
        guard outBuffer.frameLength > 0 else { return }

        writerQueue.async {
            self.appendAudio(outBuffer, now: now)
        }
    }

    private func appendAudio(_ buffer: AVAudioPCMBuffer, now: CMTime) {
        guard let input = audioInput, let start = sessionStart, !finished,
              input.isReadyForMoreMediaData else { return }
        var pts = CMTimeSubtract(now, start)
        if pts < .zero { pts = .zero }
        guard let sample = makeAudioSampleBuffer(buffer, pts: pts) else { return }
        input.append(sample)
    }

    private func makeAudioSampleBuffer(_ buffer: AVAudioPCMBuffer, pts: CMTime) -> CMSampleBuffer? {
        let frames = Int(buffer.frameLength)
        guard frames > 0, let channel = buffer.int16ChannelData else { return nil }
        let byteCount = frames * MemoryLayout<Int16>.size

        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer) == kCMBlockBufferNoErr,
            let block = blockBuffer else { return nil }

        let status = channel[0].withMemoryRebound(to: UInt8.self, capacity: byteCount) { ptr in
            CMBlockBufferReplaceDataBytes(with: ptr, blockBuffer: block,
                                          offsetIntoDestination: 0, dataLength: byteCount)
        }
        guard status == kCMBlockBufferNoErr else { return nil }

        let format = audioOutFormat.formatDescription
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 44_100),
                                        presentationTimeStamp: pts,
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: format,
            sampleCount: frames,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: [MemoryLayout<Int16>.size],
            sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }

    // MARK: - Save

    private func saveToPhotos(_ url: URL) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                AppLog.warning(.audio, "[Recorder] Photos permission denied")
                try? FileManager.default.removeItem(at: url)
                self.finish(url: nil)
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }) { success, error in
                try? FileManager.default.removeItem(at: url)
                if success {
                    AppLog.info(.audio, "[Recorder] Saved to Photos")
                    self.finish(url: url)
                } else {
                    AppLog.error(.audio, "[Recorder] Save failed: \(String(describing: error))")
                    self.finish(url: nil)
                }
            }
        }
    }

    private func finish(url: URL?) {
        let callback = onFinished
        DispatchQueue.main.async {
            callback?(url)
        }
    }
}

// OpenVision - SpeechActivityDetector.swift
// Thread-safe acoustic voice-activity detection (Silero VAD via CoreML) for end-of-turn.
// Fixes concurrency data races (P1-6): all shared state is synchronized under `lock`,
// Silero LSTM state resets on route changes, and the converted PCM buffer is reused to avoid
// heap allocations on the Core Audio real-time render thread.

import AVFoundation
import Foundation
import FluidAudio

final class SpeechActivityDetector: @unchecked Sendable {

    // MARK: - Events (delivered on the main actor)

    var onSpeechStart: (@MainActor () -> Void)?
    var onSpeechEnd: (@MainActor () -> Void)?

    // MARK: - State

    var isAvailable: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isAvailable
    }

    private let lock = NSLock()
    private var _isAvailable = false
    private var needsStateReset = false
    private var pending: [Float] = []
    private var converter: AVAudioConverter?
    private var converterInputFormat: AVAudioFormat?
    private var reusableOutBuffer: AVAudioPCMBuffer?

    private var vad: VadManager?
    private var chunks: AsyncStream<[Float]>.Continuation?
    private var consumerTask: Task<Void, Never>?

    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: Double(VadManager.sampleRate),
        channels: 1,
        interleaved: false
    )

    // MARK: - Lifecycle

    func start() async {
        guard consumerTask == nil else { return }

        let manager: VadManager
        do {
            // Threshold 0.6 keeps noisy 8 kHz glasses HFP speech classified as speech without early cut-off.
            manager = try await VadManager(config: VadConfig(defaultThreshold: 0.6))
        } catch {
            AppLog.warning(.voice, "[VAD] Unavailable, falling back to timer-based end-of-turn: \(error.localizedDescription)")
            markUnavailable()
            return
        }

        let (stream, continuation) = AsyncStream<[Float]>.makeStream(
            bufferingPolicy: .bufferingNewest(8)
        )
        markReady(manager: manager, continuation: continuation)
        AppLog.info(.voice, "[VAD] Ready — acoustic end-of-turn active (threshold 0.6)")

        consumerTask = Task { [weak self] in
            var state = await manager.makeStreamState()
            for await chunk in stream {
                guard !Task.isCancelled else { break }
                if let self, self.consumeStateResetFlag() {
                    state = await manager.makeStreamState()
                }
                do {
                    let result = try await manager.processStreamingChunk(chunk, state: state)
                    state = result.state
                    if let event = result.event {
                        await self?.deliver(event)
                    }
                } catch {
                    AppLog.warning(.voice, "[VAD] Chunk failed: \(error.localizedDescription)")
                }
            }
        }
    }

    func stop() {
        lock.lock()
        let continuation = chunks
        chunks = nil
        _isAvailable = false
        needsStateReset = false
        pending.removeAll()
        converter = nil
        converterInputFormat = nil
        reusableOutBuffer = nil
        lock.unlock()

        continuation?.finish()
        consumerTask?.cancel()
        consumerTask = nil
        vad = nil
    }

    func reset() {
        lock.lock()
        pending.removeAll()
        converter = nil
        converterInputFormat = nil
        reusableOutBuffer = nil
        needsStateReset = true
        lock.unlock()
    }

    // MARK: - Audio input (Core Audio render thread)

    func feed(_ buffer: AVAudioPCMBuffer) {
        guard let targetFormat else { return }
        lock.lock()
        let active = _isAvailable
        let continuation = chunks
        lock.unlock()
        guard active, let continuation else { return }

        guard let converted = convert(buffer, to: targetFormat) else { return }

        var ready: [[Float]] = []
        lock.lock()
        pending.append(contentsOf: converted)
        while pending.count >= VadManager.chunkSize {
            ready.append(Array(pending.prefix(VadManager.chunkSize)))
            pending.removeFirst(VadManager.chunkSize)
        }
        lock.unlock()

        for chunk in ready { continuation.yield(chunk) }
    }

    // MARK: - Private

    private func markUnavailable() {
        lock.lock()
        _isAvailable = false
        lock.unlock()
    }

    private func markReady(manager: VadManager, continuation: AsyncStream<[Float]>.Continuation) {
        lock.lock()
        vad = manager
        chunks = continuation
        _isAvailable = true
        needsStateReset = false
        lock.unlock()
    }

    private func consumeStateResetFlag() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let flag = needsStateReset
        needsStateReset = false
        return flag
    }

    @MainActor
    private func deliver(_ event: VadStreamEvent) {
        switch event.kind {
        case .speechStart:
            AppLog.debug(.voice, "[VAD] speechStart")
            onSpeechStart?()
        case .speechEnd:
            AppLog.debug(.voice, "[VAD] speechEnd")
            onSpeechEnd?()
        }
    }

    private func convert(_ buffer: AVAudioPCMBuffer, to target: AVAudioFormat) -> [Float]? {
        let ratio = target.sampleRate / max(1.0, buffer.format.sampleRate)
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard capacity > 0 else { return nil }

        lock.lock()
        if converterInputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: target)
            converterInputFormat = buffer.format
        }
        guard let converter else { lock.unlock(); return nil }

        if reusableOutBuffer == nil || (reusableOutBuffer?.frameCapacity ?? 0) < capacity {
            reusableOutBuffer = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity)
        }
        guard let out = reusableOutBuffer else { lock.unlock(); return nil }
        out.frameLength = 0

        var consumed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return buffer
        }

        let result: [Float]?
        if error == nil, out.frameLength > 0, let channel = out.floatChannelData?[0] {
            result = Array(UnsafeBufferPointer(start: channel, count: Int(out.frameLength)))
        } else {
            result = nil
        }
        lock.unlock()
        return result
    }
}

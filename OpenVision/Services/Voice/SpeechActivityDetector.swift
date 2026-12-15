// OpenVision - SpeechActivityDetector.swift
// Real-time-safe acoustic voice-activity detection (Silero VAD via CoreML) for end-of-turn (v4.0 A-02).
// - ZERO `NSLock`, ZERO `AVAudioConverter`, and ZERO heap allocations on the Core Audio render thread!
// - `feed(_:)` copies raw PCM samples in O(1) into `LockFreeAudioRingBuffer`.
// - Dedicated background consumer Task handles resampling (`AVAudioConverter`) and Silero VAD streaming.

@preconcurrency import AVFoundation
import Foundation
import Synchronization
import FluidAudio

private final class SpeechVADOnceFlag: @unchecked Sendable {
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

final class SpeechActivityDetector: @unchecked Sendable {

    // MARK: - Events (delivered on the main actor)

    var onSpeechStart: (@MainActor () -> Void)?
    var onSpeechEnd: (@MainActor () -> Void)?

    // MARK: - Lock-Free State

    var isAvailable: Bool {
        isActiveAtomic.load(ordering: .acquiring)
    }

    private let ringBuffer = LockFreeAudioRingBuffer(requestedCapacity: 32_768)
    private let isActiveAtomic = Atomic<Bool>(false)
    private let resetRequestedAtomic = Atomic<Bool>(false)

    private var consumerTask: Task<Void, Never>?
    private var vad: VadManager?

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
            isActiveAtomic.store(false, ordering: .releasing)
            return
        }

        vad = manager
        ringBuffer.reset()
        resetRequestedAtomic.store(false, ordering: .relaxed)
        isActiveAtomic.store(true, ordering: .releasing)
        AppLog.info(.voice, "[VAD] Ready — lock-free SPSC ring buffer + acoustic end-of-turn active (threshold 0.6)")

        let target = targetFormat
        consumerTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.runConsumerLoop(manager: manager, targetFormat: target)
        }
    }

    func stop() {
        isActiveAtomic.store(false, ordering: .releasing)
        consumerTask?.cancel()
        consumerTask = nil
        ringBuffer.reset()
        resetRequestedAtomic.store(false, ordering: .relaxed)
        vad = nil
    }

    func reset() {
        resetRequestedAtomic.store(true, ordering: .releasing)
    }

    // MARK: - Audio Input (Core Audio Real-Time Render Thread — O(1), Zero Locks, Zero Allocations)

    func feed(_ buffer: AVAudioPCMBuffer) {
        guard isActiveAtomic.load(ordering: .acquiring) else { return }
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return }

        ringBuffer.updateSampleRate(buffer.format.sampleRate)
        if let floatData = buffer.floatChannelData?[0] {
            ringBuffer.write(from: floatData, count: frames)
        } else if let int16Data = buffer.int16ChannelData?[0] {
            ringBuffer.write(fromInt16: int16Data, count: frames)
        }
    }

    // MARK: - Background Consumer Loop (Owns AVAudioConverter & Silero VAD State Exclusively)

    private func runConsumerLoop(manager: VadManager, targetFormat: AVAudioFormat?) async {
        guard let targetFormat else { return }
        let targetRate = Int(targetFormat.sampleRate.rounded())
        let readBlockSize = 2048
        var scratch = [Float](repeating: 0, count: readBlockSize)
        var pending: [Float] = []
        pending.reserveCapacity(VadManager.chunkSize * 4)

        var converter: AVAudioConverter?
        var converterSourceRate: Int = 0
        var reusableInBuffer: AVAudioPCMBuffer?
        var reusableOutBuffer: AVAudioPCMBuffer?
        var state = await manager.makeStreamState()

        while !Task.isCancelled && isActiveAtomic.load(ordering: .acquiring) {
            if resetRequestedAtomic.exchange(false, ordering: .acquiringAndReleasing) {
                ringBuffer.discardAllUnread()
                pending.removeAll(keepingCapacity: true)
                converter = nil
                converterSourceRate = 0
                reusableInBuffer = nil
                reusableOutBuffer = nil
                state = await manager.makeStreamState()
            }

            let readCount = scratch.withUnsafeMutableBufferPointer { ptr -> Int in
                guard let base = ptr.baseAddress else { return 0 }
                return ringBuffer.read(into: base, maxCount: readBlockSize)
            }

            guard readCount > 0 else {
                // 15 ms idle sleep: ~0% CPU when quiet, well under 32 ms Silero VAD frame period.
                try? await Task.sleep(nanoseconds: 15_000_000)
                continue
            }

            let sourceRate = ringBuffer.sampleRateHz
            guard sourceRate > 0 else { continue }

            if sourceRate == targetRate {
                pending.append(contentsOf: scratch[0..<readCount])
            } else {
                if converter == nil || converterSourceRate != sourceRate {
                    if let sourceFormat = AVAudioFormat(
                        commonFormat: .pcmFormatFloat32,
                        sampleRate: Double(sourceRate),
                        channels: 1,
                        interleaved: false
                    ) {
                        converter = AVAudioConverter(from: sourceFormat, to: targetFormat)
                        converterSourceRate = sourceRate
                        reusableInBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(readBlockSize))
                        let ratio = Double(targetRate) / Double(sourceRate)
                        let outCap = AVAudioFrameCount(Double(readBlockSize) * ratio) + 512
                        reusableOutBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap)
                    }
                }

                if let converter, let inBuf = reusableInBuffer, let outBuf = reusableOutBuffer,
                   let inPtr = inBuf.floatChannelData?[0] {
                    inBuf.frameLength = AVAudioFrameCount(readCount)
                    scratch.withUnsafeBufferPointer { src in
                        if let srcBase = src.baseAddress {
                            inPtr.update(from: srcBase, count: readCount)
                        }
                    }
                    outBuf.frameLength = 0
                    let once = SpeechVADOnceFlag()
                    var convError: NSError?
                    converter.convert(to: outBuf, error: &convError) { _, status in
                        guard once.takeOnce() else {
                            status.pointee = .noDataNow
                            return nil
                        }
                        status.pointee = .haveData
                        return inBuf
                    }
                    if convError == nil, outBuf.frameLength > 0, let outPtr = outBuf.floatChannelData?[0] {
                        let outCount = Int(outBuf.frameLength)
                        pending.append(contentsOf: UnsafeBufferPointer(start: outPtr, count: outCount))
                    }
                }
            }

            while pending.count >= VadManager.chunkSize {
                guard !Task.isCancelled else { break }
                let chunk = Array(pending.prefix(VadManager.chunkSize))
                pending.removeFirst(VadManager.chunkSize)
                do {
                    let result = try await manager.processStreamingChunk(chunk, state: state)
                    state = result.state
                    if let event = result.event {
                        await deliver(event)
                    }
                } catch {
                    AppLog.warning(.voice, "[VAD] Chunk failed: \(error.localizedDescription)")
                }
            }
        }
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
}

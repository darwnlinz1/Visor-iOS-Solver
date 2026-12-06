// OpenVision - LockFreeAudioRingBuffer.swift
// Real-time-safe Single-Producer Single-Consumer (SPSC) lock-free ring buffer for Float32 PCM audio (v4.0 A-02).
// Uses Swift Synchronization `Atomic<Int>` with acquire/release ordering and power-of-two masking:
// - ZERO `NSLock`, ZERO `os_unfair_lock`, ZERO heap allocations on the Core Audio render thread.
// - Producer (`write`) and Consumer (`read`) operate concurrently with deterministic FIFO ordering.

import Foundation
import Synchronization

final class LockFreeAudioRingBuffer: @unchecked Sendable {
    /// Actual buffer capacity (always a power of two >= 1024).
    let capacity: Int
    private let mask: Int
    private let storage: UnsafeMutableBufferPointer<Float>

    private let writePosition = Atomic<Int>(0)
    private let readPosition = Atomic<Int>(0)
    private let droppedSamples = Atomic<Int>(0)
    private let lastSampleRate = Atomic<Int>(0)

    /// Creates a lock-free SPSC ring buffer rounded up to the next power of two (default 32,768 samples).
    init(requestedCapacity: Int = 32_768) {
        let powerOfTwo = Self.nextPowerOfTwo(max(1024, requestedCapacity))
        self.capacity = powerOfTwo
        self.mask = powerOfTwo - 1
        self.storage = UnsafeMutableBufferPointer<Float>.allocate(capacity: powerOfTwo)
        self.storage.initialize(repeating: 0)
    }

    deinit {
        storage.deallocate()
    }

    // MARK: - Lock-Free Telemetry

    /// Number of samples currently available for the consumer to read.
    var availableToRead: Int {
        let write = writePosition.load(ordering: .acquiring)
        let read = readPosition.load(ordering: .relaxed)
        return max(0, min(capacity, write &- read))
    }

    /// Number of free sample slots available for the producer to write.
    var availableToWrite: Int {
        let write = writePosition.load(ordering: .relaxed)
        let read = readPosition.load(ordering: .acquiring)
        return max(0, capacity - (write &- read))
    }

    /// Total samples dropped due to consumer backpressure since init/reset.
    var droppedCount: Int {
        droppedSamples.load(ordering: .relaxed)
    }

    /// Most recent sample rate observed by the producer (0 if none written yet).
    var sampleRateHz: Int {
        lastSampleRate.load(ordering: .relaxed)
    }

    func updateSampleRate(_ sampleRate: Double) {
        let rounded = Int(sampleRate.rounded())
        if rounded > 0 {
            lastSampleRate.store(rounded, ordering: .relaxed)
        }
    }

    // MARK: - Producer API (Core Audio Real-Time Thread — O(1), Zero Locks, Zero Allocations)

    /// Copies up to `count` Float32 samples from `source` into the ring buffer.
    /// Returns the number of samples actually written (any overflow is counted in `droppedCount`).
    @discardableResult
    func write(from source: UnsafePointer<Float>, count: Int) -> Int {
        guard count > 0, let base = storage.baseAddress else { return 0 }

        let write = writePosition.load(ordering: .relaxed)
        let read = readPosition.load(ordering: .acquiring)
        let used = write &- read
        let free = capacity - used
        guard free > 0 else {
            _ = droppedSamples.wrappingAdd(count, ordering: .relaxed)
            return 0
        }

        let toWrite = min(count, free)
        if toWrite < count {
            _ = droppedSamples.wrappingAdd(count - toWrite, ordering: .relaxed)
        }

        let startIndex = write & mask
        let firstPart = min(toWrite, capacity - startIndex)
        base.advanced(by: startIndex).update(from: source, count: firstPart)

        let secondPart = toWrite - firstPart
        if secondPart > 0 {
            base.update(from: source.advanced(by: firstPart), count: secondPart)
        }

        writePosition.store(write &+ toWrite, ordering: .releasing)
        return toWrite
    }

    /// Converts and copies Int16 PCM samples (e.g., Bluetooth HFP buffers) directly into the ring buffer
    /// with zero heap allocation and zero locks.
    @discardableResult
    func write(fromInt16 source: UnsafePointer<Int16>, count: Int) -> Int {
        guard count > 0, let base = storage.baseAddress else { return 0 }

        let write = writePosition.load(ordering: .relaxed)
        let read = readPosition.load(ordering: .acquiring)
        let used = write &- read
        let free = capacity - used
        guard free > 0 else {
            _ = droppedSamples.wrappingAdd(count, ordering: .relaxed)
            return 0
        }

        let toWrite = min(count, free)
        if toWrite < count {
            _ = droppedSamples.wrappingAdd(count - toWrite, ordering: .relaxed)
        }

        let scale: Float = 1.0 / 32768.0
        var writeCursor = write
        for i in 0..<toWrite {
            base[writeCursor & mask] = Float(source[i]) * scale
            writeCursor &+= 1
        }

        writePosition.store(write &+ toWrite, ordering: .releasing)
        return toWrite
    }

    /// Convenience producer overload for Swift arrays (used in unit tests).
    @discardableResult
    func write(_ samples: [Float]) -> Int {
        samples.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return 0 }
            return write(from: base, count: ptr.count)
        }
    }

    // MARK: - Consumer API (Background Worker Thread — O(1), Zero Locks)

    /// Reads up to `maxCount` Float32 samples into `destination`. Returns number of samples read.
    @discardableResult
    func read(into destination: UnsafeMutablePointer<Float>, maxCount: Int) -> Int {
        guard maxCount > 0, let base = storage.baseAddress else { return 0 }

        let read = readPosition.load(ordering: .relaxed)
        let write = writePosition.load(ordering: .acquiring)
        let available = write &- read
        guard available > 0 else { return 0 }

        let toRead = min(maxCount, available)
        let startIndex = read & mask
        let firstPart = min(toRead, capacity - startIndex)
        destination.update(from: base.advanced(by: startIndex), count: firstPart)

        let secondPart = toRead - firstPart
        if secondPart > 0 {
            destination.advanced(by: firstPart).update(from: base, count: secondPart)
        }

        readPosition.store(read &+ toRead, ordering: .releasing)
        return toRead
    }

    /// Convenience consumer overload returning a freshly sized `[Float]` slice.
    func read(maxCount: Int) -> [Float] {
        guard maxCount > 0 else { return [] }
        let available = availableToRead
        let count = min(maxCount, available)
        guard count > 0 else { return [] }
        var output = [Float](repeating: 0, count: count)
        let actual = output.withUnsafeMutableBufferPointer { ptr -> Int in
            guard let base = ptr.baseAddress else { return 0 }
            return read(into: base, maxCount: count)
        }
        if actual < output.count {
            output.removeLast(output.count - actual)
        }
        return output
    }

    /// Consumer-side discard of all currently buffered samples (safe to call from consumer or when stopped).
    func discardAllUnread() {
        let write = writePosition.load(ordering: .acquiring)
        readPosition.store(write, ordering: .releasing)
    }

    /// Full reset when both producer and consumer are stopped.
    func reset() {
        writePosition.store(0, ordering: .sequentiallyConsistent)
        readPosition.store(0, ordering: .sequentiallyConsistent)
        droppedSamples.store(0, ordering: .relaxed)
        lastSampleRate.store(0, ordering: .relaxed)
    }

    private static func nextPowerOfTwo(_ value: Int) -> Int {
        var n = 1
        while n < value && n < (Int.max / 2) {
            n <<= 1
        }
        return n
    }
}

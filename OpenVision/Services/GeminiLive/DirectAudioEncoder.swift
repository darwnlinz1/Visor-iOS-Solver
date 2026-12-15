// OpenVision - DirectAudioEncoder.swift
// Hardware 16-24 kbps AAC-LC (.m4a) encoder (v4.0) replacing raw 256 kbps WAV (~16x lighter).
// Runs strictly inside an actor off the Core Audio real-time render thread.

import Foundation
@preconcurrency import AVFoundation

private final class DirectAudioOnceFlag: @unchecked Sendable {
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

public enum DirectAudioEncoderError: LocalizedError, Sendable {
    case noActiveSession
    case emptyAudio
    case invalidPCMFormat
    case writerInitializationFailed(String)
    case encodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noActiveSession: return "Chưa bắt đầu phiên nén âm thanh."
        case .emptyAudio: return "Không có dữ liệu âm thanh để mã hóa."
        case .invalidPCMFormat: return "Định dạng PCM đầu vào không hợp lệ."
        case .writerInitializationFailed(let detail): return "Không thể khởi tạo bộ mã hóa AAC: \(detail)"
        case .encodingFailed(let detail): return "Lỗi mã hóa AAC (.m4a): \(detail)"
        }
    }
}

public actor DirectAudioEncoder {
    public static let minBitrateBps = 16_000
    public static let maxBitrateBps = 24_000
    public static let defaultSampleRate: Double = 16_000

    private var activeFileURL: URL?
    private var activeAudioFile: AVAudioFile?
    private var activeBitrateBps: Int = 20_000
    private var activeSampleRate: Double = DirectAudioEncoder.defaultSampleRate
    private var totalFramesWritten: AVAudioFramePosition = 0
    private var converter: AVAudioConverter?
    private var converterInputFormat: AVAudioFormat?

    public init() {}

    /// Recommended AAC-LC bitrate by network tier (16-24 kbps mono 16 kHz).
    public static func recommendedBitrate(for tier: NetworkTier) -> Int {
        switch tier {
        case .optimal: return 24_000
        case .fair: return 16_000
        case .poor, .extreme, .offline: return 16_000
        }
    }

    /// Starts an incremental hardware AAC-LC `.m4a` encoding session off the audio render thread.
    public func startSession(
        bitrateBps: Int = 20_000,
        sampleRate: Double = DirectAudioEncoder.defaultSampleRate
    ) throws {
        cancelSession()
        let clampedBitrate = min(Self.maxBitrateBps, max(Self.minBitrateBps, bitrateBps))
        let clampedRate = sampleRate >= 8_000 ? sampleRate : Self.defaultSampleRate

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ov_audio_\(UUID().uuidString).m4a")
        let settings = Self.aacSettings(sampleRate: clampedRate, bitrateBps: clampedBitrate)

        do {
            let file = try AVAudioFile(
                forWriting: tempURL,
                settings: settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            SettingsSecrets.applyFileProtection(to: tempURL)
            self.activeFileURL = tempURL
            self.activeAudioFile = file
            self.activeBitrateBps = clampedBitrate
            self.activeSampleRate = clampedRate
            self.totalFramesWritten = 0
            self.converter = nil
            self.converterInputFormat = nil
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw DirectAudioEncoderError.writerInitializationFailed(error.localizedDescription)
        }
    }

    /// Appends raw 16-bit signed little-endian mono PCM bytes into the active `.m4a` encoder.
    public func appendPCM16Mono(_ pcmData: Data, sampleRate: Double = DirectAudioEncoder.defaultSampleRate) throws {
        guard !pcmData.isEmpty else { return }
        let frameCount = pcmData.count / MemoryLayout<Int16>.stride
        guard frameCount > 0,
              let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 1,
                interleaved: false
              ),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let dst = buffer.floatChannelData?[0] else {
            throw DirectAudioEncoderError.invalidPCMFormat
        }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        pcmData.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            let scale: Float = 1.0 / 32768.0
            for i in 0..<frameCount {
                dst[i] = Float(samples[i]) * scale
            }
        }
        try appendPCMBuffer(buffer)
    }

    /// Appends `Sendable` mono Float32 PCM samples (e.g., drained from a lock-free SPSC ring buffer).
    public func appendFloat32Mono(_ samples: [Float], sampleRate: Double = DirectAudioEncoder.defaultSampleRate) throws {
        guard !samples.isEmpty else { return }
        guard let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 1,
                interleaved: false
              ),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let dst = buffer.floatChannelData?[0] else {
            throw DirectAudioEncoderError.invalidPCMFormat
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            guard let base = src.baseAddress else { return }
            dst.update(from: base, count: samples.count)
        }
        try appendPCMBuffer(buffer)
    }

    /// Appends an `AVAudioPCMBuffer` (copied off the real-time render thread) to the active `.m4a` writer.
    public func appendPCMBuffer(_ buffer: AVAudioPCMBuffer) throws {
        guard let file = activeAudioFile else {
            throw DirectAudioEncoderError.noActiveSession
        }
        guard buffer.frameLength > 0 else { return }

        let targetFormat = file.processingFormat
        let bufferToWrite: AVAudioPCMBuffer
        if buffer.format.sampleRate == targetFormat.sampleRate,
           buffer.format.channelCount == targetFormat.channelCount,
           buffer.format.commonFormat == targetFormat.commonFormat,
           buffer.format.isInterleaved == targetFormat.isInterleaved {
            bufferToWrite = buffer
        } else {
            bufferToWrite = try convert(buffer: buffer, to: targetFormat)
        }

        guard bufferToWrite.frameLength > 0 else { return }
        do {
            try file.write(from: bufferToWrite)
            totalFramesWritten += AVAudioFramePosition(bufferToWrite.frameLength)
        } catch {
            throw DirectAudioEncoderError.encodingFailed(error.localizedDescription)
        }
    }

    /// Finalizes the `.m4a` container, reads the compressed AAC-LC bytes, and cleans up temp storage.
    public func finishSession() throws -> EncodedAudioPayload {
        guard let fileURL = activeFileURL, activeAudioFile != nil else {
            throw DirectAudioEncoderError.noActiveSession
        }
        let frames = totalFramesWritten
        let rate = activeSampleRate
        let bitrate = activeBitrateBps

        // Release AVAudioFile first so the MPEG-4 container moov atom flushes cleanly to disk.
        activeAudioFile = nil
        activeFileURL = nil
        converter = nil
        converterInputFormat = nil
        totalFramesWritten = 0

        defer { try? FileManager.default.removeItem(at: fileURL) }

        guard frames > 0 else {
            throw DirectAudioEncoderError.emptyAudio
        }
        let encodedData: Data
        do {
            encodedData = try Data(contentsOf: fileURL)
        } catch {
            throw DirectAudioEncoderError.encodingFailed(error.localizedDescription)
        }
        guard !encodedData.isEmpty else {
            throw DirectAudioEncoderError.emptyAudio
        }

        let duration = Double(frames) / max(1.0, rate)
        AppLog.debug(
            .audio,
            "DirectAudioEncoder finished AAC-LC .m4a: \(encodedData.count) B (\(String(format: "%.1f", duration))s @ \(bitrate / 1000) kbps)"
        )
        return EncodedAudioPayload(
            data: encodedData,
            mimeType: "audio/m4a",
            durationSeconds: duration,
            bitrateBps: bitrate
        )
    }

    /// Cancels and deletes any in-progress temporary file.
    public func cancelSession() {
        let url = activeFileURL
        activeAudioFile = nil
        activeFileURL = nil
        converter = nil
        converterInputFormat = nil
        totalFramesWritten = 0
        if let url {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// One-shot helper encoding raw 16-bit signed mono PCM data into hardware 16-24 kbps AAC-LC `.m4a`.
    public func encodePCM16Mono(
        _ pcmData: Data,
        sampleRate: Double = DirectAudioEncoder.defaultSampleRate,
        bitrateBps: Int = 20_000
    ) throws -> EncodedAudioPayload {
        guard !pcmData.isEmpty else { throw DirectAudioEncoderError.emptyAudio }
        try startSession(bitrateBps: bitrateBps, sampleRate: sampleRate)
        do {
            try appendPCM16Mono(pcmData, sampleRate: sampleRate)
            return try finishSession()
        } catch {
            cancelSession()
            throw error
        }
    }

    // MARK: - Private Helpers

    private static func aacSettings(sampleRate: Double, bitrateBps: Int) -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: bitrateBps,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue
        ]
    }

    private func convert(buffer: AVAudioPCMBuffer, to targetFormat: AVAudioFormat) throws -> AVAudioPCMBuffer {
        if converter == nil || converterInputFormat != buffer.format {
            guard let newConverter = AVAudioConverter(from: buffer.format, to: targetFormat) else {
                throw DirectAudioEncoderError.invalidPCMFormat
            }
            converter = newConverter
            converterInputFormat = buffer.format
        }
        guard let converter else {
            throw DirectAudioEncoderError.invalidPCMFormat
        }

        let ratio = targetFormat.sampleRate / max(1.0, buffer.format.sampleRate)
        let outCapacity = max(1, AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 16)
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else {
            throw DirectAudioEncoderError.encodingFailed("Failed to allocate conversion PCM buffer")
        }

        let once = DirectAudioOnceFlag()
        var convError: NSError?
        let status = converter.convert(to: outputBuffer, error: &convError) { _, outStatus in
            guard once.takeOnce() else {
                outStatus.pointee = .noDataNow
                return nil
            }
            outStatus.pointee = .haveData
            return buffer
        }
        if status == .error, let convError {
            throw DirectAudioEncoderError.encodingFailed(convError.localizedDescription)
        }
        return outputBuffer
    }
}

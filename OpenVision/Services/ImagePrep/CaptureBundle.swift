// OpenVision - CaptureBundle.swift
// Shared Sendable value types for v4.0 zero-quality-loss capture, network tiering,
// multi-page CaptureBundle (1..4 pages), and encoded AAC audio payloads.

import Foundation
import CryptoKit

/// Monotonic turn identifier preventing stale async completions from mutating newer turns.
public struct TurnEpoch: Hashable, Comparable, Codable, Sendable {
    public let value: UInt64

    public init(value: UInt64) {
        self.value = value
    }

    public init(_ value: UInt64 = 0) {
        self.value = value
    }

    public func next() -> TurnEpoch {
        TurnEpoch(value: value &+ 1)
    }

    public static func < (lhs: TurnEpoch, rhs: TurnEpoch) -> Bool {
        lhs.value < rhs.value
    }
}

/// 5-tier live network classification (`T1` optimal through `T5` offline).
/// Note: Under v4.0 Zero-Quality-Loss rules, image pixel quality is NEVER reduced on T1..T4;
/// tiers control transport strategy, audio bitrate/local STT, thinking depth, and outbox queuing.
public enum NetworkTier: Int, Codable, Comparable, CaseIterable, Sendable {
    case optimal = 1
    case fair = 2
    case poor = 3
    case extreme = 4
    case offline = 5

    public static func < (lhs: NetworkTier, rhs: NetworkTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var shortCode: String {
        "T\(rawValue)"
    }

    public var displayNameVietnamese: String {
        switch self {
        case .optimal: return "Tốt"
        case .fair: return "Trung bình"
        case .poor: return "Yếu"
        case .extreme: return "Rất yếu"
        case .offline: return "Mất mạng"
        }
    }
}

/// Origin of a captured photo frame.
public enum PhotoSource: String, Codable, Equatable, Sendable {
    case streamStill1440p
    case cameraPhoto12MP
    case metaAlbum
    case phoneCamera
    case importedFile
}

/// Pixel dimensions of the untouched native image.
public struct PixelSize: Codable, Equatable, Sendable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = max(0, width)
        self.height = max(0, height)
    }

    public var maxDimension: Int {
        max(width, height)
    }
}

/// Outcome of the local zero-bandwidth image quality gate.
public enum ImageQualityVerdict: String, Codable, Equatable, Sendable {
    case pass
    case warnLowDPI
    case warnGlare
    case warnDark
    case rejectBlurry
}

/// Local optical inspection results computed on a 512px luminance proxy (<60ms, <30 MB RAM).
public struct ImageQualityReport: Codable, Equatable, Sendable {
    public let laplacianVariance: Double
    public let clippedHighlightRatio: Double
    public let meanLuminance: Double
    public let medianTextLineHeightPx: Double?
    public let detectedTextLineCount: Int
    public let verdict: ImageQualityVerdict
    public let warningMessageVietnamese: String?

    public init(
        laplacianVariance: Double,
        clippedHighlightRatio: Double,
        meanLuminance: Double,
        medianTextLineHeightPx: Double?,
        detectedTextLineCount: Int = 0,
        verdict: ImageQualityVerdict,
        warningMessageVietnamese: String? = nil
    ) {
        self.laplacianVariance = laplacianVariance
        self.clippedHighlightRatio = clippedHighlightRatio
        self.meanLuminance = meanLuminance
        self.medianTextLineHeightPx = medianTextLineHeightPx
        self.detectedTextLineCount = detectedTextLineCount
        self.verdict = verdict
        self.warningMessageVietnamese = warningMessageVietnamese
    }

    public var isAcceptable: Bool {
        verdict != .rejectBlurry
    }
}

/// A single full-quality page stored on disk in `tmp/roi-vault/` (0 MB retained in RAM).
public struct PreparedPage: Identifiable, Codable, Equatable, Sendable {
    public let pageID: UUID
    public let pageIndex: Int
    public let sha256: String
    public let dHash: String
    public let source: PhotoSource
    public let sourcePixelSize: PixelSize
    public let binaryFileURL: URL
    public let byteCount: Int
    public let originalByteCount: Int
    public let mimeType: String
    public let quality: ImageQualityReport
    public let localOCRPreview: String?

    public var id: UUID { pageID }

    public init(
        pageID: UUID = UUID(),
        pageIndex: Int,
        sha256: String,
        dHash: String,
        source: PhotoSource,
        sourcePixelSize: PixelSize,
        binaryFileURL: URL,
        byteCount: Int,
        originalByteCount: Int? = nil,
        mimeType: String,
        quality: ImageQualityReport,
        localOCRPreview: String? = nil
    ) {
        self.pageID = pageID
        self.pageIndex = max(1, pageIndex)
        self.sha256 = sha256
        self.dHash = dHash
        self.source = source
        self.sourcePixelSize = sourcePixelSize
        self.binaryFileURL = binaryFileURL
        self.byteCount = byteCount
        self.originalByteCount = originalByteCount ?? byteCount
        self.mimeType = mimeType
        self.quality = quality
        self.localOCRPreview = localOCRPreview
    }
}

/// An ordered collection of 1...4 full-quality pages belonging to one capture turn.
public struct CaptureBundle: Identifiable, Codable, Equatable, Sendable {
    public static let maxPages = 4

    public let bundleID: UUID
    public let epoch: TurnEpoch
    public let pages: [PreparedPage]
    public let createdAt: Date

    public var id: UUID { bundleID }

    public init(
        bundleID: UUID = UUID(),
        epoch: TurnEpoch = TurnEpoch(0),
        pages: [PreparedPage],
        createdAt: Date = Date()
    ) {
        self.bundleID = bundleID
        self.epoch = epoch
        self.pages = Array(pages.sorted { $0.pageIndex < $1.pageIndex }.prefix(Self.maxPages))
        self.createdAt = createdAt
    }

    public var totalByteCount: Int {
        pages.reduce(0) { $0 + $1.byteCount }
    }

    public var combinedSHA256: String {
        if pages.count == 1, let only = pages.first {
            return only.sha256
        }
        let joined = pages.map(\.sha256).joined(separator: ":")
        let digest = SHA256.hash(data: Data(joined.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Hardware-encoded 16-24 kbps AAC-LC `.m4a` voice payload (16x lighter than raw 256 kbps WAV).
public struct EncodedAudioPayload: Codable, Equatable, Sendable {
    public let data: Data
    public let mimeType: String
    public let durationSeconds: Double
    public let bitrateBps: Int

    public init(
        data: Data,
        mimeType: String = "audio/m4a",
        durationSeconds: Double,
        bitrateBps: Int = 20_000
    ) {
        self.data = data
        self.mimeType = mimeType
        self.durationSeconds = max(0, durationSeconds)
        self.bitrateBps = bitrateBps
    }
}

/// Complexity hint guiding thinking depth and complexity-gated `code_execution` SymPy checks.
public enum MathComplexityHint: String, Codable, Equatable, Sendable {
    case auto
    case quickMCQ
    case standardEssay
    case deepVerification
}

/// Actor contract for zero-quality-loss image validation and disk-vault storage.
public protocol ImagePreparing: Actor {
    /// Inspects sharpness/glare/DPI on a 512px proxy and losslessly strips JPEG EXIF/COM metadata.
    /// NEVER downscales resolution, NEVER lossy re-encodes, NEVER converts to grayscale.
    func prepareCapturedFrame(
        _ rawData: Data,
        source: PhotoSource,
        pageIndex: Int,
        bundleID: UUID,
        allowLosslessMarginCrop: Bool
    ) async throws -> PreparedPage

    func purgeExpiredVaultFiles(olderThan: TimeInterval) async
}

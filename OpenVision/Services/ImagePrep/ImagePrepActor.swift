// OpenVision - ImagePrepActor.swift
// Zero-quality-loss image quality gate, perceptual hashing, and disk-backed ROI vault (v4.0).
// - Runs signed `vImageConvolve_PlanarF` 3x3 Laplacian blur detection on a 512px luminance proxy
//   (NEVER `Planar8`, which clamps negative responses to 0).
// - Runs fast `VNRecognizeTextRequest(["vi-VT", "en-US"])` median text line-height DPI warning (<18px).
// - Strips JPEG EXIF/APP1/APP2/APP12/APP13/COM losslessly via `LosslessJPEGMetadataStripper`.
// - Stores untouched full-quality binary bytes in `tmp/roi-vault/` (0 MB retained in RAM, 10m TTL).
// - NEVER downscales, NEVER lossy re-encodes, NEVER converts upload image to grayscale.

import Foundation
import Accelerate
import CoreGraphics
import CryptoKit
import ImageIO
import Vision

public enum ImagePrepError: LocalizedError, Sendable {
    case emptyImageData
    case unreadableImage
    case vaultWriteFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyImageData: return "Dữ liệu ảnh rỗng."
        case .unreadableImage: return "Không thể đọc kích thước hoặc định dạng ảnh."
        case .vaultWriteFailed(let detail): return "Không thể lưu ảnh tạm vào đĩa: \(detail)"
        }
    }
}

public actor ImagePrepActor: ImagePreparing {
    public struct QualityThresholds: Sendable {
        public let minLaplacianVariance: Double
        public let maxClippedHighlightRatio: Double
        public let minMeanLuminance: Double
        public let minMedianLineHeightPx: Double

        public init(
            minLaplacianVariance: Double = 22.0,
            maxClippedHighlightRatio: Double = 0.25,
            minMeanLuminance: Double = 0.12,
            minMedianLineHeightPx: Double = 18.0
        ) {
            self.minLaplacianVariance = minLaplacianVariance
            self.maxClippedHighlightRatio = maxClippedHighlightRatio
            self.minMeanLuminance = minMeanLuminance
            self.minMedianLineHeightPx = minMedianLineHeightPx
        }

        public static let `default` = QualityThresholds()
    }

    public static let shared = ImagePrepActor()
    public static let defaultVaultTTL: TimeInterval = 600 // 10 minutes
    private static let proxyMaxPixelSize = 512

    private let vaultDirectoryURL: URL
    private let thresholds: QualityThresholds
    private let enableVisionDPICheck: Bool

    public init(
        vaultDirectoryURL: URL? = nil,
        thresholds: QualityThresholds = .default,
        enableVisionDPICheck: Bool = true
    ) {
        if let vaultDirectoryURL {
            self.vaultDirectoryURL = vaultDirectoryURL
        } else {
            self.vaultDirectoryURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("roi-vault", isDirectory: true)
        }
        self.thresholds = thresholds
        self.enableVisionDPICheck = enableVisionDPICheck
    }

    /// Inspects sharpness/glare/DPI on a 512px luminance proxy, strips JPEG metadata losslessly,
    /// computes SHA-256 + 64-bit dHash, and writes the full-quality binary directly to `tmp/roi-vault/`.
    public func prepareCapturedFrame(
        _ rawData: Data,
        source: PhotoSource,
        pageIndex: Int,
        bundleID: UUID,
        allowLosslessMarginCrop: Bool = false
    ) async throws -> PreparedPage {
        guard !rawData.isEmpty else {
            throw ImagePrepError.emptyImageData
        }

        // Note: `allowLosslessMarginCrop` is strictly reserved for opt-in lossless MCU crop (OFF by default).
        // Under v4.0 zero-quality-loss guarantee we NEVER downscale or lossy re-encode any image.
        _ = allowLosslessMarginCrop

        let mimeType = Self.detectMIMEType(for: rawData)
        let originalByteCount = rawData.count

        // 1. Lossless metadata strip (JPEG only; HEIC/PNG/WebP pass through bit-for-bit).
        let finalBytes: Data
        if mimeType == "image/jpeg" {
            let stripResult = LosslessJPEGMetadataStripper.stripWithStats(rawData, preserveOrientationTag: true)
            finalBytes = stripResult.data
            if stripResult.bytesSaved > 0 {
                AppLog.debug(
                    .photo,
                    "Lossless JPEG metadata strip saved \(stripResult.bytesSaved) B (\(originalByteCount) -> \(finalBytes.count) B)"
                )
            }
        } else {
            finalBytes = rawData
        }

        // 2. Compute hardware SHA-256 on exact bytes to be uploaded.
        let sha256 = Self.sha256Hex(finalBytes)

        // 3. Read native pixel size & build 512px analysis proxy inside autoreleasepool (<30 MB RAM).
        let inspection = Self.inspectImageOnProxy(
            data: finalBytes,
            thresholds: thresholds,
            runVisionDPI: enableVisionDPICheck
        )

        // 4. Persist full-quality binary to disk vault (0 MB retained in RAM).
        let ext = Self.fileExtension(for: mimeType)
        let filename = "\(bundleID.uuidString)_p\(max(1, pageIndex)).\(ext)"
        let vaultURL = try writeVaultFile(finalBytes, filename: filename)

        return PreparedPage(
            pageID: UUID(),
            pageIndex: max(1, pageIndex),
            sha256: sha256,
            dHash: inspection.dHash,
            source: source,
            sourcePixelSize: inspection.sourcePixelSize,
            binaryFileURL: vaultURL,
            byteCount: finalBytes.count,
            originalByteCount: originalByteCount,
            mimeType: mimeType,
            quality: inspection.quality,
            localOCRPreview: inspection.ocrPreview
        )
    }

    /// Creates a validated 1...4 page `CaptureBundle`.
    public func makeBundle(
        pages: [PreparedPage],
        bundleID: UUID = UUID(),
        epoch: TurnEpoch = TurnEpoch(0)
    ) -> CaptureBundle {
        CaptureBundle(bundleID: bundleID, epoch: epoch, pages: pages)
    }

    /// Removes vault files older than `olderThan` seconds (default 10 minutes).
    public func purgeExpiredVaultFiles(olderThan: TimeInterval = ImagePrepActor.defaultVaultTTL) async {
        let fm = FileManager.default
        guard fm.fileExists(atPath: vaultDirectoryURL.path) else { return }
        let cutoff = Date().addingTimeInterval(-max(0, olderThan))
        guard let urls = try? fm.contentsOfDirectory(
            at: vaultDirectoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        var removedCount = 0
        for url in urls {
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
            let modified = values?.contentModificationDate ?? .distantPast
            if modified < cutoff {
                if (try? fm.removeItem(at: url)) != nil {
                    removedCount += 1
                }
            }
        }
        if removedCount > 0 {
            AppLog.debug(.photo, "Purged \(removedCount) expired ROI vault file(s)")
        }
    }

    // MARK: - Pure Static Utilities (Unit-Testable)

    public static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func detectMIMEType(for data: Data) -> String {
        let bytes = [UInt8](data.prefix(12))
        if bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF { return "image/jpeg" }
        if bytes.count >= 4, bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47 { return "image/png" }
        if bytes.count >= 12,
           bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,
           bytes[8] == 0x57, bytes[9] == 0x45, bytes[10] == 0x42, bytes[11] == 0x50 {
            return "image/webp"
        }
        if bytes.count >= 12,
           bytes[4] == 0x66, bytes[5] == 0x74, bytes[6] == 0x79, bytes[7] == 0x70 {
            let brand = String(decoding: bytes[8..<12], as: UTF8.self)
            return (brand.hasPrefix("hei") || brand.hasPrefix("hev")) ? "image/heic" : "image/heif"
        }
        return "image/jpeg"
    }

    public static func fileExtension(for mimeType: String) -> String {
        switch mimeType.lowercased() {
        case "image/png": return "png"
        case "image/webp": return "webp"
        case "image/heic": return "heic"
        case "image/heif": return "heif"
        default: return "jpg"
        }
    }

    /// Computes Hamming distance between two 16-hex-character 64-bit dHash strings.
    public static func dHashHammingDistance(_ lhsHex: String, _ rhsHex: String) -> Int {
        guard let a = UInt64(lhsHex, radix: 16), let b = UInt64(rhsHex, radix: 16) else {
            return 64
        }
        return (a ^ b).nonzeroBitCount
    }

    /// Computes signed 3x3 Laplacian variance on a grayscale `CGImage` using `vImageConvolve_PlanarF`.
    /// Never uses unsigned `Planar8` convolution, which would clamp negative edge responses to zero.
    public static func computeSignedLaplacianMetrics(
        from cgImage: CGImage
    ) -> (laplacianVariance: Double, clippedHighlightRatio: Double, meanLuminance: Double) {
        let width = cgImage.width
        let height = cgImage.height
        guard width >= 3, height >= 3 else {
            return (0, 0, 0)
        }

        let pixelCount = width * height
        var gray8 = [UInt8](repeating: 0, count: pixelCount)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        let rendered: Bool = gray8.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .medium
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return (0, 0, 0) }

        // Luminance & clipped highlight metrics from 8-bit luminance proxy.
        var lumSum: UInt64 = 0
        var clippedCount = 0
        for px in gray8 {
            lumSum += UInt64(px)
            if px >= 251 { clippedCount += 1 }
        }
        let meanLuminance = Double(lumSum) / (Double(pixelCount) * 255.0)
        let clippedHighlightRatio = Double(clippedCount) / Double(pixelCount)

        // Convert Planar8 -> PlanarF in [0.0, 255.0] and convolve with signed 3x3 Laplacian kernel.
        var floatInput = [Float](repeating: 0, count: pixelCount)
        var floatOutput = [Float](repeating: 0, count: pixelCount)
        let kernel: [Float] = [
            0,  1, 0,
            1, -4, 1,
            0,  1, 0
        ]

        let convolveError: vImage_Error = gray8.withUnsafeMutableBytes { srcRaw in
            floatInput.withUnsafeMutableBytes { midRaw in
                floatOutput.withUnsafeMutableBytes { dstRaw in
                    guard let srcPtr = srcRaw.baseAddress,
                          let midPtr = midRaw.baseAddress,
                          let dstPtr = dstRaw.baseAddress else {
                        return vImage_Error(kvImageNullPointerArgument)
                    }
                    var srcBuf = vImage_Buffer(
                        data: srcPtr,
                        height: vImagePixelCount(height),
                        width: vImagePixelCount(width),
                        rowBytes: width * MemoryLayout<UInt8>.stride
                    )
                    var midBuf = vImage_Buffer(
                        data: midPtr,
                        height: vImagePixelCount(height),
                        width: vImagePixelCount(width),
                        rowBytes: width * MemoryLayout<Float>.stride
                    )
                    var dstBuf = vImage_Buffer(
                        data: dstPtr,
                        height: vImagePixelCount(height),
                        width: vImagePixelCount(width),
                        rowBytes: width * MemoryLayout<Float>.stride
                    )
                    // Apple vImage parameter order: maxFloat (255.0), minFloat (0.0).
                    let convErr = vImageConvert_Planar8toPlanarF(
                        &srcBuf,
                        &midBuf,
                        255.0,
                        0.0,
                        vImage_Flags(kvImageNoFlags)
                    )
                    guard convErr == kvImageNoError else { return convErr }

                    return kernel.withUnsafeBufferPointer { kPtr in
                        vImageConvolve_PlanarF(
                            &midBuf,
                            &dstBuf,
                            nil,
                            0,
                            0,
                            kPtr.baseAddress!,
                            3,
                            3,
                            0.0,
                            vImage_Flags(kvImageEdgeExtend)
                        )
                    }
                }
            }
        }

        guard convolveError == kvImageNoError else {
            return (0, clippedHighlightRatio, meanLuminance)
        }

        // Compute variance over interior pixels (1-pixel border excluded to avoid edge artifacts).
        let interiorCount = (width - 2) * (height - 2)
        guard interiorCount > 0 else {
            return (0, clippedHighlightRatio, meanLuminance)
        }
        var sum: Double = 0
        var sumSq: Double = 0
        for y in 1..<(height - 1) {
            let rowStart = y * width
            for x in 1..<(width - 1) {
                let v = Double(floatOutput[rowStart + x])
                sum += v
                sumSq += v * v
            }
        }
        let n = Double(interiorCount)
        let mean = sum / n
        let variance = max(0, (sumSq / n) - (mean * mean))
        return (variance, clippedHighlightRatio, meanLuminance)
    }

    /// Computes a 64-bit difference hash (dHash) from a 9x8 grayscale downsample.
    public static func computeDHashHex(from cgImage: CGImage) -> String {
        let w = 9
        let h = 8
        var pixels = [UInt8](repeating: 0, count: w * h)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        let ok: Bool = pixels.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .low
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return "0000000000000000" }

        var hash: UInt64 = 0
        var bitIndex: UInt64 = 0
        for row in 0..<h {
            let rowOffset = row * w
            for col in 0..<8 {
                if pixels[rowOffset + col] > pixels[rowOffset + col + 1] {
                    hash |= (1 << bitIndex)
                }
                bitIndex += 1
            }
        }
        return String(format: "%016llx", hash)
    }

    // MARK: - Private Implementation

    private struct ProxyInspection {
        let sourcePixelSize: PixelSize
        let dHash: String
        let quality: ImageQualityReport
        let ocrPreview: String?
    }

    private func writeVaultFile(_ data: Data, filename: String) throws -> URL {
        let fm = FileManager.default
        if !fm.fileExists(atPath: vaultDirectoryURL.path) {
            do {
                try fm.createDirectory(at: vaultDirectoryURL, withIntermediateDirectories: true)
            } catch {
                throw ImagePrepError.vaultWriteFailed(error.localizedDescription)
            }
        }
        let targetURL = vaultDirectoryURL.appendingPathComponent(filename)
        do {
            try SettingsSecrets.writeProtectedFile(data, to: targetURL)
            return targetURL
        } catch {
            throw ImagePrepError.vaultWriteFailed(error.localizedDescription)
        }
    }

    private static func inspectImageOnProxy(
        data: Data,
        thresholds: QualityThresholds,
        runVisionDPI: Bool
    ) -> ProxyInspection {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                let fallbackQuality = ImageQualityReport(
                    laplacianVariance: 0,
                    clippedHighlightRatio: 0,
                    meanLuminance: 0.5,
                    medianTextLineHeightPx: nil,
                    detectedTextLineCount: 0,
                    verdict: .pass,
                    warningMessageVietnamese: nil
                )
                return ProxyInspection(
                    sourcePixelSize: PixelSize(width: 0, height: 0),
                    dHash: "0000000000000000",
                    quality: fallbackQuality,
                    ocrPreview: nil
                )
            }

            let pixelSize = readNativePixelSize(from: source)

            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: false,
                kCGImageSourceThumbnailMaxPixelSize: proxyMaxPixelSize
            ]
            guard let proxyImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
                let fallbackQuality = ImageQualityReport(
                    laplacianVariance: 0,
                    clippedHighlightRatio: 0,
                    meanLuminance: 0.5,
                    medianTextLineHeightPx: nil,
                    detectedTextLineCount: 0,
                    verdict: .pass,
                    warningMessageVietnamese: nil
                )
                return ProxyInspection(
                    sourcePixelSize: pixelSize,
                    dHash: "0000000000000000",
                    quality: fallbackQuality,
                    ocrPreview: nil
                )
            }

            let metrics = computeSignedLaplacianMetrics(from: proxyImage)
            let dHash = computeDHashHex(from: proxyImage)

            let visionResult: (medianLineHeightPx: Double?, lineCount: Int, ocrPreview: String?)
            if runVisionDPI && pixelSize.height > 0 {
                visionResult = runFastTextLineHeightCheck(
                    proxyImage: proxyImage,
                    sourcePixelHeight: pixelSize.height
                )
            } else {
                visionResult = (nil, 0, nil)
            }

            let (verdict, warning) = classifyQuality(
                laplacianVariance: metrics.laplacianVariance,
                clippedHighlightRatio: metrics.clippedHighlightRatio,
                meanLuminance: metrics.meanLuminance,
                medianTextLineHeightPx: visionResult.medianLineHeightPx,
                detectedTextLineCount: visionResult.lineCount,
                thresholds: thresholds
            )

            let report = ImageQualityReport(
                laplacianVariance: metrics.laplacianVariance,
                clippedHighlightRatio: metrics.clippedHighlightRatio,
                meanLuminance: metrics.meanLuminance,
                medianTextLineHeightPx: visionResult.medianLineHeightPx,
                detectedTextLineCount: visionResult.lineCount,
                verdict: verdict,
                warningMessageVietnamese: warning
            )
            return ProxyInspection(
                sourcePixelSize: pixelSize,
                dHash: dHash,
                quality: report,
                ocrPreview: visionResult.ocrPreview
            )
        }
    }

    private static func readNativePixelSize(from source: CGImageSource) -> PixelSize {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return PixelSize(width: 0, height: 0)
        }
        let rawW = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue
            ?? (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let rawH = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
            ?? (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue
            ?? (props[kCGImagePropertyOrientation] as? Int) ?? 1
        // Orientations 5..8 rotate 90 or 270 degrees, swapping logical width & height.
        if (5...8).contains(orientation) {
            return PixelSize(width: rawH, height: rawW)
        }
        return PixelSize(width: rawW, height: rawH)
    }

    private static func runFastTextLineHeightCheck(
        proxyImage: CGImage,
        sourcePixelHeight: Int
    ) -> (medianLineHeightPx: Double?, lineCount: Int, ocrPreview: String?) {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.recognitionLanguages = ["vi-VT", "en-US"]
        request.usesLanguageCorrection = false

        let handler = VNImageRequestHandler(cgImage: proxyImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            AppLog.debug(.photo, "Vision DPI proxy pass skipped: \(error.localizedDescription)")
            return (nil, 0, nil)
        }

        let observations = request.results ?? []
        guard !observations.isEmpty else {
            return (nil, 0, nil)
        }

        var heightsPx: [Double] = []
        heightsPx.reserveCapacity(observations.count)
        var previewParts: [String] = []

        for obs in observations {
            let linePx = Double(obs.boundingBox.height) * Double(sourcePixelHeight)
            if linePx > 0 {
                heightsPx.append(linePx)
            }
            if previewParts.count < 24, let top = obs.topCandidates(1).first?.string {
                let trimmed = top.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    previewParts.append(trimmed)
                }
            }
        }

        let medianHeight: Double?
        if heightsPx.isEmpty {
            medianHeight = nil
        } else {
            let sorted = heightsPx.sorted()
            let mid = sorted.count / 2
            medianHeight = sorted.count % 2 == 1
                ? sorted[mid]
                : (sorted[mid - 1] + sorted[mid]) * 0.5
        }

        let previewText = previewParts.isEmpty
            ? nil
            : String(previewParts.joined(separator: "\n").prefix(600))
        return (medianHeight, heightsPx.count, previewText)
    }

    private static func classifyQuality(
        laplacianVariance: Double,
        clippedHighlightRatio: Double,
        meanLuminance: Double,
        medianTextLineHeightPx: Double?,
        detectedTextLineCount: Int,
        thresholds: QualityThresholds
    ) -> (ImageQualityVerdict, String?) {
        if laplacianVariance < thresholds.minLaplacianVariance {
            return (
                .rejectBlurry,
                "Ảnh hơi mờ, bạn giữ yên đầu một giây để chụp lại rõ hơn nhé."
            )
        }
        if let medianPx = medianTextLineHeightPx,
           detectedTextLineCount >= 2,
           medianPx < thresholds.minMedianLineHeightPx {
            return (
                .warnLowDPI,
                "Chữ hơi nhỏ, bạn cúi gần hơn hoặc chụp tách làm hai nửa nhé."
            )
        }
        if clippedHighlightRatio > thresholds.maxClippedHighlightRatio {
            return (
                .warnGlare,
                "Ảnh hơi bị chói sáng, bạn nghiêng nhẹ góc nhìn để tránh lóa nhé."
            )
        }
        if meanLuminance < thresholds.minMeanLuminance {
            return (
                .warnDark,
                "Ánh sáng hơi tối, bạn hướng về chỗ sáng hơn để đọc chữ rõ hơn nhé."
            )
        }
        return (.pass, nil)
    }
}

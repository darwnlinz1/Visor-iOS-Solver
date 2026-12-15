// OpenVision - VoiceAgentViewModel.swift
// Master MVVM orchestrator for Visor-iOS-Solver v4.0:
// - TurnEpoch fencing (`C-02`) guarding every async capture, ImagePrep, network send, delivery & TTS op.
// - Zero-Silent-Answer Guarantee (§3D / `C-01`): removes audio fast-path, always verifies live playback
//   route via `AudioSessionManager.verifyLivePlaybackRoute`, eliminates `isVerifyingRouteForAnswer` vs
//   `onAnswerComplete` race, surfaces low-volume warning, auto-flushes `pendingUndeliveredPlan` on BT return.
// - 100% Zero-Quality-Loss Capture + Multi-Page `CaptureBundle` (`ImagePrepActor` signed PlanarF blur/DPI
//   gate + `LosslessJPEGMetadataStripper`, TLS/QUIC prewarm, `sendBundleTurn`, `RecentPhotoScanner` C-04).
// - Anti-English-Lock (§1.1) via `AnswerFormat.detectLanguage` & full `EssayWireV3Parser` streaming/final IR.
// - Mode-Aware Glasses Controls (§3C `ModeAwareGlassesRouter`, touchpad swipe, True Bookmark Pause/Resume,
//   6s offline PTT) & End-to-End `ConnectionHealthCheckService` (Idle Hold ~1.2s / button / voice).
// - Continuous Spoken Pipeline Telemetry (§3E) mapping every `GeminiTelemetryEvent` + `coalesceKey` Dual-Lane.
// - Reference-counted `BackgroundExecutionLease`, network recovery Outbox flush, and actual-model metrics.

import Photos
import UIKit
import ImageIO
import CryptoKit
import Combine
import SwiftUI
import Speech
import AVFoundation

/// Pre-captured photo context for "Capture First, Ask Later" workflow.
private final class PhotoResumeOnceFlag: @unchecked Sendable {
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

struct CapturedPhotoContext {
    static let ttl: TimeInterval = 120.0
    static let maxUses = 5

    let id: UUID = UUID()
    let data: Data
    let timestamp: Date
    var useCount: Int
    var source: String

    init(data: Data, timestamp: Date = Date(), useCount: Int = 0, source: String = "glasses") {
        self.data = data
        self.timestamp = timestamp
        self.useCount = useCount
        self.source = source
    }

    var isFresh: Bool { isFresh(at: Date()) }

    func isFresh(at now: Date) -> Bool {
        now.timeIntervalSince(timestamp) < Self.ttl && useCount < Self.maxUses
    }

    func remainingSeconds(at now: Date) -> Int {
        max(0, Int(ceil(Self.ttl - now.timeIntervalSince(timestamp))))
    }
}

// MARK: - Solver intent (pure, unit-testable)

enum SolverIntent {
    static let recentPhotoWindow: TimeInterval = 120.0
    static let ttsEchoSettleNanoseconds: UInt64 = 350_000_000

    static func isStopCommand(_ command: String) -> Bool {
        let lowerCommand = command.lowercased()
        let commandWords = Set(lowerCommand.split(whereSeparator: { !$0.isLetter }).map(String.init))
        let stopSingleWords: Set<String> = ["stop", "quiet", "silence", "enough"]
        let stopExact: Set<String> = ["stop", "quiet", "silence", "enough", "dừng", "thôi", "ngừng"]
        let stopPhrases = [
            "be quiet", "shut up", "ok stop", "okay stop", "stop talking", "stop it",
            "dừng lại", "dừng đi", "thôi đi", "ngừng lại", "ngừng đi"
        ]
        let isExactStop = stopExact.contains(lowerCommand.trimmingCharacters(in: .whitespacesAndNewlines))
        return (isExactStop
                || !commandWords.isDisjoint(with: stopSingleWords)
                || stopPhrases.contains { lowerCommand.contains($0) })
                && !lowerCommand.contains("video") && !lowerCommand.contains("stream")
    }

    @MainActor
    static func missingKeyMessage(for prompt: String) -> String {
        TTSService.containsVietnamese(prompt)
            ? "Chưa có API key Gemini. Bạn mở Cài đặt, chọn Gemini và dán key vào nhé."
            : "There is no Gemini API key yet. Open Settings, Gemini, and paste your key."
    }

    @MainActor
    static func networkFailureMessage(for prompt: String) -> String {
        TTSService.containsVietnamese(prompt)
            ? "Mạng đang chậm nên mình chưa nhận được câu trả lời. Bạn nhấn giữ nút kính để kiểm tra kết nối hoặc hỏi lại nhé."
            : "The connection is slow and I didn't get an answer. Hold the glasses button to run a health check or try again."
    }

    @MainActor
    static func failureMessage(
        for prompt: String,
        error: Error,
        kind: GeminiFailureKind?,
        detail: GeminiFailureDetail? = nil
    ) -> String {
        if case AIBackendError.notConfigured = error {
            return missingKeyMessage(for: prompt)
        }
        let vi = TTSService.containsVietnamese(prompt) || (TTSService.isLanguageNeutral(prompt) && speaksVietnamese)
        if detail == .captivePortal {
            return vi
                ? "Wi-Fi đang chặn mạng bởi cổng đăng nhập. Bạn tắt Wi-Fi chuyển sang 4G nhé."
                : "Wi-Fi is blocked by a captive portal. Please switch to cellular."
        }
        switch kind {
        case .offline:
            return vi
                ? "Mất kết nối mạng, bài đã được lưu và sẽ tự gửi khi có sóng."
                : "Your phone is offline. The request was saved and will send automatically when back online."
        case .badAPIKey:
            return vi
                ? "API key Google Gemini không hợp lệ hoặc đã bị khóa. Bạn kiểm tra lại key trong Cài đặt nhé."
                : "Your Google Gemini API key is invalid or revoked. Please check your key in Settings."
        case .rateLimited:
            return vi
                ? "Tất cả API key Gemini đều hết hạn mức lỗi 429. Bạn đợi một lát hoặc thêm key mới nhé."
                : "All Gemini API keys hit the 429 quota limit. Please wait a moment or add another key."
        case .serverOverloaded:
            return vi
                ? "Máy chủ Google Gemini đang quá tải lỗi 503 ở mọi key và model. Bạn thử lại sau vài giây nhé."
                : "Google Gemini servers are overloaded with 503 errors across all keys and models. Please try again shortly."
        case .modelUnavailable:
            return vi
                ? "Model Gemini tạm không khả dụng trên API key này. Bạn kiểm tra lại chuỗi model trong Cài đặt nhé."
                : "The Gemini model is unavailable on this API key."
        case .blockedOrInvalid:
            return vi
                ? "Google Gemini không xử lý được yêu cầu này. Bạn thử chụp lại rõ hơn hoặc hỏi lại nhé."
                : "Google Gemini could not process this request. Please try taking a clearer photo."
        case .network, .none:
            return networkFailureMessage(for: prompt)
        }
    }

    @MainActor
    static var speaksVietnamese: Bool {
        switch SettingsManager.shared.settings.recognitionLanguage {
        case "vi-VN": return true
        case "en-US": return false
        default: return Locale.preferredLanguages.first?.lowercased().hasPrefix("vi") ?? true
        }
    }

    @MainActor
    static var solvePhotoQuestion: String {
        UsageMode.resolvedSolvePrompt(
            customPrompt: SettingsManager.shared.settings.studySolvePrompt,
            speaksVietnamese: speaksVietnamese
        )
    }

    @MainActor
    static var photoReadyMessage: String {
        speaksVietnamese ? "Đã chụp. Bạn hỏi đi." : "Got the photo. Go ahead."
    }

    @MainActor
    static var photoFailedMessage: String {
        speaksVietnamese
            ? "Chưa lấy được ảnh từ kính. Bạn bấm nút chụp lại giúp mình nhé."
            : "I couldn't get the photo from the glasses. Please press the capture button again."
    }

    @MainActor
    static var nothingToRepeatMessage: String {
        speaksVietnamese ? "AI chưa có câu trả lời nào để đọc lại." : "The AI hasn't responded yet."
    }

    @MainActor
    static var stillWaitingForResponseMessage: String {
        speaksVietnamese ? "AI vẫn đang giải bài, bạn đợi thêm chút nhé." : "AI is still working, please wait."
    }

    @MainActor
    static func missingPhotoMessage(for prompt: String) -> String {
        TTSService.containsVietnamese(prompt)
            ? "Không tìm thấy ảnh chụp bài tập từ kính Ray-Ban. Bạn hãy bấm nút chụp trên gọng kính rồi hỏi lại nhé."
            : "No photo found from Ray-Ban glasses. Please press the temple capture button and ask again."
    }
}

private final class MetaAlbumLogState: @unchecked Sendable {
    static let shared = MetaAlbumLogState()
    private let lock = NSLock()
    private var logged = false

    func consumeShouldLogMissingAlbum() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if logged { return false }
        logged = true
        return true
    }
}

/// Thread-safe holder for cancelling an in-flight `PHImageRequestID` on timeout or task cancellation (`C-04`).
private final class PhotoKitRequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var requestIDs: [PHImageRequestID] = []
    private var cancelled = false

    func register(_ id: PHImageRequestID) {
        guard id != PHInvalidImageRequestID else { return }
        let shouldCancelImmediately: Bool = lock.withLock {
            if cancelled { return true }
            requestIDs.append(id)
            return false
        }
        if shouldCancelImmediately {
            PHImageManager.default().cancelImageRequest(id)
        }
    }

    func cancelAll() {
        let toCancel: [PHImageRequestID] = lock.withLock {
            cancelled = true
            let copy = requestIDs
            requestIDs.removeAll()
            return copy
        }
        for id in toCancel {
            PHImageManager.default().cancelImageRequest(id)
        }
    }
}

// MARK: - Recent Photo Scanner (Meta / Ray-Ban albums ONLY — Lesson 6 + C-04 + Zero-Quality-Loss)

@MainActor
final class RecentPhotoScanner: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    static let shared = RecentPhotoScanner()

    @Published private(set) var lastScannedPhotoData: Data?
    @Published private(set) var lastScannedTimestamp: Date?
    @Published private(set) var isLimitedAccess = false
    @Published private(set) var latestPhotoDate: Date?
    @Published private(set) var latestThumbnail: UIImage?
    @Published private(set) var isWaitingForPhoto = false
    var onPhotoArrived: ((Data) -> Void)?

    private var cache: (assetID: String, created: Date, data: Data)?
    private var consumedAssetIDs: Set<String> = []
    private var prefetchTask: Task<Void, Never>?
    private var inFlight: (assetID: String, task: Task<Data?, Never>)?

    private override init() {
        super.init()
        PHPhotoLibrary.shared().register(self)
        isLimitedAccess = PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited
    }

    deinit {
        PHPhotoLibrary.shared().unregisterChangeObserver(self)
    }

    func requestAuthorizationIfNeeded() async -> Bool {
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        isLimitedAccess = status == .limited
        if status == .limited {
            AppLog.warning(.photo, "Limited photo access — new glasses photos will NOT be visible. Ask for Full Access.")
        }
        return status == .authorized || status == .limited
    }

    func fetchMostRecentPhoto(
        withinSeconds seconds: TimeInterval = SolverIntent.recentPhotoWindow,
        minCreationDate: Date? = nil,
        ignoreConsumed: Bool = false,
        markConsumed: Bool = false
    ) async -> Data? {
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            _ = await requestAuthorizationIfNeeded()
            status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        }
        guard status == .authorized || status == .limited else {
            AppLog.warning(.photo, "Photo library not authorized (\(status.rawValue))")
            return nil
        }

        let windowCutoff = Date().addingTimeInterval(-seconds)
        let cutoffDate = minCreationDate.map { max(windowCutoff, $0) } ?? windowCutoff
        guard let newest = await Self.newestImageAsset(since: cutoffDate) else {
            return nil
        }
        if ignoreConsumed && consumedAssetIDs.contains(newest.id) {
            AppLog.info(.photo, "Skipping already-consumed Meta album photo (\(newest.id))")
            return nil
        }

        if let cached = cache, cached.assetID == newest.id {
            if markConsumed { consumedAssetIDs.insert(newest.id) }
            return cached.data
        }

        let tier = await NetworkQualityActor.shared.currentTier()
        let allowNetworkDownload = tier <= .fair

        let load: Task<Data?, Never>
        if let running = inFlight, running.assetID == newest.id {
            load = running.task
        } else {
            let assetID = newest.id
            load = Task.detached(priority: .userInitiated) {
                await Self.loadFullResolution(assetID: assetID, allowNetworkAccess: allowNetworkDownload)
            }
            inFlight = (assetID: assetID, task: load)
        }
        let loaded = await load.value
        if inFlight?.assetID == newest.id { inFlight = nil }
        guard let data = loaded else {
            AppLog.warning(.photo, "Could not load image data for newest Meta album asset")
            return nil
        }

        cache = (assetID: newest.id, created: newest.created, data: data)
        if markConsumed { consumedAssetIDs.insert(newest.id) }
        lastScannedPhotoData = data
        lastScannedTimestamp = Date()
        latestPhotoDate = newest.created
        let thumbnail = await Task.detached(priority: .utility) {
            PhotoPayload.renderJPEG(from: data, maxPixelSize: 180, quality: 0.7)
        }.value
        if cache?.assetID == newest.id {
            latestThumbnail = thumbnail.flatMap { UIImage(data: $0) }
        }
        if !markConsumed && !consumedAssetIDs.contains(newest.id) && newest.created >= Date().addingTimeInterval(-20) {
            onPhotoArrived?(data)
        }
        return data
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in
            self.prefetchTask?.cancel()
            self.prefetchTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
                _ = await self.fetchMostRecentPhoto(withinSeconds: 60.0)
            }
        }
    }

    nonisolated static func isMetaAlbumTitle(_ title: String?) -> Bool {
        guard let lower = title?.lowercased() else { return false }
        return lower.contains("meta") || lower.contains("ray-ban") || lower.contains("stories")
    }

    private nonisolated static func newestImageAsset(since cutoff: Date) async -> (id: String, created: Date)? {
        await withCheckedContinuation { (continuation: CheckedContinuation<(id: String, created: Date)?, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let albumCollections = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
                var metaAlbums: [PHAssetCollection] = []
                var allAlbumTitles: [String] = []
                albumCollections.enumerateObjects { col, _, _ in
                    if let title = col.localizedTitle { allAlbumTitles.append(title) }
                    if Self.isMetaAlbumTitle(col.localizedTitle) { metaAlbums.append(col) }
                }

                if metaAlbums.isEmpty {
                    if MetaAlbumLogState.shared.consumeShouldLogMissingAlbum() {
                        AppLog.info(.photo, "No Meta/Ray-Ban album found in Photos; available albums: \(allAlbumTitles.joined(separator: ", "))")
                    }
                    continuation.resume(returning: nil)
                    return
                }

                var bestMatch: (id: String, created: Date)? = nil
                for album in metaAlbums {
                    let fetchOpts = PHFetchOptions()
                    fetchOpts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
                    fetchOpts.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
                    fetchOpts.fetchLimit = 5
                    let albumAssets = PHAsset.fetchAssets(in: album, options: fetchOpts)
                    albumAssets.enumerateObjects { asset, _, stop in
                        if asset.mediaSubtypes.contains(.photoScreenshot) { return }
                        if asset.pixelWidth < 1000 && asset.pixelHeight < 1000 { return }
                        let date = asset.creationDate ?? asset.modificationDate ?? Date()
                        if date >= cutoff {
                            if bestMatch == nil || date > bestMatch!.created {
                                bestMatch = (id: asset.localIdentifier, created: date)
                            }
                            stop.pointee = true
                        }
                    }
                }
                continuation.resume(returning: bestMatch)
            }
        }
    }

    /// Loads original full-resolution bytes with C-04 `PHImageRequestID` cancellation, `tier <= .fair`
    /// iCloud network guard, and 100% Zero-Quality-Loss lossless metadata stripping (never downscaled!).
    private nonisolated static func loadFullResolution(assetID: String, allowNetworkAccess: Bool) async -> Data? {
        let requestBox = PhotoKitRequestBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
                let assets = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil)
                guard let asset = assets.firstObject else {
                    continuation.resume(returning: nil)
                    return
                }

                let options = PHImageRequestOptions()
                options.isSynchronous = false
                options.deliveryMode = .highQualityFormat
                options.isNetworkAccessAllowed = allowNetworkAccess
                options.version = .current

                let once = PhotoResumeOnceFlag()
                let resumeOnce: @Sendable (Data?) -> Void = { result in
                    guard once.takeOnce() else { return }
                    continuation.resume(returning: result)
                }

                let timeoutTask = Task.detached {
                    do {
                        try await Task.sleep(nanoseconds: 15_000_000_000)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    requestBox.cancelAll()
                    resumeOnce(nil)
                }

                let reqID = PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, info in
                    if let isCancelled = info?[PHImageCancelledKey] as? NSNumber, isCancelled.boolValue {
                        timeoutTask.cancel()
                        resumeOnce(nil)
                        return
                    }
                    if let isDegraded = info?[PHImageResultIsDegradedKey] as? NSNumber, isDegraded.boolValue {
                        return
                    }
                    if let error = info?[PHImageErrorKey] as? Error {
                        AppLog.error(.photo, "PhotoKit requestImageData error: \(error.localizedDescription)")
                        timeoutTask.cancel()
                        resumeOnce(nil)
                        return
                    }
                    if let rawData = data, !rawData.isEmpty {
                        timeoutTask.cancel()
                        // 100% Zero-Quality-Loss: strip JPEG EXIF/COM markers without decoding pixels!
                        let prepared = PhotoPayload.losslessUploadData(from: rawData)
                        resumeOnce(prepared)
                    } else {
                        let imgOptions = PHImageRequestOptions()
                        imgOptions.isSynchronous = false
                        imgOptions.deliveryMode = .highQualityFormat
                        imgOptions.isNetworkAccessAllowed = allowNetworkAccess
                        let fallbackID = PHImageManager.default().requestImage(
                            for: asset,
                            targetSize: PHImageManagerMaximumSize,
                            contentMode: .aspectFit,
                            options: imgOptions
                        ) { img, imgInfo in
                            if let isCancelled = imgInfo?[PHImageCancelledKey] as? NSNumber, isCancelled.boolValue {
                                timeoutTask.cancel()
                                resumeOnce(nil)
                                return
                            }
                            if let isImgDegraded = imgInfo?[PHImageResultIsDegradedKey] as? NSNumber, isImgDegraded.boolValue {
                                return
                            }
                            timeoutTask.cancel()
                            if let img, let fullData = img.pngData() ?? img.jpegData(compressionQuality: 1.0) {
                                resumeOnce(fullData)
                            } else {
                                resumeOnce(nil)
                            }
                        }
                        requestBox.register(fallbackID)
                    }
                }
                requestBox.register(reqID)
            }
        } onCancel: {
            requestBox.cancelAll()
        }
    }
}

// MARK: - Photo payload (pure, unit-testable — v4.0 Zero-Quality-Loss lossless strip)

enum PhotoPayload {
    /// Legacy v3 constants retained for unit test compatibility.
    static let uploadMaxDimension = 2048
    static let uploadQuality: CGFloat = 0.78
    static let historyMaxDimension: CGFloat = 1536

    static func isJPEG(_ data: Data) -> Bool {
        let bytes = [UInt8](data.prefix(3))
        return bytes.count == 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF
    }

    static func mimeType(for data: Data) -> String {
        let bytes = [UInt8](data.prefix(12))
        if bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF { return "image/jpeg" }
        if bytes.count >= 4, bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47 { return "image/png" }
        if bytes.count >= 12, bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,
           bytes[8] == 0x57, bytes[9] == 0x45, bytes[10] == 0x42, bytes[11] == 0x50 { return "image/webp" }
        if bytes.count >= 12, bytes[4] == 0x66, bytes[5] == 0x74, bytes[6] == 0x79, bytes[7] == 0x70 {
            let brand = String(decoding: bytes[8..<12], as: UTF8.self)
            return brand.hasPrefix("hei") || brand.hasPrefix("hev") ? "image/heic" : "image/heif"
        }
        return "image/jpeg"
    }

    static func imageInfo(_ data: Data) -> (width: Int, height: Int, orientation: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return nil }
        let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
        guard width > 0, height > 0 else { return nil }
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? (props[kCGImagePropertyOrientation] as? Int) ?? 1
        return (width, height, orientation)
    }

    /// Canonical v4.0 Zero-Quality-Loss upload preparation: strips EXIF/COM/thumbnail metadata
    /// losslessly via `LosslessJPEGMetadataStripper` while preserving 100% original pixels bit-for-bit.
    static func losslessUploadData(from original: Data) -> Data {
        guard !original.isEmpty else { return original }
        if isJPEG(original) {
            return LosslessJPEGMetadataStripper.strip(original, preserveOrientationTag: true)
        }
        return original
    }

    /// Legacy v3 upload helper retained for existing `BlueprintSolverTests` compatibility.
    /// Production v4.0 capture paths NEVER call this — they use `losslessUploadData(from:)` and `ImagePrepActor`.
    static func uploadJPEG(
        from original: Data,
        maxDimension: Int = PhotoPayload.uploadMaxDimension,
        quality: CGFloat = PhotoPayload.uploadQuality
    ) -> Data? {
        if let info = imageInfo(original) {
            if isJPEG(original), info.orientation == 1, max(info.width, info.height) <= maxDimension {
                return original
            }
            let target = min(max(info.width, info.height), maxDimension)
            if let rendered = renderJPEG(from: original, maxPixelSize: target, quality: quality) {
                return rendered
            }
        }
        if let uiImg = UIImage(data: original), let jpeg = uiImg.jpegData(compressionQuality: quality) {
            return jpeg
        }
        return original
    }

    static func historyCopy(of data: Data) -> Data {
        guard let info = imageInfo(data), max(info.width, info.height) > Int(historyMaxDimension) else { return data }
        return renderJPEG(from: data, maxPixelSize: Int(historyMaxDimension), quality: 0.78) ?? data
    }

    /// Generates small UI preview thumbnails (e.g. 180px) without touching upload bytes.
    static func renderJPEG(from data: Data, maxPixelSize: Int, quality: CGFloat) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output as CFMutableData, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    static func fingerprint(_ data: Data) -> Int {
        let digest = SHA256.hash(data: data)
        return digest.withUnsafeBytes { raw in
            raw.load(as: Int.self)
        }
    }
}

// MARK: - Live turn grouping (pure, unit-testable — PLAN.md T6.2)

struct LiveTurn: Identifiable, Equatable {
    let id: UUID
    let userText: String
    let photoData: Data?
    let photoMessage: Message?
    let assistantText: String?
    let readingRecord: ReadingRecord?
    let timestamp: Date
    let isActiveTurn: Bool

    init(
        id: UUID,
        userText: String,
        photoData: Data?,
        photoMessage: Message? = nil,
        assistantText: String?,
        readingRecord: ReadingRecord?,
        timestamp: Date,
        isActiveTurn: Bool
    ) {
        self.id = id
        self.userText = userText
        self.photoData = photoData
        self.photoMessage = photoMessage
        self.assistantText = assistantText
        self.readingRecord = readingRecord
        self.timestamp = timestamp
        self.isActiveTurn = isActiveTurn
    }
}

enum LiveTurnGrouper {
    private static let pendingTurnFallbackID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    static func turns(
        from messages: [Message],
        pendingUserText: String,
        pendingPhotoData: Data?,
        activePlan: ReadingPlan?,
        isThinking: Bool,
        photoResolver: ((Message) -> Data?)? = nil
    ) -> [LiveTurn] {
        var result: [LiveTurn] = []
        var i = 0
        while i < messages.count {
            let msg = messages[i]
            if msg.role == .user {
                var assistantMsg: Message? = nil
                if i + 1 < messages.count && messages[i + 1].role == .assistant {
                    assistantMsg = messages[i + 1]
                    i += 2
                } else {
                    i += 1
                }
                result.append(LiveTurn(
                    id: msg.id,
                    userText: msg.content,
                    photoData: photoResolver?(msg) ?? msg.photoData,
                    photoMessage: msg.hasPhoto ? msg : nil,
                    assistantText: assistantMsg?.content,
                    readingRecord: assistantMsg?.reading,
                    timestamp: msg.timestamp,
                    isActiveTurn: false
                ))
            } else if msg.role == .assistant {
                result.append(LiveTurn(
                    id: msg.id,
                    userText: "",
                    photoData: nil,
                    photoMessage: nil,
                    assistantText: msg.content,
                    readingRecord: msg.reading,
                    timestamp: msg.timestamp,
                    isActiveTurn: false
                ))
                i += 1
            } else {
                i += 1
            }
        }

        if let last = result.last, last.assistantText == nil, (activePlan != nil || isThinking) {
            result[result.count - 1] = LiveTurn(
                id: last.id,
                userText: last.userText,
                photoData: last.photoData ?? pendingPhotoData,
                photoMessage: last.photoMessage,
                assistantText: activePlan.map { $0.segments.map(\.displayText).joined(separator: "\n") },
                readingRecord: activePlan?.record,
                timestamp: last.timestamp,
                isActiveTurn: true
            )
        } else if !pendingUserText.isEmpty && (result.last?.userText != pendingUserText || isThinking) && (result.isEmpty || result.last?.assistantText != nil) {
            result.append(LiveTurn(
                id: activePlan?.turnID ?? pendingTurnFallbackID,
                userText: pendingUserText,
                photoData: pendingPhotoData,
                photoMessage: nil,
                assistantText: activePlan.map { $0.segments.map(\.displayText).joined(separator: "\n") },
                readingRecord: activePlan?.record,
                timestamp: Date(),
                isActiveTurn: true
            ))
        }
        return result
    }
}

/// Real-time 5-step pipeline activity card displayed on the Live screen.
struct LiveActivity: Equatable, Sendable {
    let stage: TurnStage
    let phase: PipelinePhase?
    let title: String
    let detail: String?
    let progress: Double?
    let severity: PipelineStatusPresentation.Severity
    let updatedAt: Date

    init(
        stage: TurnStage,
        presentation: PipelineStatusPresentation,
        updatedAt: Date = Date()
    ) {
        self.stage = stage
        self.phase = presentation.phase
        self.title = presentation.title
        self.detail = presentation.detail
        self.progress = presentation.progress
        self.severity = presentation.severity
        self.updatedAt = updatedAt
    }
}

// MARK: - ViewModel

@MainActor
final class VoiceAgentViewModel: ObservableObject {
    // MARK: - Dependencies

    let settingsManager = SettingsManager.shared
    let glassesManager = GlassesManager.shared
    let voiceCommandService = VoiceCommandService.shared
    let gemini = GeminiLiveService.shared
    let ttsService = TTSService.shared
    let readingEngine = ReadingEngine.shared
    let soundService = SoundService.shared
    let sessionRecorder = SessionRecorder.shared
    let backgroundKeepAlive = SessionBackgroundKeepAlive.shared
    let healthCheckService = ConnectionHealthCheckService.shared
    let wordHighlightStore = WordHighlightStore.shared

    // MARK: - Published UI state

    @Published var isSessionActive = false
    @Published var agentState: AgentState = .idle
    @Published var userTranscript = ""
    @Published var aiTranscript = ""
    @Published var errorMessage: String?
    @Published var statusMessage: String?
    @Published private(set) var liveActivity: LiveActivity? = nil
    @Published var isVoiceReady = false
    @Published var isRecording = false
    @Published var recordingStatus: String?
    @Published var activePhotoContext: CapturedPhotoContext?
    @Published var currentTranscriptPhotoData: Data? = nil
    @Published private(set) var isCapturingFromButton = false
    @Published var thinkingStartedAt: Date? = nil
    @Published private(set) var activePlan: ReadingPlan?
    @Published private(set) var activeEssayIR: EssayProofIR?
    /// Answer held back when `glassesOnlyPlayback` is enabled and glasses Bluetooth audio dropped.
    /// Automatically played once glasses audio returns or when the wearer double-presses the button.
    @Published private(set) var pendingUndeliveredPlan: ReadingPlan?
    @Published private(set) var currentOutputLabel: String = AudioSessionManager.shared.outputLabel
    @Published private(set) var turnEpoch: TurnEpoch = TurnEpoch(0)
    /// Multi-page zero-quality-loss capture queue (1...4 pages, §4).
    @Published private(set) var pendingCapturePages: [PreparedPage] = []
    /// Non-nil when `AVAudioSession.outputVolume < 0.05` during answer playback (§3D).
    @Published var lowVolumeWarningPercent: Int? = nil
    /// Live network tier from `NetworkQualityActor.shared`.
    @Published private(set) var currentNetworkTier: NetworkTier = .optimal

    /// Low-frequency reading state mirrored for `VoiceAgentView` so high-frequency word ticks never trigger
    /// `VoiceAgentView` image re-decodes or `MathPrettyText` re-formatting.
    @Published private(set) var hasActiveReadingPlan: Bool = false
    @Published private(set) var activeReadingRecordID: UUID? = nil
    @Published private(set) var activeReadingSegmentIndex: Int? = nil
    @Published private(set) var isReadingActivelySpeaking: Bool = false

    // MARK: - Internal state

    private var callbacksConfigured = false
    private var lastProcessedCommand = ""
    private var lastProcessedAt = Date.distantPast
    private var hasRequestedSpeechAuth = false

    private var activeTurnID: UUID?
    private var activeTurnCommand: String = ""
    private var activeReplyAssembler: ReplyAssembler?
    private var streamingPlan: ReadingPlan?
    private var didStartStreamingReading = false
    private var deliveredEssaySegmentCount = 0
    private var answerDeliveryGeneration = 0
    private var isVerifyingRouteForAnswer = false
    private var hasStartedReadingEngineForTurn = false
    private var pendingFinishReadingAfterRouteCheck = false

    private var pendingBundleID: UUID = UUID()
    private var glassesRouter = ModeAwareGlassesRouter()
    private var activeReadingLeaseID: UUID?
    private var readingStateCancellables = Set<AnyCancellable>()
    private var networkMonitorTask: Task<Void, Never>?

    private var echoSettleTask: Task<Void, Never>?
    private var activityClearTask: Task<Void, Never>?
    private var statusClearTask: Task<Void, Never>?
    private var wakeWordStartTask: Task<Void, Never>?
    private var thinkingHeartbeatTask: Task<Void, Never>?

    private var isRepeatingViaGlasses = false
    private var didAnnouncePhotoTransferHalfway = false
    private var didAnnounceUploadStart = false
    private var didAnnounceUploadHalfway = false
    private var didAnnounceThinking = false
    private var lastSpokenCueText: String?
    private var lastSpokenCueAt: Date = .distantPast
    private var activeBackgroundTaskID: UIBackgroundTaskIdentifier = .invalid

    private var historyAwaitingReply = false
    private var lastSpokenAnswer = ""
    private var endSessionAfterSpeaking = false
    private var activePlanPhotoID: UUID?
    private var lastAppliedSettings: AppSettings = SettingsManager.shared.settings

    // MARK: - Agent State

    enum AgentState: Equatable {
        case idle
        case connecting
        case listening
        case thinking
        case speaking

        var displayText: String {
            switch self {
            case .idle: return "Sẵn sàng"
            case .connecting: return "Đang kết nối…"
            case .listening: return "Đang nghe…"
            case .thinking: return "AI đang phân tích…"
            case .speaking: return "Đang đọc qua kính…"
            }
        }
    }

    // MARK: - TurnEpoch Fencing (`C-02`)

    @discardableResult
    private func advanceTurnEpoch() -> TurnEpoch {
        turnEpoch = turnEpoch.next()
        answerDeliveryGeneration &+= 1
        isVerifyingRouteForAnswer = false
        return turnEpoch
    }

    // MARK: - Pipeline Status Announcements (Dual-Lane Visual + Continuous Spoken Telemetry §3E)

    private func announceStage(
        _ stage: TurnStage,
        autoClearAfter seconds: TimeInterval? = nil,
        allowSpeech: Bool = true
    ) {
        let settings = settingsManager.settings
        let presentation = PipelineStatusPolicy.present(
            stage,
            cueMode: settings.resolvedStatusCueMode,
            vietnamese: SolverIntent.speaksVietnamese
        )
        let activity = LiveActivity(stage: stage, presentation: presentation)
        setLiveActivity(activity, autoClearAfter: seconds)
        AppLog.debug(.pipeline, "Stage -> \(presentation.title) \(presentation.detail ?? "")")

        guard allowSpeech, let cue = presentation.spokenCue else { return }
        let now = Date()
        let isAnswerBusy = readingEngine.isActive || didStartStreamingReading || ttsService.isAnswerLaneActive || isVerifyingRouteForAnswer

        if isAnswerBusy {
            // Dual-Lane §3E: NEVER cut off an active answer! Defer essential alerts to next segment pause.
            guard presentation.isEssentialCue else { return }
            let trimmed = cue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !(lastSpokenCueText == trimmed && now.timeIntervalSince(lastSpokenCueAt) < 4.0) else {
                return
            }
            lastSpokenCueText = trimmed
            lastSpokenCueAt = now
            _ = ttsService.speakStatusCue(
                trimmed,
                coalesceKey: presentation.coalesceKey,
                replacePreviousCue: true,
                deferUntilSegmentPause: true
            )
            return
        }

        guard PipelineStatusPolicy.shouldSpeak(
            cue: presentation.spokenCue,
            isEssential: presentation.isEssentialCue,
            isAnswerActive: false,
            lastCueText: lastSpokenCueText,
            secondsSinceLastCue: now.timeIntervalSince(lastSpokenCueAt)
        ) else {
            return
        }

        lastSpokenCueText = cue
        lastSpokenCueAt = now
        enqueueNonPreemptingStatusCue(cue, coalesceKey: presentation.coalesceKey)
    }

    private func enqueueNonPreemptingStatusCue(_ cue: String, coalesceKey: String? = nil) {
        let generation = answerDeliveryGeneration
        let epoch = turnEpoch
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard generation == self.answerDeliveryGeneration, epoch == self.turnEpoch else { return }
            if self.readingEngine.isActive || self.didStartStreamingReading || self.ttsService.isAnswerLaneActive {
                _ = self.ttsService.speakStatusCue(
                    cue,
                    coalesceKey: coalesceKey,
                    replacePreviousCue: true,
                    deferUntilSegmentPause: true
                )
                return
            }
            let verification = await self.prepareAudioForOutput(isStatusCue: true)
            guard generation == self.answerDeliveryGeneration, epoch == self.turnEpoch else { return }
            if self.readingEngine.isActive || self.didStartStreamingReading || self.ttsService.isAnswerLaneActive {
                _ = self.ttsService.speakStatusCue(
                    cue,
                    coalesceKey: coalesceKey,
                    replacePreviousCue: true,
                    deferUntilSegmentPause: true
                )
                return
            }
            if self.shouldBlockPhoneLeak(for: verification) {
                return
            }
            self.voiceCommandService.isBargeInPaused = true
            _ = self.ttsService.speakStatusCue(
                cue,
                coalesceKey: coalesceKey,
                replacePreviousCue: true,
                deferUntilSegmentPause: false
            )
        }
    }

    private func speakStatusCueAndWait(_ text: String, coalesceKey: String? = nil) async {
        guard settingsManager.settings.resolvedStatusCueMode != .off else { return }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let verification = await prepareAudioForOutput(isStatusCue: true)
        guard !shouldBlockPhoneLeak(for: verification) else { return }
        voiceCommandService.isBargeInPaused = true
        lastSpokenCueText = clean
        lastSpokenCueAt = Date()
        _ = ttsService.speakStatusCue(
            clean,
            coalesceKey: coalesceKey,
            replacePreviousCue: true,
            deferUntilSegmentPause: false
        )
        let deadline = Date().addingTimeInterval(3.2)
        while ttsService.isSpeaking && Date() < deadline {
            try? await Task.sleep(nanoseconds: 80_000_000)
        }
        try? await Task.sleep(nanoseconds: 220_000_000)
    }

    private func startThinkingHeartbeat(model: String, keyLabel: String, hasPhoto: Bool) {
        stopThinkingHeartbeat()
        let interval = settingsManager.settings.clampedThinkingHeartbeatSeconds
        guard interval >= 4 else { return }
        let epoch = turnEpoch
        thinkingHeartbeatTask = Task { @MainActor [weak self] in
            var elapsed = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled, let self, self.turnEpoch == epoch else { return }
                guard self.gemini.isProcessing, !self.didStartStreamingReading, !self.readingEngine.isActive else {
                    return
                }
                elapsed += Int(interval.rounded())
                self.announceStage(.thinkingHeartbeat(model: model, elapsedSeconds: elapsed))
            }
        }
    }

    private func stopThinkingHeartbeat() {
        thinkingHeartbeatTask?.cancel()
        thinkingHeartbeatTask = nil
    }

    private func setLiveActivity(_ activity: LiveActivity?, autoClearAfter seconds: TimeInterval? = nil) {
        activityClearTask?.cancel()
        activityClearTask = nil
        liveActivity = activity
        guard let activity, let seconds else { return }
        activityClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self, self.liveActivity == activity else { return }
            self.liveActivity = nil
        }
    }

    private func flashStatusMessage(_ text: String, duration: TimeInterval = 2.5) {
        statusClearTask?.cancel()
        statusMessage = text
        statusClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard !Task.isCancelled, let self, self.statusMessage == text else { return }
            self.statusMessage = nil
        }
    }

    private func updateReadingLiveActivity() {
        let total = readingEngine.plan?.segments.count ?? 0
        let current = min(readingEngine.currentSegmentIndex + 1, max(1, total))
        announceStage(.speakingAnswer(currentSegment: current, totalSegments: total, isRepeat: isRepeatingViaGlasses), allowSpeech: false)
    }

    private func resetTurnSpokenMilestones() {
        didAnnouncePhotoTransferHalfway = false
        didAnnounceUploadStart = false
        didAnnounceUploadHalfway = false
        didAnnounceThinking = false
    }

    // MARK: - AudioRouteGuardian & Zero-Silent-Answer Protection (§3D)

    private var expectsBluetoothGlassesAudio: Bool {
        settingsManager.settings.preferGlassesMic
            && (glassesManager.connectedDevice != nil || AudioSessionManager.shared.isBluetoothAvailable)
    }

    private func shouldBlockPhoneLeak(for verification: AudioRouteVerification) -> Bool {
        settingsManager.settings.glassesOnlyPlayback
            && glassesManager.connectedDevice != nil
            && !verification.isGlassesOrBluetoothOutput
    }

    private func prepareAudioForOutput(isStatusCue: Bool) async -> AudioRouteVerification {
        // Always perform live route activation & volume verification first (§3D Root Cause #1 — NEVER skip setActive(true)!).
        let liveStatus = await AudioSessionManager.shared.verifyLivePlaybackRoute(
            preferGlasses: expectsBluetoothGlassesAudio,
            isMicActive: voiceCommandService.isListening
        )
        currentOutputLabel = liveStatus.target.shortLabel
        AudioRouteObserver.shared.refresh()

        if liveStatus.isLowVolume {
            let pct = liveStatus.outputVolumePercent
            lowVolumeWarningPercent = pct
            SoundService.shared.playWarningHapticPulse(count: 2)
        } else if lowVolumeWarningPercent != nil {
            lowVolumeWarningPercent = nil
        }

        if liveStatus.isSessionActive && (!expectsBluetoothGlassesAudio || liveStatus.isBluetoothOutput) {
            return AudioRouteVerification(
                target: liveStatus.target,
                isGlassesOrBluetoothOutput: liveStatus.isBluetoothOutput,
                activationErrorCode: liveStatus.activationErrorCode,
                attemptsUsed: 1
            )
        }

        let retryDelays: [UInt64] = isStatusCue
            ? (expectsBluetoothGlassesAudio ? [200] : [])
            : (expectsBluetoothGlassesAudio ? [250, 600, 1200] : [])

        let verification = await AudioSessionManager.shared.verifyAndPrepareOutputBeforeSpeaking(
            preferGlasses: settingsManager.settings.preferGlassesMic,
            isMicActive: voiceCommandService.isListening,
            expectBluetoothGlasses: expectsBluetoothGlassesAudio,
            retryDelaysMs: retryDelays,
            onRetryAttempt: isStatusCue ? nil : { [weak self] attempt in
                self?.announceStage(.recoveringAudioRoute(attempt: attempt), allowSpeech: false)
            }
        )
        currentOutputLabel = verification.target.shortLabel
        AudioRouteObserver.shared.refresh()
        return verification
    }

    private func deliverPendingPlanIfGlassesAudioReady() {
        guard let buffered = pendingUndeliveredPlan else { return }
        guard AudioSessionManager.shared.currentDeliveryTarget.isBluetooth else { return }
        guard !readingEngine.isActive, !gemini.isProcessing else { return }
        pendingUndeliveredPlan = nil
        AppLog.info(.audio, "Glasses Bluetooth audio restored — auto-delivering buffered answer (\(buffered.segments.count) segments)")
        let leadIn = settingsManager.settings.resolvedStatusCueMode != .off
            ? (buffered.languageCode == "vi" ? "Loa kính đã kết nối lại. Đọc đáp án." : "Glasses speaker reconnected. Reading answer.")
            : nil
        startReadingWithRouteGuardian(plan: buffered, leadIn: leadIn)
    }

    // MARK: - Background KeepAlive Leases & Task Guards

    private func acquireReadingLeaseIfEnabled() {
        guard settingsManager.settings.keepSessionAliveInBackground else { return }
        if activeReadingLeaseID == nil {
            activeReadingLeaseID = backgroundKeepAlive.acquireLease(reason: .readingAnswer).id
        }
        backgroundKeepAlive.recordActivity()
    }

    private func releaseReadingLease() {
        if let id = activeReadingLeaseID {
            activeReadingLeaseID = nil
            backgroundKeepAlive.releaseLease(id: id)
        }
    }

    private func ensureSessionKeepAliveIfEnabled() {
        if settingsManager.settings.keepSessionAliveInBackground {
            backgroundKeepAlive.start()
        }
    }

    private func beginBackgroundWork(name: String) {
        endBackgroundWork()
        ensureSessionKeepAliveIfEnabled()
        let taskID = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            Task { @MainActor in
                AppLog.warning(.app, "iOS background task '\(name)' reached expiration limit")
                self?.endBackgroundWork()
            }
        }
        activeBackgroundTaskID = taskID
        if taskID != .invalid {
            let remaining = UIApplication.shared.backgroundTimeRemaining
            let remainingText = remaining.isFinite && remaining < 3600 ? "\(Int(remaining))s" : "unlimited"
            AppLog.info(.app, "Started background task '\(name)' (remaining=\(remainingText))")
        }
    }

    private func endBackgroundWork() {
        guard activeBackgroundTaskID != .invalid else { return }
        let id = activeBackgroundTaskID
        activeBackgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    /// True when Button-First A2DP mode should keep idle HFP mic off for maximum BT Classic stability.
    private var shouldUseButtonFirstA2DPIdle: Bool {
        settingsManager.settings.buttonFirstA2DPMode
            && settingsManager.settings.usageMode == .study
            && !isSessionActive
            && !isRecording
            && !voiceCommandService.isPTTActive
    }

    private var shouldDeferWakeWordForMusic: Bool {
        settingsManager.settings.pauseWakeWordDuringMusic
            && AudioSessionManager.shared.isOtherAudioPlaying
            && !isSessionActive
            && !readingEngine.isActive
            && !ttsService.isSpeaking
            && !isRecording
            && !voiceCommandService.isPTTActive
    }

    private func ensureWakeWordListeningIfEnabled() {
        voiceCommandService.syncAuthorizationStatus()
        if shouldUseButtonFirstA2DPIdle {
            if voiceCommandService.isListening {
                AppLog.info(.audio, "Button-First A2DP mode active — keeping idle HFP mic off for maximum BT Classic stability")
                voiceCommandService.stopListening()
            }
            return
        }
        guard settingsManager.settings.wakeWordEnabled else { return }
        guard voiceCommandService.authorizationStatus == .authorized else { return }
        guard !shouldDeferWakeWordForMusic else {
            AppLog.info(.voice, "Wake-word auto-listen deferred while music is playing")
            return
        }
        if !voiceCommandService.isListening {
            startWakeWordListening()
        } else if !voiceCommandService.isRecognitionHealthy {
            AppLog.warning(.voice, "Wake-word recognizer unhealthy — restarting cleanly")
            voiceCommandService.stopListening()
            startWakeWordListening()
        } else if !isSessionActive && !readingEngine.isActive && !gemini.isProcessing && !ttsService.isSpeaking
                    && voiceCommandService.state != .idle {
            voiceCommandService.exitConversationMode()
        }
    }

    // MARK: - View lifecycle

    func onAppear() {
        if !callbacksConfigured {
            callbacksConfigured = true
            wordHighlightStore.bind(to: readingEngine)
            bindLowFrequencyReadingState()
            setupVoiceCommandService()
            setupGlassesCallbacks()
            setupReadingEngineCallbacks()
            setupAudioSelfHealingCallbacks()
            setupHealthCheckService()
            startNetworkTierMonitor()
        }
        GeminiLiveService.modelChain = settingsManager.settings.customModelChain
        currentOutputLabel = AudioSessionManager.shared.outputLabel
        AudioRouteObserver.shared.refresh()
        if let hingeOpen = glassesManager.deviceHealth.isHingeOpen {
            backgroundKeepAlive.notifyGlassesHingeState(isClosed: !hingeOpen)
        }
        applyButtonLinkSetting()
        Task { @MainActor in
            await ImagePrepActor.shared.purgeExpiredVaultFiles()
            let granted = await RecentPhotoScanner.shared.requestAuthorizationIfNeeded()
            if !granted {
                errorMessage = "OpenVision cần quyền Ảnh (Toàn bộ ảnh) để đọc ảnh từ album kính Ray-Ban."
            } else if RecentPhotoScanner.shared.isLimitedAccess {
                errorMessage = "Quyền Ảnh đang ở chế độ Giới hạn. Chọn Toàn bộ ảnh trong Cài đặt iOS."
            }
        }
        ensureWakeWordListeningIfEnabled()
    }

    func onDisappear() {
        if !isSessionActive && !readingEngine.isActive && (!settingsManager.settings.wakeWordEnabled || shouldDeferWakeWordForMusic || shouldUseButtonFirstA2DPIdle) {
            voiceCommandService.stopListening()
        }
    }

    func handleScenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .background:
            let isIdle = !isSessionActive && !readingEngine.isActive && !ttsService.isSpeaking && !isRecording && !isCapturingFromButton && !gemini.isProcessing
            if isIdle && !backgroundKeepAlive.isRunning && (!settingsManager.settings.wakeWordEnabled || shouldDeferWakeWordForMusic || shouldUseButtonFirstA2DPIdle) {
                if voiceCommandService.isListening { voiceCommandService.stopListening() }
                Task { await AudioSessionManager.shared.deactivateSessionAsync() }
            }
        case .active:
            currentOutputLabel = AudioSessionManager.shared.outputLabel
            AudioRouteObserver.shared.refresh()
            ensureWakeWordListeningIfEnabled()
            deliverPendingPlanIfGlassesAudioReady()
            Task { await gemini.flushPendingOutbox() }
        default:
            break
        }
    }

    // MARK: - Low-Frequency Reading State Mirroring (Zero Word-Tick Churn in VoiceAgentView)

    private func bindLowFrequencyReadingState() {
        readingEngine.$plan
            .map { $0 != nil }
            .removeDuplicates()
            .sink { [weak self] hasPlan in
                self?.hasActiveReadingPlan = hasPlan
            }
            .store(in: &readingStateCancellables)

        readingEngine.$plan
            .map { $0?.turnID }
            .removeDuplicates()
            .sink { [weak self] id in
                self?.activeReadingRecordID = id
            }
            .store(in: &readingStateCancellables)

        readingEngine.$currentSegmentIndex
            .combineLatest(readingEngine.$state)
            .map { idx, state -> Int? in
                state.isActive ? idx : nil
            }
            .removeDuplicates()
            .sink { [weak self] idx in
                self?.activeReadingSegmentIndex = idx
            }
            .store(in: &readingStateCancellables)

        readingEngine.$state
            .map { $0 == .reading }
            .removeDuplicates()
            .sink { [weak self] reading in
                self?.isReadingActivelySpeaking = reading
            }
            .store(in: &readingStateCancellables)
    }

    // MARK: - Network Quality Monitor & Outbox Auto-Flush

    private func startNetworkTierMonitor() {
        networkMonitorTask?.cancel()
        networkMonitorTask = Task { @MainActor [weak self] in
            var previousTier: NetworkTier? = nil
            for await snapshot in NetworkQualityActor.shared.networkTierStream {
                guard !Task.isCancelled, let self else { return }
                self.currentNetworkTier = snapshot.tier
                if previousTier == .offline && snapshot.tier < .offline && snapshot.isSatisfied {
                    AppLog.info(.gemini, "Network recovered (\(snapshot.tier.shortCode)) — flushing pending offline Outbox")
                    Task { await self.gemini.flushPendingOutbox() }
                }
                previousTier = snapshot.tier
            }
        }
    }

    // MARK: - Connection Health Check Service Wiring (§3C)

    private func setupHealthCheckService() {
        healthCheckService.glassesProbe = { [weak self] in
            let snap = await GlassesManager.shared.healthSnapshot(autoResumeIfPaused: true)
            if let closed = snap.hingeClosed {
                self?.backgroundKeepAlive.notifyGlassesHingeState(isClosed: closed)
            }
            return snap
        }

        healthCheckService.audioRouteProbe = { [weak self] in
            let preferGlasses = self?.expectsBluetoothGlassesAudio ?? SettingsManager.shared.settings.preferGlassesMic
            let micActive = VoiceCommandService.shared.isListening
            let status = await AudioSessionManager.shared.verifyLivePlaybackRoute(
                preferGlasses: preferGlasses,
                isMicActive: micActive
            )
            self?.currentOutputLabel = status.target.shortLabel
            AudioRouteObserver.shared.refresh()
            return status
        }

        healthCheckService.networkProbe = {
            let totalKeys = await MainActor.run {
                GeminiLiveService.parseKeys(SettingsManager.shared.settings.geminiAPIKey).count
            }
            async let probeResult = GeminiLiveService.shared.probeNetworkHealth()
            async let healthyKeys = GeminiLiveService.shared.healthyAPIKeyCount()
            let (probe, healthyCount) = await (probeResult, healthyKeys)
            return Self.mapConnectionProbeToHealthResult(
                probe,
                healthyKeyCount: healthyCount,
                totalKeyCount: totalKeys
            )
        }

        healthCheckService.ttsSelfTest = { summary in
            await TTSService.shared.speakSelfTestAndAwaitStart(
                text: summary,
                languageCode: "vi-VN",
                timeout: 4.2
            )
        }

        healthCheckService.warningHapticTrigger = { pulses in
            SoundService.shared.playWarningHapticPulse(count: pulses)
        }
    }

    private nonisolated static func mapConnectionProbeToHealthResult(
        _ probe: ConnectionProbeResult,
        healthyKeyCount: Int,
        totalKeyCount: Int
    ) -> NetworkProbeResult {
        let lowerType = probe.networkType.lowercased()
        let kind: HealthNetworkKind
        if probe.captivePortal {
            kind = .captivePortal
        } else if !probe.reachable || probe.tier == .offline {
            kind = .offline
        } else if lowerType.contains("wi-fi") || lowerType.contains("wifi") {
            kind = .wifi
        } else if lowerType.contains("5g") {
            kind = .cellular5G
        } else if lowerType.contains("3g") {
            kind = .cellular3G
        } else if lowerType.contains("4g") || lowerType.contains("cellular") {
            kind = .cellular4G
        } else {
            kind = .unknown
        }

        let healthTier: HealthNetworkTier
        switch probe.tier {
        case .optimal: healthTier = .t1Optimal
        case .fair: healthTier = .t2Fair
        case .poor: healthTier = .t3Poor
        case .extreme: healthTier = .t4Extreme
        case .offline: healthTier = .t5Offline
        }

        let lowerProto = probe.httpProtocol.lowercased()
        let httpProto: HealthHTTPProtocol
        if lowerProto.contains("h3") || lowerProto.contains("3") || lowerProto.contains("quic") {
            httpProto = .http3
        } else if lowerProto.contains("h2") || lowerProto.contains("2") {
            httpProto = .http2
        } else if lowerProto.contains("1") {
            httpProto = .http1
        } else {
            httpProto = .unknown
        }

        return NetworkProbeResult(
            connectionKind: kind,
            tier: healthTier,
            rttMs: probe.rttMs,
            httpProtocol: httpProto,
            healthyAPIKeyCount: healthyKeyCount,
            totalAPIKeyCount: totalKeyCount,
            isCaptivePortal: probe.captivePortal
        )
    }

    /// Runs the 1–1.5s End-to-End Connection Health Check (Glasses + Audio Route + Network/API + Live TTS self-test).
    func runConnectionHealthCheck() {
        guard !healthCheckService.isChecking else { return }
        HapticFeedback.medium()
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.voiceCommandService.isBargeInPaused = true
            let report = await self.healthCheckService.runHealthCheck()
            self.currentOutputLabel = report.glassesAndAudio.audioTarget.shortLabel
            if report.glassesAndAudio.isLowVolume {
                self.lowVolumeWarningPercent = report.glassesAndAudio.outputVolumePercent
            } else {
                self.lowVolumeWarningPercent = nil
            }
            let summaryLabel: String
            switch report.overallStatus {
            case .green: summaryLabel = "Kết nối ổn định (\(report.elapsedMs) ms)"
            case .yellow: summaryLabel = "Có cảnh báo kết nối (\(report.elapsedMs) ms)"
            case .red: summaryLabel = "Phát hiện lỗi kết nối (\(report.elapsedMs) ms)"
            }
            self.flashStatusMessage(summaryLabel, duration: 3.5)
            self.scheduleEchoSettleAndResume()
        }
    }

    // MARK: - Observed state changes

    func ttsSpeakingChanged(_ isSpeaking: Bool) {
        if isSpeaking {
            echoSettleTask?.cancel()
            voiceCommandService.isBargeInPaused = true
            if ttsService.isAnswerLaneActive && !isCapturingFromButton && !gemini.isProcessing {
                agentState = .speaking
            }
        } else {
            // Lesson 4 / N8: NEVER re-open isBargeInPaused here immediately! `scheduleEchoSettleAndResume()` waits >= 350ms.
            if !ttsService.isAnswerLaneActive && (isCapturingFromButton || gemini.isProcessing || readingEngine.isActive) {
                return
            }
            MetricsCollector.shared.markSpokeDone()
            if !readingEngine.isActive {
                scheduleEchoSettleAndResume()
            }
        }
    }

    func agentStateChanged(_ newState: AgentState) {
        if newState == .thinking {
            if thinkingStartedAt == nil { thinkingStartedAt = Date() }
            soundService.startThinkingSound()
        } else {
            thinkingStartedAt = nil
            soundService.stopThinkingSound()
        }
    }

    func voiceStateChanged(_ newState: VoiceCommandService.ListeningState) {
        AppLog.debug(.voice, "VoiceCommandService state changed to: \(newState)")
        switch newState {
        case .idle:
            if isSessionActive && agentState == .listening && !readingEngine.isActive && !gemini.isProcessing {
                AppLog.info(.voice, "Voice service idle, stopping session")
                isSessionActive = false
                agentState = .idle
                Task { await gemini.disconnect() }
            }
        case .listening, .conversationMode:
            if ttsService.isAnswerLaneActive || readingEngine.state == .reading {
                agentState = .speaking
            } else if isSessionActive {
                agentState = .listening
            }
        case .processing:
            if !ttsService.isAnswerLaneActive && !readingEngine.isActive {
                agentState = .thinking
            }
        }
    }

    private func scheduleEchoSettleAndResume() {
        echoSettleTask?.cancel()
        echoSettleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: SolverIntent.ttsEchoSettleNanoseconds)
            guard !Task.isCancelled, let self else { return }
            guard !self.ttsService.isSpeaking && self.ttsService.pendingUtterances == 0 && self.readingEngine.state != .reading else {
                return
            }
            self.voiceCommandService.isBargeInPaused = false

            if self.voiceCommandService.state == .listening {
                self.agentState = .listening
                return
            }

            if self.isSessionActive && self.endSessionAfterSpeaking {
                self.endSessionAfterSpeaking = false
                AppLog.info(.app, "Goodbye spoken — ending session")
                self.stopSession()
            } else if self.gemini.isProcessing {
                self.agentState = .thinking
            } else if self.readingEngine.state == .paused || self.readingEngine.state == .waitingForNext {
                self.agentState = .idle
            } else if self.isSessionActive {
                self.isRepeatingViaGlasses = false
                self.agentState = .listening
                self.announceStage(.listeningFollowUp, allowSpeech: false)
                self.resumeListeningAfterSpeaking()
            } else {
                self.isRepeatingViaGlasses = false
                self.agentState = .idle
                self.releaseReadingLease()
                if let stage = self.liveActivity?.stage {
                    switch stage {
                    case .speakingAnswer, .agentThinking, .uploadingPhoto, .uploadingProgress, .uploadCompleted,
                         .analyzingProblem, .verifyingMath, .thinkingHeartbeat, .agentResponding, .aiResponding,
                         .responseProgress, .responseCompleted, .listeningFollowUp:
                        self.setLiveActivity(nil)
                    default:
                        break
                    }
                }
                self.endBackgroundWork()
                if self.shouldUseButtonFirstA2DPIdle {
                    if self.voiceCommandService.isListening { self.voiceCommandService.stopListening() }
                } else if self.settingsManager.settings.wakeWordEnabled && !self.shouldDeferWakeWordForMusic {
                    if self.voiceCommandService.isListening {
                        if self.voiceCommandService.state != .idle {
                            self.voiceCommandService.exitConversationMode()
                        } else if !self.voiceCommandService.isRecognitionHealthy {
                            self.voiceCommandService.stopListening()
                            self.startWakeWordListening()
                        }
                    } else if self.voiceCommandService.authorizationStatus == .authorized {
                        self.startWakeWordListening()
                    }
                } else {
                    if self.voiceCommandService.isListening { self.voiceCommandService.stopListening() }
                    await AudioSessionManager.shared.deactivateSessionAsync()
                }
            }
        }
    }

    // MARK: - Session lifecycle

    func toggleSession() {
        if isSessionActive {
            stopSession()
        } else {
            startSession()
        }
    }

    func toggleBackgroundKeepAliveSession() {
        if backgroundKeepAlive.isRunning {
            backgroundKeepAlive.stop()
            flashStatusMessage("Đã tắt chế độ giữ kết nối nền")
        } else {
            Task { @MainActor in
                _ = await prepareAudioForOutput(isStatusCue: true)
                _ = backgroundKeepAlive.acquireLease(reason: .manualKeepAlive)
                flashStatusMessage("Đang giữ kết nối loa kính chạy nền (0% bóp tiếng nhạc)")
            }
        }
    }

    func startSession() {
        Task { @MainActor in
            await startSessionAsync()
        }
    }

    private func startSessionAsync() async {
        isSessionActive = true
        agentState = .connecting
        ensureSessionKeepAliveIfEnabled()

        await configureAudioForGlassesAsync()

        do {
            try await gemini.connect()
            agentState = .listening
            userTranscript = ""

            if voiceCommandService.authorizationStatus == .authorized {
                if !voiceCommandService.isListening {
                    try? voiceCommandService.startListening()
                }
                voiceCommandService.enterConversationMode()
            } else {
                errorMessage = "Chưa được cấp quyền nhận dạng giọng nói."
            }
        } catch {
            if case AIBackendError.notConfigured = error {
                agentState = .listening
                if voiceCommandService.authorizationStatus == .authorized {
                    if !voiceCommandService.isListening { try? voiceCommandService.startListening() }
                    voiceCommandService.enterConversationMode()
                }
                errorMessage = "Chưa có API key Gemini — vào Cài đặt → Gemini để dán key."
                return
            }
            errorMessage = "Không kết nối được: \(error.localizedDescription)"
            isSessionActive = false
            agentState = .idle
        }
    }

    private func resumeListeningAfterSpeaking() {
        voiceCommandService.enterConversationMode()
    }

    private func configureAudioForGlassesAsync(forceRestart: Bool = false) async {
        let wantsGlasses = settingsManager.settings.preferGlassesMic
        let isHFPActive = AudioSessionManager.shared.isBluetoothHFPInputActive
        let routeAcceptable = (wantsGlasses && isHFPActive) || (!wantsGlasses && !isHFPActive)

        if !forceRestart && voiceCommandService.isListening && routeAcceptable {
            currentOutputLabel = AudioSessionManager.shared.outputLabel
            AudioRouteObserver.shared.refresh()
            return
        }
        let wasListening = voiceCommandService.isListening
        if wasListening { voiceCommandService.stopListening() }
        _ = await AudioSessionManager.shared.configurePreferredRouteAsync(preferGlasses: wantsGlasses)
        currentOutputLabel = AudioSessionManager.shared.outputLabel
        AudioRouteObserver.shared.refresh()
        if wasListening {
            do {
                try voiceCommandService.startListening()
            } catch {
                AppLog.warning(.voice, "startListening after route switch failed (\(error.localizedDescription)) — scheduling retry")
                startWakeWordListening()
            }
        }
    }

    private func configureAudioForGlasses(forceRestart: Bool = false) {
        Task { @MainActor in
            await configureAudioForGlassesAsync(forceRestart: forceRestart)
        }
    }

    func stopSession() {
        advanceTurnEpoch()
        stopThinkingHeartbeat()
        Task {
            await gemini.disconnect()
            if glassesManager.isStreaming && !isRecording {
                await glassesManager.stopStreaming()
            }
        }

        readingEngine.stop()
        ttsService.stop()
        releaseReadingLease()
        activeTurnID = nil
        historyAwaitingReply = false
        streamingPlan = nil
        activeReplyAssembler = nil
        didStartStreamingReading = false
        deliveredEssaySegmentCount = 0
        hasStartedReadingEngineForTurn = false
        pendingFinishReadingAfterRouteCheck = false
        isVerifyingRouteForAnswer = false
        isRepeatingViaGlasses = false
        isSessionActive = false
        agentState = .idle
        setLiveActivity(nil)
        endBackgroundWork()

        if !shouldUseButtonFirstA2DPIdle && settingsManager.settings.wakeWordEnabled && !shouldDeferWakeWordForMusic {
            if voiceCommandService.isListening {
                voiceCommandService.exitConversationMode()
            } else {
                startWakeWordListening()
            }
        } else {
            voiceCommandService.stopListening()
            Task { await AudioSessionManager.shared.deactivateSessionAsync() }
        }
    }

    private func performFullStop() {
        advanceTurnEpoch()
        stopThinkingHeartbeat()
        MetricsCollector.shared.markInterrupted()
        MetricsCollector.shared.markSpokeDone()
        readingEngine.stop()
        ttsService.stop()
        releaseReadingLease()
        activeTurnID = nil
        historyAwaitingReply = false
        streamingPlan = nil
        activeReplyAssembler = nil
        didStartStreamingReading = false
        deliveredEssaySegmentCount = 0
        hasStartedReadingEngineForTurn = false
        pendingFinishReadingAfterRouteCheck = false
        isVerifyingRouteForAnswer = false
        isRepeatingViaGlasses = false
        Task { await gemini.interrupt() }

        isSessionActive = false
        agentState = .idle
        setLiveActivity(nil)
        endBackgroundWork()
        if !shouldUseButtonFirstA2DPIdle && settingsManager.settings.wakeWordEnabled && !shouldDeferWakeWordForMusic {
            if voiceCommandService.isListening && voiceCommandService.state != .idle {
                voiceCommandService.exitConversationMode()
            } else if !voiceCommandService.isListening {
                startWakeWordListening()
            }
        } else {
            voiceCommandService.stopListening()
            Task { await AudioSessionManager.shared.deactivateSessionAsync() }
        }
    }

    func startNewConversation() {
        advanceTurnEpoch()
        stopThinkingHeartbeat()
        readingEngine.stop()
        ttsService.stop()
        releaseReadingLease()
        activePlan = nil
        activeEssayIR = nil
        pendingUndeliveredPlan = nil
        activePlanPhotoID = nil
        streamingPlan = nil
        pendingCapturePages.removeAll()
        pendingBundleID = UUID()
        userTranscript = ""
        aiTranscript = ""
        activePhotoContext = nil
        currentTranscriptPhotoData = nil
        isRepeatingViaGlasses = false
        errorMessage = nil
        statusMessage = nil
        lowVolumeWarningPercent = nil
        setLiveActivity(nil)
        endBackgroundWork()
        ConversationManager.shared.startNewConversation()
        gemini.clearConversationHistory()
    }

    // MARK: - Self-healing Audio & Reading Callbacks

    private func setupAudioSelfHealingCallbacks() {
        AudioSessionManager.shared.onMediaServicesReset = { [weak self] in
            guard let self else { return }
            self.currentOutputLabel = AudioSessionManager.shared.outputLabel
            AudioRouteObserver.shared.refresh()
            self.ttsService.handleMediaServicesReset()
            self.voiceCommandService.handleMediaServicesReset()
        }
        AudioSessionManager.shared.onInterruptionBegan = { [weak self] in
            guard let self else { return }
            if self.readingEngine.state == .reading {
                self.readingEngine.pause()
            }
            if self.agentState == .speaking {
                self.agentState = .idle
            }
        }
        AudioSessionManager.shared.onInterruptionEnded = { [weak self] _ in
            guard let self else { return }
            self.currentOutputLabel = AudioSessionManager.shared.outputLabel
            AudioRouteObserver.shared.refresh()
            self.deliverPendingPlanIfGlassesAudioReady()
        }
        ttsService.onNeedAudioRouteRecovery = { [weak self] in
            guard let self else {
                return AudioRouteVerification(target: .none, isGlassesOrBluetoothOutput: false, activationErrorCode: nil, attemptsUsed: 1)
            }
            return await self.prepareAudioForOutput(isStatusCue: false)
        }
        ttsService.onLowVolumeWarning = { [weak self] volume in
            guard let self else { return }
            let percent = Int((min(max(volume, 0), 1) * 100).rounded())
            self.lowVolumeWarningPercent = percent
            HapticFeedback.warning()
            SoundService.shared.playWarningHapticPulse(count: 2)
            AppLog.warning(.audio, "Low output volume detected (\(percent)%) — showing warning banner")
        }
    }

    private func setupReadingEngineCallbacks() {
        readingEngine.onWillStartSpeaking = { [weak self] in
            guard let self else { return }
            self.stopThinkingHeartbeat()
            self.acquireReadingLeaseIfEnabled()
            self.agentState = .speaking
            self.voiceCommandService.isBargeInPaused = true
            self.updateReadingLiveActivity()
        }
        readingEngine.onSegmentStarted = { [weak self] _ in
            guard let self else { return }
            self.backgroundKeepAlive.recordActivity()
            self.voiceCommandService.resetBufferForNewSegment()
            self.updateReadingLiveActivity()
        }
        readingEngine.onWaitingForNext = { [weak self] in
            guard let self else { return }
            self.agentState = .idle
            self.voiceCommandService.isBargeInPaused = false
            self.voiceCommandService.resetBufferForNewSegment()
            let total = self.readingEngine.plan?.segments.count ?? 0
            let current = min(self.readingEngine.currentSegmentIndex + 1, max(1, total))
            self.announceStage(.waitingForDictationNext(currentSegment: current, totalSegments: total), allowSpeech: false)
        }
        readingEngine.onReadingFinished = { [weak self] in
            guard let self else { return }
            self.isRepeatingViaGlasses = false
            self.releaseReadingLease()
            if case .speakingAnswer? = self.liveActivity?.stage {
                self.setLiveActivity(nil)
            }
            MetricsCollector.shared.markSpokeDone()
            self.scheduleEchoSettleAndResume()
        }
        readingEngine.onHealthCheckRequested = { [weak self] in
            self?.runConnectionHealthCheck()
        }
        readingEngine.onCaptureNextPageRequested = { [weak self] in
            Task { await self?.captureNextPage() }
        }
    }

    private func handleReadingCommand(_ command: ReadingCommand) {
        HapticFeedback.light()
        if command == .stop {
            readingEngine.stop()
            releaseReadingLease()
            isRepeatingViaGlasses = false
            setLiveActivity(nil)
            Task { await gemini.interrupt() }
            scheduleEchoSettleAndResume()
            return
        }
        if command == .healthCheck {
            runConnectionHealthCheck()
            return
        }
        if command == .captureNextPage {
            Task { await captureNextPage() }
            return
        }
        readingEngine.apply(command)
        if readingEngine.state == .paused {
            voiceCommandService.isBargeInPaused = false
            agentState = .idle
            let total = readingEngine.plan?.segments.count ?? 0
            let current = min(readingEngine.currentSegmentIndex + 1, max(1, total))
            announceStage(.pausedReading(currentSegment: current, totalSegments: total), allowSpeech: false)
        } else if readingEngine.state == .waitingForNext {
            voiceCommandService.isBargeInPaused = false
            agentState = .idle
        } else if readingEngine.state == .reading {
            updateReadingLiveActivity()
        }
    }

    // MARK: - Voice Command Setup

    func requestSpeechAuthorization() async {
        guard !hasRequestedSpeechAuth else { return }
        hasRequestedSpeechAuth = true

        let authorized = await voiceCommandService.requestAuthorization()
        if authorized {
            AppLog.info(.voice, "Speech recognition authorized")
            ensureWakeWordListeningIfEnabled()
        } else {
            AppLog.warning(.voice, "Speech recognition not authorized")
            if !shouldUseButtonFirstA2DPIdle {
                errorMessage = "Chưa được cấp quyền nhận dạng giọng nói. Hãy bật trong Cài đặt."
            }
        }
    }

    private func setupVoiceCommandService() {
        AppLog.info(.voice, "Setting up voice command callbacks")

        voiceCommandService.shouldAllowInterrupt = { [weak self] in
            guard let self else { return false }
            return self.ttsService.isSpeaking || self.readingEngine.state == .reading || self.agentState == .thinking
        }

        voiceCommandService.isPausedOrWaitingForNext = { [weak self] in
            guard let self else { return false }
            return self.readingEngine.state == .paused || self.readingEngine.state == .waitingForNext
        }

        voiceCommandService.shouldSuppressConversationTimeout = { [weak self] in
            guard let self else { return false }
            return self.readingEngine.isActive || self.gemini.isProcessing || self.isCapturingFromButton
        }

        voiceCommandService.onReadingCommand = { [weak self] command in
            self?.handleReadingCommand(command)
        }

        voiceCommandService.onHealthCheckCommand = { [weak self] in
            self?.runConnectionHealthCheck()
        }

        voiceCommandService.onWakeWordDetected = { [weak self] in
            guard let self else { return }
            AppLog.info(.voice, "Wake word detected")
            self.endSessionAfterSpeaking = false
            HapticFeedback.medium()
            self.soundService.playWakeWordSound()

            if self.ttsService.isSpeaking || self.readingEngine.isActive || self.agentState == .thinking {
                AppLog.info(.voice, "Stopping reading & Gemini due to wake word interrupt")
                self.stopThinkingHeartbeat()
                MetricsCollector.shared.markInterrupted()
                MetricsCollector.shared.markSpokeDone()
                self.echoSettleTask?.cancel()
                self.readingEngine.stop()
                self.ttsService.stop()
                self.releaseReadingLease()
                self.echoSettleTask?.cancel()
                self.voiceCommandService.isBargeInPaused = false
                Task { await self.gemini.interrupt() }
                self.agentState = .listening
            }

            Task { @MainActor in
                if !self.isSessionActive {
                    await self.startSessionAsync()
                }
            }
        }

        voiceCommandService.onStopCommand = { [weak self] in
            self?.performFullStop()
        }

        voiceCommandService.onCommandCaptured = { [weak self] (command: String) in
            guard let self else { return }
            AppLog.info(.voice, "Command captured (\(command.count) chars)")
            AppLog.debug(.voice, "Command text: \(command)", sensitive: true)

            if let globalCmd = ReadingCommand.parse(command),
               globalCmd == .healthCheck || globalCmd == .captureNextPage {
                self.handleReadingCommand(globalCmd)
                return
            }

            let canControlReading = self.readingEngine.isActive
                || (self.readingEngine.plan != nil && self.activePhotoContext?.id == self.activePlanPhotoID)
            if canControlReading, let cmd = ReadingCommand.parse(command) {
                self.handleReadingCommand(cmd)
                return
            }

            guard self.isSessionActive || self.voiceCommandService.isPTTActive else {
                AppLog.debug(.voice, "Ignoring command — session not active")
                return
            }

            self.advanceTurnEpoch()
            self.isRepeatingViaGlasses = false
            self.userTranscript = command
            self.endSessionAfterSpeaking = false
            self.activeTurnID = UUID()
            self.activeTurnCommand = command

            MetricsCollector.shared.markCommit(
                backend: "gemini",
                model: self.gemini.lastUsedModel ?? GeminiLiveService.modelName,
                ttsEngine: "apple"
            )
            self.historyAwaitingReply = true

            Task { await self.sendCommand(command) }
        }

        voiceCommandService.onInterruption = { [weak self] in
            guard let self else { return }
            self.endSessionAfterSpeaking = false
            self.stopThinkingHeartbeat()
            MetricsCollector.shared.markInterrupted()
            self.readingEngine.stop()
            self.ttsService.stop()
            self.releaseReadingLease()
            Task { await self.gemini.interrupt() }
        }

        voiceCommandService.onConversationTimeout = { [weak self] in
            guard let self else { return }
            guard !self.readingEngine.isActive, !self.gemini.isProcessing, !self.isCapturingFromButton else { return }
            AppLog.info(.voice, "Conversation timeout — returning to idle")
            self.stopSession()
        }

        AudioSessionManager.shared.onRouteChange = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.currentOutputLabel = AudioSessionManager.shared.outputLabel
                AudioRouteObserver.shared.refresh()
                // §3D: Auto-flush `pendingUndeliveredPlan` immediately when Bluetooth reconnects!
                self.deliverPendingPlanIfGlassesAudioReady()
                if self.isSessionActive || self.voiceCommandService.isListening {
                    AppLog.info(.audio, "Audio route changed — reapplying preferred route")
                    await self.configureAudioForGlassesAsync(forceRestart: false)
                    if self.voiceCommandService.isListening && !self.voiceCommandService.isRecognitionHealthy {
                        self.voiceCommandService.stopListening()
                        self.startWakeWordListening()
                    }
                } else if !self.shouldUseButtonFirstA2DPIdle && self.settingsManager.settings.wakeWordEnabled && !self.shouldDeferWakeWordForMusic {
                    self.ensureWakeWordListeningIfEnabled()
                }
            }
        }

        settingsManager.onSettingsChanged = { [weak self] newSettings in
            self?.handleSettingsChanged(newSettings)
        }

        setupAIServiceCallbacks()
    }

    private func handleSettingsChanged(_ newSettings: AppSettings) {
        let old = lastAppliedSettings
        lastAppliedSettings = newSettings
        readingEngine.refreshConfigFromSettings()

        if newSettings.customModelChain != old.customModelChain {
            GeminiLiveService.modelChain = newSettings.customModelChain
            AppLog.info(.settings, "Synced Gemini modelChain -> \(GeminiLiveService.modelChain.joined(separator: " -> "))")
        }

        if !newSettings.keepSessionAliveInBackground && backgroundKeepAlive.isRunning {
            backgroundKeepAlive.stop()
        }

        if newSettings.preferGlassesMic != old.preferGlassesMic {
            if isSessionActive || voiceCommandService.isListening {
                configureAudioForGlasses(forceRestart: true)
            }
        } else if newSettings.wakeWordEnabled != old.wakeWordEnabled
                    || newSettings.buttonFirstA2DPMode != old.buttonFirstA2DPMode
                    || newSettings.usageMode != old.usageMode
                    || newSettings.wakeWord != old.wakeWord
                    || newSettings.recognitionLanguage != old.recognitionLanguage
                    || newSettings.pauseWakeWordDuringMusic != old.pauseWakeWordDuringMusic {
            if (shouldUseButtonFirstA2DPIdle || !newSettings.wakeWordEnabled || shouldDeferWakeWordForMusic) && !isSessionActive {
                if voiceCommandService.isListening { voiceCommandService.stopListening() }
                if !readingEngine.isActive && !ttsService.isSpeaking && !isRecording && !backgroundKeepAlive.isRunning {
                    Task { await AudioSessionManager.shared.deactivateSessionAsync() }
                }
            } else if newSettings.wakeWordEnabled && !voiceCommandService.isListening && !shouldDeferWakeWordForMusic && !shouldUseButtonFirstA2DPIdle {
                startWakeWordListening()
            } else {
                voiceCommandService.refreshSettings(isSessionActive: isSessionActive)
            }
        }
    }

    private func setupAIServiceCallbacks() {
        ttsService.onSpeechEnded = { [weak self] in
            guard let self else { return }
            if !self.ttsService.isAnswerLaneActive && (self.isCapturingFromButton || self.gemini.isProcessing) {
                return
            }
            if !self.readingEngine.isActive {
                self.scheduleEchoSettleAndResume()
            }
        }

        // Streamed v2.1 structured sections (Lesson 4 + Race-free RouteGuardian).
        gemini.onPartialAnswer = { [weak self] (partial: ParsedAnswer) in
            guard let self, self.isSessionActive || self.activeTurnID != nil, !partial.requestsCapture else { return }

            if !self.didStartStreamingReading {
                guard !partial.sections.isEmpty else { return }
                // Blueprint lesson 4: .speaking + isBargeInPaused BEFORE queueing speech!
                self.stopThinkingHeartbeat()
                self.answerDeliveryGeneration &+= 1
                self.agentState = .speaking
                self.voiceCommandService.isBargeInPaused = true
                self.didStartStreamingReading = true
                self.hasStartedReadingEngineForTurn = false
                self.pendingFinishReadingAfterRouteCheck = false

                let lang = self.detectReplyLanguage(sections: partial.sections, fallbackQuestion: self.activeTurnCommand)
                let assembler = ReplyAssembler(languageCode: lang, readLineNumbers: self.settingsManager.settings.readLineNumbers)
                var plan = assembler.emptyPlan(turnID: self.activeTurnID ?? UUID(), answerType: partial.type)
                _ = assembler.update(&plan, streamed: partial)
                self.activeReplyAssembler = assembler
                self.streamingPlan = plan
                self.activePlan = plan
                self.activePlanPhotoID = self.activePhotoContext?.id
                self.aiTranscript = plan.segments.map(\.displayText).joined(separator: "\n")
                MetricsCollector.shared.markFirstToken()
                let leadIn = self.settingsManager.settings.resolvedStatusCueMode == .full
                    ? (lang == "vi" ? "AI đang phản hồi." : "AI is responding.") : nil
                self.startReadingWithRouteGuardian(plan: plan, leadIn: leadIn, isStreamingTurn: true)
                return
            }

            guard let assembler = self.activeReplyAssembler, var plan = self.streamingPlan else { return }
            let added = assembler.update(&plan, streamed: partial)
            self.streamingPlan = plan
            self.activePlan = plan
            self.aiTranscript = plan.segments.map(\.displayText).joined(separator: "\n")
            if !added.isEmpty {
                if self.pendingUndeliveredPlan != nil {
                    self.pendingUndeliveredPlan = plan
                } else if self.hasStartedReadingEngineForTurn && !self.isVerifyingRouteForAnswer {
                    self.readingEngine.append(added, answerType: plan.answerType)
                }
            }
        }

        // Streamed v4.0 EssayWireV3 structured IR (never passes raw @META tags to AnswerFormat).
        gemini.onPartialEssayWire = { [weak self] (partialIR: EssayProofIR) in
            guard let self else { return }
            guard self.isSessionActive || self.activeTurnID != nil else { return }
            guard !partialIR.requestsCapture else { return }

            let turnID = self.activeTurnID ?? UUID()
            var compiled = partialIR.compileReadingPlan(
                turnID: turnID,
                readLineNumbers: self.settingsManager.settings.readLineNumbers
            )
            compiled.isComplete = false
            guard !compiled.segments.isEmpty else { return }

            self.activeEssayIR = partialIR

            if !self.didStartStreamingReading {
                // Lesson 4: .speaking + isBargeInPaused BEFORE queueing speech!
                self.stopThinkingHeartbeat()
                self.answerDeliveryGeneration &+= 1
                self.agentState = .speaking
                self.voiceCommandService.isBargeInPaused = true
                self.didStartStreamingReading = true
                self.hasStartedReadingEngineForTurn = false
                self.pendingFinishReadingAfterRouteCheck = false
                self.deliveredEssaySegmentCount = compiled.segments.count
                self.streamingPlan = compiled
                self.activePlan = compiled
                self.activePlanPhotoID = self.activePhotoContext?.id
                self.aiTranscript = compiled.segments.map(\.displayText).joined(separator: "\n")
                MetricsCollector.shared.markFirstToken()

                let leadIn = self.settingsManager.settings.resolvedStatusCueMode == .full
                    ? (compiled.languageCode == "vi" ? "AI đang phản hồi." : "AI is responding.")
                    : nil
                self.startReadingWithRouteGuardian(plan: compiled, leadIn: leadIn, isStreamingTurn: true)
                return
            }

            self.streamingPlan = compiled
            self.activePlan = compiled
            self.aiTranscript = compiled.segments.map(\.displayText).joined(separator: "\n")
            if compiled.segments.count > self.deliveredEssaySegmentCount {
                let added = Array(compiled.segments[self.deliveredEssaySegmentCount...])
                self.deliveredEssaySegmentCount = compiled.segments.count
                if self.pendingUndeliveredPlan != nil {
                    self.pendingUndeliveredPlan = compiled
                } else if self.hasStartedReadingEngineForTurn && !self.isVerifyingRouteForAnswer {
                    self.readingEngine.append(added, answerType: compiled.answerType)
                }
            }
        }

        // Final reply (supports both EssayWireV3 & legacy v2.1 AnswerFormat + Race-Free Route Verification!).
        gemini.onAnswerComplete = { [weak self] (raw: String, finishReason: String?) in
            guard let self else { return }
            guard self.isSessionActive || self.activeTurnID != nil else { return }
            self.stopThinkingHeartbeat()

            if let actualModel = self.gemini.lastUsedModel {
                MetricsCollector.shared.markCommit(backend: "gemini", model: actualModel, ttsEngine: "apple")
            }

            let turnID = self.activeTurnID ?? UUID()
            let readLineNums = self.settingsManager.settings.readLineNumbers
            let isWireV3 = EssayWireV3Parser.isEssayWireV3(raw)
            var finalPlan: ReadingPlan
            var endsConversation = false

            if isWireV3 {
                let ir = EssayWireV3Parser.parse(raw, finishReason: finishReason)
                if ir.requestsCapture {
                    MetricsCollector.shared.abandonTurn()
                    return
                }
                self.activeEssayIR = ir
                endsConversation = ir.endsConversation
                MetricsCollector.shared.markFirstToken()
                MetricsCollector.shared.markGenerationDone()

                finalPlan = EssayWireV3Parser.parseToReadingPlan(
                    raw,
                    turnID: turnID,
                    fallbackLanguageCode: SolverIntent.speaksVietnamese ? "vi" : "en",
                    readLineNumbers: readLineNums,
                    finishReason: finishReason
                )

                if self.didStartStreamingReading {
                    self.streamingPlan = finalPlan
                    if self.pendingUndeliveredPlan != nil {
                        self.pendingUndeliveredPlan = finalPlan
                    } else if self.isVerifyingRouteForAnswer || !self.hasStartedReadingEngineForTurn {
                        self.pendingFinishReadingAfterRouteCheck = true
                    } else {
                        if finalPlan.segments.count > self.deliveredEssaySegmentCount {
                            let tail = Array(finalPlan.segments[self.deliveredEssaySegmentCount...])
                            self.deliveredEssaySegmentCount = finalPlan.segments.count
                            self.readingEngine.append(tail, answerType: finalPlan.answerType)
                        }
                        self.readingEngine.finishAppending(answerType: finalPlan.answerType)
                    }
                } else if !finalPlan.segments.isEmpty {
                    self.answerDeliveryGeneration &+= 1
                    self.agentState = .speaking
                    self.voiceCommandService.isBargeInPaused = true
                    self.streamingPlan = finalPlan
                    self.hasStartedReadingEngineForTurn = false
                    self.pendingFinishReadingAfterRouteCheck = true
                    let leadIn = self.settingsManager.settings.resolvedStatusCueMode == .full
                        ? (finalPlan.languageCode == "vi" ? "AI đang phản hồi." : "AI is responding.")
                        : nil
                    self.startReadingWithRouteGuardian(plan: finalPlan, leadIn: leadIn, isStreamingTurn: true)
                } else {
                    MetricsCollector.shared.abandonTurn()
                }
            } else {
                let parsed = AnswerFormat.parse(raw, finishReason: finishReason)
                if parsed.requestsCapture {
                    MetricsCollector.shared.abandonTurn()
                    return
                }
                endsConversation = parsed.endsConversation
                MetricsCollector.shared.markFirstToken()
                MetricsCollector.shared.markGenerationDone()

                if self.didStartStreamingReading, let assembler = self.activeReplyAssembler, var plan = self.streamingPlan {
                    let tail = assembler.finish(&plan, with: parsed)
                    self.streamingPlan = plan
                    finalPlan = plan
                    if self.pendingUndeliveredPlan != nil {
                        self.pendingUndeliveredPlan = finalPlan
                    } else if self.isVerifyingRouteForAnswer || !self.hasStartedReadingEngineForTurn {
                        self.pendingFinishReadingAfterRouteCheck = true
                    } else {
                        if !tail.isEmpty {
                            self.readingEngine.append(tail, answerType: plan.answerType)
                        }
                        self.readingEngine.finishAppending(answerType: plan.answerType)
                    }
                } else {
                    let lang = self.detectReplyLanguage(sections: parsed.sections, fallbackQuestion: self.activeTurnCommand)
                    let assembler = ReplyAssembler(languageCode: lang, readLineNumbers: readLineNums)
                    let plan = assembler.plan(turnID: turnID, parsed: parsed)
                    finalPlan = plan
                    if !plan.segments.isEmpty {
                        // Lesson 4: .speaking + isBargeInPaused BEFORE queueing speech!
                        self.answerDeliveryGeneration &+= 1
                        self.agentState = .speaking
                        self.voiceCommandService.isBargeInPaused = true
                        self.streamingPlan = plan
                        self.hasStartedReadingEngineForTurn = false
                        self.pendingFinishReadingAfterRouteCheck = true
                        let leadIn = self.settingsManager.settings.resolvedStatusCueMode == .full
                            ? (lang == "vi" ? "AI đang phản hồi." : "AI is responding.")
                            : nil
                        self.startReadingWithRouteGuardian(plan: plan, leadIn: leadIn, isStreamingTurn: true)
                    } else {
                        MetricsCollector.shared.abandonTurn()
                    }
                }
            }

            self.activePlan = finalPlan
            self.activePlanPhotoID = self.activePhotoContext?.id
            let displayJoined = finalPlan.segments.map(\.displayText).joined(separator: "\n")
            let spokenJoined = finalPlan.segments.map(\.speechText).joined(separator: " ")
            self.aiTranscript = displayJoined
            if !spokenJoined.isEmpty && !endsConversation {
                self.lastSpokenAnswer = spokenJoined
            }
            self.endSessionAfterSpeaking = endsConversation
            self.recordAssistantReply(displayJoined, reading: finalPlan.record)
            self.activeTurnID = nil
            // Keep `streamingPlan` alive until `startReadingWithRouteGuardian` finishes if route check is still in flight!
            if !self.isVerifyingRouteForAnswer {
                self.streamingPlan = nil
            }
            self.activeReplyAssembler = nil
            self.didStartStreamingReading = false
            self.deliveredEssaySegmentCount = 0
        }

        gemini.processingChangedCallback = { [weak self] (isProcessing: Bool) in
            guard let self else { return }
            if isProcessing {
                self.agentState = .thinking
                self.didStartStreamingReading = false
                self.deliveredEssaySegmentCount = 0
                self.hasStartedReadingEngineForTurn = false
                self.pendingFinishReadingAfterRouteCheck = false
                self.streamingPlan = nil
                self.activeReplyAssembler = nil
            } else {
                self.stopThinkingHeartbeat()
                if self.didStartStreamingReading {
                    if self.hasStartedReadingEngineForTurn && !self.isVerifyingRouteForAnswer {
                        self.readingEngine.finishAppending()
                    } else if self.isVerifyingRouteForAnswer {
                        self.pendingFinishReadingAfterRouteCheck = true
                    }
                    self.didStartStreamingReading = false
                }
                if self.agentState == .thinking
                    && !self.ttsService.isSpeaking && self.ttsService.pendingUtterances == 0 && !self.readingEngine.isActive {
                    self.agentState = self.isSessionActive ? .listening : .idle
                }
            }
        }

        gemini.onCaptureRequested = { [weak self] (_: String) async -> Data? in
            guard let self else { return nil }
            return await self.captureForAgent()
        }

        // Legacy v3 status callback (kept for fallback paths; deduplicated against v4 telemetry via coalesceKey).
        gemini.onStatusUpdate = { [weak self] status in
            guard let self else { return }
            guard self.isSessionActive || self.activeTurnID != nil else { return }
            switch status {
            case .preparingImage:
                self.announceStage(.optimizingPhoto)

            case .uploading(let progress, let kilobytes):
                let pct = Int((progress * 100).rounded())
                let shouldSpeakStart = !self.didAnnounceUploadStart && pct <= 20
                let shouldSpeakHalf = !self.didAnnounceUploadHalfway && pct >= 45 && pct < 95
                if shouldSpeakStart { self.didAnnounceUploadStart = true }
                if shouldSpeakHalf { self.didAnnounceUploadHalfway = true }
                self.announceStage(
                    .uploadingProgress(percent: pct, kilobytes: kilobytes),
                    allowSpeech: shouldSpeakStart || shouldSpeakHalf
                )

            case .waitingForModel(let model, let keyLabel):
                let hasPhoto = self.currentTranscriptPhotoData != nil || !self.pendingCapturePages.isEmpty
                let isFirstWait = !self.didAnnounceThinking
                self.didAnnounceThinking = true
                self.announceStage(
                    .analyzingProblem(model: model, keyLabel: keyLabel, hasPhoto: hasPhoto),
                    allowSpeech: isFirstWait
                )
                self.startThinkingHeartbeat(model: model, keyLabel: keyLabel, hasPhoto: hasPhoto)

            case .retrying(let code, let reason, let spokenCue):
                self.stopThinkingHeartbeat()
                self.announceStage(.retrying(code: code, screenReason: reason, spokenReason: spokenCue))

            case .streaming(let model):
                self.stopThinkingHeartbeat()
                if !self.didStartStreamingReading {
                    self.announceStage(.aiResponding(model: model), allowSpeech: false)
                }
            }
        }

        // v4.0 Continuous Spoken Pipeline Telemetry (§3E) — maps EVERY stage with coalesceKey + Dual-Lane protection!
        gemini.onTelemetryEvent = { [weak self] event in
            guard let self else { return }
            guard self.isSessionActive || self.activeTurnID != nil else { return }
            self.handleGeminiTelemetry(event)
        }
    }

    private func handleGeminiTelemetry(_ event: GeminiTelemetryEvent) {
        switch event {
        case .preparingLosslessMedia(let pageCount, _):
            announceStage(.photoReceived(pageIndex: pageCount, totalPages: pageCount), allowSpeech: false)

        case .uploadStarted(let totalKB, let resumedFromKB):
            if resumedFromKB > 0 {
                let pct = Int((Double(resumedFromKB) / Double(max(1, totalKB)) * 100.0).rounded())
                announceStage(.uploadInterruptedResuming(percent: pct))
            } else {
                didAnnounceUploadStart = true
                announceStage(.uploadingProgress(percent: 5, kilobytes: totalKB))
            }

        case .uploadProgress(let percent, _, let totalKB, _):
            let milestone = percent >= 75 ? 75 : (percent >= 50 ? 50 : (percent >= 25 ? 25 : percent))
            announceStage(.uploadingProgress(percent: milestone, kilobytes: totalKB))

        case .uploadInterruptedResuming(let percent, _):
            announceStage(.uploadInterruptedResuming(percent: percent))

        case .uploadCompleted(let totalKB, let fromCache):
            if !fromCache {
                announceStage(.uploadCompleted(kilobytes: totalKB))
            }

        case .handoverWaiting:
            announceStage(.networkHandover)

        case .waitingForModel(let model, let keyLabel):
            let hasPhoto = currentTranscriptPhotoData != nil || !pendingCapturePages.isEmpty
            let isFirstWait = !didAnnounceThinking
            didAnnounceThinking = true
            announceStage(.analyzingProblem(model: model, keyLabel: keyLabel, hasPhoto: hasPhoto), allowSpeech: isFirstWait)
            startThinkingHeartbeat(model: model, keyLabel: keyLabel, hasPhoto: hasPhoto)

        case .verifyingMath:
            announceStage(.verifyingMath(model: gemini.lastUsedModel ?? GeminiLiveService.modelName))

        case .reasoningHeartbeat(let elapsedSeconds):
            announceStage(.thinkingHeartbeat(model: gemini.lastUsedModel ?? GeminiLiveService.modelName, elapsedSeconds: elapsedSeconds))

        case .streamingStarted(let model):
            stopThinkingHeartbeat()
            announceStage(.aiResponding(model: model), allowSpeech: !didStartStreamingReading)

        case .streamingProgress(_, let completedLines):
            if completedLines > 0 && completedLines % 4 == 0 {
                let label = SolverIntent.speaksVietnamese ? "dòng \(completedLines)" : "line \(completedLines)"
                announceStage(.responseProgress(percent: nil, stepLabel: label), allowSpeech: !readingEngine.isActive)
            }

        case .resumingStream:
            announceStage(.retryingAttempt(attempt: 1, reason: "Đang nối tiếp phần lời giải còn lại"))

        case .keyFailoverRehydrating(_, _):
            let total = max(1, GeminiLiveService.parseKeys(settingsManager.settings.geminiAPIKey).count)
            announceStage(.switchingKey(keyIndex: min(2, total), totalKeys: total))

        case .modelFallback(_, let toModel, _):
            announceStage(.switchingModel(model: toModel))

        case .streamingCompleted:
            announceStage(.responseCompleted, allowSpeech: !readingEngine.isActive)

        case .captivePortalDetected:
            stopThinkingHeartbeat()
            announceStage(.captivePortalBlocked, autoClearAfter: 10.0)

        case .queuedOffline:
            stopThinkingHeartbeat()
            announceStage(.queuedOffline, autoClearAfter: 8.0)

        case .failed(let detail, let message):
            stopThinkingHeartbeat()
            if detail == .captivePortal {
                announceStage(.captivePortalBlocked, autoClearAfter: 10.0)
            } else {
                announceStage(.terminalError(title: "Phản hồi lỗi từ AI", detail: message, spoken: nil), autoClearAfter: 10.0)
            }
        }
    }

    /// Runs live `AVAudioSession` + Bluetooth route verification BEFORE EVERY spoken answer (§3D / `C-01`).
    /// Never takes an unverified cache fast-path, and never drops segments arriving mid-check.
    private func startReadingWithRouteGuardian(
        plan: ReadingPlan,
        leadIn: String?,
        isStreamingTurn: Bool = false
    ) {
        answerDeliveryGeneration &+= 1
        let generation = answerDeliveryGeneration
        let epoch = turnEpoch
        isVerifyingRouteForAnswer = true
        hasStartedReadingEngineForTurn = false
        pendingUndeliveredPlan = nil
        if isStreamingTurn {
            streamingPlan = plan
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            let verification = await self.prepareAudioForOutput(isStatusCue: false)
            guard generation == self.answerDeliveryGeneration, epoch == self.turnEpoch else {
                return
            }

            // Grab the latest plan including every segment streamed during the route check.
            var latestPlan = isStreamingTurn ? (self.streamingPlan ?? self.activePlan ?? plan) : plan
            if isStreamingTurn && self.pendingFinishReadingAfterRouteCheck {
                latestPlan.isComplete = true
            }
            self.isVerifyingRouteForAnswer = false

            if self.shouldBlockPhoneLeak(for: verification) {
                AppLog.warning(.audio, "Glasses audio unavailable after retries — buffering answer in pendingUndeliveredPlan (glassesOnlyPlayback=true)")
                self.pendingUndeliveredPlan = latestPlan
                if isStreamingTurn {
                    self.streamingPlan = nil
                    self.pendingFinishReadingAfterRouteCheck = false
                }
                self.agentState = .idle
                self.voiceCommandService.isBargeInPaused = false
                HapticFeedback.warning()
                SoundService.shared.playWarningHapticPulse(count: 2)
                self.announceStage(.deliveryPendingGlasses, allowSpeech: false)
                return
            }

            self.hasStartedReadingEngineForTurn = true
            self.readingEngine.start(plan: latestPlan, leadIn: leadIn)
            if isStreamingTurn && self.pendingFinishReadingAfterRouteCheck {
                self.pendingFinishReadingAfterRouteCheck = false
                if !latestPlan.isComplete {
                    self.readingEngine.finishAppending(answerType: latestPlan.answerType)
                }
                if !self.didStartStreamingReading {
                    self.streamingPlan = nil
                }
            }
        }
    }

    /// Anti-English-Lock (§1.1): strips `$...$` & LaTeX commands before detecting language!
    private func detectReplyLanguage(sections: [AnswerSection], fallbackQuestion: String) -> String {
        AnswerFormat.detectLanguage(
            sections: sections,
            fallbackQuestion: fallbackQuestion,
            defaultVietnamese: SolverIntent.speaksVietnamese
        )
    }

    private func startWakeWordListening() {
        voiceCommandService.syncAuthorizationStatus()
        guard !shouldUseButtonFirstA2DPIdle else { return }
        guard settingsManager.settings.wakeWordEnabled else { return }
        guard voiceCommandService.authorizationStatus == .authorized else { return }
        if shouldDeferWakeWordForMusic { return }
        guard wakeWordStartTask == nil else { return }

        wakeWordStartTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.wakeWordStartTask = nil }

            if AVAudioApplication.shared.recordPermission == .undetermined {
                let granted = await AVAudioApplication.requestRecordPermission()
                guard granted else {
                    self.errorMessage = "Chưa cấp quyền Micro để lắng nghe từ đánh thức."
                    return
                }
            } else if AVAudioApplication.shared.recordPermission != .granted {
                return
            }

            let retryDelaysNs: [UInt64] = [0, 700_000_000, 1_500_000_000]
            var lastError: Error?
            for (attempt, delayNs) in retryDelaysNs.enumerated() {
                if delayNs > 0 { try? await Task.sleep(nanoseconds: delayNs) }
                guard !Task.isCancelled, self.settingsManager.settings.wakeWordEnabled,
                      !self.shouldDeferWakeWordForMusic, !self.shouldUseButtonFirstA2DPIdle else { return }
                if self.voiceCommandService.isListening && self.voiceCommandService.isRecognitionHealthy {
                    self.isVoiceReady = true
                    return
                }
                await self.configureAudioForGlassesAsync(forceRestart: attempt > 0)
                do {
                    try self.voiceCommandService.startListening()
                    self.isVoiceReady = true
                    if self.errorMessage == VoiceCommandError.audioEngineUnavailable.errorDescription {
                        self.errorMessage = nil
                    }
                    AppLog.info(.voice, "Started wake word listening (attempt \(attempt + 1), route=\(AudioSessionManager.shared.currentRouteDescription))")
                    return
                } catch {
                    lastError = error
                    AppLog.warning(.voice, "Wake-word start attempt \(attempt + 1) failed: \(error.localizedDescription)")
                }
            }
            if let lastError {
                AppLog.error(.voice, "Failed to start wake-word listening after retries: \(lastError.localizedDescription)")
                self.errorMessage = lastError.localizedDescription
            }
        }
    }

    // MARK: - Command routing

    func sendTypedCommand(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        advanceTurnEpoch()
        stopThinkingHeartbeat()
        readingEngine.stop()
        ttsService.stop()
        releaseReadingLease()
        pendingUndeliveredPlan = nil
        if voiceCommandService.isListening && (voiceCommandService.state == .conversationMode || voiceCommandService.state == .listening) {
            voiceCommandService.enterProcessingState()
        }
        errorMessage = nil
        isRepeatingViaGlasses = false
        userTranscript = trimmed
        aiTranscript = ""
        endSessionAfterSpeaking = false
        activeTurnID = UUID()
        activeTurnCommand = trimmed
        historyAwaitingReply = true
        resetTurnSpokenMilestones()
        ensureSessionKeepAliveIfEnabled()
        let hasPhoto = activePhotoContext?.isFresh == true || !pendingCapturePages.isEmpty
        announceStage(.analyzingProblem(model: GeminiLiveService.modelName, keyLabel: "key 1", hasPhoto: hasPhoto), allowSpeech: false)

        MetricsCollector.shared.markCommit(
            backend: "gemini",
            model: gemini.lastUsedModel ?? GeminiLiveService.modelName,
            ttsEngine: "apple"
        )

        Task { @MainActor in
            _ = await prepareAudioForOutput(isStatusCue: false)
            await sendCommand(trimmed, allowRepeat: true)
        }
    }

    func replayFromHistory(_ record: ReadingRecord) {
        let plan = ReadingPlan(record: record)
        isRepeatingViaGlasses = false
        pendingUndeliveredPlan = nil
        activePlan = plan
        aiTranscript = plan.segments.map(\.displayText).joined(separator: "\n")
        if voiceCommandService.isListening && (voiceCommandService.state == .conversationMode || voiceCommandService.state == .listening) {
            voiceCommandService.enterProcessingState()
        }
        startReadingWithRouteGuardian(plan: plan, leadIn: nil)
    }

    func detachPhoto() {
        activePhotoContext = nil
        currentTranscriptPhotoData = nil
        pendingCapturePages.removeAll()
        pendingBundleID = UUID()
        HapticFeedback.light()
        AppLog.info(.photo, "Photo(s) detached by user")
    }

    /// Captures an additional full-quality page (`1...4`) into `pendingCapturePages` for multi-page essays.
    func captureNextPage() async {
        guard pendingCapturePages.count < CaptureBundle.maxPages else {
            let msg = SolverIntent.speaksVietnamese
                ? "Đã đạt tối đa \(CaptureBundle.maxPages) trang cho một lượt giải."
                : "Maximum \(CaptureBundle.maxPages) pages reached for one capture bundle."
            flashStatusMessage(msg)
            enqueueNonPreemptingStatusCue(msg, coalesceKey: "capture")
            return
        }
        Task { await gemini.prewarmConnection() }
        HapticFeedback.light()
        let nextIndex = pendingCapturePages.count + 1
        let captureRequestedAt = Date()
        announceStage(.capturingPhoto(highResolution: settingsManager.settings.fullResolutionPhotos))

        guard let data = await acquireGlassesPhoto(freshSince: captureRequestedAt) else {
            HapticFeedback.error()
            announceStage(.failed(title: "Chưa nhận được ảnh trang \(nextIndex)", detail: "Kiểm tra kết nối kính và thử chụp lại", spoken: SolverIntent.photoFailedMessage), autoClearAfter: 5.0)
            return
        }

        let sourceTag = glassesManager.lastPhotoSource ?? "glasses"
        if let page = await prepareLosslessPage(data, sourceTag: sourceTag, pageIndex: nextIndex) {
            pendingCapturePages.append(page)
            activePhotoContext = CapturedPhotoContext(data: data, source: sourceTag)
            currentTranscriptPhotoData = data
            HapticFeedback.success()
            announceStage(.photoReceived(pageIndex: pendingCapturePages.count, totalPages: pendingCapturePages.count), autoClearAfter: 4.0)
        }
    }

    /// Submits all queued `pendingCapturePages` (`1...4` pages) as one lossless `CaptureBundle`.
    func solvePendingCaptureBundle() {
        guard !pendingCapturePages.isEmpty else { return }
        sendTypedCommand(SolverIntent.solvePhotoQuestion)
    }

    private func photoSourceEnum(from sourceTag: String) -> PhotoSource {
        let lower = sourceTag.lowercased()
        if lower.contains("12mp") || lower.contains("camera") || lower.contains("full") {
            return .cameraPhoto12MP
        }
        if lower.contains("roll") || lower.contains("album") {
            return .metaAlbum
        }
        return .streamStill1440p
    }

    private func prepareLosslessPage(_ rawData: Data, sourceTag: String, pageIndex: Int) async -> PreparedPage? {
        do {
            let page = try await ImagePrepActor.shared.prepareCapturedFrame(
                rawData,
                source: photoSourceEnum(from: sourceTag),
                pageIndex: pageIndex,
                bundleID: pendingBundleID,
                allowLosslessMarginCrop: settingsManager.settings.allowLosslessMarginCrop
            )
            if let warn = page.quality.warningMessageVietnamese, !warn.isEmpty {
                announceStage(.photoQualityWarning(reason: warn, spoken: warn), autoClearAfter: 4.5)
            }
            return page
        } catch {
            AppLog.warning(.photo, "ImagePrepActor failed (\(error.localizedDescription)) — falling back to lossless raw bytes")
            return nil
        }
    }

    private func sendCommand(_ command: String, allowRepeat: Bool = false) async {
        if SolverIntent.isStopCommand(command) {
            performFullStop()
            return
        }

        let now = Date()
        if !allowRepeat, command == lastProcessedCommand, now.timeIntervalSince(lastProcessedAt) < 4 {
            activeTurnID = nil
            historyAwaitingReply = false
            MetricsCollector.shared.abandonTurn()
            return
        }
        lastProcessedCommand = command
        lastProcessedAt = now
        agentState = .thinking

        let epoch = turnEpoch
        let turnLease = backgroundKeepAlive.acquireLease(reason: .activeTurn)
        defer {
            backgroundKeepAlive.releaseLease(id: turnLease.id)
        }

        if !ConversationManager.shared.isCurrentConversationFresh {
            gemini.clearConversationHistory()
        }

        var photo: Data?
        var bundleToSend: CaptureBundle? = nil

        if !pendingCapturePages.isEmpty {
            let pages = pendingCapturePages
            let bundleID = pendingBundleID
            pendingCapturePages.removeAll()
            pendingBundleID = UUID()
            bundleToSend = await ImagePrepActor.shared.makeBundle(pages: pages, bundleID: bundleID, epoch: epoch)
            if let first = pages.first {
                photo = activePhotoContext?.data ?? (try? Data(contentsOf: first.binaryFileURL))
            }
            AppLog.info(.photo, "Prepared multi-page CaptureBundle (\(pages.count) page(s), \(max(1, (bundleToSend?.totalByteCount ?? 0) / 1024)) KB lossless)")
        } else if let context = activePhotoContext, context.isFresh {
            activePhotoContext?.useCount += 1
            photo = context.data
            if let prepared = await prepareLosslessPage(context.data, sourceTag: context.source, pageIndex: 1) {
                bundleToSend = await ImagePrepActor.shared.makeBundle(pages: [prepared], bundleID: pendingBundleID, epoch: epoch)
                pendingBundleID = UUID()
            }
            AppLog.info(.photo, "Fusing zero-loss photo context (\(context.data.count) bytes, use #\(context.useCount))")
        }

        guard epoch == turnEpoch else { return }

        currentTranscriptPhotoData = photo
        ConversationManager.shared.addUserMessage(command, photoData: photo)
        didAnnounceUploadStart = false
        didAnnounceUploadHalfway = false
        didAnnounceThinking = false

        let conversationID = ConversationManager.shared.currentConversation?.id ?? UUID()
        let complexity: MathComplexityHint = settingsManager.settings.usageMode == .study ? .standardEssay : .auto

        do {
            if let bundleToSend {
                try await gemini.sendBundleTurn(
                    prompt: command,
                    bundle: bundleToSend,
                    audio: nil,
                    complexity: complexity,
                    epoch: epoch,
                    conversationID: conversationID
                )
            } else {
                try await gemini.sendRESTMessage(command, imageData: photo)
            }
        } catch {
            guard epoch == turnEpoch else { return }
            handleSendFailure(error, command: command)
        }
    }

    private func handleSendFailure(_ error: Error, command: String) {
        stopThinkingHeartbeat()
        if error is CancellationError {
            MetricsCollector.shared.abandonTurn()
            endBackgroundWork()
            return
        }
        let failureKind = gemini.lastFailureKind
        let failureDetail = gemini.lastFailureDetail
        AppLog.error(.gemini, "Send failed [kind=\(String(describing: failureKind)), detail=\(String(describing: failureDetail))]: \(error.localizedDescription)")
        MetricsCollector.shared.abandonTurn()

        let spokenError = SolverIntent.failureMessage(for: command, error: error, kind: failureKind, detail: failureDetail)
        if historyAwaitingReply {
            ConversationManager.shared.addAssistantMessage("⚠️ \(spokenError)", reading: nil)
            historyAwaitingReply = false
        }
        errorMessage = spokenError
        aiTranscript = spokenError
        let cardTitle: String
        if failureDetail == .captivePortal {
            cardTitle = "Wi-Fi bị chặn Captive Portal"
        } else {
            switch failureKind {
            case .offline: cardTitle = "Mất kết nối mạng (đã lưu hàng đợi)"
            case .badAPIKey: cardTitle = "Lỗi API key Google Gemini"
            case .rateLimited: cardTitle = "Hết hạn mức API (HTTP 429)"
            case .serverOverloaded: cardTitle = "Máy chủ Google quá tải (HTTP 503)"
            case .modelUnavailable: cardTitle = "Model không khả dụng (HTTP 404)"
            case .blockedOrInvalid: cardTitle = "Gemini từ chối yêu cầu"
            case .network, .none: cardTitle = "Lỗi kết nối mạng tới Gemini"
            }
        }
        announceStage(.terminalError(title: cardTitle, detail: error.localizedDescription, spoken: spokenError), autoClearAfter: 10.0, allowSpeech: false)

        let shouldSpeak = (isSessionActive || activeTurnID != nil) && !ttsService.isAnswerLaneActive
        activeTurnID = nil
        if shouldSpeak {
            Task { @MainActor in
                let verification = await self.prepareAudioForOutput(isStatusCue: false)
                if !self.shouldBlockPhoneLeak(for: verification) {
                    self.speakResponse(spokenError)
                } else {
                    HapticFeedback.error()
                    self.agentState = self.isSessionActive ? .listening : .idle
                    self.endBackgroundWork()
                }
            }
        } else {
            agentState = isSessionActive ? .listening : .idle
            endBackgroundWork()
        }
    }

    // MARK: - POV Recording

    func toggleRecording() {
        if isRecording {
            sessionRecorder.stop()
        } else {
            Task { await startRecording() }
        }
    }

    private func startRecording() async {
        guard glassesManager.isRegistered else {
            errorMessage = "Hãy kết nối kính trước khi ghi hình."
            return
        }
        if !glassesManager.isStreaming {
            await glassesManager.startStreaming(reason: "pov_recording")
        }
        guard glassesManager.isStreaming else {
            errorMessage = "Không bật được camera kính để ghi hình."
            return
        }

        glassesManager.onVideoSampleBuffer = { [weak self] sampleBuffer in
            self?.sessionRecorder.appendVideoSampleBuffer(sampleBuffer)
        }

        sessionRecorder.onFinished = { [weak self] url in
            guard let self else { return }
            self.isRecording = false
            self.glassesManager.onVideoSampleBuffer = nil
            self.showRecordingStatus(url != nil ? "Đã lưu vào Ảnh" : "Không lưu được bản ghi")
            if self.glassesManager.isStreaming {
                Task { await self.glassesManager.stopStreaming() }
            }
        }

        if !voiceCommandService.isListening {
            try? voiceCommandService.startListening()
        }
        do {
            try sessionRecorder.start()
            isRecording = true
        } catch {
            glassesManager.onVideoSampleBuffer = nil
            errorMessage = "Không bắt đầu ghi được: \(error.localizedDescription)"
        }
    }

    private func showRecordingStatus(_ text: String) {
        recordingStatus = text
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if self?.recordingStatus == text { self?.recordingStatus = nil }
        }
    }

    // MARK: - Photo capture (Zero-Quality-Loss + TLS Pre-Warm + Post-capture route restoration)

    private func acquireGlassesPhoto(freshSince: Date? = nil) async -> Data? {
        // Pre-warm TLS 1.3 / HTTP/3 QUIC while glasses transfer bytes over Bluetooth!
        Task { await gemini.prewarmConnection() }

        defer {
            AppLog.info(.audio, "Post-capture route: \(AudioSessionManager.shared.currentRouteDescription), otherAudio=\(AudioSessionManager.shared.isOtherAudioPlaying)")
            currentOutputLabel = AudioSessionManager.shared.outputLabel
            AudioRouteObserver.shared.refresh()
            if isSessionActive || voiceCommandService.isListening {
                configureAudioForGlasses(forceRestart: false)
            }
        }

        if isRecording {
            if let raw = await glassesManager.capturePhotoFromActiveStream(timeout: 8.0) {
                return PhotoPayload.losslessUploadData(from: raw)
            }
            return nil
        }
        if glassesManager.isRegistered,
           let direct = await glassesManager.captureFullResolutionPhoto(
               fullResolution: settingsManager.settings.fullResolutionPhotos) {
            return PhotoPayload.losslessUploadData(from: direct)
        }
        if let freshSince {
            let minDate = freshSince.addingTimeInterval(-3.0)
            let synced = await RecentPhotoScanner.shared.fetchMostRecentPhoto(
                withinSeconds: 20.0,
                minCreationDate: minDate,
                ignoreConsumed: true,
                markConsumed: true
            )
            if synced == nil {
                AppLog.warning(.photo, "Direct glasses capture failed and no new Meta album photo arrived since \(minDate)")
            }
            return synced
        }
        return await RecentPhotoScanner.shared.fetchMostRecentPhoto(
            withinSeconds: SolverIntent.recentPhotoWindow,
            ignoreConsumed: false,
            markConsumed: true
        )
    }

    private func captureForAgent() async -> Data? {
        HapticFeedback.light()
        resetTurnSpokenMilestones()
        announceStage(.capturingPhoto(highResolution: settingsManager.settings.fullResolutionPhotos))
        let data = await acquireGlassesPhoto(freshSince: nil)
        if let data {
            let source = glassesManager.lastPhotoSource ?? "camera-roll"
            activePhotoContext = CapturedPhotoContext(data: data, source: source)
            currentTranscriptPhotoData = data
            ConversationManager.shared.attachPhotoToLatestUserMessage(data)
            HapticFeedback.success()
            AppLog.info(.photo, "Agent capture: got lossless photo (\(data.count) bytes, source=\(source))")
        } else {
            HapticFeedback.error()
            announceStage(.failed(title: "Không lấy được ảnh từ kính", detail: "Hãy bấm nút chụp trên kính rồi thử lại", spoken: SolverIntent.photoFailedMessage), autoClearAfter: 5.0, allowSpeech: false)
        }
        return data
    }

    func snapPhotoFromGlasses() async {
        HapticFeedback.light()
        AppLog.info(.photo, "Manual photo snap requested from glasses")
        let captureRequestedAt = Date()
        resetTurnSpokenMilestones()
        errorMessage = nil
        activePhotoContext = nil
        currentTranscriptPhotoData = nil
        pendingCapturePages.removeAll()
        pendingBundleID = UUID()
        announceStage(.capturingPhoto(highResolution: settingsManager.settings.fullResolutionPhotos))
        let data = await acquireGlassesPhoto(freshSince: captureRequestedAt)

        if let data {
            let source = glassesManager.lastPhotoSource ?? "camera-roll"
            activePhotoContext = CapturedPhotoContext(data: data, source: source)
            currentTranscriptPhotoData = data
            if let page = await prepareLosslessPage(data, sourceTag: source, pageIndex: 1) {
                pendingCapturePages = [page]
            }
            HapticFeedback.success()
            announceStage(.photoReceived(pageIndex: 1, totalPages: 1), autoClearAfter: 3.5)
            AppLog.info(.photo, "Manual lossless photo context cached (\(data.count) bytes, source=\(source))")
        } else {
            HapticFeedback.error()
            let message = SolverIntent.photoFailedMessage
            errorMessage = message
            announceStage(.failed(title: "Chưa nhận được ảnh từ kính", detail: "Kiểm tra kết nối kính và thử chụp lại", spoken: message), autoClearAfter: 6.0, allowSpeech: false)
            let verification = await prepareAudioForOutput(isStatusCue: false)
            if !shouldBlockPhoneLeak(for: verification) {
                speakNotice(message)
            }
        }
    }

    // MARK: - Glasses callbacks (Mode-Aware Router + Swipe + Health §3C)

    private func setupGlassesCallbacks() {
        glassesManager.onPhotoCaptured = { [weak self] data in
            Task { @MainActor in
                guard let self else { return }
                let lossless = PhotoPayload.losslessUploadData(from: data)
                let source = self.glassesManager.lastPhotoSource ?? "stream-still"
                self.activePhotoContext = CapturedPhotoContext(data: lossless, source: source)
                self.currentTranscriptPhotoData = lossless
                AppLog.info(.photo, "Active lossless photo context cached (\(lossless.count) bytes)")
            }
        }
        glassesManager.onPhotoProgress = { [weak self] received, total in
            guard let self, self.isCapturingFromButton || self.liveActivity?.phase == .capture else { return }
            let receivedKB = max(1, received / 1024)
            let totalKB = max(0, total / 1024)
            let pct = total > 0 ? Int(min(100, max(0, (Double(received) / Double(total) * 100.0).rounded()))) : 0
            let shouldSpeakHalf = pct >= 45 && pct < 95 && !self.didAnnouncePhotoTransferHalfway
            if shouldSpeakHalf { self.didAnnouncePhotoTransferHalfway = true }
            if self.settingsManager.settings.fullResolutionPhotos {
                self.announceStage(
                    .transferringHighResPhoto(percent: pct, receivedKB: receivedKB, totalKB: totalKB),
                    allowSpeech: pct <= 20 || shouldSpeakHalf
                )
            } else {
                self.announceStage(
                    .transferringPhoto(percent: pct, receivedKB: receivedKB, totalKB: totalKB),
                    allowSpeech: shouldSpeakHalf
                )
            }
        }
        glassesManager.onReconnecting = { [weak self] attempt in
            self?.announceStage(.reconnectingGlasses(attempt: attempt), autoClearAfter: 5.0)
        }
        glassesManager.onHealthWarning = { [weak self] warning in
            self?.announceStage(.notice(title: "Cảnh báo kính", detail: warning, spoken: warning), autoClearAfter: 6.0)
        }
        RecentPhotoScanner.shared.onPhotoArrived = { [weak self] data in
            Task { @MainActor in
                guard let self, !self.isCapturingFromButton else { return }
                let lossless = PhotoPayload.losslessUploadData(from: data)
                self.activePhotoContext = CapturedPhotoContext(data: lossless, source: "camera-roll")
                self.currentTranscriptPhotoData = lossless
                AppLog.info(.photo, "RecentPhotoScanner synced lossless Meta album photo (\(lossless.count) bytes)")
            }
        }
        glassesManager.onCaptureButton = { [weak self] press in
            self?.handleCaptureButton(press)
        }
        glassesManager.onTouchSwipe = { [weak self] direction in
            self?.handleTouchSwipe(direction)
        }
    }

    func applyButtonLinkSetting() {
        let settings = settingsManager.settings
        Task { await glassesManager.applySettings(settings) }
    }

    // MARK: - Mode-Aware Glasses Button & Touchpad Routing (§3C)

    private func handleCaptureButton(_ press: GlassesButtonPress) {
        let settings = settingsManager.settings
        let context = readingEngine.interactionContext
        let resolved = glassesRouter.route(press: press, context: context, settings: settings)
        AppLog.info(.glasses, "Button \(press.rawValue) [ctx=\(context.rawValue), mode=\(settings.usageMode.rawValue)] -> \(String(describing: resolved))")
        executeResolvedGlassesAction(resolved)
    }

    private func handleTouchSwipe(_ direction: GlassesSwipeDirection) {
        let context = readingEngine.interactionContext
        let resolved = glassesRouter.routeSwipe(direction, context: context)
        guard resolved != .none else { return }
        AppLog.info(.glasses, "Touch swipe \(direction.rawValue) [ctx=\(context.rawValue)] -> \(String(describing: resolved))")
        executeResolvedGlassesAction(resolved)
    }

    private func executeResolvedGlassesAction(_ action: ResolvedGlassesAction) {
        switch action {
        case .captureAndSolve:
            Task { await performButtonCapture(action: .captureAndSolve) }
        case .captureAndListen:
            Task { await performButtonCapture(action: .captureAndListen) }
        case .captureOnly:
            Task { await performButtonCapture(action: .capture) }
        case .forceReplayLastAnswer:
            repeatLastAnswer()
        case .runConnectionHealthCheck:
            runConnectionHealthCheck()
        case .togglePauseResume:
            HapticFeedback.light()
            if readingEngine.state == .reading {
                readingEngine.pause()
                voiceCommandService.isBargeInPaused = false
                agentState = .idle
                let total = readingEngine.plan?.segments.count ?? 0
                let current = min(readingEngine.currentSegmentIndex + 1, max(1, total))
                announceStage(.pausedReading(currentSegment: current, totalSegments: total), allowSpeech: false)
            } else {
                readingEngine.resume()
            }
        case .dictationNext:
            HapticFeedback.light()
            readingEngine.resume()
        case .replayCurrent:
            HapticFeedback.light()
            readingEngine.repeatCurrent()
        case .replaySlowExplicit:
            HapticFeedback.medium()
            flashStatusMessage("Đọc chậm 0,7× & rõ ngoặc", duration: 2.0)
            readingEngine.repeatSlowExplicit(rateMultiplier: 0.70)
        case .startVoiceCommandPTT(let seconds):
            HapticFeedback.medium()
            let wasReading = readingEngine.state == .reading
            if wasReading {
                readingEngine.pause()
            }
            voiceCommandService.isBargeInPaused = false
            announceStage(.listeningFollowUp, autoClearAfter: seconds, allowSpeech: false)
            voiceCommandService.startPTTWindow(seconds: seconds) { [weak self] in
                guard let self else { return }
                if case .listeningFollowUp? = self.liveActivity?.stage {
                    self.setLiveActivity(nil)
                }
            }
        case .nextStep:
            HapticFeedback.light()
            readingEngine.next()
        case .previousStep:
            HapticFeedback.light()
            readingEngine.previous()
        case .none:
            break
        }
    }

    private func performButtonCapture(action: GlassesButtonAction) async {
        guard !isCapturingFromButton else {
            AppLog.info(.glasses, "Ignoring overlapping button capture while another capture is running")
            return
        }
        if action == .captureAndSolve && !settingsManager.settings.isGeminiConfigured {
            HapticFeedback.error()
            let msg = SolverIntent.missingKeyMessage(for: SolverIntent.solvePhotoQuestion)
            errorMessage = msg
            announceStage(.failed(title: "Chưa cấu hình Gemini API key", detail: "Mở Cài đặt → Gemini để dán key", spoken: msg), autoClearAfter: 6.0, allowSpeech: false)
            let verification = await prepareAudioForOutput(isStatusCue: false)
            if !shouldBlockPhoneLeak(for: verification) { speakNotice(msg) }
            return
        }

        let epoch = advanceTurnEpoch()
        let captureRequestedAt = Date()
        beginBackgroundWork(name: "OpenVision.Button.\(action.rawValue)")
        let captureLease = backgroundKeepAlive.acquireLease(reason: .activeTurn)
        isCapturingFromButton = true
        isRepeatingViaGlasses = false
        var handoffBackgroundWorkToTurn = false
        defer {
            isCapturingFromButton = false
            backgroundKeepAlive.releaseLease(id: captureLease.id)
            if !handoffBackgroundWorkToTurn {
                endBackgroundWork()
            }
        }
        HapticFeedback.light()

        errorMessage = nil
        activePhotoContext = nil
        currentTranscriptPhotoData = nil
        pendingUndeliveredPlan = nil
        if action != .capture {
            pendingCapturePages.removeAll()
            pendingBundleID = UUID()
        }

        if action == .captureAndSolve || action == .captureAndListen {
            stopThinkingHeartbeat()
            if ttsService.isSpeaking || readingEngine.isActive {
                readingEngine.stop()
                ttsService.stop()
                releaseReadingLease()
            }
            if action == .captureAndSolve, voiceCommandService.isListening {
                voiceCommandService.enterProcessingState()
            }
            await gemini.interrupt()
        }

        resetTurnSpokenMilestones()
        announceStage(.capturingPhoto(highResolution: settingsManager.settings.fullResolutionPhotos))
        let data = await acquireGlassesPhoto(freshSince: captureRequestedAt)
        guard epoch == turnEpoch else { return }

        guard let data else {
            HapticFeedback.error()
            errorMessage = SolverIntent.photoFailedMessage
            announceStage(.failed(title: "Chưa nhận được ảnh từ kính", detail: "Kiểm tra kết nối kính và bấm nút chụp lại", spoken: SolverIntent.photoFailedMessage), autoClearAfter: 6.0, allowSpeech: false)
            let verification = await prepareAudioForOutput(isStatusCue: false)
            if !shouldBlockPhoneLeak(for: verification) { speakNotice(SolverIntent.photoFailedMessage) }
            return
        }

        let source = glassesManager.lastPhotoSource ?? "glasses"
        activePhotoContext = CapturedPhotoContext(data: data, source: source)
        currentTranscriptPhotoData = data
        let pageIdx = max(1, pendingCapturePages.count + 1)
        if let prepared = await prepareLosslessPage(data, sourceTag: source, pageIndex: pageIdx) {
            if pendingCapturePages.count < CaptureBundle.maxPages {
                pendingCapturePages.append(prepared)
            }
        }
        guard epoch == turnEpoch else { return }

        HapticFeedback.success()
        AppLog.info(.photo, "Button lossless photo ready (\(data.count) bytes, source=\(source), action=\(action.rawValue))")

        switch action {
        case .captureAndSolve:
            announceStage(.photoReceived(pageIndex: max(1, pendingCapturePages.count), totalPages: max(1, pendingCapturePages.count)))
            let question = SolverIntent.solvePhotoQuestion
            errorMessage = nil
            userTranscript = question
            aiTranscript = ""
            endSessionAfterSpeaking = false
            activeTurnID = UUID()
            activeTurnCommand = question
            historyAwaitingReply = true
            MetricsCollector.shared.markCommit(
                backend: "gemini",
                model: gemini.lastUsedModel ?? GeminiLiveService.modelName,
                ttsEngine: "apple"
            )
            handoffBackgroundWorkToTurn = true
            await sendCommand(question, allowRepeat: true)

        case .captureAndListen:
            errorMessage = nil
            announceStage(.listeningFollowUp, allowSpeech: false)
            await speakStatusCueAndWait(
                SolverIntent.speaksVietnamese ? "Đã nhận ảnh, mời bạn nói lệnh." : "Photo received, go ahead.",
                coalesceKey: "capture"
            )
            await configureAudioForGlassesAsync()
            if settingsManager.settings.playActivationSound {
                soundService.playWakeWordSound()
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            handoffBackgroundWorkToTurn = true
            await startSessionAsync()

        case .capture:
            announceStage(.photoReceived(pageIndex: max(1, pendingCapturePages.count), totalPages: max(1, pendingCapturePages.count)), autoClearAfter: 3.5)

        case .repeatAnswer, .none:
            break
        }
    }

    private func repeatLastAnswer() {
        AppLog.info(.reading, "Double-press rescue repeat requested (isProcessing=\(gemini.isProcessing), hasPending=\(pendingUndeliveredPlan != nil), hasPlan=\(readingEngine.plan != nil))")

        if gemini.isProcessing || activeTurnID != nil {
            flashStatusMessage("AI đang giải bài, bạn đợi thêm chút…", duration: 2.5)
            enqueueNonPreemptingStatusCue(SolverIntent.stillWaitingForResponseMessage, coalesceKey: "thinking")
            return
        }
        if voiceCommandService.isListening && (voiceCommandService.state == .conversationMode || voiceCommandService.state == .listening) {
            voiceCommandService.enterProcessingState()
        }

        // Priority 1: deliver any answer previously buffered because glasses audio had dropped.
        if let buffered = pendingUndeliveredPlan {
            beginBackgroundWork(name: "OpenVision.DeliverBuffered")
            isRepeatingViaGlasses = true
            let leadIn = settingsManager.settings.resolvedStatusCueMode != .off
                ? (buffered.languageCode == "vi" ? "Đọc đáp án vừa nhận." : "Reading the buffered answer.")
                : nil
            pendingUndeliveredPlan = nil
            startReadingWithRouteGuardian(plan: buffered, leadIn: leadIn)
            return
        }

        // Priority 2: force-verify live audio route & repeat active plan from beginning (§3D Rescue #4).
        if readingEngine.plan != nil {
            beginBackgroundWork(name: "OpenVision.RepeatAnswer")
            isRepeatingViaGlasses = true
            let epoch = turnEpoch
            Task { @MainActor [weak self] in
                guard let self, self.turnEpoch == epoch else { return }
                let verification = await self.prepareAudioForOutput(isStatusCue: false)
                guard self.turnEpoch == epoch else { return }
                if self.shouldBlockPhoneLeak(for: verification) {
                    if let plan = self.readingEngine.plan {
                        self.pendingUndeliveredPlan = plan
                    }
                    HapticFeedback.warning()
                    self.announceStage(.deliveryPendingGlasses, allowSpeech: false)
                    self.endBackgroundWork()
                    return
                }
                self.readingEngine.repeatLastAnswerFromBeginning()
            }
            return
        }

        if ttsService.isSpeaking { ttsService.stop() }
        if !lastSpokenAnswer.isEmpty {
            beginBackgroundWork(name: "OpenVision.RepeatAnswer")
            isRepeatingViaGlasses = true
            Task { @MainActor in
                let verification = await self.prepareAudioForOutput(isStatusCue: false)
                if !self.shouldBlockPhoneLeak(for: verification) {
                    self.speakNotice(self.lastSpokenAnswer)
                } else {
                    self.endBackgroundWork()
                }
            }
        } else {
            announceStage(.notice(title: "AI chưa có câu trả lời để đọc lại", detail: "Hãy chụp ảnh hoặc đặt câu hỏi trước", spoken: SolverIntent.nothingToRepeatMessage), autoClearAfter: 3.5)
        }
    }

    private func speakNotice(_ text: String) {
        let awaiting = historyAwaitingReply
        historyAwaitingReply = false
        speakResponse(text)
        historyAwaitingReply = awaiting
    }

    // MARK: - Speech output

    /// Speaks a notice or short response (Blueprint lesson 4: `.speaking` + `isBargeInPaused` BEFORE speech).
    private func speakResponse(_ text: String, historyText: String? = nil) {
        guard !text.isEmpty else { return }
        recordAssistantReply(historyText ?? text, reading: nil)
        agentState = .speaking
        voiceCommandService.isBargeInPaused = true
        MetricsCollector.shared.markTTSRequested()
        ttsService.speak(text)
    }

    // MARK: - History

    private func recordAssistantReply(_ text: String, reading: ReadingRecord? = nil) {
        guard historyAwaitingReply else { return }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        ConversationManager.shared.addAssistantMessage(clean, reading: reading)
        historyAwaitingReply = false
    }
}

// MARK: - Text chunking (pure, unit-testable — respects `$...$` and `$$...$$` math spans, T3.3)

enum TextChunking {
    static func lastSentenceBoundary(in s: String) -> String.Index? {
        let terminators: Set<Character> = [".", "!", "?"]
        var boundary: String.Index? = nil
        var inMath = false
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            var next = s.index(after: i)
            if c == "$" && (i == s.startIndex || s[s.index(before: i)] != "\\") {
                inMath.toggle()
                if next < s.endIndex && s[next] == "$" {
                    next = s.index(after: next)
                }
            } else if !inMath {
                if c == "\n" {
                    boundary = next
                } else if terminators.contains(c) {
                    let followedByBreak = next == s.endIndex || s[next] == " " || s[next] == "\n"
                    if followedByBreak { boundary = next }
                }
            }
            i = next
        }
        return boundary
    }

    static func sentences(_ s: String) -> [String] {
        let terminators: Set<Character> = [".", "!", "?"]
        var result: [String] = []
        var current = ""
        var inMath = false
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            current.append(c)
            var next = s.index(after: i)
            if c == "$" && (i == s.startIndex || s[s.index(before: i)] != "\\") {
                inMath.toggle()
                if next < s.endIndex && s[next] == "$" {
                    current.append("$")
                    next = s.index(after: next)
                }
            } else if !inMath {
                let isBoundary = c == "\n"
                    || (terminators.contains(c) && (next == s.endIndex || s[next] == " " || s[next] == "\n"))
                if isBoundary {
                    let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { result.append(trimmed) }
                    current = ""
                }
            }
            i = next
        }
        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { result.append(tail) }
        return result
    }
}

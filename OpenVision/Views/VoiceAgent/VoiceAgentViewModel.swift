// OpenVision - VoiceAgentViewModel.swift
// MVVM orchestrator for OpenVision v3.0:
// - Ultra-stable connection & audio delivery (`AudioRouteGuardian`, `SessionBackgroundKeepAlive`,
//   Self-Healing `TTSService`, `glassesOnlyPlayback` + `pendingUndeliveredPlan`).
// - Real-time spoken & visual `PipelineStatus` / `TurnStage` progress announcements (including
//   periodic thinking heartbeat) over a dedicated low-priority status lane that NEVER kills answers.
// - Full v2.1 structured streaming (`AnswerFormat` -> `ReplyAssembler` -> `ReadingEngine`),
//   Button-First A2DP mode, Meta-album-only `RecentPhotoScanner`, and lean `PhotoPayload`.

import Photos
import UIKit
import ImageIO
import CryptoKit
import SwiftUI
import Speech
import AVFoundation

/// Pre-captured photo context for "Capture First, Ask Later" workflow.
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
            ? "Mạng đang chậm nên mình chưa nhận được câu trả lời. Bạn hỏi lại giúp mình nhé."
            : "The connection is slow and I didn't get an answer. Please ask again."
    }

    @MainActor
    static func failureMessage(for prompt: String, error: Error, kind: GeminiFailureKind?) -> String {
        if case AIBackendError.notConfigured = error {
            return missingKeyMessage(for: prompt)
        }
        let vi = TTSService.containsVietnamese(prompt) || (TTSService.isLanguageNeutral(prompt) && speaksVietnamese)
        switch kind {
        case .offline:
            return vi
                ? "Điện thoại đang mất kết nối mạng. Bạn kiểm tra 4G hoặc Wi-Fi rồi thử lại nhé."
                : "Your phone is offline. Check cellular or Wi-Fi and try again."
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
                ? "Model Gemini tạm không khả dụng trên API key này. Bạn kiểm tra lại trong Google AI Studio nhé."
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
        speaksVietnamese ? "Agent đang giải bài, bạn đợi thêm chút nhé." : "The agent is still working, please wait."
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

// MARK: - Recent Photo Scanner (Meta / Ray-Ban albums ONLY — fixes B6 / T7.6)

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

        let load: Task<Data?, Never>
        if let running = inFlight, running.assetID == newest.id {
            load = running.task
        } else {
            let assetID = newest.id
            load = Task.detached(priority: .userInitiated) { await Self.loadFullResolution(assetID: assetID) }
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

    private nonisolated static func loadFullResolution(assetID: String) async -> Data? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil)
            guard let asset = assets.firstObject else {
                continuation.resume(returning: nil)
                return
            }

            let options = PHImageRequestOptions()
            options.isSynchronous = false
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = true
            options.version = .current

            var didResume = false
            let lock = NSLock()
            let resumeOnce: (Data?) -> Void = { result in
                lock.lock()
                defer { lock.unlock() }
                if !didResume {
                    didResume = true
                    continuation.resume(returning: result)
                }
            }

            Task.detached {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                resumeOnce(nil)
            }

            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, info in
                if let isDegraded = info?[PHImageResultIsDegradedKey] as? NSNumber, isDegraded.boolValue {
                    return
                }
                if let error = info?[PHImageErrorKey] as? Error {
                    AppLog.error(.photo, "PhotoKit requestImageData error: \(error.localizedDescription)")
                    resumeOnce(nil)
                    return
                }
                if let rawData = data, !rawData.isEmpty {
                    let prepared = PhotoPayload.uploadJPEG(from: rawData) ?? rawData
                    resumeOnce(prepared)
                } else {
                    let imgOptions = PHImageRequestOptions()
                    imgOptions.isSynchronous = false
                    imgOptions.deliveryMode = .highQualityFormat
                    imgOptions.isNetworkAccessAllowed = true
                    PHImageManager.default().requestImage(for: asset, targetSize: PHImageManagerMaximumSize, contentMode: .aspectFit, options: imgOptions) { img, imgInfo in
                        if let isImgDegraded = imgInfo?[PHImageResultIsDegradedKey] as? NSNumber, isImgDegraded.boolValue {
                            return
                        }
                        if let img, let fullData = img.jpegData(compressionQuality: PhotoPayload.uploadQuality) {
                            resumeOnce(fullData)
                        } else {
                            resumeOnce(nil)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Photo payload (pure, unit-testable)

enum PhotoPayload {
    /// Default fast-document upload ceiling (2048 px @ q0.78 -> ~200–350 KB, 4–6× faster over weak 4G).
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

    /// Prepares an upright JPEG capped at `maxDimension` and encoded at `quality`.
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
        // NOTE: Foundation's `Data.hash(into:)` only inspects the first ~80 bytes (identical JPEG headers!).
        // Hardware-accelerated SHA-256 hashes all bytes in <0.1 ms with zero false duplicate collisions.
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
    let assistantText: String?
    let readingRecord: ReadingRecord?
    let timestamp: Date
    let isActiveTurn: Bool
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
    /// Answer held back when `glassesOnlyPlayback` is enabled and glasses Bluetooth audio dropped.
    /// Automatically played once glasses audio returns or when the wearer double-presses the button.
    @Published private(set) var pendingUndeliveredPlan: ReadingPlan?
    @Published private(set) var currentOutputLabel: String = AudioSessionManager.shared.outputLabel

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
    private var answerDeliveryGeneration = 0
    private var isVerifyingRouteForAnswer = false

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
            case .thinking: return "Agent đang phân tích…"
            case .speaking: return "Đang đọc qua kính…"
            }
        }
    }

    // MARK: - Pipeline Status Announcements (Visual + Non-Preempting Spoken Lane)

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

        guard allowSpeech else { return }
        let now = Date()
        let isAnswerBusy = readingEngine.isActive || didStartStreamingReading || ttsService.isAnswerLaneActive || isVerifyingRouteForAnswer
        guard PipelineStatusPolicy.shouldSpeak(
            cue: presentation.spokenCue,
            isEssential: presentation.isEssentialCue,
            isAnswerActive: isAnswerBusy,
            lastCueText: lastSpokenCueText,
            secondsSinceLastCue: now.timeIntervalSince(lastSpokenCueAt)
        ), let cue = presentation.spokenCue else {
            return
        }

        lastSpokenCueText = cue
        lastSpokenCueAt = now
        enqueueNonPreemptingStatusCue(cue)
    }

    private func enqueueNonPreemptingStatusCue(_ cue: String) {
        let generation = answerDeliveryGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard generation == self.answerDeliveryGeneration else { return }
            guard !self.readingEngine.isActive, !self.didStartStreamingReading, !self.ttsService.isAnswerLaneActive else {
                return
            }
            let verification = await self.prepareAudioForOutput(isStatusCue: true)
            guard generation == self.answerDeliveryGeneration else { return }
            guard !self.readingEngine.isActive, !self.didStartStreamingReading, !self.ttsService.isAnswerLaneActive else {
                return
            }
            if self.shouldBlockPhoneLeak(for: verification) {
                return
            }
            self.voiceCommandService.isBargeInPaused = true
            self.ttsService.speakStatusCue(cue, replacePreviousCue: true)
        }
    }

    private func speakStatusCueAndWait(_ text: String) async {
        guard settingsManager.settings.resolvedStatusCueMode != .off else { return }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let verification = await prepareAudioForOutput(isStatusCue: true)
        guard !shouldBlockPhoneLeak(for: verification) else { return }
        voiceCommandService.isBargeInPaused = true
        lastSpokenCueText = clean
        lastSpokenCueAt = Date()
        ttsService.speakStatusCue(clean, replacePreviousCue: true)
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
        thinkingHeartbeatTask = Task { @MainActor [weak self] in
            var pulse = 1
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                guard self.gemini.isProcessing, !self.didStartStreamingReading, !self.readingEngine.isActive else {
                    return
                }
                self.announceStage(.agentThinking(model: model, keyLabel: keyLabel, hasPhoto: hasPhoto, waitPulse: pulse))
                pulse += 1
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

    // MARK: - AudioRouteGuardian & Glasses-Only Delivery Protection

    private var expectsBluetoothGlassesAudio: Bool {
        settingsManager.settings.preferGlassesMic
            && (glassesManager.connectedDevice != nil || AudioSessionManager.shared.isBluetoothAvailable)
    }

    private func shouldBlockPhoneLeak(for verification: AudioRouteVerification) -> Bool {
        // Only hold back playback when glasses are actually paired/connected via DAT AND user enabled glassesOnlyPlayback.
        settingsManager.settings.glassesOnlyPlayback
            && glassesManager.connectedDevice != nil
            && !verification.isGlassesOrBluetoothOutput
    }

    private func prepareAudioForOutput(isStatusCue: Bool) async -> AudioRouteVerification {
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
        readingEngine.start(plan: buffered, leadIn: leadIn)
    }

    // MARK: - Background KeepAlive & Task Guards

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
    }

    private var shouldDeferWakeWordForMusic: Bool {
        settingsManager.settings.pauseWakeWordDuringMusic
            && AudioSessionManager.shared.isOtherAudioPlaying
            && !isSessionActive
            && !readingEngine.isActive
            && !ttsService.isSpeaking
            && !isRecording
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
            setupVoiceCommandService()
            setupGlassesCallbacks()
            setupReadingEngineCallbacks()
            setupAudioSelfHealingCallbacks()
        }
        currentOutputLabel = AudioSessionManager.shared.outputLabel
        applyButtonLinkSetting()
        Task { @MainActor in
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
            ensureWakeWordListeningIfEnabled()
            deliverPendingPlanIfGlassesAudioReady()
        default:
            break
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
            // N8: NEVER re-open isBargeInPaused here immediately! `scheduleEchoSettleAndResume()` waits >= 350ms.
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
                if let stage = self.liveActivity?.stage {
                    switch stage {
                    case .speakingAnswer, .agentThinking, .uploadingPhoto, .agentResponding, .listeningFollowUp:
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
                backgroundKeepAlive.start()
                flashStatusMessage("Đang giữ kết nối loa kính chạy nền (ổn định khi khoá máy)")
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
            return
        }
        let wasListening = voiceCommandService.isListening
        if wasListening { voiceCommandService.stopListening() }
        _ = await AudioSessionManager.shared.configurePreferredRouteAsync(preferGlasses: wantsGlasses)
        currentOutputLabel = AudioSessionManager.shared.outputLabel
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
        stopThinkingHeartbeat()
        Task {
            await gemini.disconnect()
            if glassesManager.isStreaming && !isRecording {
                await glassesManager.stopStreaming()
            }
        }

        readingEngine.stop()
        ttsService.stop()
        activeTurnID = nil
        historyAwaitingReply = false
        streamingPlan = nil
        activeReplyAssembler = nil
        didStartStreamingReading = false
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
        stopThinkingHeartbeat()
        MetricsCollector.shared.markInterrupted()
        MetricsCollector.shared.markSpokeDone()
        readingEngine.stop()
        ttsService.stop()
        activeTurnID = nil
        historyAwaitingReply = false
        streamingPlan = nil
        activeReplyAssembler = nil
        didStartStreamingReading = false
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
        stopThinkingHeartbeat()
        readingEngine.stop()
        ttsService.stop()
        activePlan = nil
        pendingUndeliveredPlan = nil
        activePlanPhotoID = nil
        streamingPlan = nil
        userTranscript = ""
        aiTranscript = ""
        activePhotoContext = nil
        currentTranscriptPhotoData = nil
        isRepeatingViaGlasses = false
        errorMessage = nil
        statusMessage = nil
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
            self.ttsService.handleMediaServicesReset()
            self.voiceCommandService.handleMediaServicesReset()
        }
        AudioSessionManager.shared.onInterruptionEnded = { [weak self] _ in
            guard let self else { return }
            self.currentOutputLabel = AudioSessionManager.shared.outputLabel
            self.deliverPendingPlanIfGlassesAudioReady()
        }
        ttsService.onNeedAudioRouteRecovery = { [weak self] in
            guard let self else {
                return AudioRouteVerification(target: .none, isGlassesOrBluetoothOutput: false, activationErrorCode: nil, attemptsUsed: 1)
            }
            return await self.prepareAudioForOutput(isStatusCue: false)
        }
    }

    private func setupReadingEngineCallbacks() {
        readingEngine.onWillStartSpeaking = { [weak self] in
            guard let self else { return }
            self.stopThinkingHeartbeat()
            self.agentState = .speaking
            self.voiceCommandService.isBargeInPaused = true
            self.updateReadingLiveActivity()
        }
        readingEngine.onSegmentStarted = { [weak self] _ in
            guard let self else { return }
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
            if case .speakingAnswer? = self.liveActivity?.stage {
                self.setLiveActivity(nil)
            }
            MetricsCollector.shared.markSpokeDone()
            self.scheduleEchoSettleAndResume()
        }
    }

    private func handleReadingCommand(_ command: ReadingCommand) {
        HapticFeedback.light()
        if command == .stop {
            readingEngine.stop()
            isRepeatingViaGlasses = false
            setLiveActivity(nil)
            Task { await gemini.interrupt() }
            scheduleEchoSettleAndResume()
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

            guard self.isSessionActive else {
                AppLog.debug(.voice, "Ignoring command — session not active")
                return
            }

            let canControlReading = self.readingEngine.isActive
                || (self.readingEngine.plan != nil && self.activePhotoContext?.id == self.activePlanPhotoID)
            if canControlReading, let cmd = ReadingCommand.parse(command) {
                self.handleReadingCommand(cmd)
                return
            }

            self.isRepeatingViaGlasses = false
            self.userTranscript = command
            self.endSessionAfterSpeaking = false
            self.activeTurnID = UUID()
            self.activeTurnCommand = command

            MetricsCollector.shared.markCommit(backend: "gemini", model: GeminiLiveService.modelName, ttsEngine: "apple")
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

        // Streamed v2.1 structured sections (T4.2 + T4.3 + AudioRouteGuardian check right before speaking).
        gemini.onPartialAnswer = { [weak self] (partial: ParsedAnswer) in
            guard let self else { return }
            guard self.isSessionActive || self.activeTurnID != nil else { return }
            guard !partial.requestsCapture else { return }

            if !self.didStartStreamingReading {
                guard !partial.sections.isEmpty else { return }
                // Blueprint lesson 4: .speaking + isBargeInPaused BEFORE queueing speech!
                self.stopThinkingHeartbeat()
                self.answerDeliveryGeneration += 1
                self.agentState = .speaking
                self.voiceCommandService.isBargeInPaused = true
                self.didStartStreamingReading = true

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
                    ? (lang == "vi" ? "Agent đang phản hồi." : "Agent is responding.")
                    : nil

                self.startReadingWithRouteGuardian(plan: plan, leadIn: leadIn)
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
                } else if !self.isVerifyingRouteForAnswer {
                    self.readingEngine.append(added, answerType: plan.answerType)
                }
            }
        }

        // Final v2.1 reply + finishReason (N12).
        gemini.onAnswerComplete = { [weak self] (raw: String, finishReason: String?) in
            guard let self else { return }
            guard self.isSessionActive || self.activeTurnID != nil else { return }
            self.stopThinkingHeartbeat()

            let parsed = AnswerFormat.parse(raw, finishReason: finishReason)
            if parsed.requestsCapture {
                MetricsCollector.shared.abandonTurn()
                return
            }

            MetricsCollector.shared.markFirstToken()
            MetricsCollector.shared.markGenerationDone()

            let finalPlan: ReadingPlan
            if self.didStartStreamingReading, let assembler = self.activeReplyAssembler, var plan = self.streamingPlan {
                let tail = assembler.finish(&plan, with: parsed)
                self.streamingPlan = plan
                finalPlan = plan
                if self.pendingUndeliveredPlan != nil {
                    self.pendingUndeliveredPlan = finalPlan
                } else if !self.isVerifyingRouteForAnswer {
                    if !tail.isEmpty {
                        self.readingEngine.append(tail, answerType: plan.answerType)
                    }
                    self.readingEngine.finishAppending(answerType: plan.answerType)
                }
            } else {
                let lang = self.detectReplyLanguage(sections: parsed.sections, fallbackQuestion: self.activeTurnCommand)
                let assembler = ReplyAssembler(languageCode: lang, readLineNumbers: self.settingsManager.settings.readLineNumbers)
                let plan = assembler.plan(turnID: self.activeTurnID ?? UUID(), parsed: parsed)
                finalPlan = plan
                if !plan.segments.isEmpty {
                    // Lesson 4: .speaking + isBargeInPaused BEFORE queueing speech!
                    self.answerDeliveryGeneration += 1
                    self.agentState = .speaking
                    self.voiceCommandService.isBargeInPaused = true
                    let leadIn = self.settingsManager.settings.resolvedStatusCueMode == .full
                        ? (lang == "vi" ? "Agent đang phản hồi." : "Agent is responding.")
                        : nil
                    self.startReadingWithRouteGuardian(plan: plan, leadIn: leadIn)
                } else {
                    MetricsCollector.shared.abandonTurn()
                }
            }

            self.activePlan = finalPlan
            self.activePlanPhotoID = self.activePhotoContext?.id
            let displayJoined = finalPlan.segments.map(\.displayText).joined(separator: "\n")
            let spokenJoined = finalPlan.segments.map(\.speechText).joined(separator: " ")
            self.aiTranscript = displayJoined
            if !spokenJoined.isEmpty && !parsed.endsConversation {
                self.lastSpokenAnswer = spokenJoined
            }
            self.endSessionAfterSpeaking = parsed.endsConversation
            self.recordAssistantReply(displayJoined, reading: finalPlan.record)
            self.activeTurnID = nil
            self.streamingPlan = nil
            self.activeReplyAssembler = nil
            self.didStartStreamingReading = false
        }

        gemini.processingChangedCallback = { [weak self] (isProcessing: Bool) in
            guard let self else { return }
            if isProcessing {
                self.agentState = .thinking
                self.didStartStreamingReading = false
                self.streamingPlan = nil
                self.activeReplyAssembler = nil
            } else {
                self.stopThinkingHeartbeat()
                if self.didStartStreamingReading {
                    self.readingEngine.finishAppending()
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
                    .uploadingPhoto(percent: pct, kilobytes: kilobytes),
                    allowSpeech: shouldSpeakStart || shouldSpeakHalf
                )

            case .waitingForModel(let model, let keyLabel):
                let hasPhoto = self.currentTranscriptPhotoData != nil
                let isFirstWait = !self.didAnnounceThinking
                self.didAnnounceThinking = true
                self.announceStage(
                    .agentThinking(model: model, keyLabel: keyLabel, hasPhoto: hasPhoto, waitPulse: 0),
                    allowSpeech: isFirstWait
                )
                self.startThinkingHeartbeat(model: model, keyLabel: keyLabel, hasPhoto: hasPhoto)

            case .retrying(let code, let reason, let spokenCue):
                self.stopThinkingHeartbeat()
                self.announceStage(.retrying(code: code, screenReason: reason, spokenReason: spokenCue))

            case .streaming(let model):
                self.stopThinkingHeartbeat()
                if !self.didStartStreamingReading {
                    // Screen shows "Agent đang phản hồi…" immediately; spoken lead-in plays cleanly inside ReadingEngine.
                    self.announceStage(.agentResponding(model: model), allowSpeech: false)
                }
            }
        }
    }

    /// Runs `AudioRouteGuardian` right before speaking the answer (after upload + Gemini wait!),
    /// restoring glasses Bluetooth output if it drifted after capture, or holding in `pendingUndeliveredPlan`
    /// if `glassesOnlyPlayback` is enabled and glasses audio is unavailable.
    private func startReadingWithRouteGuardian(plan: ReadingPlan, leadIn: String?) {
        let generation = answerDeliveryGeneration
        isVerifyingRouteForAnswer = true
        pendingUndeliveredPlan = nil

        // Fast path: Bluetooth glasses audio is ALREADY confirmed active right now — start synchronously!
        if AudioSessionManager.shared.currentDeliveryTarget.isBluetooth || !expectsBluetoothGlassesAudio {
            isVerifyingRouteForAnswer = false
            readingEngine.start(plan: plan, leadIn: leadIn)
            return
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            let verification = await self.prepareAudioForOutput(isStatusCue: false)
            self.isVerifyingRouteForAnswer = false
            guard generation == self.answerDeliveryGeneration else { return }

            // Grab the latest segments that may have streamed in during the brief route check.
            let latestPlan = self.streamingPlan ?? self.activePlan ?? plan

            if self.shouldBlockPhoneLeak(for: verification) {
                AppLog.warning(.audio, "Glasses audio unavailable after retries — buffering answer in pendingUndeliveredPlan (glassesOnlyPlayback=true)")
                self.pendingUndeliveredPlan = latestPlan
                self.agentState = .idle
                self.voiceCommandService.isBargeInPaused = false
                HapticFeedback.warning()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { HapticFeedback.warning() }
                self.announceStage(.deliveryPendingGlasses, allowSpeech: false)
                return
            }

            self.readingEngine.start(plan: latestPlan, leadIn: leadIn)
        }
    }

    private func detectReplyLanguage(sections: [AnswerSection], fallbackQuestion: String) -> String {
        let joined = sections.map(\.text).joined(separator: " ")
        if !TTSService.isLanguageNeutral(joined) {
            return TTSService.containsVietnamese(joined) ? "vi" : "en"
        }
        if !fallbackQuestion.isEmpty && !TTSService.isLanguageNeutral(fallbackQuestion) {
            return TTSService.containsVietnamese(fallbackQuestion) ? "vi" : "en"
        }
        return SolverIntent.speaksVietnamese ? "vi" : "en"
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

        stopThinkingHeartbeat()
        readingEngine.stop()
        ttsService.stop()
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
        announceStage(.agentThinking(model: GeminiLiveService.modelName, keyLabel: "key 1", hasPhoto: activePhotoContext?.isFresh == true, waitPulse: 0), allowSpeech: false)

        MetricsCollector.shared.markCommit(backend: "gemini", model: GeminiLiveService.modelName, ttsEngine: "apple")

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
        Task { @MainActor in
            _ = await prepareAudioForOutput(isStatusCue: false)
            self.readingEngine.start(plan: plan)
        }
    }

    func detachPhoto() {
        activePhotoContext = nil
        currentTranscriptPhotoData = nil
        HapticFeedback.light()
        AppLog.info(.photo, "Photo detached by user")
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

        if !ConversationManager.shared.isCurrentConversationFresh {
            gemini.clearConversationHistory()
        }

        var photo: Data?
        if let context = activePhotoContext, context.isFresh {
            activePhotoContext?.useCount += 1
            photo = context.data
            AppLog.info(.photo, "Fusing photo context (\(context.data.count) bytes, use #\(context.useCount + 1))")
        }

        currentTranscriptPhotoData = photo
        ConversationManager.shared.addUserMessage(command, photoData: photo)
        didAnnounceUploadStart = false
        didAnnounceUploadHalfway = false
        didAnnounceThinking = false

        do {
            try await gemini.sendRESTMessage(command, imageData: photo)
        } catch {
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
        AppLog.error(.gemini, "Send failed [kind=\(String(describing: failureKind))]: \(error.localizedDescription)")
        MetricsCollector.shared.abandonTurn()

        let spokenError = SolverIntent.failureMessage(for: command, error: error, kind: failureKind)
        if historyAwaitingReply {
            ConversationManager.shared.addAssistantMessage("⚠️ \(spokenError)", reading: nil)
            historyAwaitingReply = false
        }
        errorMessage = spokenError
        aiTranscript = spokenError
        let cardTitle: String
        switch failureKind {
        case .offline: cardTitle = "Mất kết nối mạng Internet"
        case .badAPIKey: cardTitle = "Lỗi API key Google Gemini"
        case .rateLimited: cardTitle = "Hết hạn mức API (HTTP 429)"
        case .serverOverloaded: cardTitle = "Máy chủ Google quá tải (HTTP 503)"
        case .modelUnavailable: cardTitle = "Model không khả dụng (HTTP 404)"
        case .blockedOrInvalid: cardTitle = "Gemini từ chối yêu cầu"
        case .network, .none: cardTitle = "Lỗi kết nối mạng tới Gemini"
        }
        announceStage(.failed(title: cardTitle, detail: error.localizedDescription, spoken: spokenError), autoClearAfter: 10.0, allowSpeech: false)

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

    // MARK: - Photo capture (simplified T7.5 + T7.7 post-capture route restoration)

    private func acquireGlassesPhoto(freshSince: Date? = nil) async -> Data? {
        defer {
            AppLog.info(.audio, "Post-capture route: \(AudioSessionManager.shared.currentRouteDescription), otherAudio=\(AudioSessionManager.shared.isOtherAudioPlaying)")
            currentOutputLabel = AudioSessionManager.shared.outputLabel
            if isSessionActive || voiceCommandService.isListening {
                configureAudioForGlasses(forceRestart: false)
            }
        }

        if isRecording {
            return await glassesManager.capturePhotoFromActiveStream(timeout: 8.0)
        }
        if glassesManager.isRegistered,
           let direct = await glassesManager.captureFullResolutionPhoto(
               fullResolution: settingsManager.settings.fullResolutionPhotos) {
            return direct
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
            AppLog.info(.photo, "Agent capture: got photo (\(data.count) bytes, source=\(source))")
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
        announceStage(.capturingPhoto(highResolution: settingsManager.settings.fullResolutionPhotos))
        let data = await acquireGlassesPhoto(freshSince: captureRequestedAt)

        if let data {
            let source = glassesManager.lastPhotoSource ?? "camera-roll"
            activePhotoContext = CapturedPhotoContext(data: data, source: source)
            currentTranscriptPhotoData = data
            HapticFeedback.success()
            announceStage(.notice(
                title: "Đã nhận ảnh từ kính",
                detail: "Nguồn: \(source) · \(max(1, data.count / 1024)) KB",
                spoken: SolverIntent.speaksVietnamese ? "Đã chụp ảnh xong." : "Photo captured."
            ), autoClearAfter: 3.0)
            AppLog.info(.photo, "Manual photo context cached (\(data.count) bytes, source=\(source))")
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

    // MARK: - Glasses callbacks

    private func setupGlassesCallbacks() {
        glassesManager.onPhotoCaptured = { [weak self] data in
            Task { @MainActor in
                guard let self else { return }
                let source = self.glassesManager.lastPhotoSource ?? "stream-still"
                self.activePhotoContext = CapturedPhotoContext(data: data, source: source)
                self.currentTranscriptPhotoData = data
                AppLog.info(.photo, "Active photo context cached (\(data.count) bytes)")
            }
        }
        glassesManager.onPhotoProgress = { [weak self] received, total in
            guard let self, self.isCapturingFromButton || self.liveActivity?.phase == .capture else { return }
            let receivedKB = max(1, received / 1024)
            let totalKB = max(0, total / 1024)
            let pct = total > 0 ? Int(min(100, max(0, (Double(received) / Double(total) * 100.0).rounded()))) : 0
            let shouldSpeakHalf = pct >= 45 && pct < 95 && !self.didAnnouncePhotoTransferHalfway
            if shouldSpeakHalf { self.didAnnouncePhotoTransferHalfway = true }
            self.announceStage(
                .transferringPhoto(percent: pct, receivedKB: receivedKB, totalKB: totalKB),
                allowSpeech: shouldSpeakHalf
            )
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
                self.activePhotoContext = CapturedPhotoContext(data: data, source: "camera-roll")
                self.currentTranscriptPhotoData = data
                AppLog.info(.photo, "RecentPhotoScanner synced Meta album photo (\(data.count) bytes)")
            }
        }
        glassesManager.onCaptureButton = { [weak self] press in
            self?.handleCaptureButton(press)
        }
    }

    func applyButtonLinkSetting() {
        let settings = settingsManager.settings
        Task { await glassesManager.applySettings(settings) }
    }

    // MARK: - Capture & Action button

    private func handleCaptureButton(_ press: GlassesButtonPress) {
        let settings = settingsManager.settings
        let action = GlassesWorkflowPolicy.action(for: press, settings: settings)
        AppLog.info(.glasses, "Button \(press.rawValue) [mode=\(settings.usageMode.rawValue)] -> \(action.rawValue)")
        switch action {
        case .captureAndSolve:
            Task { await performButtonCapture(action: .captureAndSolve) }
        case .captureAndListen:
            Task { await performButtonCapture(action: .captureAndListen) }
        case .capture:
            Task { await performButtonCapture(action: .capture) }
        case .repeatAnswer:
            repeatLastAnswer()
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

        let captureRequestedAt = Date()
        beginBackgroundWork(name: "OpenVision.Button.\(action.rawValue)")
        isCapturingFromButton = true
        isRepeatingViaGlasses = false
        defer { isCapturingFromButton = false }
        HapticFeedback.light()

        errorMessage = nil
        activePhotoContext = nil
        currentTranscriptPhotoData = nil
        pendingUndeliveredPlan = nil

        if action == .captureAndSolve || action == .captureAndListen {
            stopThinkingHeartbeat()
            if ttsService.isSpeaking || readingEngine.isActive {
                readingEngine.stop()
                ttsService.stop()
            }
            if action == .captureAndSolve, voiceCommandService.isListening {
                voiceCommandService.enterProcessingState()
            }
            await gemini.interrupt()
        }

        resetTurnSpokenMilestones()
        announceStage(.capturingPhoto(highResolution: settingsManager.settings.fullResolutionPhotos))
        let data = await acquireGlassesPhoto(freshSince: captureRequestedAt)

        guard let data else {
            HapticFeedback.error()
            errorMessage = SolverIntent.photoFailedMessage
            announceStage(.failed(title: "Chưa nhận được ảnh từ kính", detail: "Kiểm tra kết nối kính và bấm nút chụp lại", spoken: SolverIntent.photoFailedMessage), autoClearAfter: 6.0, allowSpeech: false)
            let verification = await prepareAudioForOutput(isStatusCue: false)
            if !shouldBlockPhoneLeak(for: verification) { speakNotice(SolverIntent.photoFailedMessage) }
            endBackgroundWork()
            return
        }

        let source = glassesManager.lastPhotoSource ?? "glasses"
        activePhotoContext = CapturedPhotoContext(data: data, source: source)
        currentTranscriptPhotoData = data
        HapticFeedback.success()
        AppLog.info(.photo, "Button photo ready (\(data.count) bytes, source=\(source), action=\(action.rawValue))")

        switch action {
        case .captureAndSolve:
            let question = SolverIntent.solvePhotoQuestion
            errorMessage = nil
            userTranscript = question
            aiTranscript = ""
            endSessionAfterSpeaking = false
            activeTurnID = UUID()
            activeTurnCommand = question
            historyAwaitingReply = true
            MetricsCollector.shared.markCommit(backend: "gemini", model: GeminiLiveService.modelName, ttsEngine: "apple")

            // Note: upload start cue is emitted by GeminiLiveService `.uploading` so the wearer hears
            // "Đã chụp xong, đang gửi ảnh lên AI." exactly once without duplicate status cues!
            await sendCommand(question, allowRepeat: true)

        case .captureAndListen:
            errorMessage = nil
            announceStage(.listeningFollowUp, allowSpeech: false)
            await speakStatusCueAndWait(
                SolverIntent.speaksVietnamese ? "Đã chụp ảnh xong, mời bạn nói lệnh." : "Photo captured, go ahead."
            )
            await configureAudioForGlassesAsync()
            if settingsManager.settings.playActivationSound {
                soundService.playWakeWordSound()
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            await startSessionAsync()

        case .capture:
            announceStage(.notice(
                title: "Đã lưu ảnh vào bộ nhớ tạm",
                detail: "Nguồn: \(source) · \(max(1, data.count / 1024)) KB",
                spoken: SolverIntent.speaksVietnamese ? "Đã chụp ảnh xong." : "Photo captured."
            ), autoClearAfter: 3.0)
            endBackgroundWork()

        case .repeatAnswer, .none:
            endBackgroundWork()
        }
    }

    private func repeatLastAnswer() {
        AppLog.info(.reading, "Double-press repeat requested (isProcessing=\(gemini.isProcessing), hasPending=\(pendingUndeliveredPlan != nil), hasPlan=\(readingEngine.plan != nil))")

        if gemini.isProcessing || activeTurnID != nil {
            flashStatusMessage("Agent đang giải bài, bạn đợi thêm chút…", duration: 2.5)
            enqueueNonPreemptingStatusCue(SolverIntent.stillWaitingForResponseMessage)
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

        if let plan = readingEngine.plan {
            beginBackgroundWork(name: "OpenVision.RepeatAnswer")
            isRepeatingViaGlasses = true
            let leadIn = settingsManager.settings.resolvedStatusCueMode != .off
                ? (SolverIntent.speaksVietnamese ? "Đọc lại câu trả lời trước." : "Repeating the previous answer.")
                : nil
            startReadingWithRouteGuardian(plan: plan, leadIn: leadIn)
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

// MARK: - Text chunking (pure, unit-testable — respects `$...$` math spans, T3.3)

enum TextChunking {
    static func lastSentenceBoundary(in s: String) -> String.Index? {
        let terminators: Set<Character> = [".", "!", "?"]
        var boundary: String.Index? = nil
        var inMath = false
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            let next = s.index(after: i)
            if c == "$" && (i == s.startIndex || s[s.index(before: i)] != "\\") {
                inMath.toggle()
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
            let next = s.index(after: i)
            if c == "$" && (i == s.startIndex || s[s.index(before: i)] != "\\") {
                inMath.toggle()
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

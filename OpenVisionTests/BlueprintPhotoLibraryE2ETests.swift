// OpenVision - BlueprintPhotoLibraryE2ETests.swift
// Real PhotoKit tests (PLAN.md B6 / T7.6 / N1 + v4.0 Zero-Quality-Loss):
// - A glasses photo landing in a Meta / Ray-Ban album IS found and preserved at full 4032px native resolution.
// - A private iPhone photo outside any Meta/Ray-Ban album is NEVER leaked to Gemini.
// - Old photos (> 120s) are rejected; repeated lookups hit cache fast.

import XCTest
import Photos
@testable import OpenVision

@MainActor
final class BlueprintPhotoLibraryE2ETests: XCTestCase {

    override func setUp() async throws {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        print("[BlueprintPhotoLibraryE2ETests] Photos authorization (.readWrite): \(status.rawValue) \(Self.name(of: status))")
        try XCTSkipUnless(status == .authorized,
                          "Photos access not granted (status \(status.rawValue) \(Self.name(of: status))); run via scripts/e2e/run-simulator-tests.sh")
    }

    nonisolated private static func name(of status: PHAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "notDetermined"
        case .restricted: return "restricted"
        case .denied: return "denied"
        case .authorized: return "authorized"
        case .limited: return "limited"
        @unknown default: return "unknown"
        }
    }

    func testJustTakenGlassesPhotoInMetaAlbumIsFoundAndPreparedForUpload() async throws {
        let photo = try XCTUnwrap(BlueprintSolverTests.jpeg(width: 4032, height: 3024))
        try await Self.addToLibrary(photo, createdAt: Date(), albumTitle: "Meta View")

        let found = await RecentPhotoScanner.shared.fetchMostRecentPhoto(withinSeconds: SolverIntent.recentPhotoWindow)
        let data = try XCTUnwrap(found, "the scanner must find a photo in the Meta View album")
        let info = try XCTUnwrap(PhotoPayload.imageInfo(data))
        XCTAssertEqual(max(info.width, info.height), 4032, "v4.0 Zero-Quality-Loss preserves native 4032px resolution")
        XCTAssertEqual(info.orientation, 1)
    }

    func testPrivatePhotoOutsideMetaAlbumIsNeverReturned() async throws {
        // Distinctive dimensions (1777x1333) placed only in general Recents, NOT a Meta album.
        let privatePhoto = try XCTUnwrap(BlueprintSolverTests.jpeg(width: 1777, height: 1333))
        try await Self.addToLibrary(privatePhoto, createdAt: Date().addingTimeInterval(2), albumTitle: nil)

        if let found = await RecentPhotoScanner.shared.fetchMostRecentPhoto(withinSeconds: SolverIntent.recentPhotoWindow),
           let info = PhotoPayload.imageInfo(found) {
            XCTAssertNotEqual(info.width, 1777, "non-Meta album photos must never be attached (B6 privacy fix)")
        }
    }

    func testAnOldPhotoIsNotTreatedAsTheOneJustTaken() async throws {
        let stale = try XCTUnwrap(BlueprintSolverTests.jpeg(width: 1111, height: 777))
        try await Self.addToLibrary(stale, createdAt: Date().addingTimeInterval(-600), albumTitle: "Meta View")

        if let found = await RecentPhotoScanner.shared.fetchMostRecentPhoto(withinSeconds: SolverIntent.recentPhotoWindow),
           let info = PhotoPayload.imageInfo(found) {
            XCTAssertNotEqual(info.width, 1111, "a 10-minute-old photo must not be attached to a new question")
        }
    }

    func testRepeatedLookupsUseThePrefetchedBytes() async throws {
        let photo = try XCTUnwrap(BlueprintSolverTests.jpeg(width: 4032, height: 3024))
        try await Self.addToLibrary(photo, createdAt: Date(), albumTitle: "Meta View")
        let first = await RecentPhotoScanner.shared.fetchMostRecentPhoto()
        let started = Date()
        let second = await RecentPhotoScanner.shared.fetchMostRecentPhoto()
        XCTAssertEqual(first, second)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
    }

    private static func findOrCreateAlbum(named title: String) async throws -> PHAssetCollection {
        let fetch = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        var existing: PHAssetCollection?
        fetch.enumerateObjects { col, _, stop in
            if col.localizedTitle == title {
                existing = col
                stop.pointee = true
            }
        }
        if let existing { return existing }

        var placeholderID: String?
        try await PHPhotoLibrary.shared().performChanges {
            let req = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
            placeholderID = req.placeholderForCreatedAssetCollection.localIdentifier
        }
        guard let id = placeholderID,
              let created = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject else {
            throw NSError(domain: "BlueprintPhotoLibraryE2ETests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create album \(title)"])
        }
        return created
    }

    private static func addToLibrary(_ jpeg: Data, createdAt: Date, albumTitle: String?) async throws {
        let album: PHAssetCollection?
        if let albumTitle {
            album = try await findOrCreateAlbum(named: albumTitle)
        } else {
            album = nil
        }

        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .photo, data: jpeg, options: nil)
            request.creationDate = createdAt
            if let album, let placeholder = request.placeholderForCreatedAsset,
               let albumChange = PHAssetCollectionChangeRequest(for: album) {
                albumChange.addAssets([placeholder] as NSArray)
            }
        }
    }
}

// OpenVision - LosslessJPEGMetadataStripper.swift
// Pure-Swift zero-quality-loss JPEG metadata stripper (v4.0).
// Walks JPEG markers (0xFF 0xE1..0xEF, 0xFF 0xFE) and removes EXIF, XMP, ICC, IPTC, comments,
// and embedded thumbnails WITHOUT decoding or re-encoding DCT coefficients.
// The entropy-coded image scan, quantization tables (DQT), Huffman tables (DHT), and frame headers
// (SOF*, DRI) remain 100% bit-for-bit identical.

import Foundation

public enum LosslessJPEGMetadataStripper: Sendable {
    public struct StripResult: Equatable, Sendable {
        public let data: Data
        public let originalByteCount: Int
        public let strippedByteCount: Int
        public let removedMarkers: [UInt8]
        public let preservedOrientation: Int?

        public var bytesSaved: Int {
            max(0, originalByteCount - strippedByteCount)
        }
    }

    // JPEG marker constants (byte following 0xFF)
    private static let markerSOI: UInt8 = 0xD8
    private static let markerEOI: UInt8 = 0xD9
    private static let markerSOS: UInt8 = 0xDA
    private static let markerTEM: UInt8 = 0x01
    private static let markerRST0: UInt8 = 0xD0
    private static let markerRST7: UInt8 = 0xD7
    private static let markerAPP0: UInt8 = 0xE0
    private static let markerAPP1: UInt8 = 0xE1
    private static let markerAPP14: UInt8 = 0xEE
    private static let markerAPP15: UInt8 = 0xEF
    private static let markerCOM: UInt8 = 0xFE

    /// Strips removable metadata segments from a JPEG while keeping the image scan bit-for-bit identical.
    /// Returns `data` untouched if it is not a valid JPEG, is truncated, or stripping does not reduce size.
    public static func strip(_ data: Data, preserveOrientationTag: Bool = true) -> Data {
        stripWithStats(data, preserveOrientationTag: preserveOrientationTag).data
    }

    /// Strips metadata segments and returns diagnostic stats alongside the lossless JPEG bytes.
    public static func stripWithStats(_ data: Data, preserveOrientationTag: Bool = true) -> StripResult {
        let originalCount = data.count
        guard originalCount >= 4 else {
            return StripResult(
                data: data,
                originalByteCount: originalCount,
                strippedByteCount: originalCount,
                removedMarkers: [],
                preservedOrientation: nil
            )
        }

        return data.withUnsafeBytes { rawBuffer -> StripResult in
            guard let bytes = rawBuffer.bindMemory(to: UInt8.self).baseAddress else {
                return StripResult(
                    data: data,
                    originalByteCount: originalCount,
                    strippedByteCount: originalCount,
                    removedMarkers: [],
                    preservedOrientation: nil
                )
            }

            // Must begin with SOI (0xFF 0xD8)
            guard bytes[0] == 0xFF, bytes[1] == markerSOI else {
                return StripResult(
                    data: data,
                    originalByteCount: originalCount,
                    strippedByteCount: originalCount,
                    removedMarkers: [],
                    preservedOrientation: nil
                )
            }

            var output = Data()
            output.reserveCapacity(originalCount)
            output.append(0xFF)
            output.append(markerSOI)

            var offset = 2
            var removedMarkers: [UInt8] = []
            var sawSOS = false
            var sawEOI = false
            var preservedOrientation: Int?

            while offset < originalCount {
                // Every JPEG marker starts with one or more 0xFF fill bytes.
                guard bytes[offset] == 0xFF else {
                    return untouchedResult(data)
                }
                while offset < originalCount && bytes[offset] == 0xFF {
                    offset += 1
                }
                guard offset < originalCount else {
                    return untouchedResult(data)
                }

                let marker = bytes[offset]
                offset += 1

                if marker == 0x00 {
                    // Stuffed byte outside entropy-coded scan indicates malformed stream.
                    return untouchedResult(data)
                }

                if marker == markerEOI {
                    output.append(0xFF)
                    output.append(markerEOI)
                    sawEOI = true
                    break
                }

                if marker == markerSOI || marker == markerTEM || (marker >= markerRST0 && marker <= markerRST7) {
                    output.append(0xFF)
                    output.append(marker)
                    continue
                }

                // Variable-length segment: next 2 bytes are big-endian length including the 2 length bytes.
                guard offset + 2 <= originalCount else {
                    return untouchedResult(data)
                }
                let segLen = (Int(bytes[offset]) << 8) | Int(bytes[offset + 1])
                guard segLen >= 2, offset + segLen <= originalCount else {
                    return untouchedResult(data)
                }

                let segmentStart = offset
                let segmentEnd = offset + segLen
                offset = segmentEnd

                if marker == markerSOS {
                    sawSOS = true
                    output.append(0xFF)
                    output.append(markerSOS)
                    output.append(bytes + segmentStart, count: segLen)

                    // Copy entropy-coded scan data bit-for-bit until the next real marker.
                    let scanStart = offset
                    var scanCursor = offset
                    var foundNextMarker = false
                    while scanCursor < originalCount {
                        if bytes[scanCursor] == 0xFF {
                            var nextIdx = scanCursor + 1
                            while nextIdx < originalCount && bytes[nextIdx] == 0xFF {
                                nextIdx += 1
                            }
                            if nextIdx >= originalCount {
                                // Truncated right at 0xFF without EOI.
                                return untouchedResult(data)
                            }
                            let nextByte = bytes[nextIdx]
                            if nextByte == 0x00 || (nextByte >= markerRST0 && nextByte <= markerRST7) {
                                // Byte-stuffed 0xFF or restart marker inside entropy scan: continue scanning.
                                scanCursor = nextIdx + 1
                                continue
                            }
                            // Real marker reached (EOI or next scan/table in progressive JPEG).
                            output.append(bytes + scanStart, count: scanCursor - scanStart)
                            offset = scanCursor
                            foundNextMarker = true
                            break
                        }
                        scanCursor += 1
                    }
                    if !foundNextMarker {
                        // Missing EOI after scan data: abort and preserve original.
                        return untouchedResult(data)
                    }
                    continue
                }

                if shouldStripMarker(marker) {
                    removedMarkers.append(marker)
                    if preserveOrientationTag && marker == markerAPP1 && preservedOrientation == nil {
                        let payloadStart = segmentStart + 2
                        let payloadCount = segLen - 2
                        if let orientation = extractExifOrientation(bytes: bytes + payloadStart, count: payloadCount),
                           (2...8).contains(orientation) {
                            preservedOrientation = orientation
                            output.append(contentsOf: minimalOrientationAPP1Segment(orientation: orientation))
                        }
                    }
                    continue
                }

                // Preserve APP0 (JFIF), APP14 (Adobe), DQT, DHT, SOF*, DRI, DAC, etc. bit-for-bit.
                output.append(0xFF)
                output.append(marker)
                output.append(bytes + segmentStart, count: segLen)
            }

            guard sawSOS && sawEOI else {
                return untouchedResult(data)
            }

            guard output.count < originalCount else {
                return StripResult(
                    data: data,
                    originalByteCount: originalCount,
                    strippedByteCount: originalCount,
                    removedMarkers: [],
                    preservedOrientation: preservedOrientation
                )
            }

            return StripResult(
                data: output,
                originalByteCount: originalCount,
                strippedByteCount: output.count,
                removedMarkers: removedMarkers,
                preservedOrientation: preservedOrientation
            )
        }
    }

    /// Extracts all image-defining segments (DQT, DHT, SOF*, DRI, DAC, SOS + entropy-coded scans, EOI)
    /// so tests can prove bit-for-bit pixel/DCT identity before and after metadata stripping.
    public static func extractImageCoreBytes(from data: Data) -> Data? {
        let count = data.count
        guard count >= 4 else { return nil }
        return data.withUnsafeBytes { rawBuffer -> Data? in
            guard let bytes = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return nil }
            guard bytes[0] == 0xFF, bytes[1] == markerSOI else { return nil }

            var core = Data()
            var offset = 2
            var sawSOS = false
            var sawEOI = false

            while offset < count {
                guard bytes[offset] == 0xFF else { return nil }
                while offset < count && bytes[offset] == 0xFF { offset += 1 }
                guard offset < count else { return nil }
                let marker = bytes[offset]
                offset += 1

                if marker == markerEOI {
                    core.append(0xFF)
                    core.append(markerEOI)
                    sawEOI = true
                    break
                }
                if marker == markerSOI || marker == markerTEM || (marker >= markerRST0 && marker <= markerRST7) {
                    continue
                }
                guard offset + 2 <= count else { return nil }
                let segLen = (Int(bytes[offset]) << 8) | Int(bytes[offset + 1])
                guard segLen >= 2, offset + segLen <= count else { return nil }
                let segmentStart = offset
                offset += segLen

                if marker == markerSOS {
                    sawSOS = true
                    core.append(0xFF)
                    core.append(markerSOS)
                    core.append(bytes + segmentStart, count: segLen)
                    let scanStart = offset
                    var cursor = offset
                    var foundMarker = false
                    while cursor < count {
                        if bytes[cursor] == 0xFF {
                            var nextIdx = cursor + 1
                            while nextIdx < count && bytes[nextIdx] == 0xFF { nextIdx += 1 }
                            guard nextIdx < count else { return nil }
                            let nextByte = bytes[nextIdx]
                            if nextByte == 0x00 || (nextByte >= markerRST0 && nextByte <= markerRST7) {
                                cursor = nextIdx + 1
                                continue
                            }
                            core.append(bytes + scanStart, count: cursor - scanStart)
                            offset = cursor
                            foundMarker = true
                            break
                        }
                        cursor += 1
                    }
                    guard foundMarker else { return nil }
                    continue
                }

                // Keep all coding/frame/quantization/Huffman segments; skip APP* and COM.
                let isAppOrCom = (marker >= markerAPP0 && marker <= markerAPP15) || marker == markerCOM
                if !isAppOrCom {
                    core.append(0xFF)
                    core.append(marker)
                    core.append(bytes + segmentStart, count: segLen)
                }
            }

            return (sawSOS && sawEOI) ? core : nil
        }
    }

    // MARK: - Helpers

    private static func untouchedResult(_ data: Data) -> StripResult {
        StripResult(
            data: data,
            originalByteCount: data.count,
            strippedByteCount: data.count,
            removedMarkers: [],
            preservedOrientation: nil
        )
    }

    private static func shouldStripMarker(_ marker: UInt8) -> Bool {
        if marker == markerCOM { return true }
        // Strip APP1..APP13 and APP15; preserve APP0 (JFIF) and APP14 (Adobe color transform).
        if marker >= markerAPP1 && marker <= markerAPP15 && marker != markerAPP14 {
            return true
        }
        return false
    }

    /// Parses TIFF IFD0 inside an `Exif\0\0` APP1 payload to read tag `0x0112` (Orientation).
    private static func extractExifOrientation(bytes: UnsafePointer<UInt8>, count: Int) -> Int? {
        // Needs "Exif\0\0" (6) + TIFF header (8) = 14 bytes minimum.
        guard count >= 14 else { return nil }
        guard bytes[0] == 0x45, bytes[1] == 0x78, bytes[2] == 0x69, bytes[3] == 0x66,
              bytes[4] == 0x00, bytes[5] == 0x00 else {
            return nil
        }

        let tiffBase = bytes + 6
        let tiffCount = count - 6
        let isLittleEndian: Bool
        if tiffBase[0] == 0x49 && tiffBase[1] == 0x49 {
            isLittleEndian = true
        } else if tiffBase[0] == 0x4D && tiffBase[1] == 0x4D {
            isLittleEndian = false
        } else {
            return nil
        }

        func readUInt16(at offset: Int) -> UInt16? {
            guard offset >= 0, offset + 2 <= tiffCount else { return nil }
            if isLittleEndian {
                return UInt16(tiffBase[offset]) | (UInt16(tiffBase[offset + 1]) << 8)
            } else {
                return (UInt16(tiffBase[offset]) << 8) | UInt16(tiffBase[offset + 1])
            }
        }

        func readUInt32(at offset: Int) -> UInt32? {
            guard offset >= 0, offset + 4 <= tiffCount else { return nil }
            if isLittleEndian {
                return UInt32(tiffBase[offset])
                    | (UInt32(tiffBase[offset + 1]) << 8)
                    | (UInt32(tiffBase[offset + 2]) << 16)
                    | (UInt32(tiffBase[offset + 3]) << 24)
            } else {
                return (UInt32(tiffBase[offset]) << 24)
                    | (UInt32(tiffBase[offset + 1]) << 16)
                    | (UInt32(tiffBase[offset + 2]) << 8)
                    | UInt32(tiffBase[offset + 3])
            }
        }

        guard readUInt16(at: 2) == 42,
              let ifd0Offset32 = readUInt32(at: 4) else {
            return nil
        }
        let ifd0Offset = Int(ifd0Offset32)
        guard let entryCount = readUInt16(at: ifd0Offset) else { return nil }

        let entriesStart = ifd0Offset + 2
        let cappedEntries = min(Int(entryCount), 128)
        for index in 0..<cappedEntries {
            let entryOffset = entriesStart + index * 12
            guard entryOffset + 12 <= tiffCount else { break }
            if readUInt16(at: entryOffset) == 0x0112,
               readUInt16(at: entryOffset + 2) == 3, // SHORT
               readUInt32(at: entryOffset + 4) == 1,
               let orientationValue = readUInt16(at: entryOffset + 8) {
                return Int(orientationValue)
            }
        }
        return nil
    }

    /// Builds a 36-byte spec-compliant minimal EXIF APP1 segment containing ONLY the Orientation tag.
    private static func minimalOrientationAPP1Segment(orientation: Int) -> [UInt8] {
        let clamped = UInt8(min(max(orientation, 1), 8))
        return [
            0xFF, 0xE1,                         // APP1 marker
            0x00, 0x22,                         // Length = 34 bytes (2 len + 6 Exif + 26 TIFF)
            0x45, 0x78, 0x69, 0x66, 0x00, 0x00, // "Exif\0\0"
            0x49, 0x49,                         // Little-endian ("II")
            0x2A, 0x00,                         // TIFF magic 42
            0x08, 0x00, 0x00, 0x00,             // IFD0 offset = 8
            0x01, 0x00,                         // IFD0 entry count = 1
            0x12, 0x01,                         // Tag 0x0112 (Orientation)
            0x03, 0x00,                         // Type 3 (SHORT)
            0x01, 0x00, 0x00, 0x00,             // Count = 1
            clamped, 0x00, 0x00, 0x00,          // Orientation value
            0x00, 0x00, 0x00, 0x00,             // Next IFD offset = 0
        ]
    }
}

import CryptoKit
import Foundation
import Testing

@testable import DerivedSegmentsCore

/// Inputs of the container tests. The golden values in the tests come from an independent reference
/// implementation, not from this code.
enum SegmentFixture {
    static let writerID = "00112233445566778899aabbccddeeff"
    static let fileID = "a0a1a2a3a4a5a6a7a8a9aaabacadaeaf"
    static let build = "1.5.0 (42)"
    static let prefixByteCount = 10

    static func space(dimension: Int = 4) throws -> SegmentSpace {
        try SegmentSpace(
            compatibilityKey: "recipe-b", modelIdentifier: "model-b", descriptorVersion: 1,
            dimension: dimension, preprocessingID: "prep-b")
    }

    /// An epoch key of the bytes 0 to 31, each raised by `seed`.
    static func key(epoch: UInt32 = 1, seed: UInt8 = 0) throws -> SegmentKey {
        try SegmentKey(epoch: epoch, epochKey: SymmetricKey(data: Data((0..<32).map { UInt8($0) &+ seed })))
    }

    /// The nonce of chunk `n` is eight zero bytes and the big-endian number `n + 1`; the file id is the 16 bytes
    /// that count up from `fileIDBase`.
    static func makeCodec(fileIDBase: UInt8) -> SegmentCodec {
        SegmentCodec(
            randomSource: SegmentRandomSource(
                nonce: { chunk in
                    var nonce = Data(count: 8)
                    withUnsafeBytes(of: (chunk + 1).bigEndian) { nonce.append(contentsOf: $0) }
                    return nonce
                },
                fileID: { Data((0..<16).map { fileIDBase + UInt8($0) }) }))
    }

    /// The codec of the golden file: its file id is `fileID`.
    static let codec = makeCodec(fileIDBase: 0xA0)

    static func recordKey(_ byte: UInt8) throws -> SegmentRecordKey {
        try #require(SegmentRecordKey(bytes: [UInt8](repeating: byte, count: 16)))
    }

    static func goldenRecords() throws -> [SegmentRecord] {
        [
            SegmentRecord(
                key: try recordKey(0x11),
                revision: try #require(SegmentRevisionTag(bytes: [UInt8](repeating: 0xA1, count: 8))),
                vector: [0x3C00, 0x4000, 0x4200, 0x4400]),
            SegmentRecord(
                key: try recordKey(0x22), revision: .unknown, vector: [0x0000, 0x8000, 0x7C00, 0xFBFF]),
        ]
    }

    static func goldenFile() throws -> Data {
        try codec.seal(
            records: try goldenRecords(), space: try space(), writerID: writerID, appBuild: build, key: key())
    }

    /// Records with ascending, unique keys and a vector that differs per record and per `seed`.
    static func records(count: Int, dimension: Int, seed: Int = 0) throws -> [SegmentRecord] {
        var pattern = (0..<dimension).map { UInt16(truncatingIfNeeded: $0 &* 7 &+ seed) }
        return try (0..<count).map { index in
            var bytes = [UInt8](repeating: 0, count: 16)
            withUnsafeBytes(of: UInt32(index + 1).bigEndian) { bytes.replaceSubrange(12..<16, with: $0) }
            pattern[0] = UInt16(truncatingIfNeeded: index &+ seed &* 1000)
            return SegmentRecord(
                key: try #require(SegmentRecordKey(bytes: bytes)), revision: .unknown, vector: pattern)
        }
    }

    static func header(recordCount: Int, dimension: Int = 4, epoch: UInt32 = 1) throws -> SegmentHeader {
        try SegmentHeader(
            space: try space(dimension: dimension), writerID: writerID, fileID: fileID, appBuild: build,
            recordCount: recordCount, keyEpoch: epoch)
    }

    /// Byte range of the header inside a container.
    static func headerRange(of file: Data) -> Range<Int> {
        let length = Int(file[6]) | Int(file[7]) << 8 | Int(file[8]) << 16 | Int(file[9]) << 24
        return prefixByteCount..<(prefixByteCount + length)
    }

    /// A container made of explicit parts, for files that no writer produces.
    static func assemble(
        magic: String = "EMSG", format: UInt16 = 1, headerLength: UInt32? = nil, header: Data, body: Data = Data()
    ) -> Data {
        var file = Data(magic.utf8)
        withUnsafeBytes(of: format.littleEndian) { file.append(contentsOf: $0) }
        withUnsafeBytes(of: (headerLength ?? UInt32(header.count)).littleEndian) { file.append(contentsOf: $0) }
        file.append(header)
        file.append(body)
        return file
    }

    /// The golden container with its header text changed by `transform`.
    static func goldenFile(editingHeader transform: (String) -> String) throws -> Data {
        let file = try goldenFile()
        let range = headerRange(of: file)
        let header = transform(String(decoding: file[range], as: UTF8.self))
        return assemble(header: Data(header.utf8), body: Data(file[range.upperBound...]))
    }

    /// Opens `file` under the name that the file has in storage: its own hash, unless a test passes another name.
    static func open(
        _ file: Data, space: SegmentSpace? = nil, key: SegmentKey? = nil, expectedName: String? = nil,
        codec: SegmentCodec = SegmentFixture.codec
    ) throws -> OpenedSegment {
        try codec.open(
            file, space: try space ?? self.space(), key: try key ?? self.key(),
            expectedName: expectedName ?? SegmentCodec.segmentName(of: file))
    }
}

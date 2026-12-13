import Foundation

/// Sizes of the container body. All numbers come from the header, so a reader knows the exact file size before it
/// sizes a buffer or decrypts.
enum SegmentLayout {
    /// Bytes of the nonce in front of each chunk.
    static let nonceBytes = 12
    /// Bytes of the authentication tag behind each chunk.
    static let tagBytes = 16
    /// Size classes of the plaintext: the tail of a small container is padded to the first class that fits.
    static let paddingClasses = [65_536, 262_144, 1_048_576]

    static func recordByteCount(dimension: Int) -> Int {
        SegmentRecordKey.byteCount + SegmentRevisionTag.byteCount + 2 * dimension
    }

    /// The plaintext size of a container: the first class that holds the records, but never more than a full
    /// container (the most records at this dimension). Above the last class the size is that of a full container, so
    /// the size does not reveal the record count.
    static func paddedPlaintextByteCount(recordCount: Int, dimension: Int) -> Int {
        let record = recordByteCount(dimension: dimension)
        let full = SegmentLimits.maxRecords * record
        let needed = recordCount * record
        return min(paddingClasses.first { needed <= $0 } ?? full, full)
    }

    static func chunkCount(plaintextBytes: Int) -> Int {
        max(1, (plaintextBytes + SegmentLimits.chunkBytes - 1) / SegmentLimits.chunkBytes)
    }

    /// Bytes of the body that follows the header: every chunk with its nonce and tag.
    static func bodyByteCount(plaintextBytes: Int) -> Int {
        plaintextBytes + chunkCount(plaintextBytes: plaintextBytes) * (nonceBytes + tagBytes)
    }

    /// Associated data of a chunk: every byte in front of the body (marker, format, header length, header), then
    /// the chunk number as u32 little-endian.
    static func associatedData(framing: Data, chunk: UInt32) -> Data {
        var data = framing
        withUnsafeBytes(of: chunk.littleEndian) { data.append(contentsOf: $0) }
        return data
    }
}

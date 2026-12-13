import CryptoKit
import Foundation

/// One record: the keyed photo hash, the revision tag and the vector as IEEE binary16 bit patterns.
public struct SegmentRecord: Sendable, Hashable {
    public let key: SegmentRecordKey
    public let revision: SegmentRevisionTag
    public let vector: [UInt16]

    public init(key: SegmentRecordKey, revision: SegmentRevisionTag, vector: [UInt16]) {
        self.key = key
        self.revision = revision
        self.vector = vector
    }
}

/// A container that passed every check of the reader.
public struct OpenedSegment: Sendable, Hashable {
    public let header: SegmentHeader
    public let records: [SegmentRecord]
}

/// The random inputs of a writer: the 12-byte nonce of each chunk and the 16-byte file id. The type is internal, so
/// no caller outside the module can supply a nonce: the production writer always draws fresh random bytes. A test
/// supplies fixed bytes for golden files.
struct SegmentRandomSource: Sendable {
    let nonce: @Sendable (UInt32) -> Data
    let fileID: @Sendable () -> Data

    /// Fresh random nonces and file ids from the CryptoKit generator.
    static let system = SegmentRandomSource(
        nonce: { _ in Data(AES.GCM.Nonce()) },
        fileID: { SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) } })
}

/// Writer and reader of container format 1.
///
/// ```
/// bytes 0-3    "EMSG"
/// bytes 4-5    format, u16 little-endian
/// bytes 6-9    header length, u32 little-endian
/// then         header: canonical JSON (`SegmentHeader`)
/// then         chunks: nonce (12) + AES-256-GCM ciphertext + tag (16); plaintext of 1 MiB per chunk
/// ```
///
/// The plaintext is every record in ascending key order, then zero bytes up to the size of `SegmentLayout`. The
/// associated data of a chunk is every byte in front of the body (bytes 0 up to the end of the header) plus the
/// chunk number, u32 little-endian.
///
/// Nonces are random 96-bit values, so one key can seal about 2^32 chunks before a repeated nonce becomes a risk
/// (NIST SP 800-38D). The key-epoch policy of the caller must keep every epoch below that budget.
///
/// What a reader bounds: it refuses a header length above `SegmentLimits.maxHeaderBytes` before it reads the header,
/// and a record count or dimension above its limit before it computes the body size. The body size then follows
/// exactly from the header, so a file of another size is refused before any chunk is decrypted, and the plaintext
/// buffer has at most the size of a full container (about 17 MB at the largest dimension). The caller's `Data` is
/// already in memory; a slice with a non-zero start index is copied once, before the checks.
public struct SegmentCodec: Sendable {
    public static let magic = Data("EMSG".utf8)
    public static let currentFormat: UInt16 = 1
    private static let prefixBytes = 10

    private let randomSource: SegmentRandomSource

    /// A codec with fresh random nonces and file ids.
    public init() {
        self.init(randomSource: .system)
    }

    init(randomSource: SegmentRandomSource) {
        self.randomSource = randomSource
    }

    /// The segment name: the lowercase SHA-256 of the final file bytes.
    public static func segmentName(of file: Data) -> String {
        SegmentText.lowercaseHex(Data(SHA256.hash(data: file)))
    }

    // MARK: Writing

    /// Seals records into a container. The writer sorts the records by key and refuses duplicate keys, zero keys,
    /// vectors of another length than the space's dimension, and more than `SegmentLimits.maxRecords` records.
    public func seal(
        records: [SegmentRecord], space: SegmentSpace, writerID: String, appBuild: String, key: SegmentKey
    ) throws -> Data {
        guard records.count <= SegmentLimits.maxRecords else { throw SegmentWriteError.tooManyRecords }
        guard records.allSatisfy({ $0.vector.count == space.dimension }) else {
            throw SegmentWriteError.vectorLengthMismatch
        }
        guard !records.contains(where: { $0.key.isZero }) else { throw SegmentWriteError.zeroKey }
        let sorted = records.sorted { $0.key < $1.key }
        for index in sorted.indices.dropFirst() where sorted[index].key == sorted[index - 1].key {
            throw SegmentWriteError.duplicateKey
        }
        let fileID = randomSource.fileID()
        guard fileID.count == 16 else { throw SegmentWriteError.invalidRandomInput }
        let header = try SegmentHeader(
            space: space, writerID: writerID, fileID: SegmentText.lowercaseHex(fileID), appBuild: appBuild,
            recordCount: sorted.count, keyEpoch: key.epoch)
        return try sealUnchecked(records: sorted, header: header, key: key)
    }

    /// Seals the given records in the given order under the given header, with no check of the header against the
    /// records. The size comes from the records. Only `seal` and tests that need a file no writer produces call it.
    func sealUnchecked(records: [SegmentRecord], header: SegmentHeader, key: SegmentKey) throws -> Data {
        var plaintext = Data()
        for record in records {
            plaintext.append(contentsOf: record.key.bytes)
            plaintext.append(contentsOf: record.revision.bytes)
            for value in record.vector {
                plaintext.append(UInt8(truncatingIfNeeded: value))
                plaintext.append(UInt8(truncatingIfNeeded: value >> 8))
            }
        }
        let paddedByteCount = SegmentLayout.paddedPlaintextByteCount(
            recordCount: records.count, dimension: header.space.dimension)
        plaintext.append(Data(count: max(0, paddedByteCount - plaintext.count)))

        let headerBytes = header.canonicalBytes
        var framing = Self.magic
        withUnsafeBytes(of: Self.currentFormat.littleEndian) { framing.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(headerBytes.count).littleEndian) { framing.append(contentsOf: $0) }
        framing.append(headerBytes)

        var file = framing
        for chunk in 0..<SegmentLayout.chunkCount(plaintextBytes: plaintext.count) {
            let start = chunk * SegmentLimits.chunkBytes
            let end = min(start + SegmentLimits.chunkBytes, plaintext.count)
            let number = UInt32(chunk)
            guard let nonce = try? AES.GCM.Nonce(data: randomSource.nonce(number)) else {
                throw SegmentWriteError.invalidRandomInput
            }
            let box = try AES.GCM.seal(
                plaintext[start..<end], using: key.aeadKey, nonce: nonce,
                authenticating: SegmentLayout.associatedData(framing: framing, chunk: number))
            guard let combined = box.combined else { throw SegmentWriteError.sealFailed }
            file.append(combined)
        }
        return file
    }

    // MARK: Reading

    /// Opens a container for one space and key. The reader never changes, repairs or deletes the file.
    ///
    /// Every container has a name, the SHA-256 of its bytes (`segmentName(of:)`), so every read passes the name that
    /// the file has in storage as `expectedName`. The reader compares the hash of the whole input first, before it
    /// looks at any byte: a flipped bit anywhere, also in the format field, is a `nameMismatch`. A file is reported
    /// as `unsupportedNewerFormat` or `unsupportedContent` only when its hash equals its name.
    public func open(
        _ input: Data, space: SegmentSpace, key: SegmentKey, expectedName: String
    ) throws -> OpenedSegment {
        let file = input.startIndex == 0 ? input : Data(input)

        guard Self.segmentName(of: file) == expectedName else { throw SegmentReadError.corrupt(.nameMismatch) }
        guard file.count >= 4 else { throw SegmentReadError.corrupt(.truncated) }
        guard file.prefix(4) == Self.magic else { throw SegmentReadError.corrupt(.badMagic) }
        guard file.count >= 6 else { throw SegmentReadError.corrupt(.truncated) }
        let format = UInt16(file[4]) | UInt16(file[5]) << 8
        // A newer format may lay out everything after these bytes differently: stop before reading any of it.
        guard format <= Self.currentFormat else { throw SegmentReadError.unsupportedNewerFormat(format) }
        guard format >= 1 else { throw SegmentReadError.corrupt(.invalidFormat) }
        guard file.count >= Self.prefixBytes else { throw SegmentReadError.corrupt(.truncated) }

        let headerLength =
            Int(file[6]) | Int(file[7]) << 8 | Int(file[8]) << 16 | Int(file[9]) << 24
        guard headerLength <= SegmentLimits.maxHeaderBytes else { throw SegmentReadError.corrupt(.headerTooLarge) }
        let bodyStart = Self.prefixBytes + headerLength
        guard file.count >= bodyStart else { throw SegmentReadError.corrupt(.truncated) }
        let framing = Data(file[0..<bodyStart])
        let header = try SegmentHeader.parse(Data(file[Self.prefixBytes..<bodyStart]))

        guard header.space == space else { throw SegmentReadError.wrongSpace }
        guard header.keyEpoch == key.epoch else { throw SegmentReadError.wrongKeyEpoch }

        // The count and dimension are bounded, so these sizes cannot overflow or exceed a full container.
        let plaintextBytes = SegmentLayout.paddedPlaintextByteCount(
            recordCount: header.recordCount, dimension: space.dimension)
        let bodyBytes = SegmentLayout.bodyByteCount(plaintextBytes: plaintextBytes)
        let available = file.count - bodyStart
        guard available >= bodyBytes else { throw SegmentReadError.corrupt(.truncated) }
        guard available == bodyBytes else { throw SegmentReadError.corrupt(.trailingBytes) }

        var plaintext = Data()
        plaintext.reserveCapacity(plaintextBytes)
        let sealedChunk = SegmentLimits.chunkBytes + SegmentLayout.nonceBytes + SegmentLayout.tagBytes
        for chunk in 0..<SegmentLayout.chunkCount(plaintextBytes: plaintextBytes) {
            let start = bodyStart + chunk * sealedChunk
            let end = min(start + sealedChunk, file.count)
            do {
                let box = try AES.GCM.SealedBox(combined: Data(file[start..<end]))
                plaintext.append(
                    try AES.GCM.open(
                        box, using: key.aeadKey,
                        authenticating: SegmentLayout.associatedData(framing: framing, chunk: UInt32(chunk))))
            } catch {
                throw SegmentReadError.authenticationFailed
            }
        }
        return OpenedSegment(
            header: header,
            records: try Self.records(
                in: plaintext, count: header.recordCount, recordBytes: space.recordByteCount,
                dimension: space.dimension))
    }

    private static func records(
        in plaintext: Data, count: Int, recordBytes: Int, dimension: Int
    ) throws -> [SegmentRecord] {
        var records: [SegmentRecord] = []
        records.reserveCapacity(count)
        for index in 0..<count {
            let start = index * recordBytes
            let bytes = [UInt8](plaintext[start..<start + recordBytes])
            let key = SegmentRecordKey(bytes: Array(bytes[0..<16]))!
            // A header count above the real records reads back as records of zero bytes.
            if key.isZero { throw SegmentReadError.corrupt(.zeroKey) }
            if let previous = records.last?.key {
                if key == previous { throw SegmentReadError.corrupt(.duplicateKey) }
                if key < previous { throw SegmentReadError.corrupt(.unsortedKeys) }
            }
            let revision = SegmentRevisionTag(bytes: Array(bytes[16..<24]))!
            let vector = (0..<dimension).map { UInt16(bytes[24 + 2 * $0]) | UInt16(bytes[25 + 2 * $0]) << 8 }
            records.append(SegmentRecord(key: key, revision: revision, vector: vector))
        }
        guard !plaintext[(count * recordBytes)...].contains(where: { $0 != 0 }) else {
            throw SegmentReadError.corrupt(.paddingNotZero)
        }
        return records
    }
}

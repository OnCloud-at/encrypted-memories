import CryptoKit
import Foundation

/// The keys of one key epoch: one for the authenticated encryption of the chunks and one for the keyed photo hash.
/// Both come from one epoch key with different HKDF labels, so a value of one never serves the other purpose.
public struct SegmentKey: Sendable {
    public let epoch: UInt32
    let aeadKey: SymmetricKey
    let recordKey: SymmetricKey

    /// Splits an epoch key of 256 bits into the two purpose keys. A key of another size is refused.
    public init(epoch: UInt32, epochKey: SymmetricKey) throws {
        guard epochKey.bitCount == 256 else { throw SegmentFieldError(field: "key") }
        func purposeKey(_ label: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(
                inputKeyMaterial: epochKey, salt: Data(), info: Data("\(epoch)/\(label)".utf8), outputByteCount: 32)
        }
        self.epoch = epoch
        self.aeadKey = purposeKey("aead")
        self.recordKey = purposeKey("record-key")
    }
}

/// Derivation of the container key from a caller-supplied secret. Pure: it reads no storage and logs nothing.
public enum SegmentKeyDerivation {
    /// Prefix of the HKDF salt. The caller's stable user id follows it. Never change it: it fixes every key.
    public static let saltPrefix = "EncryptedMemories.derived-segments.v1."

    /// HKDF-SHA256 with the salt prefix plus the user id and the decimal epoch as info gives the epoch key of 32
    /// bytes. `SegmentKey` splits it into the purpose keys. An empty secret or an empty user id is refused.
    public static func derive(secret: Data, userID: String, epoch: UInt32) throws -> SegmentKey {
        guard !secret.isEmpty else { throw SegmentFieldError(field: "secret") }
        guard !userID.isEmpty else { throw SegmentFieldError(field: "userID") }
        let epochKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: secret),
            salt: Data((saltPrefix + userID).utf8),
            info: Data(String(epoch).utf8),
            outputByteCount: 32)
        return try SegmentKey(epoch: epoch, epochKey: epochKey)
    }
}

/// The keyed hash of a photo identity: the first 16 bytes of HMAC-SHA256(record key, volumeID + 0x1F + nodeID).
/// The separator 0x1F cannot occur in either id, so two different pairs never give the same message. A key of only
/// zero bytes is not a valid value: it is how an unwritten record reads back.
public struct SegmentRecordKey: Sendable, Hashable, Comparable {
    public static let byteCount = 16
    public let bytes: [UInt8]

    public init?(bytes: [UInt8]) {
        guard bytes.count == Self.byteCount else { return nil }
        self.bytes = bytes
    }

    public static func make(volumeID: String, nodeID: String, key: SegmentKey) throws -> SegmentRecordKey {
        guard !volumeID.utf8.contains(0x1F) else { throw SegmentFieldError(field: "volumeID") }
        guard !nodeID.utf8.contains(0x1F) else { throw SegmentFieldError(field: "nodeID") }
        let message = Data(volumeID.utf8) + Data([0x1F]) + Data(nodeID.utf8)
        let code = HMAC<SHA256>.authenticationCode(for: message, using: key.recordKey)
        return SegmentRecordKey(bytes: Array(Data(code).prefix(byteCount)))!
    }

    public static func < (lhs: SegmentRecordKey, rhs: SegmentRecordKey) -> Bool {
        lhs.bytes.lexicographicallyPrecedes(rhs.bytes)
    }

    var isZero: Bool { bytes.allSatisfy { $0 == 0 } }
}

/// The first 8 bytes of the SHA-256 of the active revision UID. Zero means that the revision is unknown.
public struct SegmentRevisionTag: Sendable, Hashable {
    public static let byteCount = 8
    public static let unknown = SegmentRevisionTag(bytes: [UInt8](repeating: 0, count: byteCount))!
    public let bytes: [UInt8]

    public init?(bytes: [UInt8]) {
        guard bytes.count == Self.byteCount else { return nil }
        self.bytes = bytes
    }

    public static func make(revisionUID: String?) -> SegmentRevisionTag {
        guard let revisionUID else { return .unknown }
        return SegmentRevisionTag(bytes: Array(SHA256.hash(data: Data(revisionUID.utf8)).prefix(byteCount)))!
    }
}

import Foundation

/// Why a reader refused a container that it recognizes as damaged or malformed.
public enum SegmentCorruption: Error, Equatable, Hashable, Sendable {
    /// The first four bytes are not the container marker.
    case badMagic
    /// The format number is zero.
    case invalidFormat
    /// The file ends before the end that its header implies.
    case truncated
    /// Bytes follow the last chunk.
    case trailingBytes
    /// The header length is above `SegmentLimits.maxHeaderBytes`.
    case headerTooLarge
    /// The header cannot be read, or it is not exactly the canonical header of format 1.
    case unknownHeader
    /// The record count is above `SegmentLimits.maxRecords`.
    case countAboveLimit
    /// The embedding dimension is above `SegmentLimits.maxDimension`.
    case dimensionAboveLimit
    /// A record key is smaller than the key before it.
    case unsortedKeys
    /// Two records have the same key.
    case duplicateKey
    /// A record key has only zero bytes: this is how an unwritten record reads back.
    case zeroKey
    /// A byte after the last record is not zero.
    case paddingNotZero
    /// The hash of the file bytes is not the expected segment name.
    case nameMismatch
}

/// The result of a refused read. A caller leaves every refused file untouched: it never repairs, rewrites or
/// deletes one.
///
/// The rule for `unsupportedNewerFormat` and `unsupportedContent`: the reader reports a file as one of them only
/// when the hash of its bytes equals the name that the caller passes. Such a file is then exactly what a newer
/// writer made, and a newer build can read it. Every other file, damaged or not, is `corrupt` with `nameMismatch`.
public enum SegmentReadError: Error, Equatable, Hashable, Sendable {
    /// The file is of a newer format than this reader knows. Its hash equals its name.
    case unsupportedNewerFormat(UInt16)
    /// The header is well formed, but it names content that this reader does not know: another kind, another
    /// precision, a space format above 1 or a field that format 1 does not have. Its hash equals its name.
    case unsupportedContent
    /// The file is damaged or malformed.
    case corrupt(SegmentCorruption)
    /// The file belongs to another space than the one that the caller asked for.
    case wrongSpace
    /// The file was written under another key epoch than the key of the caller.
    case wrongKeyEpoch
    /// A chunk failed its authentication: wrong key, or changed bytes.
    case authenticationFailed
}

/// Why a writer refused its input.
public enum SegmentWriteError: Error, Equatable, Hashable, Sendable {
    case tooManyRecords
    case duplicateKey
    case zeroKey
    case vectorLengthMismatch
    case invalidRandomInput
    case sealFailed
}

/// An input that a writer or a key derivation cannot use. The error names the field, never its value.
public struct SegmentFieldError: Error, Equatable, Hashable, Sendable {
    public let field: String

    public init(field: String) {
        self.field = field
    }
}

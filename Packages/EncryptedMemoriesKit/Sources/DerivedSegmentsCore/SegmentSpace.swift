import CryptoKit
import Foundation

/// The fixed limits of container format 1.
public enum SegmentLimits {
    /// Records in one container.
    public static let maxRecords = 2048
    /// Values in one vector.
    public static let maxDimension = 4096
    /// Bytes of the canonical header. A reader refuses a longer header before it reads the header.
    public static let maxHeaderBytes = 4096
    /// Plaintext bytes in one authenticated chunk.
    public static let chunkBytes = 1_048_576
    /// Longest text of a space field.
    public static let maxFieldBytes = 256
    /// Longest text of the app build.
    public static let maxBuildBytes = 64
}

/// Text rules of the space and of the header: printable ASCII only (0x20 to 0x7E), non-empty, at most `maxBytes`
/// bytes. ASCII keeps the canonical bytes free of Unicode normalization differences between builds.
enum SegmentText {
    static func validate(_ text: String, field: String, maxBytes: Int) throws {
        guard !text.isEmpty, text.utf8.count <= maxBytes, text.utf8.allSatisfy({ (0x20...0x7E).contains($0) })
        else { throw SegmentFieldError(field: field) }
    }

    /// Fixed escaping of the canonical form: the quote and the backslash, nothing else.
    static func quoted(_ text: String) -> String {
        var result = "\""
        for scalar in text.unicodeScalars {
            if scalar == "\"" || scalar == "\\" { result.append("\\") }
            result.unicodeScalars.append(scalar)
        }
        return result + "\""
    }

    /// A random value as lowercase hex.
    static func lowercaseHex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    static func isLowercaseHex(_ text: String, byteCount: Int) -> Bool {
        let digits = Set("0123456789abcdef".utf8)
        return text.utf8.count == 2 * byteCount && text.utf8.allSatisfy { digits.contains($0) }
    }
}

/// One set of comparable vectors. Two containers are comparable only when their spaces are equal.
///
/// The identity is canonical JSON with sorted keys, no whitespace and the fixed escaping of `SegmentText`.
/// The name `id` is the first 32 lowercase hex characters of the SHA-256 of that text. No model is fixed in the
/// code: a new model, descriptor version, dimension or preprocessing gives a new space.
///
/// The compatibility key is required and never empty. A model without one has no space: the caller neither writes nor
/// reads a container for it. No fallback value is defined here, because a fallback could make two unrelated recipes
/// comparable. The descriptor version is a value of 0 up to `UInt32.max`.
///
/// Precision is part of the identity and format 1 knows only `f16`. Another precision needs a new container format:
/// a format 1 reader reports such a file as `unsupportedContent`.
public struct SegmentSpace: Sendable, Hashable {
    /// The format of this identity text.
    public static let identityFormat = 1
    /// The only precision of format 1: IEEE binary16.
    public static let precision = "f16"

    public let compatibilityKey: String
    public let modelIdentifier: String
    public let descriptorVersion: Int
    public let dimension: Int
    public let preprocessingID: String
    public let canonicalJSON: String
    public let id: String

    public init(
        compatibilityKey: String, modelIdentifier: String, descriptorVersion: Int, dimension: Int,
        preprocessingID: String
    ) throws {
        try SegmentText.validate(compatibilityKey, field: "compatibilityKey", maxBytes: SegmentLimits.maxFieldBytes)
        try SegmentText.validate(modelIdentifier, field: "modelIdentifier", maxBytes: SegmentLimits.maxFieldBytes)
        try SegmentText.validate(preprocessingID, field: "preprocessingID", maxBytes: SegmentLimits.maxFieldBytes)
        guard (0...Int(UInt32.max)).contains(descriptorVersion) else {
            throw SegmentFieldError(field: "descriptorVersion")
        }
        guard (1...SegmentLimits.maxDimension).contains(dimension) else { throw SegmentFieldError(field: "dimension") }
        self.compatibilityKey = compatibilityKey
        self.modelIdentifier = modelIdentifier
        self.descriptorVersion = descriptorVersion
        self.dimension = dimension
        self.preprocessingID = preprocessingID
        // Keys in byte order: compatibilityKey, descriptorVersion, dimension, format, modelIdentifier, precision,
        // preprocessingID.
        let parts: [String] = [
            "{\"compatibilityKey\":\(SegmentText.quoted(compatibilityKey))",
            "\"descriptorVersion\":\(descriptorVersion)",
            "\"dimension\":\(dimension)",
            "\"format\":\(Self.identityFormat)",
            "\"modelIdentifier\":\(SegmentText.quoted(modelIdentifier))",
            "\"precision\":\"\(Self.precision)\"",
            "\"preprocessingID\":\(SegmentText.quoted(preprocessingID))}",
        ]
        let text = parts.joined(separator: ",")
        self.canonicalJSON = text
        self.id = SegmentText.lowercaseHex(Data(SHA256.hash(data: Data(text.utf8)).prefix(16)))
    }

    /// Equal when the canonical bytes are equal.
    public static func == (lhs: SegmentSpace, rhs: SegmentSpace) -> Bool {
        lhs.canonicalJSON.utf8.elementsEqual(rhs.canonicalJSON.utf8)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(Data(canonicalJSON.utf8))
    }

    /// Bytes of one record in this space: key, revision tag and the vector.
    public var recordByteCount: Int { SegmentLayout.recordByteCount(dimension: dimension) }
}

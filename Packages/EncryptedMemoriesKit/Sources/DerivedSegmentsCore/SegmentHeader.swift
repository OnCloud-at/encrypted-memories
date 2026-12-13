import Foundation

/// The header of a container, in the canonical form that a reader compares byte by byte.
///
/// Canonical form: sorted keys, no whitespace, the fixed escaping of `SegmentText`. A reader decodes the header,
/// builds the canonical bytes again and refuses any file whose header bytes differ. This closes every second
/// spelling of one header. The `file` field is a random value of 16 bytes that the writer draws for each container:
/// it makes the associated data of every chunk unique to its file, so chunks of two containers with the same space,
/// writer, build and count cannot be spliced.
public struct SegmentHeader: Sendable, Hashable {
    public static let kind = "vectors"

    public let space: SegmentSpace
    public let writerID: String
    public let fileID: String
    public let appBuild: String
    public let recordCount: Int
    public let keyEpoch: UInt32

    public init(
        space: SegmentSpace, writerID: String, fileID: String, appBuild: String, recordCount: Int,
        keyEpoch: UInt32
    ) throws {
        guard SegmentText.isLowercaseHex(writerID, byteCount: 16) else { throw SegmentFieldError(field: "writerID") }
        guard SegmentText.isLowercaseHex(fileID, byteCount: 16) else { throw SegmentFieldError(field: "fileID") }
        try SegmentText.validate(appBuild, field: "appBuild", maxBytes: SegmentLimits.maxBuildBytes)
        guard recordCount >= 0 else { throw SegmentFieldError(field: "recordCount") }
        self.space = space
        self.writerID = writerID
        self.fileID = fileID
        self.appBuild = appBuild
        self.recordCount = recordCount
        self.keyEpoch = keyEpoch
    }

    /// Keys in byte order: build, epoch, file, kind, records, space, writer.
    public var canonicalBytes: Data {
        let parts: [String] = [
            "{\"build\":\(SegmentText.quoted(appBuild))",
            "\"epoch\":\(keyEpoch)",
            "\"file\":\"\(fileID)\"",
            "\"kind\":\"\(Self.kind)\"",
            "\"records\":\(recordCount)",
            "\"space\":\(space.canonicalJSON)",
            "\"writer\":\"\(writerID)\"}",
        ]
        return Data(parts.joined(separator: ",").utf8)
    }

    private struct AnyKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    /// The space as the header spells it. `hasUnknownKeys` is true when the object has a key that format 1 does not.
    private struct RawSpace: Decodable {
        static let knownKeys: Set<String> = [
            "compatibilityKey", "descriptorVersion", "dimension", "format", "modelIdentifier", "precision",
            "preprocessingID",
        ]
        let compatibilityKey: String
        let descriptorVersion: Int
        let dimension: Int
        let format: Int
        let modelIdentifier: String
        let precision: String
        let preprocessingID: String
        let hasUnknownKeys: Bool

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: AnyKey.self)
            func key(_ name: String) -> AnyKey { AnyKey(stringValue: name)! }
            compatibilityKey = try container.decode(String.self, forKey: key("compatibilityKey"))
            descriptorVersion = try container.decode(Int.self, forKey: key("descriptorVersion"))
            dimension = try container.decode(Int.self, forKey: key("dimension"))
            format = try container.decode(Int.self, forKey: key("format"))
            modelIdentifier = try container.decode(String.self, forKey: key("modelIdentifier"))
            precision = try container.decode(String.self, forKey: key("precision"))
            preprocessingID = try container.decode(String.self, forKey: key("preprocessingID"))
            hasUnknownKeys = !Set(container.allKeys.map(\.stringValue)).isSubset(of: Self.knownKeys)
        }
    }

    private struct Raw: Decodable {
        static let knownKeys: Set<String> = ["build", "epoch", "file", "kind", "records", "space", "writer"]
        let build: String
        let epoch: UInt32
        let file: String
        let kind: String
        let records: Int
        let space: RawSpace
        let writer: String
        let hasUnknownKeys: Bool

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: AnyKey.self)
            func key(_ name: String) -> AnyKey { AnyKey(stringValue: name)! }
            build = try container.decode(String.self, forKey: key("build"))
            epoch = try container.decode(UInt32.self, forKey: key("epoch"))
            file = try container.decode(String.self, forKey: key("file"))
            kind = try container.decode(String.self, forKey: key("kind"))
            records = try container.decode(Int.self, forKey: key("records"))
            space = try container.decode(RawSpace.self, forKey: key("space"))
            writer = try container.decode(String.self, forKey: key("writer"))
            hasUnknownKeys = !Set(container.allKeys.map(\.stringValue)).isSubset(of: Self.knownKeys)
        }
    }

    /// Decodes header bytes whose length the reader has bounded already. Every refusal is a `SegmentReadError`:
    /// `unsupportedContent` for a readable header that names something format 1 does not have, `corrupt` for the rest.
    static func parse(_ bytes: Data) throws -> SegmentHeader {
        guard let raw = try? JSONDecoder().decode(Raw.self, from: bytes) else {
            throw SegmentReadError.corrupt(.unknownHeader)
        }
        guard raw.kind == kind, !raw.hasUnknownKeys, raw.space.format <= SegmentSpace.identityFormat,
            raw.space.precision == SegmentSpace.precision, !raw.space.hasUnknownKeys
        else { throw SegmentReadError.unsupportedContent }
        guard raw.records <= SegmentLimits.maxRecords else { throw SegmentReadError.corrupt(.countAboveLimit) }
        guard raw.space.dimension <= SegmentLimits.maxDimension else {
            throw SegmentReadError.corrupt(.dimensionAboveLimit)
        }
        guard
            let space = try? SegmentSpace(
                compatibilityKey: raw.space.compatibilityKey, modelIdentifier: raw.space.modelIdentifier,
                descriptorVersion: raw.space.descriptorVersion, dimension: raw.space.dimension,
                preprocessingID: raw.space.preprocessingID),
            let header = try? SegmentHeader(
                space: space, writerID: raw.writer, fileID: raw.file, appBuild: raw.build,
                recordCount: raw.records, keyEpoch: raw.epoch),
            header.canonicalBytes == bytes
        else { throw SegmentReadError.corrupt(.unknownHeader) }
        return header
    }
}

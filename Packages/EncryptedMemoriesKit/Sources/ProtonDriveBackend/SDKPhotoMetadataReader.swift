import Foundation
import PhotosCore
import ProtonDriveSDK
import UploadCore

/// Reads the volume-qualified SDK node. A shared photo cannot use the account's own Photos share key chain.
enum SDKPhotoMetadataReader {
    struct ReadResult: Sendable {
        let metadata: PhotoMetadata
        let timelineOrder: TimelineOrderMetadata?
    }

    static func metadata(for uid: PhotoUID, client: any SDKPhotoCatalogClient) async throws -> PhotoMetadata {
        try await read(for: uid, client: client).metadata
    }

    /// Reuses the SDK's decrypted sections from the same node read as the Info panel.
    /// With `sharing`, an overlapping album membership read of the same photo shares the SDK read.
    static func read(
        for uid: PhotoUID, client: any SDKPhotoCatalogClient, sharing: SDKPresentationNodeReads? = nil,
        workMeasurements: SupportWorkMeasurements? = nil
    ) async throws -> ReadResult {
        try await WorkMeasurementOperation.run(.viewerRead, collector: workMeasurements) { measurement in
            measurement?.record(.nodesRequested)
            measurement?.record(.nodesUnique)
            let node = try await SDKNodeRead.node(
                SDKNodeUid(volumeID: uid.volumeID, nodeID: uid.nodeID), client: client, sharing: sharing,
                measurement: measurement)
            try Task.checkCancellation()
            let result: ReadResult
            switch node {
            case .photo(let photo):
                result = read(name: photo.name, mimeType: photo.mediaType, revision: photo.activeRevision)
            case .file(let file):
                result = read(name: file.name, mimeType: file.mediaType, revision: file.activeRevision)
            default:
                throw CocoaError(.fileReadUnknown)
            }
            measurement?.record(.factsCreated)
            return result
        }
    }

    private static func read(
        name: Result<String, ProtonDriveSDKDriveError>, mimeType: String, revision: FileRevision
    ) -> ReadResult {
        let order = revision.claimedAdditionalMetadata.map { additional in
            TimelineOrderMetadataDecoder().decode(
                camera: additional.first { $0.name == "Camera" }?.utf8JsonValue,
                source: additional.first { $0.name == "iOS.photos" }?.utf8JsonValue)
        }
        return ReadResult(metadata: metadata(name: name, mimeType: mimeType, revision: revision), timelineOrder: order)
    }

    /// What a standalone copy of a series member keeps. The node must be a photo: only a photo node carries
    /// the capture time that places the copy in the timeline.
    static func seriesMemberSource(
        for uid: PhotoUID, client: any SDKPhotoCatalogClient
    ) async throws -> SeriesMemberSource {
        try await relatedFileSource(for: uid, client: client).metadata
    }

    /// Accepts photo nodes only: their capture time supplies the existing series-member projection.
    /// File nodes and other kinds throw CocoaError(.fileReadUnknown), which the transfer maps to copyFailed.
    /// A trustworthy claimed size is this photo's activeRevision.claimedSize, checked against streamed bytes.
    static func relatedFileSource(
        for uid: PhotoUID, client: any SDKPhotoCatalogClient
    ) async throws -> ExactDuplicateRelatedFileSource {
        let node = try await SDKCancellableOperation.run { token in
            try await client.getNode(
                nodeUid: SDKNodeUid(volumeID: uid.volumeID, nodeID: uid.nodeID), cancellationToken: token)
        } cancel: { token in
            try? await client.cancelGetNode(cancellationToken: token)
        }
        try Task.checkCancellation()
        guard case .photo(let photo) = node else { throw CocoaError(.fileReadUnknown) }
        return ExactDuplicateRelatedFileSource(
            metadata: seriesMemberSource(
                name: try photo.name.get(), mimeType: photo.mediaType,
                captureTime: photo.captureTime, revision: photo.activeRevision),
            claimedSize: photo.activeRevision.claimedSize)
    }

    /// `iOS.photos` identifies the source asset of the series compound. The copy is a new photo without a
    /// source asset, so that section stays behind. The `EncryptedMemories.` sections describe the earlier photo,
    /// for example the uploads that it replaced, so they stay behind as well. Every other section travels unchanged.
    static func seriesMemberSource(
        name: String, mimeType: String, captureTime: TimeInterval, revision: FileRevision
    ) -> SeriesMemberSource {
        let captureDate = Date(timeIntervalSince1970: captureTime)
        return SeriesMemberSource(
            filename: name,
            mediaType: mimeType.isEmpty ? "application/octet-stream" : mimeType,
            captureTime: captureDate,
            modificationDate: revision.claimedModificationTime.flatMap(SDKModificationTime.date(from:)) ?? captureDate,
            additionalMetadata: (revision.claimedAdditionalMetadata ?? [])
                .filter { $0.name != "iOS.photos" && !$0.name.hasPrefix("EncryptedMemories.") }
                .map { PhotoUploadAdditionalMetadata(name: $0.name, utf8JsonValue: $0.utf8JsonValue) }
        )
    }

    /// The metadata that the Info panel shows, with the capture time of the photo node, as the Duplicates screen
    /// compares copies.
    static func fingerprint(
        captureTime: TimeInterval, name: Result<String, ProtonDriveSDKDriveError>, mimeType: String,
        revision: FileRevision
    ) -> ExactDuplicateFingerprint {
        ExactDuplicateFingerprint(
            captureTime: captureTime.isFinite ? Date(timeIntervalSince1970: captureTime) : nil,
            metadata: metadata(name: name, mimeType: mimeType, revision: revision))
    }

    static func metadata(
        name: Result<String, ProtonDriveSDKDriveError>, mimeType: String, revision: FileRevision
    ) -> PhotoMetadata {
        // Optional sections are independent. One absent or unsupported section must not discard other details.
        let media = section(Media.self, named: "Media", of: revision)
        let camera = section(Camera.self, named: "Camera", of: revision)
        let location = section(Location.self, named: "Location", of: revision)
        let modificationTime = revision.claimedModificationTime.flatMap(SDKModificationTime.date(from:))
        return PhotoMetadata(
            filename: try? name.get(),
            mimeType: mimeType.isEmpty ? nil : mimeType,
            fileSize: revision.claimedSize.flatMap { $0 >= 0 ? Int(exactly: $0) : nil },
            pixelWidth: media?.width,
            pixelHeight: media?.height,
            device: camera?.device,
            durationSeconds: media?.duration,
            modificationTime: modificationTime,
            latitude: location?.latitude,
            longitude: location?.longitude
        )
    }

    /// The details of a photo node are unknown, not absent: the SDK reports an error on the node, or a metadata
    /// section of `revision` that the fingerprint compares exists but does not decode. A node error names no field;
    /// a failed decryption of the extended attributes, which hold every section, is one of them, so any node error
    /// counts.
    static func hasUnreadableDetails(_ revision: FileRevision, nodeErrors: [ProtonDriveSDKDriveError]) -> Bool {
        !nodeErrors.isEmpty
            || isUnreadable(Media.self, named: "Media", of: revision)
            || isUnreadable(Camera.self, named: "Camera", of: revision)
            || isUnreadable(Location.self, named: "Location", of: revision)
    }

    /// Every field of every metadata section of `revision`, as "section.field=value" with the value as canonical
    /// JSON. A section that is no JSON object counts as one entry with its whole value, and a section that is no JSON
    /// at all with its bytes. Two copies carry the same stored detail only when both have the entry.
    static func storedDetails(_ revision: FileRevision) -> Set<String> {
        var details: Set<String> = []
        for section in revision.claimedAdditionalMetadata ?? [] {
            let data = section.utf8JsonValue
            guard let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
                details.insert("\(section.name)=bytes:\(data.base64EncodedString())")
                continue
            }
            guard let fields = value as? [String: Any] else {
                details.insert("\(section.name)=\(canonicalJSON(value))")
                continue
            }
            for (field, fieldValue) in fields {
                details.insert("\(section.name).\(field)=\(canonicalJSON(fieldValue))")
            }
        }
        return details
    }

    private static func canonicalJSON(_ value: Any) -> String {
        let data = try? JSONSerialization.data(withJSONObject: [value], options: [.sortedKeys, .fragmentsAllowed])
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? String(describing: value)
    }

    private static func section<T: Decodable>(_ type: T.Type, named name: String, of revision: FileRevision) -> T? {
        guard let data = sectionData(named: name, of: revision) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private static func isUnreadable<T: Decodable>(
        _ type: T.Type, named name: String, of revision: FileRevision
    ) -> Bool {
        sectionData(named: name, of: revision) != nil && section(type, named: name, of: revision) == nil
    }

    private static func sectionData(named name: String, of revision: FileRevision) -> Data? {
        (revision.claimedAdditionalMetadata ?? []).first(where: { $0.name == name })?.utf8JsonValue
    }

    // The SDK exposes decrypted sections of Proton's extended attributes, not full EXIF.
    private struct Media: Decodable {
        let width: Int?
        let height: Int?
        let duration: Double?
        enum CodingKeys: String, CodingKey {
            case width = "Width"
            case height = "Height"
            case duration = "Duration"
        }
    }
    private struct Camera: Decodable {
        let device: String?
        enum CodingKeys: String, CodingKey { case device = "Device" }
    }
    private struct Location: Decodable {
        let latitude: Double?
        let longitude: Double?
        enum CodingKeys: String, CodingKey {
            case latitude = "Latitude"
            case longitude = "Longitude"
        }
    }
}

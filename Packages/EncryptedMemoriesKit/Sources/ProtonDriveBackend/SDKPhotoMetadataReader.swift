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
            guard let result = read(node) else { throw CocoaError(.fileReadUnknown) }
            measurement?.record(.factsCreated)
            return result
        }
    }

    /// One slot per requested photo in order. A running single read ends this prefix so it can be joined next.
    static func readPage(
        for uids: [PhotoUID], client: any SDKPhotoCatalogClient, sharing: SDKPresentationNodeReads,
        workMeasurements: SupportWorkMeasurements? = nil
    ) async throws -> (reads: [ReadResult?], isCurrent: @Sendable () async -> Bool) {
        let ids = uids.map { SDKNodeUid(volumeID: $0.volumeID, nodeID: $0.nodeID) }
        let (running, generation) = await sharing.runningIndices(in: ids.map { .init($0, client: client) })
        let count = running.first ?? ids.count
        let isCurrent: @Sendable () async -> Bool = { await sharing.generation == generation }
        guard count > 1 else { return ([], isCurrent) }
        return try await WorkMeasurementOperation.run(.viewerRead, collector: workMeasurements) { measurement in
            measurement?.record(.nodesRequested, count: count)
            measurement?.record(.nodesUnique, count: count)
            let page = try await SDKNodeRead.read(
                Array(ids.prefix(count)), client: client, limit: 1, measurement: measurement)
            try Task.checkCancellation()
            var results: [PhotoUID: ReadResult] = [:]
            for (id, node) in page.nodes {
                let uid = PhotoUID(volumeID: id.volumeID, nodeID: id.nodeID)
                results[uid] = read(node, for: uid)
            }
            // A partial page can prove a coordinate, never the absence of one.
            // An explicit not-found reply fills its slot but cannot supply metadata for that photo.
            let complete = page.failure == nil && page.nodes.count == count
            let accepted = uids.prefix(count).map { uid -> ReadResult? in
                guard let read = results[uid],
                    read.metadata.hasLocation || (complete && !read.metadata.hasUnreadableLocation)
                else { return nil }
                return read
            }
            measurement?.record(.factsCreated, count: accepted.compactMap { $0 }.count)
            return (accepted, isCurrent)
        }
    }

    static func pageValues(
        for uids: [PhotoUID], reads: [ReadResult?], current: Bool, sessionClosed: Bool,
        record: (ReadResult, PhotoUID) -> PhotoMetadata
    ) throws -> ArraySlice<PhotoMetadata?> {
        try Task.checkCancellation()
        guard !sessionClosed else { throw CancellationError() }
        // Leaving any shared album invalidates the page. Recheck access per photo before recording anything.
        guard current else { return [] }
        return ArraySlice(zip(uids, reads).map { uid, read in read.map { record($0, uid) } })
    }

    private static func read(_ node: DriveNode?, for uid: PhotoUID? = nil) -> ReadResult? {
        switch node {
        case .photo(let photo):
            return read(
                name: photo.name, mimeType: photo.mediaType, revision: photo.activeRevision, errors: photo.errors,
                for: uid)
        case .file(let file):
            return read(
                name: file.name, mimeType: file.mediaType, revision: file.activeRevision, errors: file.errors, for: uid)
        default:
            return nil
        }
    }

    private static func read(
        name: Result<String, ProtonDriveSDKDriveError>, mimeType: String, revision: FileRevision,
        errors: [ProtonDriveSDKDriveError], for uid: PhotoUID?
    ) -> ReadResult? {
        if let uid, revision.uid.volumeID != uid.volumeID || revision.uid.nodeID != uid.nodeID { return nil }
        let order = revision.claimedAdditionalMetadata.map { additional in
            TimelineOrderMetadataDecoder().decode(
                camera: additional.first { $0.name == "Camera" }?.utf8JsonValue,
                source: additional.first { $0.name == "iOS.photos" }?.utf8JsonValue)
        }
        var details = metadata(name: name, mimeType: mimeType, revision: revision)
        details.hasUnreadableLocation = isUnreadable(
            "Location", of: revision, nodeErrors: errors, decoded: details.hasLocation)
        return ReadResult(metadata: details, timelineOrder: order)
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

    /// The source with every section that travels with a copy, see `SeriesMemberSource.leavesBehind(_:)`.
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
                .filter { !SeriesMemberSource.leavesBehind($0.name) }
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
        func unreadable<T: Decodable>(_ type: T.Type, _ name: String) -> Bool {
            isUnreadable(
                name, of: revision, nodeErrors: nodeErrors, decoded: section(type, named: name, of: revision) != nil)
        }
        return unreadable(Media.self, "Media") || unreadable(Camera.self, "Camera")
            || unreadable(Location.self, "Location")
    }

    /// Every field of every metadata section of `revision`, with its value as canonical JSON. A section that is no
    /// JSON object counts as one entry with its whole value. A section that is no JSON, or that repeats a field name
    /// at any depth, counts by its exact bytes, because a parsed object keeps only one of the repeated values. Each
    /// part keeps its exact bytes, see `StoredDetail`.
    static func storedDetails(_ revision: FileRevision) -> Set<StoredDetail> {
        var details: Set<StoredDetail> = []
        for section in revision.claimedAdditionalMetadata ?? [] {
            let data = section.utf8JsonValue
            guard let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
                objectKeyCount(in: data) == objectKeyCount(of: value)
            else {
                details.insert(StoredDetail(section: section.name, field: nil, value: data))
                continue
            }
            // NSDictionary keeps keys apart by their code units; a Swift dictionary would join canonically equal keys.
            guard let fields = value as? NSDictionary else {
                details.insert(StoredDetail(section: section.name, field: nil, value: canonicalJSON(value)))
                continue
            }
            for (field, fieldValue) in fields {
                guard let field = field as? String else { continue }
                details.insert(StoredDetail(section: section.name, field: field, value: canonicalJSON(fieldValue)))
            }
        }
        return details
    }

    private static func canonicalJSON(_ value: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: [value], options: [.sortedKeys, .fragmentsAllowed]))
            ?? Data(String(describing: value).utf8)
    }

    /// The names of object fields in the JSON `data`, at every depth: each string that a colon follows.
    private static func objectKeyCount(in data: Data) -> Int {
        var count = 0
        var inString = false
        var escaped = false
        var stringJustEnded = false
        for byte in data {
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                    stringJustEnded = true
                }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""):
                inString = true
                stringJustEnded = false
            case UInt8(ascii: ":"):
                if stringJustEnded { count += 1 }
                stringJustEnded = false
            case UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\n"), UInt8(ascii: "\r"):
                break
            default:
                stringJustEnded = false
            }
        }
        return count
    }

    /// The fields of the objects in a parsed JSON value, at every depth.
    private static func objectKeyCount(of value: Any) -> Int {
        if let object = value as? NSDictionary {
            return object.count + object.allValues.reduce(0) { $0 + objectKeyCount(of: $1) }
        }
        if let array = value as? NSArray { return array.reduce(0) { $0 + objectKeyCount(of: $1) } }
        return 0
    }

    private static func section<T: Decodable>(_ type: T.Type, named name: String, of revision: FileRevision) -> T? {
        guard let data = sectionData(named: name, of: revision) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private static func isUnreadable(
        _ name: String, of revision: FileRevision, nodeErrors: [ProtonDriveSDKDriveError],
        decoded: @autoclosure () -> Bool
    ) -> Bool {
        !nodeErrors.isEmpty || (sectionData(named: name, of: revision) != nil && !decoded())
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

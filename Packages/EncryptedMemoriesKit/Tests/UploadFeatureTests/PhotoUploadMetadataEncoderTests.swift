import CoreLocation
import Foundation
import PhotosCore
import ProtonDriveSDK
import XCTest

@testable import PhotoLibraryBackupAdapter
@testable import ProtonDriveBackend
@testable import UploadCore

final class PhotoUploadMetadataEncoderTests: XCTestCase {
    func testEncodesProtonPhotoXAttrSections() throws {
        let metadata = try PhotoUploadMetadataEncoder.metadata(
            location: .init(latitude: 48.2082, longitude: 16.3738),
            camera: .init(captureTime: "2026-07-05T10:00:00.000Z", device: "iPhone", orientation: 1),
            media: .init(width: 4032, height: 3024, duration: nil),
            iOSPhotos: .init(iCloudID: "cloud-id", modificationTime: "2026-07-05T10:01:00.000Z")
        )

        XCTAssertEqual(metadata.map(\.name), ["Location", "Camera", "Media", "iOS.photos"])
        XCTAssertEqual(try json(metadata[0])["Latitude"] as? Double, 48.2082)
        XCTAssertEqual(try json(metadata[0])["Longitude"] as? Double, 16.3738)
        XCTAssertEqual(try json(metadata[1])["CaptureTime"] as? String, "2026-07-05T10:00:00.000Z")
        XCTAssertEqual(try json(metadata[1])["Device"] as? String, "iPhone")
        XCTAssertEqual(try json(metadata[1])["Orientation"] as? Int, 1)
        XCTAssertEqual(try json(metadata[2])["Width"] as? Int, 4032)
        XCTAssertEqual(try json(metadata[2])["Height"] as? Int, 3024)
        XCTAssertNil(try json(metadata[2])["Duration"])
        XCTAssertEqual(try json(metadata[3])["ICloudID"] as? String, "cloud-id")
        XCTAssertEqual(try json(metadata[3])["ModificationTime"] as? String, "2026-07-05T10:01:00.000Z")
    }

    func testLocationRoundTripPreservesCoordinateOrder() throws {
        for (latitude, longitude) in [(12.25, -45.5), (-62.5, 131.25)] {
            let source = CLLocation(latitude: latitude, longitude: longitude)
            let location = try XCTUnwrap(PhotoLibraryUploadMetadataBuilder.location(from: source))
            let sections = try PhotoUploadMetadataEncoder.metadata(
                location: location, camera: .init(captureTime: nil),
                media: .init(width: nil, height: nil, duration: nil), iOSPhotos: nil)
            let revision = FileRevision(
                uid: SDKRevisionUid(volumeID: "test", nodeID: "photo", revisionID: "revision"),
                state: .active, creationTime: 1, storageSize: 1, claimedSize: 1,
                claimedDigests: FileContentDigests(sha1: nil, sha1Verified: false),
                claimedModificationTime: nil, thumbnails: [],
                claimedAdditionalMetadata: sections.map {
                    AdditionalMetadata(name: $0.name, utf8JsonValue: $0.utf8JsonValue)
                }, contentAuthor: nil)
            let decoded = SDKPhotoMetadataReader.metadata(
                name: .success("photo.jpg"), mimeType: "image/jpeg", revision: revision)
            XCTAssertEqual(decoded.latitude, latitude)
            XCTAssertEqual(decoded.longitude, longitude)
            XCTAssertFalse(SDKPhotoMetadataReader.hasUnreadableDetails(revision, nodeErrors: []))
            XCTAssertTrue(
                SDKPhotoMetadataReader.hasUnreadableDetails(
                    revision, nodeErrors: [ProtonDriveSDKDriveError(message: "extended attributes")]),
                "a node error names no field, so the details are unknown")
        }
        // A place section that does not decode is unknown, not absent: the photo can have a place.
        let unreadable = FileRevision(
            uid: SDKRevisionUid(volumeID: "test", nodeID: "photo", revisionID: "revision"),
            state: .active, creationTime: 1, storageSize: 1, claimedSize: 1,
            claimedDigests: FileContentDigests(sha1: nil, sha1Verified: false),
            claimedModificationTime: nil, thumbnails: [],
            claimedAdditionalMetadata: [
                AdditionalMetadata(name: "Location", utf8JsonValue: Data(#"{"Latitude":"north"}"#.utf8))
            ],
            contentAuthor: nil)
        XCTAssertNil(
            SDKPhotoMetadataReader.metadata(name: .success("photo.jpg"), mimeType: "image/jpeg", revision: unreadable)
                .latitude)
        XCTAssertTrue(SDKPhotoMetadataReader.hasUnreadableDetails(unreadable, nodeErrors: []))
        // Every stored field counts, also the ones that the fingerprint does not compare.
        let revision = { (sections: [(String, String)]) in
            FileRevision(
                uid: SDKRevisionUid(volumeID: "test", nodeID: "photo", revisionID: "revision"),
                state: .active, creationTime: 1, storageSize: 1, claimedSize: 1,
                claimedDigests: FileContentDigests(sha1: nil, sha1Verified: false),
                claimedModificationTime: nil, thumbnails: [],
                claimedAdditionalMetadata: sections.map {
                    AdditionalMetadata(name: $0.0, utf8JsonValue: Data($0.1.utf8))
                },
                contentAuthor: nil)
        }
        let stored = { (sections: [(String, String)]) in SDKPhotoMetadataReader.storedDetails(revision(sections)) }
        XCTAssertEqual(
            stored([("Camera", #"{"Orientation":6,"Device":"Phone"}"#), ("Note", #""plain""#), ("Raw", "not json")]),
            [
                StoredDetail(section: "Camera", field: "Orientation", value: Data("[6]".utf8)),
                StoredDetail(section: "Camera", field: "Device", value: Data(#"["Phone"]"#.utf8)),
                StoredDetail(section: "Note", field: nil, value: Data(#"["plain"]"#.utf8)),
                StoredDetail(section: "Raw", field: nil, value: Data("not json".utf8)),
            ])
        XCTAssertEqual(
            stored([("Place", #"{"Area":{"b":1,"a":2}}"#)]), stored([("Place", #"{"Area":{"a":2,"b":1}}"#)]),
            "nested values compare without their key order")
        XCTAssertEqual(
            stored([("Camera", #"{"Orientation":1,"Orientation":6}"#)]),
            [StoredDetail(section: "Camera", field: nil, value: Data(#"{"Orientation":1,"Orientation":6}"#.utf8))],
            "a repeated field name counts by the bytes of its section")
        XCTAssertNotEqual(
            stored([("Note", #"{"Title":"Caf\u00e9"}"#)]), stored([("Note", #"{"Title":"Cafe\u0301"}"#)]),
            "a precomposed and a decomposed letter are different bytes")
        XCTAssertNotEqual(
            stored([("A.B", #"{"C":1}"#)]), stored([("A", #"{"B.C":1}"#)]), "a dot in a section name joins nothing")
        XCTAssertEqual(
            stored([("Note", #"{"Caf\u00e9":1,"Cafe\u0301":2}"#)]).count, 2,
            "two field names that differ only in their bytes stay two fields")
        for nested in [#"{"Area":{"a":1,"a":2}}"#, #"{"Items":[{"a":1,"a":2}]}"#] {
            XCTAssertEqual(
                stored([("Place", nested)]), [StoredDetail(section: "Place", field: nil, value: Data(nested.utf8))],
                "a repeated field name in a nested object or an array counts by the bytes of its section")
        }
        XCTAssertEqual(
            stored([("Place", #"{"Items":[{"a":1},{"b":2}]}"#)]),
            [StoredDetail(section: "Place", field: "Items", value: Data(#"[[{"a":1},{"b":2}]]"#.utf8))],
            "objects in an array without a repeated name still count by their fields")
    }

    func testEqualCoordinatesEmitOnlyADiagnosticAndKeepBothValues() throws {
        let diagnostics = PhotoDiagnostics()
        for value in [12.25, -45.5, 0] {
            let sections = try PhotoUploadMetadataEncoder.metadata(
                location: .init(latitude: value, longitude: value), camera: .init(captureTime: nil),
                media: .init(width: nil, height: nil, duration: nil), iOSPhotos: nil, diagnostics: diagnostics)
            XCTAssertEqual(try json(sections[0])["Latitude"] as? Double, value)
            XCTAssertEqual(try json(sections[0])["Longitude"] as? Double, value)
        }
        XCTAssertEqual(diagnostics.counter("backup.metadata.equalCoordinates"), 3)
        XCTAssertEqual(diagnostics.supportSnapshot().counters, ["backup.metadata.equalCoordinates": 3])
        for location in [PhotoUploadMetadataEncoder.Location(latitude: 12.25, longitude: 45.5), nil] {
            _ = try PhotoUploadMetadataEncoder.metadata(
                location: location, camera: .init(captureTime: nil),
                media: .init(width: nil, height: nil, duration: nil),
                iOSPhotos: nil, diagnostics: diagnostics)
        }
        XCTAssertEqual(diagnostics.counter("backup.metadata.equalCoordinates"), 3)
    }

    func testApplyingIdentityPreservesAdditionalMetadata() {
        let metadata = PhotoUploadAdditionalMetadata(name: "Media", utf8JsonValue: Data(#"{"Width":1}"#.utf8))
        let request = PhotoUploadRequest(
            queueItemID: UUID(),
            cancellationToken: UUID(),
            fileURL: URL(fileURLWithPath: "/tmp/photo.heic"),
            name: "photo.heic",
            mediaType: "image/heic",
            fileSize: 10,
            captureTime: Date(timeIntervalSince1970: 1),
            modificationDate: Date(timeIntervalSince1970: 2),
            tags: [],
            additionalMetadata: [metadata]
        )

        let identity = UploadIdentity(
            correctedName: "photo-corrected.heic",
            nameHash: "name",
            sha1Hex: "0123456789012345678901234567890123456789",
            sha1Digest: Data(repeating: 1, count: 20),
            contentHash: "content"
        )

        let applied = request.applying(identity: identity)
        XCTAssertEqual(applied.name, "photo-corrected.heic")
        XCTAssertEqual(applied.additionalMetadata, [metadata])
        XCTAssertTrue(applied.allowsExpensiveNetwork, "uploads keep every network by default")

        var wiFiOnly = request
        wiFiOnly.allowsExpensiveNetwork = false
        XCTAssertFalse(wiFiOnly.applying(identity: identity).allowsExpensiveNetwork)
        XCTAssertFalse(wiFiOnly.replacingExistingDraft(true).allowsExpensiveNetwork)
    }

    private func json(_ metadata: PhotoUploadAdditionalMetadata) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: metadata.utf8JsonValue) as? [String: Any])
    }
}

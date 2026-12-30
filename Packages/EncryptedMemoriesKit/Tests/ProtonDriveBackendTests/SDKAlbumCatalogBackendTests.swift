import AlbumCore
import CoreImage
import Foundation
import MediaLocationCore
import PhotosCore
import Testing
import UploadCore

@testable import ProtonDriveBackend
@testable import ProtonDriveSDK

@Suite("SDK album catalog")
struct SDKAlbumCatalogBackendTests {
    @Test func diagnosticNodeFactsCountActualReadsWithoutRetainingInputs() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let photo = photoNode(
            id: "private-photo-id", albumIDs: [],
            additionalMetadata: [
                AdditionalMetadata(
                    name: "Camera", utf8JsonValue: Data(#"{"Device":"private-camera-name"}"#.utf8))
            ])
        await client.configureNodes([photo.uid.sdkCompatibleIdentifier: DriveNode(photoNode: photo)])
        let uid = PhotoUID(volumeID: "volume", nodeID: "private-photo-id")
        let measurements = SupportWorkMeasurements()
        let facts = try await SDKAlbumCatalogBackend(client: client, workMeasurements: measurements)
            .nodeFacts(of: [uid, uid])
        #expect(facts[uid]?.fingerprint.device == "private-camera-name")
        #expect(await client.getNodeCalls == 1)
        let snapshot = measurements.workMeasurementSupportSnapshot()
        let state = snapshot.passes[SupportMeasurementKind.nodeFactsBatch.rawValue]
        #expect(state.counters == [0, 0, 2, 1, 1, 1, 1])
        #expect(state.samples.last?.outcome == 0)
        let exported = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
        #expect(!exported.contains("private-photo-id"))
        #expect(!exported.contains("private-camera-name"))
        #expect(!exported.contains(".jpg"))
    }

    @Test func diagnosticNodeFactsCountsNoFactsForABatchThatThrows() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let photos = (0..<16).map { photoNode(id: "fact-photo-\($0)", albumIDs: []) }
        let nodes = Dictionary(
            uniqueKeysWithValues: photos.map { ($0.uid.sdkCompatibleIdentifier, DriveNode(photoNode: $0)) })
        await client.configureNodes(nodes)
        let requested =
            photos.map {
                PhotoUID(volumeID: $0.uid.volumeID, nodeID: $0.uid.nodeID)
            } + [PhotoUID(volumeID: "volume", nodeID: "fact-photo-missing")]
        let measurements = SupportWorkMeasurements()
        await #expect(throws: (any Error).self) {
            _ = try await SDKAlbumCatalogBackend(client: client, workMeasurements: measurements)
                .nodeFacts(of: requested)
        }
        let state = measurements.workMeasurementSupportSnapshot().passes[
            SupportMeasurementKind.nodeFactsBatch.rawValue]
        #expect(state.started == 1 && state.completed == 1 && state.inProgress == 0)
        #expect(state.counters[SupportMeasurementCounter.nodesRequested.rawValue] == 17)
        #expect(state.counters[SupportMeasurementCounter.nodesUnique.rawValue] == 17)
        #expect(state.counters[SupportMeasurementCounter.factsCreated.rawValue] == 0)
        #expect(state.samples.last?.outcome == 2)
    }

    @Test func diagnosticViewerReadsDistinguishNilFromProducedMetadata() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let photo = photoNode(id: "private-photo", albumIDs: [])
        await client.configureNodes([photo.uid.sdkCompatibleIdentifier: DriveNode(photoNode: photo)])
        let measurements = SupportWorkMeasurements()
        let uid = PhotoUID(volumeID: "volume", nodeID: "private-photo")
        for _ in 0..<2 {
            _ = try await SDKPhotoMetadataReader.read(for: uid, client: client, workMeasurements: measurements)
        }
        await #expect(throws: (any Error).self) {
            _ = try await SDKPhotoMetadataReader.read(
                for: PhotoUID(volumeID: "volume", nodeID: "private-missing"),
                client: client, workMeasurements: measurements)
        }
        let state = measurements.workMeasurementSupportSnapshot().passes[SupportMeasurementKind.viewerRead.rawValue]
        #expect(await client.getNodeCalls == 3)
        #expect(state.completed == 3)
        #expect(state.counters == [0, 0, 3, 3, 3, 3, 2])
        #expect(state.samples.last?.counters == [0, 0, 1, 1, 1, 1, 0])
        #expect(state.samples.last?.outcome == 2)
    }

    @Test func diagnosticNodeFactsKeepTheExistingConcurrencyLimit() async throws {
        let client = FakeSDKPhotoCatalogClient(nodeDelay: .milliseconds(1))
        let photos = (0..<(SDKNodeRead.batchSize * 8)).map { photoNode(id: "photo-\($0)", albumIDs: []) }
        await client.configureNodes(
            Dictionary(
                uniqueKeysWithValues: photos.map {
                    ($0.uid.sdkCompatibleIdentifier, DriveNode(photoNode: $0))
                }))
        let measurements = SupportWorkMeasurements()
        let uids = photos.map { PhotoUID(volumeID: $0.uid.volumeID, nodeID: $0.uid.nodeID) }
        let facts = try await SDKAlbumCatalogBackend(client: client, workMeasurements: measurements).nodeFacts(of: uids)
        #expect(facts.count == 400)
        #expect(await client.maximumConcurrentEnumerateCalls <= 4)
        let state = measurements.workMeasurementSupportSnapshot().passes[SupportMeasurementKind.nodeFactsBatch.rawValue]
        // Eight batches of fifty nodes: eight calls, not four hundred.
        #expect(state.counters == [0, 0, 400, 400, 8, 8, 400])
    }

    @Test func detailReadUsesOneRequestForDisplayAndOrderMetadata() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let photo = photoNode(
            id: "detail", albumIDs: [],
            additionalMetadata: [
                AdditionalMetadata(
                    name: "Camera",
                    utf8JsonValue: Data(#"{"CaptureTime":"2023-11-14T22:13:20.125Z","Device":"Test camera"}"#.utf8)),
                AdditionalMetadata(name: "iOS.photos", utf8JsonValue: Data(#"{"ICloudID":"source-photo"}"#.utf8)),
            ])
        await client.configureNodes([photo.uid.sdkCompatibleIdentifier: DriveNode(photoNode: photo)])
        let read = try await SDKPhotoMetadataReader.read(
            for: PhotoUID(volumeID: "volume", nodeID: "detail"), client: client)
        #expect(read.metadata.device == "Test camera")
        #expect(read.timelineOrder?.exactCaptureTime == Date(timeIntervalSince1970: 1_700_000_000.125))
        #expect(read.timelineOrder?.stableIdentity == "source-photo")
        #expect(await client.getNodeCalls == 1)
    }

    @Test func photoMetadataUsesForeignVolumeAndKeepsMissingAttributesOptional() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let photo = photoNode(id: "same-node", albumIDs: [], volumeID: "foreign-volume")
        await client.configureNodes([photo.uid.sdkCompatibleIdentifier: DriveNode(photoNode: photo)])

        let metadata = try await SDKPhotoMetadataReader.metadata(
            for: PhotoUID(volumeID: "foreign-volume", nodeID: "same-node"), client: client)

        #expect(metadata.filename == "same-node.jpg")
        #expect(metadata.mimeType == "image/jpeg")
        #expect(metadata.fileSize == 1)
        #expect(metadata.pixelWidth == nil)
        #expect(metadata.device == nil)
        #expect(metadata.latitude == nil)
        #expect(await client.getNodeCalls == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func unreadableLocationsStayEligibleForAnotherCrawl() async {
        let client = FakeSDKPhotoCatalogClient()
        let photos = [
            photoNode(id: "absent", albumIDs: []),
            photoNode(
                id: "located", albumIDs: [],
                additionalMetadata: [
                    AdditionalMetadata(name: "Location", utf8JsonValue: Data(#"{"Latitude":48,"Longitude":16}"#.utf8))
                ], errors: [ProtonDriveSDKDriveError(message: "unreadable name")]),
            photoNode(id: "unreadable", albumIDs: [], errors: [ProtonDriveSDKDriveError(message: "unreadable")]),
            photoNode(
                id: "broken", albumIDs: [],
                additionalMetadata: [
                    AdditionalMetadata(name: "Location", utf8JsonValue: Data("invalid".utf8))
                ]),
            photoNode(
                id: "partial", albumIDs: [],
                additionalMetadata: [
                    AdditionalMetadata(name: "Location", utf8JsonValue: Data(#"{"Latitude":48}"#.utf8))
                ]),
        ]
        await client.configureNodes(
            Dictionary(uniqueKeysWithValues: photos.map { ($0.uid.sdkCompatibleIdentifier, .photo($0)) }))
        let uids = photos.map { PhotoUID(volumeID: $0.uid.volumeID, nodeID: $0.uid.nodeID) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PhotoLocationStore(directory: directory)
        store.configure(accountUID: "account", key: .init(size: .bits256))
        let crawl = LocationCrawl(sleep: { _ in })
        let probe = LocationCrawl.metadataProbe(client)
        let unavailable = PhotoUID(volumeID: "volume", nodeID: "unavailable")
        func scan(_ candidates: [PhotoUID]) async -> PhotoLocationIndex {
            let index = PhotoLocationIndex()
            await crawl.start(
                uids: candidates, captureDates: [:],
                location: { uid in
                    if uid == unavailable { return .failed(category: "http-503") }
                    return await probe.single(uid)
                }, index: index, store: store)
            for await phase in Observations({ index.scanProgress.phase }) where phase == .completed || phase == .failed
            {
                break
            }
            return index
        }

        let unreadable = Array(uids.dropFirst(2))
        let permanent = await scan(unreadable)
        #expect(permanent.scanProgress.phase == .completed)
        #expect(!MapEmptyState(isOnline: true, progress: permanent.scanProgress).offersRetry)
        #expect(permanent.scanProgress.failed == unreadable.count)
        #expect(permanent.indexedUIDs().isEmpty)
        let mixed = await scan(unreadable + [unavailable])
        #expect(mixed.scanProgress.phase == .failed)
        #expect(MapEmptyState(isOnline: true, progress: mixed.scanProgress).offersRetry)
        #expect(mixed.indexedUIDs().isEmpty)

        let index = await scan(uids)
        #expect(index.scanProgress.failed == 3)
        #expect(index.scanProgress.noLocation == 1)
        #expect(index.indexedUIDs() == [uids[0], uids[1]])
        let snapshot = store.loadSnapshot()
        #expect(snapshot.noLocationUIDs == [uids[0]])
        #expect(
            snapshot.coordinates == [PhotoCoordinate(uid: uids[1], latitude: 48, longitude: 16, date: .distantPast)])
    }

    @Test func photoMetadataPreservesIndependentSDKSectionsAndOriginalSize() {
        let revision = FileRevision(
            uid: SDKRevisionUid(volumeID: "foreign", nodeID: "photo", revisionID: "revision"),
            state: .active, creationTime: 1, storageSize: 9999, claimedSize: 1234,
            claimedDigests: FileContentDigests(sha1: nil, sha1Verified: false),
            claimedModificationTime: "1970-01-01T00:02:03.0000000+00:00", thumbnails: [],
            claimedAdditionalMetadata: [
                AdditionalMetadata(
                    name: "Media", utf8JsonValue: Data(#"{"Width":4032,"Height":3024,"Duration":2.5}"#.utf8)),
                AdditionalMetadata(name: "Camera", utf8JsonValue: Data(#"{"Device":"iPhone"}"#.utf8)),
                AdditionalMetadata(name: "Location", utf8JsonValue: Data(#"{"Latitude":48.2,"Longitude":16.3}"#.utf8)),
            ], contentAuthor: nil)
        let metadata = SDKPhotoMetadataReader.metadata(
            name: .success("photo.heic"), mimeType: "image/heic", revision: revision)

        #expect(metadata.fileSize == 1234, "encrypted storage size is not the original photo size")
        #expect(metadata.pixelWidth == 4032)
        #expect(metadata.pixelHeight == 3024)
        #expect(metadata.durationSeconds == 2.5)
        #expect(metadata.device == "iPhone")
        #expect(metadata.latitude == 48.2)
        #expect(metadata.longitude == 16.3)
        #expect(metadata.modificationTime == Date(timeIntervalSince1970: 123))
    }

    @Test func duplicateNodeFactsCarryTheMetadataThatTheInfoPanelShows() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let described = photoNode(
            id: "described", albumIDs: [], captureTime: 1_700_000_000,
            additionalMetadata: [
                AdditionalMetadata(name: "Media", utf8JsonValue: Data(#"{"Width":4000,"Height":3000}"#.utf8)),
                AdditionalMetadata(name: "Camera", utf8JsonValue: Data(#"{"Device":"Test Camera"}"#.utf8)),
                AdditionalMetadata(
                    name: "Location", utf8JsonValue: Data(#"{"Latitude":10.5,"Longitude":-20.25}"#.utf8)),
            ])
        let bare = photoNode(id: "bare", albumIDs: [], captureTime: 1_700_000_000)
        await client.configureNodes([
            described.uid.sdkCompatibleIdentifier: DriveNode(photoNode: described),
            bare.uid.sdkCompatibleIdentifier: DriveNode(photoNode: bare),
        ])
        let describedUID = PhotoUID(volumeID: "volume", nodeID: "described")
        let bareUID = PhotoUID(volumeID: "volume", nodeID: "bare")

        let facts = try await SDKAlbumCatalogBackend(client: client).nodeFacts(of: [describedUID, bareUID])

        let captureTime = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(
            facts[describedUID]?.fingerprint
                == ExactDuplicateFingerprint(
                    captureTime: captureTime, latitude: 10.5, longitude: -20.25, device: "Test Camera",
                    pixelWidth: 4000, pixelHeight: 3000, mimeType: "image/jpeg"))
        #expect(
            facts[bareUID]?.fingerprint == ExactDuplicateFingerprint(captureTime: captureTime, mimeType: "image/jpeg"),
            "an upload without metadata has only its capture time and type")
        #expect(facts[describedUID]?.fingerprint != facts[bareUID]?.fingerprint)
    }

    @Test func malformedOptionalSDKSectionDoesNotDiscardAvailableMetadata() {
        let revision = FileRevision(
            uid: SDKRevisionUid(volumeID: "foreign", nodeID: "photo", revisionID: "revision"),
            state: .active, creationTime: 1, storageSize: 9999, claimedSize: nil,
            claimedDigests: FileContentDigests(sha1: nil, sha1Verified: false),
            claimedModificationTime: nil, thumbnails: [],
            claimedAdditionalMetadata: [
                AdditionalMetadata(name: "Media", utf8JsonValue: Data("unsupported".utf8)),
                AdditionalMetadata(name: "Camera", utf8JsonValue: Data(#"{"Device":"Camera"}"#.utf8)),
            ], contentAuthor: nil)
        let metadata = SDKPhotoMetadataReader.metadata(
            name: .failure(ProtonDriveSDKDriveError(message: "name unavailable")), mimeType: "", revision: revision)

        #expect(metadata.filename == nil)
        #expect(metadata.mimeType == nil)
        #expect(metadata.fileSize == nil)
        #expect(metadata.pixelWidth == nil)
        #expect(metadata.device == "Camera")
    }

    @Test func plainFileNodesWithTheSameMetadataNeverMatch() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let files = ["file-1", "file-2"].map { fileNode(id: $0) }
        await client.configureNodes(
            Dictionary(uniqueKeysWithValues: files.map { ($0.uid.sdkCompatibleIdentifier, DriveNode.file($0)) }))
        let uids = files.map { PhotoUID(volumeID: $0.uid.volumeID, nodeID: $0.uid.nodeID) }
        let backend = SDKAlbumCatalogBackend(client: client)

        let facts = try await backend.nodeFacts(of: uids)
        let again = try await backend.nodeFacts(of: uids)

        #expect(facts[uids[0]]?.fingerprint != facts[uids[1]]?.fingerprint, "a file has no capture time to compare")
        #expect(facts[uids[0]]?.fingerprint == again[uids[0]]?.fingerprint, "a file still matches itself")
    }

    @Test func seriesMemberCopyLeavesTheSourceAssetAndAppSectionsBehind() {
        let revision = FileRevision(
            uid: SDKRevisionUid(volumeID: "own", nodeID: "member", revisionID: "revision"),
            state: .active, creationTime: 1, storageSize: 10, claimedSize: 10,
            claimedDigests: FileContentDigests(sha1: nil, sha1Verified: false),
            claimedModificationTime: "1970-01-01T00:02:03.0000000+00:00", thumbnails: [],
            claimedAdditionalMetadata: [
                AdditionalMetadata(name: "Camera", utf8JsonValue: Data(#"{"Device":"iPhone"}"#.utf8)),
                AdditionalMetadata(name: "iOS.photos", utf8JsonValue: Data(#"{"ICloudID":"cloud"}"#.utf8)),
                AdditionalMetadata(
                    name: "EncryptedMemories.lineage",
                    utf8JsonValue: Data(#"{"V":1,"Reason":"edit","Replaces":["earlier"]}"#.utf8)),
            ], contentAuthor: nil)

        let source = SDKPhotoMetadataReader.seriesMemberSource(
            name: "IMG_2.HEIC", mimeType: "image/heic", captureTime: 100, revision: revision)

        #expect(source.additionalMetadata.map(\.name) == ["Camera"], "the copy replaces no earlier upload")
    }

    @Test(arguments: [nil, -1, 1234] as [Int64?])
    func relatedFileSourceUsesThePhotoRevisionClaimedSizeFromOneRead(size: Int64?) async throws {
        let client = FakeSDKPhotoCatalogClient()
        let photo = photoNode(
            id: "related", albumIDs: [],
            additionalMetadata: [
                AdditionalMetadata(name: "Camera", utf8JsonValue: Data("camera".utf8)),
                AdditionalMetadata(name: "iOS.photos", utf8JsonValue: Data("source-asset".utf8)),
                AdditionalMetadata(name: "EncryptedMemories.lineage", utf8JsonValue: Data("earlier-node".utf8)),
            ], claimedSize: size)
        await client.configureNodes([photo.uid.sdkCompatibleIdentifier: .photo(photo)])
        let source = try await SDKPhotoMetadataReader.relatedFileSource(
            for: PhotoUID(volumeID: photo.uid.volumeID, nodeID: photo.uid.nodeID), client: client)
        #expect(source.claimedSize == size)
        #expect(source.metadata.filename == "related.jpg")
        #expect(
            source.metadata.additionalMetadata == [
                PhotoUploadAdditionalMetadata(name: "Camera", utf8JsonValue: Data("camera".utf8))
            ])
        #expect(await client.getNodeCalls == 1)
    }

    @Test func relatedFileSourceRejectsAFileNodeInsteadOfGuessingACaptureTime() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let file = fileNode(id: "related-file")
        await client.configureNodes([file.uid.sdkCompatibleIdentifier: .file(file)])
        await #expect(throws: CocoaError(.fileReadUnknown)) {
            try await SDKPhotoMetadataReader.relatedFileSource(
                for: PhotoUID(volumeID: file.uid.volumeID, nodeID: file.uid.nodeID), client: client)
        }
        #expect(await client.getNodeCalls == 1)
    }

    // The SDK answers a UID without a node with nil. Every read that needs the node fails: absence proves nothing.

    @Test func relatedFileSourceFailsForAMissingNode() async throws {
        let client = FakeSDKPhotoCatalogClient()
        await #expect(throws: CocoaError(.fileReadUnknown)) {
            try await SDKPhotoMetadataReader.relatedFileSource(
                for: PhotoUID(volumeID: "volume", nodeID: "missing"), client: client)
        }
        #expect(await client.getNodeCalls == 1)
    }

    @Test func nodeFactsFailForAMissingNode() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let present = photoNode(id: "present", albumIDs: [])
        await client.configureNodes([present.uid.sdkCompatibleIdentifier: DriveNode(photoNode: present)])
        let error = await #expect(throws: SDKAlbumCatalogError.self) {
            try await SDKAlbumCatalogBackend(client: client).nodeFacts(
                of: [PhotoUID(volumeID: "volume", nodeID: "present"), PhotoUID(volumeID: "volume", nodeID: "missing")])
        }
        guard case .missingNode(let node)? = error else {
            Issue.record("expected a missing node, got \(String(describing: error))")
            return
        }
        #expect(node == AlbumNodeIdentifier(volumeID: "volume", nodeID: "missing"))
    }

    @Test func albumMembershipsFailForAMissingNode() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let error = await #expect(throws: SDKAlbumCatalogError.self) {
            try await SDKAlbumCatalogBackend(client: client)
                .albumMemberships(for: [PhotoUID(volumeID: "volume", nodeID: "missing")])
        }
        guard case .missingNode(let node)? = error else {
            Issue.record("expected a missing node, got \(String(describing: error))")
            return
        }
        #expect(node == AlbumNodeIdentifier(volumeID: "volume", nodeID: "missing"))
    }

    @Test func ownedCatalogFailsForAMissingAlbumNode() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let present = albumNode(id: "present", name: .success("Present"), photoCount: 1, coverID: nil)
        let missing = SDKNodeUid(volumeID: "volume", nodeID: "missing")
        await client.configureOwned(
            [present.uid, missing], nodes: [present.uid.sdkCompatibleIdentifier: .init(albumNode: present)])
        let error = await #expect(throws: SDKAlbumCatalogError.self) {
            try await SDKAlbumCatalogBackend(client: client).listAlbums()
        }
        guard case .missingNode(let node)? = error else {
            Issue.record("expected a missing node, got \(String(describing: error))")
            return
        }
        #expect(node == AlbumNodeIdentifier(volumeID: "volume", nodeID: "missing"))
    }

    @Test func ownedCatalogMapsSDKMetadataSortsAndKeepsDegradedNodesVisible() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let z = albumNode(id: "z", name: .success("Zoo"), photoCount: 7, coverID: "cover-z")
        let a = albumNode(
            id: "a",
            name: .failure(ProtonDriveSDKDriveError(message: "name verification failed")),
            photoCount: 2,
            coverID: nil,
            errors: [ProtonDriveSDKDriveError(message: "node warning")]
        )
        await client.configureOwned(
            [z.uid, a.uid],
            nodes: [
                z.uid.sdkCompatibleIdentifier: .init(albumNode: z),
                a.uid.sdkCompatibleIdentifier: .init(albumNode: a),
            ])

        let albums = try await SDKAlbumCatalogBackend(client: client).listAlbums()

        #expect(albums.map(\.id) == ["a", "z"])
        #expect(albums[0].title == L10n.string("upload.album_label"))
        #expect(albums[0].isMetadataDegraded)
        #expect(albums[1].photoCount == 7)
        #expect(albums[1].coverPhotoID == "cover-z")
        #expect(albums[1].coverPhotoUID == PhotoUID(volumeID: "volume", nodeID: "cover-z"))
        #expect(albums[1].volumeID == "volume")
    }

    @Test func ownedCatalogHydratesNodesWithBoundedConcurrency() async throws {
        let client = FakeSDKPhotoCatalogClient(nodeDelay: .milliseconds(30))
        let albums = (0..<(SDKNodeRead.batchSize * 8)).map {
            albumNode(id: "album-\($0)", name: .success("Album \($0)"), photoCount: Int64($0))
        }
        await client.configureOwned(
            albums.map(\.uid),
            nodes: Dictionary(
                uniqueKeysWithValues: albums.map {
                    ($0.uid.sdkCompatibleIdentifier, DriveNode(albumNode: $0))
                })
        )

        _ = try await SDKAlbumCatalogBackend(
            client: client,
            maximumConcurrentNodeLoads: 2
        ).listAlbums()

        #expect(await client.maximumConcurrentEnumerateCalls == 2)
    }

    @Test func sharedCatalogFiltersPhotosAndMapsOwnerAndSharingState() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let shared = albumNode(
            id: "shared",
            name: .success("Family"),
            photoCount: 11,
            coverID: "cover",
            owner: "owner@example.test",
            isShared: true,
            isSharedByURL: true
        )
        let photo = photoNode(id: "photo", albumIDs: [])
        await client.configureShared(
            [photo.uid, shared.uid],
            nodes: [
                photo.uid.sdkCompatibleIdentifier: .init(photoNode: photo),
                shared.uid.sdkCompatibleIdentifier: .init(albumNode: shared),
            ])

        let albums = try await SDKAlbumCatalogBackend(client: client).listSharedWithMeAlbums()

        #expect(albums.count == 1)
        #expect(albums[0].title == "Family")
        #expect(albums[0].owner == "owner@example.test")
        #expect(albums[0].photoCount == 11)
        #expect(albums[0].coverPhotoUID == PhotoUID(volumeID: "volume", nodeID: "cover"))
        #expect(albums[0].isSharedByURL)
    }

    @Test func sharedCatalogMapsEffectiveRoleFromDirectRoleAndKeepsInvitationSeparate() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let inherited = albumNode(id: "a-inherited", name: .success("A"), photoCount: 1, directRole: .inherited)
        let viewer = albumNode(
            id: "b-viewer", name: .success("B"), photoCount: 1, directRole: .viewer,
            membership: Membership(
                role: .viewer, inviteTime: 1_700_000_000,
                sharedBy: Author(emailAddress: "inviter@example.test", signatureVerificationError: nil)))
        // The effective role can be higher than the direct invitation (access also inherited).
        let editor = albumNode(
            id: "c-editor", name: .success("C"), photoCount: 1, directRole: .editor,
            membership: Membership(
                role: .viewer, inviteTime: 0,
                sharedBy: Author(emailAddress: nil, signatureVerificationError: "bad signature")))
        let admin = albumNode(
            id: "d-admin", name: .success("D"), photoCount: 1, directRole: .admin,
            membership: Membership(
                role: .admin, inviteTime: 1_700_000_000,
                sharedBy: Author(emailAddress: "claimed@example.test", signatureVerificationError: "forged")))
        await client.configureShared(
            [inherited.uid, viewer.uid, editor.uid, admin.uid],
            nodes: Dictionary(
                uniqueKeysWithValues: [inherited, viewer, editor, admin].map {
                    ($0.uid.sdkCompatibleIdentifier, .init(albumNode: $0))
                }))

        let albums = try await SDKAlbumCatalogBackend(client: client).listSharedWithMeAlbums()

        #expect(albums.map(\.role) == [.inherited, .viewer, .editor, .admin])
        #expect(albums[0].invitation == nil)
        #expect(
            albums[1].invitation
                == SharedAlbumInvitation(
                    role: .viewer, sharedBy: "inviter@example.test", isSharedByVerified: true,
                    inviteTime: Date(timeIntervalSince1970: 1_700_000_000)))
        #expect(albums[1].invitation?.isDegraded == false)
        #expect(albums[2].invitation?.role == .viewer)
        #expect(albums[2].invitation?.sharedBy == nil)
        #expect(albums[2].invitation?.inviteTime == nil)
        #expect(albums[2].invitation?.isDegraded == true)
        #expect(albums[3].invitation?.sharedBy == "claimed@example.test")
        #expect(albums[3].invitation?.isSharedByVerified == false)
    }

    @Test func memberRoleMappingCoversEverySDKRole() {
        #expect(SDKAlbumCatalogBackend.role(.inherited) == .inherited)
        #expect(SDKAlbumCatalogBackend.role(.viewer) == .viewer)
        #expect(SDKAlbumCatalogBackend.role(.editor) == .editor)
        #expect(SDKAlbumCatalogBackend.role(.admin) == .admin)
        let future = Membership(
            role: .editor, inviteTime: 4_000_000_000,
            sharedBy: Author(emailAddress: "a@example.test", signatureVerificationError: nil))
        #expect(
            SDKAlbumCatalogBackend.invitation(future, now: Date(timeIntervalSince1970: 1_800_000_000)).inviteTime
                == nil)
    }

    @Test func sharedCatalogAndSourceDiscoveryJoinOneHydrationSweep() async throws {
        let client = FakeSDKPhotoCatalogClient(nodeDelay: .milliseconds(30))
        let shared = albumNode(
            id: "shared",
            name: .success("Shared"),
            photoCount: 1,
            isShared: true
        )
        await client.configureShared(
            [shared.uid],
            nodes: [shared.uid.sdkCompatibleIdentifier: .init(albumNode: shared)]
        )
        let backend = SDKAlbumCatalogBackend(client: client)

        async let summaries = backend.listSharedWithMeAlbums()
        async let locators = backend.librarySourceLocators()
        let (resolvedSummaries, resolvedLocators) = try await (summaries, locators)

        #expect(resolvedSummaries.map(\.node) == resolvedLocators)
        #expect(await client.sharedEnumerationCalls == 1)
        #expect(await client.getNodeCalls == 1)
    }

    @Test func leavingSharedAlbumInvalidatesTheSharedSnapshot() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let shared = albumNode(
            id: "shared",
            name: .success("Shared"),
            photoCount: 1,
            isShared: true
        )
        await client.configureShared(
            [shared.uid],
            nodes: [shared.uid.sdkCompatibleIdentifier: .init(albumNode: shared)]
        )
        let backend = SDKAlbumCatalogBackend(client: client)

        _ = try await backend.listSharedWithMeAlbums()
        try await backend.leaveSharedAlbum(
            AlbumNodeIdentifier(volumeID: shared.uid.volumeID, nodeID: shared.uid.nodeID)
        )
        _ = try await backend.librarySourceLocators()

        #expect(await client.sharedEnumerationCalls == 2)
        #expect(await client.getNodeCalls == 2)
        #expect(await client.leftSharedNodeIdentifiers == [shared.uid.sdkCompatibleIdentifier])
    }

    @Test func cancellingOneSharedSnapshotWaiterDoesNotCancelTheOther() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let cache = SDKSharedAlbumSnapshotCache()
        let probe = SharedSnapshotLoaderProbe()
        let shared = albumNode(
            id: "shared",
            name: .success("Shared"),
            photoCount: 1,
            isShared: true
        )
        let first = Task {
            try await cache.value(client: client) { try await probe.load() }
        }
        while await probe.loadCalls == 0 { await Task.yield() }
        let second = Task {
            try await cache.value(client: client) { try await probe.load() }
        }
        try await Task.sleep(for: .milliseconds(10))
        #expect(await probe.loadCalls == 1)

        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }
        await probe.finish(with: [shared])

        #expect(
            try await second.value.map { $0.uid.sdkCompatibleIdentifier }
                == [shared.uid.sdkCompatibleIdentifier]
        )
        #expect(await probe.loadCalls == 1)
        await cache.invalidateAll()
    }

    @Test func invalidationRejectsEveryOldSnapshotWaiterAndFencesLateCompletion() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let cache = SDKSharedAlbumSnapshotCache()
        let probe = SharedSnapshotLoaderProbe()
        let stale = albumNode(
            id: "stale",
            name: .success("Stale"),
            photoCount: 1,
            isShared: true
        )
        let current = albumNode(
            id: "current",
            name: .success("Current"),
            photoCount: 1,
            isShared: true
        )
        let first = Task {
            try await cache.value(client: client) { try await probe.load() }
        }
        while await probe.loadCalls == 0 { await Task.yield() }
        let second = Task {
            try await cache.value(client: client) { try await probe.load() }
        }
        try await Task.sleep(for: .milliseconds(10))
        #expect(await probe.loadCalls == 1)

        await cache.invalidate(client: client)
        await #expect(throws: CancellationError.self) { try await first.value }
        await #expect(throws: CancellationError.self) { try await second.value }

        let resolved = try await cache.value(client: client) { [current] }
        #expect(
            resolved.map { $0.uid.sdkCompatibleIdentifier }
                == [current.uid.sdkCompatibleIdentifier]
        )
        await probe.finish(with: [stale])
        let cached = try await cache.value(client: client) { [stale] }
        #expect(
            cached.map { $0.uid.sdkCompatibleIdentifier }
                == [current.uid.sdkCompatibleIdentifier]
        )
        await cache.invalidateAll()
    }

    @Test func canceledWaiterCannotObserveAConcurrentSuccessfulCompletion() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let cache = SDKSharedAlbumSnapshotCache()
        let probe = SharedSnapshotLoaderProbe()
        let shared = albumNode(
            id: "shared",
            name: .success("Shared"),
            photoCount: 1,
            isShared: true
        )
        let waiter = Task {
            try await cache.value(client: client) { try await probe.load() }
        }
        while await probe.loadCalls == 0 { await Task.yield() }

        waiter.cancel()
        await probe.finish(with: [shared])

        await #expect(throws: CancellationError.self) { try await waiter.value }
        await cache.invalidateAll()
    }

    @Test func unresolvedSharedNodeRejectsTheWholeSnapshot() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let unresolved = SDKNodeUid(volumeID: "volume", nodeID: "unresolved")
        await client.configureShared([unresolved], nodes: [:])

        await #expect(throws: SDKAlbumCatalogError.self) {
            try await SDKAlbumCatalogBackend(client: client).librarySourceLocators()
        }
        #expect(await client.sharedEnumerationCalls == 1)
        #expect(await client.getNodeCalls == 1)
    }

    @Test func membershipLookupReturnsLosslessAlbumUIDs() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let photo = photoNode(
            id: "photo",
            albumIDs: [
                SDKNodeUid(volumeID: "volume", nodeID: "one"),
                SDKNodeUid(volumeID: "shared-volume", nodeID: "two"),
            ])
        await client.configureNodes([
            photo.uid.sdkCompatibleIdentifier: .init(photoNode: photo)
        ])

        let uid = PhotoUID(volumeID: "volume", nodeID: "photo")
        let memberships = try await SDKAlbumCatalogBackend(client: client)
            .albumMemberships(for: [uid])

        #expect(
            memberships[uid] == [
                AlbumNodeIdentifier(volumeID: "volume", nodeID: "one"),
                AlbumNodeIdentifier(volumeID: "shared-volume", nodeID: "two"),
            ])
    }

    @Test func sourceInventoryUsesVolumeQualifiedAlbumItemsAndExplicitPartialMetadata() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let shared = albumNode(
            id: "source-album",
            name: .success("Source"),
            photoCount: 1,
            isShared: true
        )
        let photo = AlbumItem(
            nodeUid: SDKNodeUid(volumeID: "shared-volume", nodeID: "photo"),
            captureTime: 42,
            activeRevisionUid: SDKRevisionUid(volumeID: "shared-volume", nodeID: "photo", revisionID: "revision")
        )
        await client.configureShared(
            [shared.uid],
            nodes: [shared.uid.sdkCompatibleIdentifier: .init(albumNode: shared)]
        )
        await client.configureAlbumContents([shared.uid.sdkCompatibleIdentifier: [photo]])
        let backend = SDKAlbumCatalogBackend(client: client)

        let locators = try await backend.librarySourceLocators()
        let items = try await backend.librarySourceItems(for: locators[0])

        #expect(locators == [AlbumNodeIdentifier(volumeID: "volume", nodeID: "source-album")])
        #expect(items.count == 1)
        #expect(items[0].uid == PhotoUID(volumeID: "shared-volume", nodeID: "photo"))
        #expect(items[0].item.captureTime == Date(timeIntervalSince1970: 42))
        #expect(items[0].item.mediaType.isEmpty)
        #expect(items[0].knownFields == [.captureTime])
    }

    @Test func invalidSourceCaptureTimeRejectsTheWholeInventory() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let album = AlbumNodeIdentifier(volumeID: "volume", nodeID: "source-album")
        await client.configureAlbumContents([
            "volume~source-album": [
                AlbumItem(
                    nodeUid: SDKNodeUid(volumeID: "volume", nodeID: "photo"),
                    captureTime: .nan,
                    activeRevisionUid: SDKRevisionUid(volumeID: "volume", nodeID: "photo", revisionID: "revision")
                )
            ]
        ])

        await #expect(throws: SDKAlbumCatalogError.self) {
            try await SDKAlbumCatalogBackend(client: client).librarySourceItems(for: album)
        }
    }

    @Test func cancellingSourceInventoryCancelsItsSDKEnumerationAndPublishesNoPartialResult() async throws {
        let client = FakeSDKPhotoCatalogClient(waitForAlbumContentCancellation: true)
        let backend = SDKAlbumCatalogBackend(client: client)
        let task = Task {
            try await backend.librarySourceItems(
                for: AlbumNodeIdentifier(volumeID: "volume", nodeID: "source-album")
            )
        }

        while await client.albumContentEnumerationToken == nil {
            await Task.yield()
        }
        task.cancel()

        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        #expect(await client.albumContentEnumerationToken == client.cancelledAlbumContentEnumerationToken)
    }

    @Test func cancellingCatalogUsesEnumerationTokenAndPublishesNoPartialResult() async throws {
        let client = FakeSDKPhotoCatalogClient(waitForAlbumCancellation: true)
        let task = Task {
            try await SDKAlbumCatalogBackend(client: client).listAlbums()
        }

        while await client.albumEnumerationToken == nil {
            await Task.yield()
        }
        task.cancel()

        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        #expect(await client.albumEnumerationToken == client.cancelledAlbumEnumerationToken)
    }
}

/// #538: the Info panel and the album memberships of one photo share one SDK node read while both miss.
@Suite("Shared viewer node reads", .timeLimit(.minutes(1)))
struct SDKPresentationNodeReadTests {
    private static let album = SDKNodeUid(volumeID: "volume", nodeID: "album")

    private static func uid(_ node: PhotoNode) -> PhotoUID {
        PhotoUID(volumeID: node.uid.volumeID, nodeID: node.uid.nodeID)
    }

    private static func heldClient(
        _ nodes: [DriveNode], holdCancelled: Bool = false
    ) async -> FakeSDKPhotoCatalogClient {
        let client = FakeSDKPhotoCatalogClient(holdGetNode: true, holdCancelledGetNodes: holdCancelled)
        await client.configureNodes(
            Dictionary(uniqueKeysWithValues: nodes.map { (Self.identifier($0), $0) }))
        return client
    }

    private static func identifier(_ node: DriveNode) -> String {
        switch node {
        case .photo(let photo): photo.uid.sdkCompatibleIdentifier
        case .file(let file): file.uid.sdkCompatibleIdentifier
        case .album(let album): album.uid.sdkCompatibleIdentifier
        case .folder(let folder): folder.uid.sdkCompatibleIdentifier
        }
    }

    private static func waitUntil(_ condition: @Sendable () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while await !condition() {
            guard ContinuousClock.now < deadline else { throw BoundedWaitTimeout() }
            await Task.yield()
        }
    }

    /// The value of `task`, or a failure after `limit`: a broken share must end the test, not hang it. The race
    /// resumes once and leaves a task that never ends behind instead of waiting for it.
    private static func bounded<T: Sendable>(
        _ task: Task<T, any Error>, _ limit: Duration = .seconds(10)
    ) async throws -> T {
        let race = BoundedRace<T>()
        return try await withCheckedThrowingContinuation { continuation in
            race.install(continuation)
            Task { race.finish(await task.result) }
            Task {
                try? await Task.sleep(for: limit)
                if race.finish(.failure(BoundedWaitTimeout())) { task.cancel() }
            }
        }
    }

    private struct BoundedWaitTimeout: Error {}

    /// True once every caller joined the shared read, or, without sharing, started its own read.
    private static func joinedOrStarted(
        _ reads: SDKPresentationNodeReads, _ client: FakeSDKPhotoCatalogClient, _ callers: Int
    ) async -> Bool {
        let waiting = await reads.waitingCallers
        let started = await client.getNodeCalls
        return waiting == callers || started == callers
    }

    @Test func aSelectionNeedsOneCompletePageAndAWritingCallerReadsAgain() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let photos = (0..<20).map { photoNode(id: "p\($0)", albumIDs: $0.isMultiple(of: 2) ? [Self.album] : []) }
        let uids = photos.map(Self.uid)
        let nodes = photos.map { DriveNode(photoNode: $0) }
        await client.configureNodes(Dictionary(uniqueKeysWithValues: nodes.map { (Self.identifier($0), $0) }))
        await client.deliverEnumerationReversed()
        let backend = SDKAlbumCatalogBackend(client: client, presentationNodeReads: SDKPresentationNodeReads())
        let displayed = try await backend.albumMemberships(for: uids)
        for (index, uid) in uids.enumerated() {
            #expect(displayed[uid]?.count == (index.isMultiple(of: 2) ? 1 : 0))
        }
        #expect(await client.enumerateNodesCalls == 1)
        #expect(await client.getNodeCalls == 0)

        let changed = DriveNode(photoNode: photoNode(id: "p0", albumIDs: []))
        await client.configureNodes([Self.identifier(changed): changed, Self.identifier(nodes[1]): nodes[1]])
        let pair = Array(uids.prefix(2))
        #expect(try await backend.currentAlbumMemberships(for: pair)[uids[0]]?.isEmpty == true)
        await client.omitAnswer(for: photos[1].uid)
        await #expect(throws: SDKAlbumCatalogError.self) { try await backend.albumMemberships(for: pair) }
    }

    @Test func aViewerReadAndAMembershipReadOfOnePhotoShareOneNodeRead() async throws {
        let photo = photoNode(id: "photo", albumIDs: [Self.album])
        let others = [photoNode(id: "b", albumIDs: []), photoNode(id: "c", albumIDs: [])]
        let client = await Self.heldClient(([photo] + others).map { .photo($0) })
        let reads = SDKPresentationNodeReads()
        let backend = SDKAlbumCatalogBackend(client: client, presentationNodeReads: reads)
        let uid = Self.uid(photo)

        let metadata = Task { try await SDKPhotoMetadataReader.read(for: uid, client: client, sharing: reads) }
        let memberships = Task { try await backend.albumMemberships(for: [uid]) }
        try await Self.waitUntil { await Self.joinedOrStarted(reads, client, 2) }
        let selection = Task { try await backend.albumMemberships(for: [uid] + others.map(Self.uid)) }
        try await Self.waitUntil { await Self.joinedOrStarted(reads, client, 3) }
        await client.releaseHeldGetNodes()

        #expect(try await Self.bounded(selection)[uid]?.count == 1)
        #expect(await client.enumerateNodesCalls == 1)
        #expect(try await Self.bounded(metadata).metadata.filename == "photo.jpg")
        #expect(
            try await Self.bounded(memberships)[uid] == [AlbumNodeIdentifier(volumeID: "volume", nodeID: "album")])
        #expect(await client.getNodeCalls == 1)
    }

    #if DEBUG
        @Test(.timeLimit(.minutes(1)))
        @MainActor func aRunningLocationReadSurvivesTheNextPageFailure() async throws {
            let photos = [
                locatedPhoto("one"), photoNode(id: "two", albumIDs: []), photoNode(id: "three", albumIDs: []),
            ]
            let client = await Self.heldClient(photos.map { .photo($0) })
            let reads = client.reads
            let backend = SDKAlbumCatalogBackend(client: client, presentationNodeReads: reads)
            for photo in photos.dropFirst() {
                await client.failNode(
                    photo.uid.sdkCompatibleIdentifier, with: ProtonFailureTestFixture.api(httpCode: 503, wrapped: true))
            }
            let first = Self.uid(photos[0])
            let album = Task { try await backend.albumMemberships(for: [first]) }
            await reads.waitUntilCallersWait(1)
            let scan = Task { await scanLocations(photos, client: client) }
            await reads.waitUntilCallersWait(2)
            await client.releaseHeldGetNodes()
            _ = try await album.value
            let index = await scan.value
            #expect(index.indexedUIDs() == [first])
            #expect(index.scanProgress.scanned == 3)
            #expect(index.scanProgress.failed == 2)
            #expect(index.scanProgress.phase == .completed)
            #expect(await client.getNodeCalls == 3)
            #expect(await client.enumeratedBatches == [photos.dropFirst().map { $0.uid.sdkCompatibleIdentifier }])
        }
    #endif

    @Test func eachCallerKeepsItsOwnMappingOfASharedFileOrMissingNode() async throws {
        let file = fileNode(id: "file")
        let client = await Self.heldClient([DriveNode(fileNode: file)])
        let reads = SDKPresentationNodeReads()
        let backend = SDKAlbumCatalogBackend(client: client, presentationNodeReads: reads)
        let fileUID = PhotoUID(volumeID: "volume", nodeID: "file")
        let missingUID = PhotoUID(volumeID: "volume", nodeID: "missing")

        let fileMetadata = Task { try await SDKPhotoMetadataReader.read(for: fileUID, client: client, sharing: reads) }
        let fileMemberships = Task { try await backend.albumMemberships(for: [fileUID]) }
        let missingMetadata = Task {
            try await SDKPhotoMetadataReader.read(for: missingUID, client: client, sharing: reads)
        }
        let missingMemberships = Task { try await backend.albumMemberships(for: [missingUID]) }
        try await Self.waitUntil { await Self.joinedOrStarted(reads, client, 4) }
        await client.releaseHeldGetNodes()

        // The metadata accepts a file node; the memberships require a photo and fail on a missing node.
        #expect(try await Self.bounded(fileMetadata).metadata.filename == "same.jpg")
        await #expect(throws: SDKAlbumCatalogError.self) { try await Self.bounded(fileMemberships) }
        await #expect(throws: CocoaError.self) { try await Self.bounded(missingMetadata) }
        await #expect(throws: SDKAlbumCatalogError.self) { try await Self.bounded(missingMemberships) }
        #expect(await client.getNodeCalls == 2)
    }

    @Test func distinctVolumesAndDistinctClientsReadSeparately() async throws {
        let own = photoNode(id: "same-node", albumIDs: [])
        let foreign = photoNode(id: "same-node", albumIDs: [], volumeID: "foreign-volume")
        let client = await Self.heldClient([DriveNode(photoNode: own), DriveNode(photoNode: foreign)])
        let otherClient = await Self.heldClient([DriveNode(photoNode: own)])
        let reads = SDKPresentationNodeReads()

        let ownRead = Task { try await SDKPhotoMetadataReader.read(for: Self.uid(own), client: client, sharing: reads) }
        let foreignRead = Task {
            try await SDKPhotoMetadataReader.read(for: Self.uid(foreign), client: client, sharing: reads)
        }
        let otherClientRead = Task {
            try await SDKPhotoMetadataReader.read(for: Self.uid(own), client: otherClient, sharing: reads)
        }
        try await Self.waitUntil {
            let held = await client.heldGetNodeCount
            let otherHeld = await otherClient.heldGetNodeCount
            return held == 2 && otherHeld == 1
        }
        await client.releaseHeldGetNodes()
        await otherClient.releaseHeldGetNodes()

        _ = try await (Self.bounded(ownRead), Self.bounded(foreignRead), Self.bounded(otherClientRead))
        #expect(await client.getNodeCalls == 2)
        #expect(await otherClient.getNodeCalls == 1)
    }

    @Test func aCancelledCallerLeavesTheSharedReadToTheOtherCaller() async throws {
        let photo = photoNode(id: "photo", albumIDs: [Self.album])
        let client = await Self.heldClient([DriveNode(photoNode: photo)])
        let reads = SDKPresentationNodeReads()
        let backend = SDKAlbumCatalogBackend(client: client, presentationNodeReads: reads)
        let uid = Self.uid(photo)

        let metadata = Task { try await SDKPhotoMetadataReader.read(for: uid, client: client, sharing: reads) }
        let memberships = Task { try await backend.albumMemberships(for: [uid]) }
        try await Self.waitUntil { await Self.joinedOrStarted(reads, client, 2) }

        metadata.cancel()
        await #expect(throws: CancellationError.self) { try await Self.bounded(metadata) }
        try await Self.waitUntil { await reads.waitingCallers == 1 }
        #expect(await client.cancelledGetNodeTokens.isEmpty)
        await client.releaseHeldGetNodes()

        #expect(try await Self.bounded(memberships)[uid]?.count == 1)
        #expect(await client.getNodeCalls == 1)
    }

    @Test func aReadThatEveryCallerLeftIsCancelledAndNotJoinedLater() async throws {
        let photo = photoNode(id: "photo", albumIDs: [])
        // The cancelled read stays open, so a later caller could still find it.
        let client = await Self.heldClient([DriveNode(photoNode: photo)], holdCancelled: true)
        let reads = SDKPresentationNodeReads()
        let uid = Self.uid(photo)

        let first = Task { try await SDKPhotoMetadataReader.read(for: uid, client: client, sharing: reads) }
        try await Self.waitUntil { await client.heldGetNodeCount == 1 }
        first.cancel()
        await #expect(throws: CancellationError.self) { try await Self.bounded(first) }
        try await Self.waitUntil { await client.cancelledGetNodeTokens.count == 1 }

        let later = Task { try await SDKPhotoMetadataReader.read(for: uid, client: client, sharing: reads) }
        try await Self.waitUntil { await client.heldGetNodeCount == 2 }
        await client.releaseHeldGetNodes()
        #expect(try await Self.bounded(later).metadata.filename == "photo.jpg")
        #expect(await client.getNodeCalls == 2)
    }

    @Test func leavingASharedAlbumStartsANewReadForLaterCallers() async throws {
        let photo = photoNode(id: "photo", albumIDs: [])
        let client = await Self.heldClient([DriveNode(photoNode: photo)])
        let reads = SDKPresentationNodeReads()
        let backend = SDKAlbumCatalogBackend(client: client, presentationNodeReads: reads)
        let uid = Self.uid(photo)

        let before = Task { try await SDKPhotoMetadataReader.read(for: uid, client: client, sharing: reads) }
        try await Self.waitUntil { await client.heldGetNodeCount == 1 }
        try await backend.leaveSharedAlbum(AlbumNodeIdentifier(volumeID: "volume", nodeID: "shared"))
        let after = Task { try await SDKPhotoMetadataReader.read(for: uid, client: client, sharing: reads) }
        try await Self.waitUntil { await client.heldGetNodeCount == 2 }
        await client.releaseHeldGetNodes()

        _ = try await (Self.bounded(before), Self.bounded(after))
        #expect(await client.getNodeCalls == 2)
    }

    @Test func shutdownCancelsAndJoinsARunningSharedRead() async throws {
        let photo = photoNode(id: "photo", albumIDs: [])
        let client = await Self.heldClient([DriveNode(photoNode: photo)])
        let reads = SDKPresentationNodeReads()
        let uid = Self.uid(photo)

        let read = Task { try await SDKPhotoMetadataReader.read(for: uid, client: client, sharing: reads) }
        try await Self.waitUntil { await client.heldGetNodeCount == 1 }
        // The join ends only because the shutdown cancels the read.
        try await Self.bounded(Task { () async throws in await reads.invalidateAndJoin() })

        #expect(await client.cancelledGetNodeTokens.count == 1)
        #expect(await client.heldGetNodeCount == 0)
        await #expect(throws: CancellationError.self) { try await Self.bounded(read) }
    }

    @Test func aReadForAWriteNeverJoinsARunningViewerRead() async throws {
        let photo = photoNode(id: "photo", albumIDs: [Self.album])
        let client = await Self.heldClient([DriveNode(photoNode: photo)])
        let reads = SDKPresentationNodeReads()
        let backend = SDKAlbumCatalogBackend(client: client, presentationNodeReads: reads)
        let repository = AlbumsRepository(catalogBackend: backend, writeBackend: UnusedAlbumWriteBackend())
        let uid = Self.uid(photo)

        let viewer = Task { try await SDKPhotoMetadataReader.read(for: uid, client: client, sharing: reads) }
        try await Self.waitUntil { await client.heldGetNodeCount == 1 }
        let current = Task { try await repository.currentAlbumMemberships(for: [uid]) }
        try await Self.waitUntil { await client.heldGetNodeCount == 2 }
        await client.releaseHeldGetNodes()

        _ = try await Self.bounded(viewer)
        #expect(try await Self.bounded(current)[uid]?.count == 1)
        #expect(await client.getNodeCalls == 2)
    }
}

/// Resumes its continuation with the first result only.
private final class BoundedRace<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?
    private var result: Result<T, any Error>?

    func install(_ continuation: CheckedContinuation<T, any Error>) {
        let early = lock.withLock { () -> Result<T, any Error>? in
            if let result { return result }
            self.continuation = continuation
            return nil
        }
        if let early { continuation.resume(with: early) }
    }

    @discardableResult
    func finish(_ result: Result<T, any Error>) -> Bool {
        let (won, continuation) = lock.withLock { () -> (Bool, CheckedContinuation<T, any Error>?) in
            guard self.result == nil else { return (false, nil) }
            self.result = result
            defer { self.continuation = nil }
            return (true, self.continuation)
        }
        continuation?.resume(with: result)
        return won
    }
}

private struct UnusedAlbumWriteBackend: AlbumWriteBackend {
    func createAlbum(name: String) async throws -> AlbumID { throw CancellationError() }
    func deleteAlbum(albumID: AlbumID) async throws { throw CancellationError() }
    func addPhotos(_ photoUIDs: [PhotoUID], to albumID: AlbumID) async throws { throw CancellationError() }
    func removePhotos(_ photoUIDs: [PhotoUID], from albumID: AlbumID) async throws { throw CancellationError() }
    func setAlbumCover(albumID: AlbumID, photoUID: PhotoUID) async throws { throw CancellationError() }
}

private actor SharedSnapshotLoaderProbe {
    private(set) var loadCalls = 0
    private var continuation: CheckedContinuation<[AlbumNode], any Error>?

    func load() async throws -> [AlbumNode] {
        loadCalls += 1
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
        }
    }

    func finish(with nodes: [AlbumNode]) {
        continuation?.resume(returning: nodes)
        continuation = nil
    }
}

@Suite("SDK album catalog node batches")
struct SDKNodeBatchReadTests {
    private func photos(_ count: Int) -> [PhotoNode] {
        (0..<count).map { photoNode(id: "batch-\($0)", albumIDs: []) }
    }

    private func configured(_ photos: [PhotoNode], client: FakeSDKPhotoCatalogClient) async {
        await client.configureNodes(
            Dictionary(uniqueKeysWithValues: photos.map { ($0.uid.sdkCompatibleIdentifier, DriveNode(photoNode: $0)) }))
    }

    private func uids(_ photos: [PhotoNode]) -> [PhotoUID] {
        photos.map { PhotoUID(volumeID: $0.uid.volumeID, nodeID: $0.uid.nodeID) }
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func anOutageStopsPagesUntilASingleReadSucceeds() async {
        let client = FakeSDKPhotoCatalogClient()
        let all = photos(36)
        await configured(all, client: client)
        let outage = ProtonFailureTestFixture.api(httpCode: 503, wrapped: true)
        for photo in all.prefix(25) { await client.failNode(photo.uid.sdkCompatibleIdentifier, with: outage) }
        let index = await scanLocations(all, client: client)
        let ids = all.map { $0.uid.sdkCompatibleIdentifier }
        #expect(await client.enumeratedBatches == [Array(ids.prefix(10)), Array(ids.suffix(10))])
        #expect(await client.getNodeCalls == 26)
        #expect(index.scanProgress.failed == 25)
        #expect(index.indexedUIDs() == Set(uids(all).dropFirst(25)))
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func leavingASharedAlbumDiscardsBufferedLocations() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let all = [locatedPhoto("first"), locatedPhoto("pin"), photoNode(id: "absent", albumIDs: [])]
        await configured(all, client: client)
        let backend = SDKAlbumCatalogBackend(client: client, presentationNodeReads: client.reads)
        let index = await scanLocations(all, client: client) { _ in
            guard await client.leftSharedNodeIdentifiers.isEmpty else { return }
            try await backend.leaveSharedAlbum(AlbumNodeIdentifier(volumeID: "volume", nodeID: "shared"))
            await client.configureNodes([:])
        }
        #expect(await client.enumerateNodesCalls == 1)
        #expect(index.indexedUIDs() == [uids(all)[0]])
        #expect(index.scanProgress.failed == 2)

        // While a ZIP page is in flight, leave an unrelated album. The originals are still accessible.
        let originals = ["original-first", "original-second", "original-third"].map { photoNode(id: $0, albumIDs: []) }
        await configured(originals, client: client)
        await client.duringNextEnumeration {
            try await backend.leaveSharedAlbum(AlbumNodeIdentifier(volumeID: "volume", nodeID: "another"))
        }
        let items = uids(originals).map { PhotoItem(uid: $0, captureTime: .distantPast, mediaType: "image/jpeg") }
        let archive = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".zip")
        defer { try? FileManager.default.removeItem(at: archive) }
        let previous = await client.getNodeCalls
        try await OriginalExportWriter.writeArchive(items: items, to: archive, provider: client) { _ in }
        #expect(await client.leftSharedNodeIdentifiers.count == 2)
        #expect(await client.getNodeCalls == previous + items.count)
        let bytes = try Data(contentsOf: archive)
        for item in items {
            #expect(bytes.range(of: Data((item.uid.nodeID + ".jpg").utf8)) != nil)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func aLaterPageOutageKeepsPinsAndProbesTheRest() async {
        let client = FakeSDKPhotoCatalogClient()
        var all = photos(13)
        all[0] = locatedPhoto("first")
        all[12] = locatedPhoto("last")
        await configured(all, client: client)
        await client.failNode(
            all[10].uid.sdkCompatibleIdentifier, with: ProtonFailureTestFixture.api(httpCode: 503, wrapped: true))
        let index = await scanLocations(all, client: client)
        #expect(index.scanProgress.phase == .completed)
        #expect(index.scanProgress.scanned == 13)
        #expect(index.scanProgress.failed == 1)
        #expect(index.indexedUIDs() == Set(uids(all)).subtracting([uids(all)[10]]))
        #expect(Set(index.coordinates.map(\.uid)) == [uids(all)[0], uids(all)[12]])
        #expect(await client.enumeratedBatches.map(\.count) == [10, 3])
        #expect(await client.getNodeCalls == 3)
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func aMissingPhotoDoesNotHideTheOtherNine() async {
        let client = FakeSDKPhotoCatalogClient()
        let all = photos(10)
        await configured(Array(all.dropLast()), client: client)
        let index = await scanLocations(all, client: client)
        #expect(index.scanProgress.phase == .completed)
        #expect(index.scanProgress.noLocation == 9)
        #expect(index.scanProgress.failed == 1)
        #expect(index.indexedUIDs() == Set(uids(all).dropLast()))
        #expect(await client.enumerateNodesCalls == 1)
        #expect(await client.getNodeCalls == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor func anUncertainPageLeavesAbsenceToSingleReads() async {
        let client = FakeSDKPhotoCatalogClient()
        var all = photos(5)
        all[0] = locatedPhoto("pin")
        all[1] = photoNode(id: "broken", albumIDs: [], errors: [ProtonDriveSDKDriveError(message: "unreadable")])
        await configured(all, client: client)
        await client.deliverEnumerationReversed()
        await client.omitAnswer(for: all[2].uid)
        await client.addEnumerationAnswer(for: all[3].uid)
        let index = await scanLocations(all, client: client)
        #expect(index.indexedUIDs() == Set(uids(all)).subtracting([uids(all)[1]]))
        #expect(index.scanProgress.noLocation == 3)
        #expect(index.scanProgress.failed == 1)
        #expect(await client.getNodeCalls == 4)
    }

    @Test func manyNodesAreReadWithOneCallForEveryBatch() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let all = photos(120)
        await configured(all, client: client)

        let facts = try await SDKAlbumCatalogBackend(client: client).nodeFacts(of: uids(all))

        #expect(facts.count == 120)
        #expect(await client.getNodeCalls == 0)
        #expect(await client.enumeratedBatches.map(\.count).sorted() == [20, 50, 50])
    }

    @Test func theNodeCallCounterCountsEveryBatchOnce() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let all = photos(100)
        await configured(all, client: client)
        let measurements = SupportWorkMeasurements()

        _ = try await SDKAlbumCatalogBackend(client: client, workMeasurements: measurements).nodeFacts(of: uids(all))

        let state = measurements.workMeasurementSupportSnapshot().passes[SupportMeasurementKind.nodeFactsBatch.rawValue]
        // requested, unique, calls started, calls returned, facts: 100 nodes took 2 calls instead of 100.
        #expect(state.counters == [0, 0, 100, 100, 2, 2, 100])
    }

    @Test func nodesDeliveredInAnyOrderKeepTheirOwnIdentity() async throws {
        let client = FakeSDKPhotoCatalogClient()
        // Each node has its own capture time, so a node that is paired with the wrong UID shows in its fingerprint.
        let all = (0..<5).map { photoNode(id: "batch-\($0)", albumIDs: [], captureTime: 1_000 + TimeInterval($0)) }
        await configured(all, client: client)
        await client.deliverEnumerationReversed()

        let facts = try await SDKAlbumCatalogBackend(client: client).nodeFacts(of: uids(all))

        #expect(Set(facts.keys) == Set(uids(all)))
        for (index, uid) in uids(all).enumerated() {
            let expected = ExactDuplicateFingerprint(
                captureTime: Date(timeIntervalSince1970: 1_000 + TimeInterval(index)), mimeType: "image/jpeg")
            #expect(facts[uid]?.fingerprint == expected, "\(uid.nodeID) keeps the facts of its own node")
        }
    }

    @Test func aUIDThatTheCallerRepeatsIsAnsweredForEachEntryWithoutExtraReads() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let all = photos(6)
        await configured(all, client: client)
        let requested = (all + all).map { $0.uid }

        let answers = try await SDKNodeRead.nodes(requested, client: client, limit: 2)

        #expect(answers.map { $0.0.sdkCompatibleIdentifier } == requested.map(\.sdkCompatibleIdentifier))
        #expect(answers.allSatisfy { $0.1 != nil })
        #expect(await client.enumerateNodesCalls == 1)
        #expect(await client.getNodeCalls == 0)
    }

    @Test func everyNodeMustMatchTheRequestedPhoto() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let all = photos(2)
        await client.configureNodes(
            Dictionary(
                uniqueKeysWithValues: all.map {
                    ($0.uid.sdkCompatibleIdentifier, DriveNode.photo(all[0]))
                }))
        for requested in [all, [all[1]]] {
            await #expect(throws: SDKAlbumCatalogError.self) {
                try await SDKAlbumCatalogBackend(client: client).nodeFacts(of: uids(requested))
            }
        }
    }

    @Test(arguments: [false, true])
    func aNodeRefusalCannotHideAnInterruption(cancelled: Bool) async throws {
        let client = FakeSDKPhotoCatalogClient()
        let all = photos(52)
        await configured(all, client: client)
        let failure = ProtonDriveSDKError(
            protoError: cancelled
                ? ProtonFailureTestFixture.cancelled
                : .with {
                    $0.type = NSURLErrorDomain
                    $0.domain = .network
                    $0.message = "fixture"
                    $0.primaryCode = Int64(NSURLErrorNetworkConnectionLost)
                })
        await client.failNode(
            all[0].uid.sdkCompatibleIdentifier, with: ProtonFailureTestFixture.api(httpCode: 403, wrapped: false))
        await client.failNode(all[1].uid.sdkCompatibleIdentifier, with: failure)
        let ids = all.map(\.uid)
        for requested in [[ids[0], ids[1]], [ids[1], ids[0]], [ids[0]] + Array(ids.dropFirst(2)) + [ids[1]]] {
            let error = await #expect(throws: (any Error).self) {
                try await SDKNodeRead.nodes(requested, client: client, limit: 2)
            }
            if let error {
                let signal = ProtonFailureClassifier.relatedTransferSignal(error) ?? error
                if cancelled {
                    #expect(signal is CancellationError)
                } else {
                    #expect((signal as? URLError)?.code == .networkConnectionLost)
                }
            }
        }

        await client.failNode(
            all[1].uid.sdkCompatibleIdentifier, with: ProtonFailureTestFixture.api(httpCode: 429, wrapped: true))
        await #expect(throws: ProtonDriveSDKError.self) {
            try await SDKAlbumCatalogBackend(client: client).rankingFacts(of: uids(all))
        }
    }

    @Test func aSingleNodeStillUsesGetNode() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let all = photos(1)
        await configured(all, client: client)

        _ = try await SDKAlbumCatalogBackend(client: client).nodeFacts(of: uids(all))

        #expect(await client.getNodeCalls == 1)
        #expect(await client.enumerateNodesCalls == 0)
    }

    @Test func aNodeThatTheBatchReportsMissingIsMissingWithoutAnotherRead() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let all = photos(4)
        await configured(Array(all.dropLast()), client: client)

        await #expect(throws: SDKAlbumCatalogError.self) {
            _ = try await SDKAlbumCatalogBackend(client: client).nodeFacts(of: uids(all))
        }
        #expect(await client.getNodeCalls == 0)
        let page = try await SDKAlbumCatalogBackend(client: client).rankingFacts(of: uids(all))
        #expect(Set(page.members.keys) == Set(uids(Array(all.dropLast()))))
    }

    @Test(arguments: [false, true])
    func uncertainNodeBatchesFailBeforeReturningAnyFacts(repeated: Bool) async throws {
        let client = FakeSDKPhotoCatalogClient()
        let all = photos(3)
        await configured(all, client: client)
        await client.addEnumerationAnswer(for: all[repeated ? 0 : 2].uid)

        await #expect(throws: SDKAlbumCatalogError.self) {
            _ = try await SDKAlbumCatalogBackend(client: client).nodeFacts(of: uids(Array(all.prefix(2))))
        }
    }

    /// A node that the SDK could not read may still exist, so its error fails the read and is never a missing node.
    @Test func aNodeThatFailsFailsTheReadWithItsOwnError() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let all = photos(10)
        await configured(all, client: client)
        let failure = ProtonFailureTestFixture.api(httpCode: 403, wrapped: false)
        await client.failNode(all[6].uid.sdkCompatibleIdentifier, with: failure)

        let error = await #expect(throws: ProtonDriveSDKError.self) {
            _ = try await SDKAlbumCatalogBackend(client: client).nodeFacts(of: uids(all))
        }
        #expect(error?.type == failure.type)
        #expect(await client.getNodeCalls == 0)
    }

    @Test func aFailedBatchFailsTheReadWithoutSingleReads() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let all = photos(10)
        await configured(all, client: client)
        await client.failEnumeration(with: FakeSDKPhotoCatalogClient.FakeNodeFailure.enumeration)

        await #expect(throws: FakeSDKPhotoCatalogClient.FakeNodeFailure.enumeration) {
            _ = try await SDKAlbumCatalogBackend(client: client).nodeFacts(of: uids(all))
        }
        #expect(await client.enumerateNodesCalls == 1)
        #expect(await client.getNodeCalls == 0)

        let backend = SDKAlbumCatalogBackend(client: client)
        await client.failEnumeration(with: ProtonFailureTestFixture.api(httpCode: 503, wrapped: true))
        await #expect(throws: ProtonDriveSDKError.self) { try await backend.rankingFacts(of: uids(all)) }
    }

    @Test func oneUnavailablePhotoDoesNotRenameOtherOriginalsInTheArchive() async throws {
        let client = FakeSDKPhotoCatalogClient()
        // A fallback uses the first eight characters of the node ID, so every full name must be longer.
        let originals = (0..<4).map { photoNode(id: "original-item-\($0)", albumIDs: []) }
        await configured(originals, client: client)
        await client.failNode(
            originals[2].uid.sdkCompatibleIdentifier, with: ProtonFailureTestFixture.api(httpCode: 503, wrapped: true))
        let items = uids(originals).map { PhotoItem(uid: $0, captureTime: .distantPast, mediaType: "image/jpeg") }
        let archive = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".zip")
        defer { try? FileManager.default.removeItem(at: archive) }
        try await OriginalExportWriter.writeArchive(items: items, to: archive, provider: client) { _ in }
        let bytes = try Data(contentsOf: archive)
        for index in [0, 1, 3] {
            #expect(bytes.range(of: Data((items[index].uid.nodeID + ".jpg").utf8)) != nil)
        }
    }

    @Test func readsForAWriteAndTheAlbumListUseBatches() async throws {
        let client = FakeSDKPhotoCatalogClient()
        let all = photos(8)
        await configured(all, client: client)

        _ = try await SDKAlbumCatalogBackend(client: client).currentAlbumMemberships(for: uids(all))

        #expect(await client.enumerateNodesCalls == 1)
        #expect(await client.getNodeCalls == 0)
    }
}

private func locatedPhoto(_ id: String) -> PhotoNode {
    let gps = AdditionalMetadata(name: "Location", utf8JsonValue: Data(#"{"Latitude":48,"Longitude":16}"#.utf8))
    return photoNode(id: id, albumIDs: [], additionalMetadata: [gps])
}

@MainActor
private func scanLocations(
    _ photos: [PhotoNode], client: FakeSDKPhotoCatalogClient,
    sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in }
) async -> PhotoLocationIndex {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = PhotoLocationStore(directory: directory)
    store.configure(accountUID: "account", key: .init(size: .bits256))
    let session = LocationCrawlSession(
        platform: .init(headStart: .zero, requiresStoreSession: false), store: store,
        crawl: LocationCrawl(mergeEvery: 1, sleep: sleep), isEnabled: { true }, runtimeState: LibraryRuntimeState())
    let items = photos.reversed().map {
        PhotoItem(
            uid: PhotoUID(volumeID: $0.uid.volumeID, nodeID: $0.uid.nodeID), captureTime: .distantPast,
            mediaType: "image/jpeg")
    }
    session.start(
        items: items,
        .init(
            accountUID: "account", location: LocationCrawl.metadataProbe(client), visibleDemand: { false },
            isCurrent: { true }))
    for await phase in Observations({ session.index.scanProgress.phase }) where phase == .completed || phase == .failed
    {
        break
    }
    #expect(store.loadSnapshot().noLocationUIDs == session.index.snapshot().noLocationUIDs)
    return session.index
}

private actor FakeSDKPhotoCatalogClient: SDKPhotoCatalogClient, PhotoMetadataPageProvider, OriginalFileProvider {
    func writeOriginal(
        for uid: PhotoUID, to destination: URL, onProgress: @escaping @Sendable (Double) -> Void
    ) throws {
        let image = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4))
        try CIContext().writeJPEGRepresentation(of: image, to: destination, colorSpace: CGColorSpaceCreateDeviceRGB())
    }

    let reads = SDKPresentationNodeReads()
    func metadataPage(for uids: [PhotoUID]) async throws -> PhotoMetadataPage {
        let (results, isCurrent) = try await SDKPhotoMetadataReader.readPage(for: uids, client: self, sharing: reads)
        let values = try SDKPhotoMetadataReader.pageValues(
            for: uids, reads: results, current: await isCurrent(), sessionClosed: false
        ) { read, _ in read.metadata }
        return (values, isCurrent)
    }

    func metadata(for uid: PhotoUID) async throws -> PhotoMetadata {
        try await SDKPhotoMetadataReader.read(for: uid, client: self, sharing: reads).metadata
    }

    private var ownedUIDs: [SDKNodeUid] = []
    private var sharedUIDs: [SDKNodeUid] = []
    private var nodes: [String: DriveNode] = [:]
    private let nodeDelay: Duration
    private let waitForAlbumCancellation: Bool
    private let deferAlbumCancellationCompletion: Bool
    private let waitForAlbumContentCancellation: Bool
    private var albumContinuation: CheckedContinuation<Void, any Error>?
    private var albumContentContinuation: CheckedContinuation<Void, any Error>?
    private var albumItemsByUID: [String: [AlbumItem]] = [:]
    private(set) var albumEnumerationToken: UUID?
    private(set) var cancelledAlbumEnumerationToken: UUID?
    private(set) var albumContentEnumerationToken: UUID?
    private(set) var cancelledAlbumContentEnumerationToken: UUID?
    private(set) var getNodeCalls = 0
    private(set) var sharedEnumerationCalls = 0
    private(set) var leftSharedNodeIdentifiers: [String] = []
    private var holdGetNode: Bool
    /// A cancelled held read stays open until the release, as a native call that has not seen its cancellation yet.
    private let holdCancelledGetNodes: Bool
    private var heldGetNodes: [UUID: CheckedContinuation<Void, any Error>] = [:]
    private(set) var cancelledGetNodeTokens: [UUID] = []
    private(set) var enumerateNodesCalls = 0
    private(set) var enumeratedBatches: [[String]] = []
    private(set) var maximumConcurrentEnumerateCalls = 0
    private(set) var cancelledEnumerateTokens: [UUID] = []
    private var concurrentEnumerateCalls = 0
    private var holdEnumerate = false
    private var heldEnumerations: [UUID: CheckedContinuation<Void, any Error>] = [:]
    /// The enumeration answers these nodes with their error.
    private var nodeFailures: [String: ProtonDriveSDKError] = [:]
    private var enumerationDeliversReversed = false
    private var enumerationFailure: (any Error)?
    private var extraEnumerationAnswers: [SDKNodeUid] = []

    enum FakeNodeFailure: Error { case enumeration }

    init(
        nodeDelay: Duration = .zero,
        holdGetNode: Bool = false,
        holdCancelledGetNodes: Bool = false,
        waitForAlbumCancellation: Bool = false,
        deferAlbumCancellationCompletion: Bool = false,
        waitForAlbumContentCancellation: Bool = false
    ) {
        self.nodeDelay = nodeDelay
        self.holdGetNode = holdGetNode
        self.holdCancelledGetNodes = holdCancelledGetNodes
        self.waitForAlbumCancellation = waitForAlbumCancellation
        self.deferAlbumCancellationCompletion = deferAlbumCancellationCompletion
        self.waitForAlbumContentCancellation = waitForAlbumContentCancellation
    }

    func configureOwned(_ uids: [SDKNodeUid], nodes: [String: DriveNode]) {
        ownedUIDs = uids
        self.nodes = nodes
    }

    func configureShared(_ uids: [SDKNodeUid], nodes: [String: DriveNode]) {
        sharedUIDs = uids
        self.nodes = nodes
    }

    func configureNodes(_ nodes: [String: DriveNode]) {
        self.nodes = nodes
    }

    func configureAlbumContents(_ items: [String: [AlbumItem]]) {
        albumItemsByUID = items
    }

    func enumerateAlbumNodeUids(
        cancellationToken: UUID,
        onNodeUidEnumerated: @escaping NodeUidCallback
    ) async throws {
        albumEnumerationToken = cancellationToken
        if waitForAlbumCancellation {
            try await withCheckedThrowingContinuation { continuation in
                albumContinuation = continuation
            }
            return
        }
        for uid in ownedUIDs {
            onNodeUidEnumerated(.success(uid))
        }
    }

    func cancelEnumerateAlbumNodeUids(cancellationToken: UUID) {
        cancelledAlbumEnumerationToken = cancellationToken
        guard !deferAlbumCancellationCompletion else { return }
        releaseAlbumEnumeration()
    }

    func releaseAlbumEnumeration() {
        albumContinuation?.resume(throwing: CancellationError())
        albumContinuation = nil
    }

    func enumerateSharedWithMeNodeUids(
        cancellationToken: UUID,
        onNodeUidEnumerated: @escaping NodeUidCallback
    ) async throws {
        sharedEnumerationCalls += 1
        for uid in sharedUIDs {
            onNodeUidEnumerated(.success(uid))
        }
    }

    func cancelEnumerateSharedWithMeNodeUids(cancellationToken: UUID) {}

    func enumerateAlbum(
        albumUid: SDKNodeUid,
        cancellationToken: UUID,
        onAlbumItemEnumerated: @escaping AlbumItemCallback
    ) async throws {
        albumContentEnumerationToken = cancellationToken
        if waitForAlbumContentCancellation {
            try await withCheckedThrowingContinuation { continuation in
                albumContentContinuation = continuation
            }
            return
        }
        for item in albumItemsByUID[albumUid.sdkCompatibleIdentifier] ?? [] {
            onAlbumItemEnumerated(.success(item))
        }
    }

    func cancelEnumerateAlbum(cancellationToken: UUID) {
        cancelledAlbumContentEnumerationToken = cancellationToken
        albumContentContinuation?.resume(throwing: CancellationError())
        albumContentContinuation = nil
    }

    func getNode(nodeUid: SDKNodeUid, cancellationToken: UUID) async throws -> DriveNode? {
        getNodeCalls += 1
        if nodeDelay != .zero {
            try await Task.sleep(for: nodeDelay)
        }
        if holdGetNode {
            if cancelledGetNodeTokens.contains(cancellationToken) { throw CancellationError() }
            try await withCheckedThrowingContinuation { heldGetNodes[cancellationToken] = $0 }
        }
        if let failure = nodeFailures[nodeUid.sdkCompatibleIdentifier] { throw failure }
        return nodes[nodeUid.sdkCompatibleIdentifier]
    }

    private var duringEnumeration: (@Sendable () async throws -> Void)?
    func duringNextEnumeration(_ action: @escaping @Sendable () async throws -> Void) { duringEnumeration = action }

    func failEnumeration(with error: any Error) { enumerationFailure = error }
    func failNode(_ uid: String, with error: ProtonDriveSDKError) { nodeFailures[uid] = error }
    private var omittedAnswer: String?
    func omitAnswer(for uid: SDKNodeUid) { omittedAnswer = uid.sdkCompatibleIdentifier }
    func deliverEnumerationReversed() { enumerationDeliversReversed = true }
    func addEnumerationAnswer(for uid: SDKNodeUid) { extraEnumerationAnswers.append(uid) }

    func enumerateNodes(
        nodeUids: [SDKNodeUid], cancellationToken: UUID, onNodeEnumerated: @escaping NodeCallback
    ) async throws {
        enumerateNodesCalls += 1
        enumeratedBatches.append(nodeUids.map(\.sdkCompatibleIdentifier))
        concurrentEnumerateCalls += 1
        maximumConcurrentEnumerateCalls = max(maximumConcurrentEnumerateCalls, concurrentEnumerateCalls)
        defer { concurrentEnumerateCalls -= 1 }
        if nodeDelay != .zero { try await Task.sleep(for: nodeDelay) }
        if holdEnumerate {
            if cancelledEnumerateTokens.contains(cancellationToken) { throw CancellationError() }
            try await withCheckedThrowingContinuation { heldEnumerations[cancellationToken] = $0 }
        }
        let action = duringEnumeration
        duringEnumeration = nil
        try await action?()
        if let enumerationFailure { throw enumerationFailure }
        // The SDK answers every UID once: with its node, its error, or as a missing node.
        let requested = enumerationDeliversReversed ? Array(nodeUids.reversed()) : nodeUids
        for uid in requested + extraEnumerationAnswers where uid.sdkCompatibleIdentifier != omittedAnswer {
            let id = uid.sdkCompatibleIdentifier
            if let error = nodeFailures[id] {
                onNodeEnumerated(.success(.failure(uid: uid, error: error)))
            } else if let node = nodes[id] {
                onNodeEnumerated(.success(.success(uid: uid, value: node)))
            } else {
                onNodeEnumerated(.success(.failure(uid: uid, error: ProtonFailureTestFixture.notFound(uid))))
            }
        }
    }

    func cancelEnumerateNodes(cancellationToken: UUID) {
        cancelledEnumerateTokens.append(cancellationToken)
        heldEnumerations.removeValue(forKey: cancellationToken)?.resume(throwing: CancellationError())
    }

    func cancelGetNode(cancellationToken: UUID) {
        cancelledGetNodeTokens.append(cancellationToken)
        guard !holdCancelledGetNodes else { return }
        heldGetNodes.removeValue(forKey: cancellationToken)?.resume(throwing: CancellationError())
    }

    var heldGetNodeCount: Int { heldGetNodes.count }

    /// Releases the held reads and every later read.
    func releaseHeldGetNodes() {
        holdGetNode = false
        let held = heldGetNodes.values
        heldGetNodes.removeAll()
        held.forEach { $0.resume() }
    }
    func leaveSharedNode(nodeUid: SDKNodeUid, cancellationToken: UUID) async throws {
        leftSharedNodeIdentifiers.append(nodeUid.sdkCompatibleIdentifier)
    }
    func cancelLeaveSharedNode(cancellationToken: UUID) {}
}

private func albumNode(
    id: String,
    name: Result<String, ProtonDriveSDKDriveError>,
    photoCount: Int64,
    coverID: String? = nil,
    owner: String? = nil,
    isShared: Bool = false,
    isSharedByURL: Bool = false,
    errors: [ProtonDriveSDKDriveError] = [],
    directRole: MemberRole = .inherited,
    membership: Membership? = nil
) -> AlbumNode {
    let uid = SDKNodeUid(volumeID: "volume", nodeID: id)
    return AlbumNode(
        uid: uid,
        parentUid: nil,
        name: name,
        creationTime: 10,
        trashTime: nil,
        nameAuthor: Author(emailAddress: owner, signatureVerificationError: nil),
        keyAuthor: Author(emailAddress: owner, signatureVerificationError: nil),
        ownedBy: OwnedBy(email: owner, organization: nil),
        isShared: isShared,
        isSharedByUrl: isSharedByURL,
        directRole: directRole,
        membership: membership,
        errors: errors,
        photoCount: photoCount,
        coverPhotoNodeUid: coverID.map { SDKNodeUid(volumeID: "volume", nodeID: $0) },
        lastActivityTime: 20
    )
}

private func fileNode(id: String) -> FileNode {
    FileNode(
        uid: SDKNodeUid(volumeID: "volume", nodeID: id),
        parentUid: nil,
        name: .success("same.jpg"),
        creationTime: 1,
        trashTime: nil,
        nameAuthor: Author(emailAddress: nil, signatureVerificationError: nil),
        keyAuthor: Author(emailAddress: nil, signatureVerificationError: nil),
        ownedBy: OwnedBy(email: nil, organization: nil),
        directRole: .inherited,
        membership: nil,
        mediaType: "image/jpeg",
        totalStorageSize: 1,
        activeRevision: FileRevision(
            uid: SDKRevisionUid(volumeID: "volume", nodeID: id, revisionID: "revision"),
            state: .active, creationTime: 1, storageSize: 1, claimedSize: 1,
            claimedDigests: FileContentDigests(sha1: nil, sha1Verified: false),
            claimedModificationTime: nil, thumbnails: [], claimedAdditionalMetadata: nil, contentAuthor: nil),
        isShared: false,
        isSharedByUrl: false,
        errors: []
    )
}

/// A photo node for the tests of this module. `revisionID` names its active revision.
func photoNode(
    id: String, albumIDs: [SDKNodeUid], volumeID: String = "volume", captureTime: TimeInterval = 1,
    additionalMetadata: [AdditionalMetadata]? = nil, claimedSize: Int64? = 1, revisionID: String = "revision",
    errors: [ProtonDriveSDKDriveError] = []
) -> PhotoNode {
    let uid = SDKNodeUid(volumeID: volumeID, nodeID: id)
    let revision = FileRevision(
        uid: SDKRevisionUid(volumeID: volumeID, nodeID: id, revisionID: revisionID),
        state: .active,
        creationTime: 1,
        storageSize: 1,
        claimedSize: claimedSize,
        claimedDigests: FileContentDigests(sha1: nil, sha1Verified: false),
        claimedModificationTime: nil,
        thumbnails: [],
        claimedAdditionalMetadata: additionalMetadata,
        contentAuthor: nil
    )
    return PhotoNode(
        uid: uid,
        parentUid: nil,
        name: .success("\(id).jpg"),
        creationTime: 1,
        trashTime: nil,
        nameAuthor: Author(emailAddress: nil, signatureVerificationError: nil),
        keyAuthor: Author(emailAddress: nil, signatureVerificationError: nil),
        ownedBy: OwnedBy(email: nil, organization: nil),
        mediaType: "image/jpeg",
        totalStorageSize: 1,
        activeRevision: revision,
        isShared: false,
        isSharedByUrl: false,
        directRole: .inherited,
        membership: nil,
        errors: errors,
        captureTime: captureTime,
        albumUids: albumIDs
    )
}

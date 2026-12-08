import PhotosCore
import XCTest

@testable import AlbumCore
@testable import AlbumsFeature

private func sharedAlbum(
    _ nodeID: String,
    role: SharedAlbumRole,
    invitation: SharedAlbumInvitation? = nil,
    photoCount: Int = 3
) -> SharedAlbumSummary {
    SharedAlbumSummary(
        node: AlbumNodeIdentifier(volumeID: "foreign-volume", nodeID: nodeID),
        title: "Shared \(nodeID)",
        photoCount: photoCount,
        coverPhotoID: nil,
        owner: "owner@example.test",
        lastActivityTime: nil,
        isSharedByURL: false,
        isMetadataDegraded: false,
        role: role,
        invitation: invitation
    )
}

private var sharedWriteTransport: AlbumCapabilities {
    var capabilities = AlbumCapabilities.sdkCatalogAndWrites
    capabilities.canWriteSharedAlbums = true
    return capabilities
}

final class SharedAlbumPermissionTests: XCTestCase {
    func testViewerAndInheritedAccessStayReadOnlyEvenWithATransport() {
        for role in [SharedAlbumRole.viewer, .inherited] {
            for capabilities in [AlbumCapabilities.sdkCatalogAndWrites, sharedWriteTransport] {
                let permissions = SharedAlbumPermissions.resolve(role: role, capabilities: capabilities)
                XCTAssertTrue(permissions.canView)
                XCTAssertFalse(permissions.canAddPhotos, "\(role)")
                XCTAssertFalse(permissions.canRemovePhotos, "\(role)")
                XCTAssertFalse(permissions.canSetCover, "\(role)")
                XCTAssertFalse(permissions.canDelete, "\(role)")
                XCTAssertFalse(permissions.canManageMembers, "\(role)")
                XCTAssertEqual(permissions.writeRestriction, .roleDoesNotPermitEditing)
            }
        }
    }

    func testEditorAndAdminAreReadOnlyWithoutASharedAlbumTransport() {
        for role in [SharedAlbumRole.editor, .admin] {
            let permissions = SharedAlbumPermissions.resolve(
                role: role, capabilities: .sdkCatalogAndWrites)
            XCTAssertTrue(permissions.isReadOnly, "\(role)")
            XCTAssertEqual(permissions.writeRestriction, .transportUnsupported)
        }
    }

    func testEditorAndAdminEditOnlyWithAConfirmedTransportAndNeverDeleteOrManageMembers() {
        for role in [SharedAlbumRole.editor, .admin] {
            let permissions = SharedAlbumPermissions.resolve(role: role, capabilities: sharedWriteTransport)
            XCTAssertTrue(permissions.canAddPhotos, "\(role)")
            XCTAssertTrue(permissions.canRemovePhotos, "\(role)")
            XCTAssertTrue(permissions.canSetCover, "\(role)")
            XCTAssertFalse(permissions.canDelete, "\(role)")
            XCTAssertFalse(permissions.canManageMembers, "\(role)")
            XCTAssertNil(permissions.writeRestriction)
        }
    }

    func testEffectiveRoleWinsOverALowerInvitationRole() {
        let invitation = SharedAlbumInvitation(
            role: .viewer, sharedBy: "a@example.test", isSharedByVerified: true, inviteTime: nil)
        let album = sharedAlbum("one", role: .editor, invitation: invitation)
        let permissions = SharedAlbumPermissions.resolve(role: album.role, capabilities: sharedWriteTransport)
        XCTAssertTrue(permissions.canAddPhotos)
    }

    func testInviteTimePlausibility() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(
            SharedAlbumInvitation.plausibleInviteTime(1_700_000_000, now: now),
            Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertNil(SharedAlbumInvitation.plausibleInviteTime(0, now: now))
        XCTAssertNil(SharedAlbumInvitation.plausibleInviteTime(-5, now: now))
        XCTAssertNil(SharedAlbumInvitation.plausibleInviteTime(.nan, now: now))
        XCTAssertNil(SharedAlbumInvitation.plausibleInviteTime(.infinity, now: now))
        XCTAssertNil(SharedAlbumInvitation.plausibleInviteTime(1_800_000_000 + 2 * 86_400, now: now))
        XCTAssertNotNil(SharedAlbumInvitation.plausibleInviteTime(1_800_000_000 + 3_600, now: now))
    }

    func testInvitationDegradedWhenInviterMissingUnverifiedOrTimeInvalid() {
        let complete = SharedAlbumInvitation(
            role: .viewer, sharedBy: "a@example.test", isSharedByVerified: true, inviteTime: Date())
        XCTAssertFalse(complete.isDegraded)
        XCTAssertTrue(
            SharedAlbumInvitation(role: .viewer, sharedBy: "  ", isSharedByVerified: true, inviteTime: Date())
                .isDegraded)
        XCTAssertTrue(
            SharedAlbumInvitation(role: .viewer, sharedBy: "a@x", isSharedByVerified: false, inviteTime: Date())
                .isDegraded)
        XCTAssertTrue(
            SharedAlbumInvitation(role: .viewer, sharedBy: "a@x", isSharedByVerified: true, inviteTime: nil)
                .isDegraded)
    }
}

final class SharedAlbumRepositoryGuardTests: XCTestCase {
    func testOwnedWritesRejectAKnownSharedAlbumBeforeAnyRequest() async throws {
        let backend = FakeAlbumBackend(capabilities: .sdkCatalogAndWrites)
        backend.sharedAlbums = [sharedAlbum("viewer-album", role: .viewer), sharedAlbum("editor-album", role: .editor)]
        let repo = repository(backend)
        _ = try await repo.listAlbums()
        _ = try await repo.listSharedWithMeAlbums()
        let photo = PhotoUID(volumeID: "vol", nodeID: "p")

        await assertReadOnly(.roleDoesNotPermitEditing) { try await repo.addPhotos([photo], to: "viewer-album") }
        await assertReadOnly(.roleDoesNotPermitEditing) { try await repo.removePhotos([photo], from: "viewer-album") }
        await assertReadOnly(.roleDoesNotPermitEditing) {
            try await repo.setAlbumCover(albumID: "viewer-album", photoUID: photo)
        }
        await assertReadOnly(.roleDoesNotPermitEditing) { try await repo.deleteAlbum(albumID: "viewer-album") }
        await assertReadOnly(.transportUnsupported) { try await repo.addPhotos([photo], to: "editor-album") }

        XCTAssertTrue(backend.added.isEmpty)
        XCTAssertTrue(backend.removed.isEmpty)
        XCTAssertTrue(backend.covers.isEmpty)
        XCTAssertTrue(backend.deleted.isEmpty)
    }

    func testOwnedAlbumWritesAreUnchangedWhenSharedAlbumsAreLoaded() async throws {
        let backend = FakeAlbumBackend(
            capabilities: .sdkCatalogAndWrites,
            albums: [AlbumSummary(id: "owned", title: "Mine", photoCount: 0, coverPhotoID: nil)])
        backend.sharedAlbums = [sharedAlbum("shared", role: .viewer)]
        let repo = repository(backend)
        _ = try await repo.listAlbums()
        _ = try await repo.listSharedWithMeAlbums()
        let photo = PhotoUID(volumeID: "vol", nodeID: "p")

        try await repo.addPhotos([photo], to: "owned")
        try await repo.removePhotos([photo], from: "owned")
        try await repo.setAlbumCover(albumID: "owned", photoUID: photo)
        try await repo.deleteAlbum(albumID: "owned")

        XCTAssertEqual(backend.added.map(\.album), ["owned"])
        XCTAssertEqual(backend.removed.map(\.album), ["owned"])
        XCTAssertEqual(backend.covers.map(\.album), ["owned"])
        XCTAssertEqual(backend.deleted, ["owned"])
    }

    private func assertReadOnly(
        _ expected: SharedAlbumWriteRestriction,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail("shared album write was not rejected", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? AlbumError, .sharedAlbumReadOnly(expected), file: file, line: line)
        }
    }
}

final class SharedAlbumCoordinatorTests: XCTestCase {
    @MainActor
    func testFailedMembershipReadKeepsTheOwnedWritePathEnabled() async {
        let backend = FailingMembershipBackend(
            capabilities: .sdkCatalogAndWrites,
            albums: [AlbumSummary(id: "owned", title: "Mine", photoCount: 0, coverPhotoID: nil)])
        let coordinator = AlbumActionCoordinator(repository: repository(backend))
        let photo = PhotoUID(volumeID: "vol", nodeID: "p")

        await coordinator.loadMemberships(for: [photo])

        XCTAssertNil(coordinator.membershipState(for: "owned"))
        XCTAssertTrue(coordinator.canAddPhotos)
        let added = await coordinator.add([photo], to: "owned")
        XCTAssertTrue(added)
        XCTAssertEqual(backend.added.map(\.album), ["owned"])
    }

    @MainActor
    func testPartialAddStaysVisibleAndDoesNotCreateAnotherAlbum() async {
        let backend = FakeAlbumBackend(
            capabilities: .sdkCatalogAndWrites,
            albums: [AlbumSummary(id: "owned", title: "Mine", photoCount: 0, coverPhotoID: nil)])
        backend.addError = AlbumError.partialAdd(succeeded: 1, total: 2, message: "code 2011")
        let coordinator = AlbumActionCoordinator(repository: repository(backend))

        let added = await coordinator.add(
            [PhotoUID(volumeID: "vol", nodeID: "a"), PhotoUID(volumeID: "vol", nodeID: "b")], to: "owned")

        XCTAssertFalse(added)
        XCTAssertEqual(
            coordinator.actionFailure?.message,
            AlbumError.partialAdd(succeeded: 1, total: 2, message: "").errorDescription)
        XCTAssertTrue(backend.created.isEmpty)
    }
}

final class SharedAlbumPresentationTests: XCTestCase {
    func testInheritedAccessNeverShowsInvitationDetailsEvenIfTheSDKSendsThem() {
        let invitation = SharedAlbumInvitation(
            role: .viewer, sharedBy: "a@example.test", isSharedByVerified: true, inviteTime: Date())
        let presentation = SharedAlbumPresentation(
            album: sharedAlbum("one", role: .inherited, invitation: invitation),
            permissions: .resolve(role: .inherited, capabilities: .sdkCatalogAndWrites))
        XCTAssertNil(presentation.invitationDetail)
    }

    func testVerifiedAndUnverifiedInviterWording() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let verified = SharedAlbumPresentation(
            album: sharedAlbum(
                "one", role: .viewer,
                invitation: .init(
                    role: .viewer, sharedBy: "a@example.test", isSharedByVerified: true, inviteTime: date)),
            permissions: .resolve(role: .viewer, capabilities: .sdkCatalogAndWrites))
        XCTAssertEqual(
            verified.invitationDetail,
            L10n.string("albums.shared_invited_by \("a@example.test")") + " • "
                + L10n.string("albums.shared_invited_on \(date.formatted(date: .abbreviated, time: .omitted))"))

        let unverified = SharedAlbumPresentation(
            album: sharedAlbum(
                "one", role: .viewer,
                invitation: .init(
                    role: .viewer, sharedBy: "a@example.test", isSharedByVerified: false, inviteTime: nil)),
            permissions: .resolve(role: .viewer, capabilities: .sdkCatalogAndWrites))
        XCTAssertEqual(
            unverified.invitationDetail, L10n.string("albums.shared_invited_by_unverified \("a@example.test")"))
        XCTAssertNotEqual(unverified.invitationDetail, L10n.string("albums.shared_invited_by \("a@example.test")"))

        let anonymous = SharedAlbumPresentation(
            album: sharedAlbum(
                "one", role: .viewer,
                invitation: .init(role: .viewer, sharedBy: nil, isSharedByVerified: false, inviteTime: nil)),
            permissions: .resolve(role: .viewer, capabilities: .sdkCatalogAndWrites))
        XCTAssertEqual(anonymous.invitationDetail, L10n.string("albums.shared_inviter_unverified"))

        let missing = SharedAlbumPresentation(
            album: sharedAlbum(
                "one", role: .viewer,
                invitation: .init(role: .viewer, sharedBy: nil, isSharedByVerified: true, inviteTime: nil)),
            permissions: .resolve(role: .viewer, capabilities: .sdkCatalogAndWrites))
        XCTAssertNil(missing.invitationDetail)
    }
}

private final class FailingMembershipBackend: AlbumCatalogBackend, AlbumWriteBackend, @unchecked Sendable {
    let capabilities: AlbumCapabilities
    let albums: [AlbumSummary]
    private(set) var added: [(uids: [PhotoUID], album: AlbumID)] = []

    init(capabilities: AlbumCapabilities, albums: [AlbumSummary]) {
        self.capabilities = capabilities
        self.albums = albums
    }

    func listAlbums() async throws -> [AlbumSummary] { albums }
    func listSharedWithMeAlbums() async throws -> [SharedAlbumSummary] { [] }
    func leaveSharedAlbum(_ album: AlbumNodeIdentifier) async throws {}
    func albumMemberships(for photoUIDs: [PhotoUID]) async throws -> [PhotoUID: Set<AlbumNodeIdentifier>] {
        throw AlbumError.backend("membership read failed")
    }
    func createAlbum(name: String) async throws -> AlbumID { "unexpected" }
    func deleteAlbum(albumID: AlbumID) async throws {}
    func addPhotos(_ photoUIDs: [PhotoUID], to albumID: AlbumID) async throws { added.append((photoUIDs, albumID)) }
    func removePhotos(_ photoUIDs: [PhotoUID], from albumID: AlbumID) async throws {}
    func setAlbumCover(albumID: AlbumID, photoUID: PhotoUID) async throws {}
}

private func repository(_ backend: FailingMembershipBackend) -> AlbumsRepository {
    AlbumsRepository(catalogBackend: backend, writeBackend: backend, capabilities: backend.capabilities)
}

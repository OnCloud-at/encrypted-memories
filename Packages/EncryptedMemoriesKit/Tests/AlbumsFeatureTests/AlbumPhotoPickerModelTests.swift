import PhotosCore
import XCTest

@testable import AlbumCore
@testable import AlbumsFeature

private func pickerUID(_ nodeID: String, volume: String = "volume") -> PhotoUID {
    PhotoUID(volumeID: volume, nodeID: nodeID)
}

private func pickerItem(_ uid: PhotoUID) -> PhotoItem {
    PhotoItem(uid: uid, captureTime: Date(timeIntervalSince1970: 0), mediaType: "image/jpeg")
}

private func loaded(
    _ uids: [PhotoUID], authority: SourceInventoryAuthority = .authoritative
) -> AlbumPhotoPickerLibrary {
    .loaded(uids.map(pickerItem), authority: authority)
}

@MainActor
final class AlbumPhotoPickerModelTests: XCTestCase {
    private let pending = PhotoUID(localPending: .photoLibrary, identifier: "asset-1")

    private func makeModel(_ backend: FakeAlbumBackend) -> AlbumPhotoPickerModel {
        AlbumPhotoPickerModel(albumID: "album", coordinator: AlbumActionCoordinator(repository: repository(backend)))
    }

    private func readyModel(
        _ backend: FakeAlbumBackend = FakeAlbumBackend(capabilities: .sdkCatalogAndWrites),
        library: [PhotoUID],
        members: Set<String> = []
    ) async -> AlbumPhotoPickerModel {
        let model = makeModel(backend)
        await model.update(library: loaded(library), albumNodeIDs: members)
        return model
    }

    // MARK: Candidates

    func testCandidatesLeaveOutPhotosOfTheAlbumAndKeepPhotosThatAreBackingUp() async {
        let model = await readyModel(
            library: [pickerUID("a"), pickerUID("b"), pending, pickerUID("c")], members: ["b", "asset-1"])

        XCTAssertEqual(model.candidates.map(\.uid), [pickerUID("a"), pending, pickerUID("c")])
        XCTAssertEqual(model.content, .choose)
    }

    func testAlbumMembershipComparesNodesNotVolumes() {
        let candidates = AlbumPhotoPickerModel.candidates(
            from: [pickerItem(pickerUID("a", volume: "own")), pickerItem(pickerUID("b", volume: "own"))],
            excludingAlbumNodeIDs: AlbumPhotoPickerModel.albumNodeIDs(of: [pickerItem(pickerUID("a", volume: "route"))])
        )

        XCTAssertEqual(candidates.map(\.uid), [pickerUID("b", volume: "own")])
    }

    func testAlbumMembershipCoversLivePhotoAndBurstGrouping() {
        let livePhoto = PhotoItem(
            uid: pickerUID("live"), captureTime: .distantPast, mediaType: "image/heic", isLivePhoto: true,
            relatedVideoID: "live-video")
        let libraryBurst = PhotoItem(
            uid: pickerUID("burst-2"), captureTime: .distantPast, mediaType: "image/jpeg",
            burstMemberIDs: ["burst-1", "burst-2", "burst-3"])
        let routeBurst = PhotoItem(
            uid: pickerUID("burst-1"), captureTime: .distantPast, mediaType: "image/jpeg",
            burstMemberIDs: ["burst-1", "burst-2", "burst-3"])
        let other = pickerItem(pickerUID("other"))

        let candidates = AlbumPhotoPickerModel.candidates(
            from: [livePhoto, libraryBurst, other],
            excludingAlbumNodeIDs: AlbumPhotoPickerModel.albumNodeIDs(of: [livePhoto, routeBurst])
        )

        XCTAssertEqual(
            candidates.map(\.uid), [pickerUID("other")], "a burst grouped under another main is in the album")
    }

    /// A library of 100,000 photos with half of them in the album keeps the other half in library order. The time goes
    /// to the log only: a time limit would fail on a loaded runner.
    func testCandidatesOfALargeLibraryKeepLibraryOrder() {
        let library = (0..<100_000).map { pickerItem(pickerUID("p\($0)")) }
        let members = Set((0..<50_000).map { "p\($0 * 2)" })
        let start = ContinuousClock.now

        let candidates = AlbumPhotoPickerModel.candidates(from: library, excludingAlbumNodeIDs: members)

        print("[AlbumPhotoPicker] 100k candidates in \(ContinuousClock.now - start)")
        XCTAssertEqual(candidates.count, 50_000)
        XCTAssertEqual(candidates.first?.uid, pickerUID("p1"))
        XCTAssertEqual(candidates.last?.uid, pickerUID("p99999"))
    }

    // MARK: Content states

    func testPhotosThatAreBackingUpAreHandedToTheBackupForTheAlbum() async {
        let backend = FakeAlbumBackend(capabilities: .sdkCatalogAndWrites)
        let albums = repository(backend)
        let recorded = RecordedPendingAlbumAdds()
        await albums.setPendingAlbumAdds { uids, albumID in
            await recorded.append(uids, albumID)
            return true
        }
        let model = AlbumPhotoPickerModel(albumID: "album", coordinator: AlbumActionCoordinator(repository: albums))
        await model.update(library: loaded([pickerUID("a"), pending]), albumNodeIDs: [])
        XCTAssertEqual(model.content, .choose)
        model.replaceSelection(with: [pickerUID("a"), pending])

        let outcome = await model.submit()

        XCTAssertEqual(outcome, .added)
        XCTAssertEqual(backend.added.first?.uids, [pickerUID("a")], "only the uploaded photo reaches Proton now")
        let handedToBackup = await recorded.adds
        XCTAssertEqual(handedToBackup.map(\.uids), [[pending]])
        XCTAssertEqual(handedToBackup.map(\.album), ["album"])
    }

    // MARK: Library source

    func testAConnectionReturnDoesNotRepeatAnUnrelatedFailure() async {
        for (cause, canRetry) in [(FailureCause.permission, false), (.serviceTemporary, true)] {
            let model = makeModel(FakeAlbumBackend(capabilities: .sdkCatalogAndWrites))
            let library = PickerLibrary(item: pickerItem(pickerUID("photo")))
            let expected = WholeLibraryLoadFailure(message: "", cause: cause)
            library.failure = expected
            library.beforeReturn = { model.connectionRestored() }

            await model.loadLibrary(from: library, isOnline: { true })
            await model.update(from: library, albumItems: [])

            guard case .failed(let failure) = model.content else { return XCTFail("Expected a visible failure") }
            XCTAssertEqual(library.reads, 1)
            XCTAssertEqual(failure, expected)
            XCTAssertEqual(failure.canRetry, canRetry)
        }
    }

    func testProviderAbortWhileThePickerIsOpenKeepsAUsefulRetry() async {
        let model = makeModel(FakeAlbumBackend(capabilities: .sdkCatalogAndWrites))
        let library = PickerLibrary(item: pickerItem(pickerUID("photo")))
        library.failure = .init(message: "", cause: .cancelled)

        await model.loadLibrary(from: library)
        await model.update(from: library, albumItems: [])

        let retry = WholeLibraryLoadFailure(message: "", cause: .localTransient)
        XCTAssertEqual(model.content, .failed(retry))
        XCTAssertTrue(retry.canRetry)
    }

    func testASecondReconnectRecoversTheNetworkFailureOfTheFirstReload() async {
        let model = makeModel(FakeAlbumBackend(capabilities: .sdkCatalogAndWrites))
        let library = PickerLibrary(item: pickerItem(pickerUID("photo")))
        library.failure = .init(message: "", cause: .network)
        library.beforeReturn = { [weak library] in
            guard let library, library.reads <= 2 else { return }
            model.connectionRestored()
            if library.reads == 2 { library.failure = nil }
        }

        await model.loadLibrary(from: library, isOnline: { true })
        await model.update(from: library, albumItems: [])

        XCTAssertEqual(library.reads, 3)
        XCTAssertEqual(model.content, .choose)
        XCTAssertEqual(model.candidates.map(\.uid), [pickerUID("photo")])
    }

    func testClosingThePickerCancelsTheLoadOwnerAndRefusesLateRetry() async {
        let model = makeModel(FakeAlbumBackend(capabilities: .sdkCatalogAndWrites))
        let library = PickerLibrary(item: pickerItem(pickerUID("photo")))
        library.failure = .init(message: "", cause: .network)
        let (entered, entry) = AsyncStream<Void>.makeStream()
        let (pending, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        library.beforeReturn = {
            entry.finish()
            for await _ in pending {}
        }
        let owner = Task { await model.observeLibrary(from: library, isOnline: { true }) }
        for await _ in entered {}
        owner.cancel()
        await owner.value
        model.connectionRestored()
        model.libraryReloadRequests?.yield(.manual)

        XCTAssertEqual(library.reads, 1)
        XCTAssertNil(model.libraryLoadFailure)
    }

    func testARejectedSessionUsesTheExistingSignInSentenceWithoutRetry() async {
        let model = makeModel(FakeAlbumBackend(capabilities: .sdkCatalogAndWrites))
        let library = PickerLibrary(item: pickerItem(pickerUID("photo")))
        library.failure = .init(message: "", cause: .authentication)
        await model.loadLibrary(from: library)
        await model.update(from: library, albumItems: [])

        guard case .failed(let failure) = model.content else { return XCTFail("Expected a visible failure") }
        XCTAssertEqual(failure.message, LibraryLoadFailureMessage.rejectedSession)
        XCTAssertFalse(failure.canRetry)
    }

    // MARK: Selection and submit

    func testAnEmptySelectionCannotBeSubmittedAndSendsNoRequest() async {
        let backend = FakeAlbumBackend(capabilities: .sdkCatalogAndWrites)
        let model = await readyModel(backend, library: [pickerUID("a")])

        XCTAssertFalse(model.canSubmit)
        let outcome = await model.submit()

        XCTAssertEqual(outcome, .notStarted)
        XCTAssertTrue(backend.added.isEmpty)
    }

    func testSubmitAddsTheSelectionOnceInLibraryOrder() async {
        let backend = FakeAlbumBackend(capabilities: .sdkCatalogAndWrites)
        let model = await readyModel(backend, library: [pickerUID("c"), pickerUID("a"), pickerUID("b")])
        model.toggle(pickerUID("b"))
        model.toggle(pickerUID("c"))

        XCTAssertTrue(model.canSubmit)
        let outcome = await model.submit()

        XCTAssertEqual(outcome, .added)
        XCTAssertEqual(backend.added.count, 1)
        XCTAssertEqual(backend.added.first?.uids, [pickerUID("c"), pickerUID("b")])
        XCTAssertEqual(backend.added.first?.album, "album")
        XCTAssertNil(model.coordinator.actionFailure)
    }

    func testAnAddWhileAnotherAlbumChangeRunsDoesNotStart() async {
        let backend = FakeAlbumBackend(capabilities: .sdkCatalogAndWrites)
        let gate = AsyncStream<Void>.makeStream()
        backend.listHold = { for await _ in gate.stream { break } }
        let coordinator = AlbumActionCoordinator(repository: repository(backend))
        let model = AlbumPhotoPickerModel(albumID: "album", coordinator: coordinator)
        await model.update(library: loaded([pickerUID("a")]), albumNodeIDs: [])
        model.toggle(pickerUID("a"))
        let running = Task { await coordinator.createAlbum(name: "Other") }
        while !coordinator.isWorking { await Task.yield() }

        XCTAssertFalse(model.canSubmit)
        let outcome = await model.submit()

        XCTAssertEqual(outcome, .notStarted)
        XCTAssertEqual(model.selection, [pickerUID("a")])
        XCTAssertNil(coordinator.actionFailure)
        gate.continuation.finish()
        _ = await running.value
        XCTAssertTrue(backend.added.isEmpty)
    }

    func testAFailedAddKeepsTheSelectionAndCanBeRetried() async {
        let backend = FakeAlbumBackend(capabilities: .sdkCatalogAndWrites)
        backend.addError = AlbumError.partialAdd(succeeded: 1, total: 2, message: "one photo failed")
        let model = await readyModel(backend, library: [pickerUID("a"), pickerUID("b")])
        model.replaceSelection(with: [pickerUID("a"), pickerUID("b")])

        let failed = await model.submit()

        XCTAssertEqual(failed, .failed)
        XCTAssertEqual(model.selection, [pickerUID("a"), pickerUID("b")])
        XCTAssertNotNil(model.coordinator.actionFailure)
        XCTAssertTrue(model.canSubmit, "the person can retry the same selection")

        backend.addError = nil
        model.coordinator.clearActionFailure()
        let retried = await model.submit()

        XCTAssertEqual(retried, .added)
        XCTAssertEqual(backend.added.last?.uids, [pickerUID("a"), pickerUID("b")])
    }

    // MARK: Availability and the shared-album guard

    func testTheActionIsOfferedOnlyForAnOwnedAlbumThatAcceptsPhotos() {
        let writable = AlbumsRepository(
            catalogBackend: FakeAlbumBackend(capabilities: .sdkCatalogAndWrites),
            writeBackend: FakeAlbumBackend(capabilities: .sdkCatalogAndWrites),
            capabilities: .sdkCatalogAndWrites
        )
        let readOnly = AlbumsRepository(
            catalogBackend: FakeAlbumBackend(capabilities: .sdkCatalogAndWrites),
            writeBackend: FakeAlbumBackend(capabilities: .sdkCatalogAndWrites),
            capabilities: AlbumCapabilities(
                canList: true, canCreate: true, canAddPhotos: false, canSetCover: false, canReadMemberships: true)
        )
        let owned = PhotoFilter.album(id: "album", title: "Album")
        let shared = PhotoFilter.sharedAlbum(volumeID: "shared-volume", nodeID: "album", title: "Shared")
        let writableActions = AlbumActionCoordinator(repository: writable)
        let readOnlyActions = AlbumActionCoordinator(repository: readOnly)

        XCTAssertTrue(AlbumPhotoPickerModel.isOffered(for: owned, coordinator: writableActions))
        XCTAssertFalse(AlbumPhotoPickerModel.isOffered(for: shared, coordinator: writableActions))
        XCTAssertFalse(AlbumPhotoPickerModel.isOffered(for: .all, coordinator: writableActions))
        XCTAssertFalse(AlbumPhotoPickerModel.isOffered(for: owned, coordinator: readOnlyActions))
    }

    func testAKnownSharedAlbumIsRejectedBeforeAnyRequest() async {
        let backend = FakeAlbumBackend(capabilities: .sdkCatalogAndWrites)
        backend.sharedAlbums = [
            SharedAlbumSummary(
                node: AlbumNodeIdentifier(volumeID: "shared-volume", nodeID: "album"),
                title: "Shared",
                photoCount: 1,
                coverPhotoID: nil,
                owner: "Owner",
                lastActivityTime: nil,
                isSharedByURL: false,
                isMetadataDegraded: false
            )
        ]
        let coordinator = AlbumActionCoordinator(repository: repository(backend))
        await coordinator.refreshSharedAlbums()
        let model = AlbumPhotoPickerModel(albumID: "album", coordinator: coordinator)
        await model.update(library: loaded([pickerUID("a")]), albumNodeIDs: [])
        model.toggle(pickerUID("a"))

        let outcome = await model.submit()

        XCTAssertEqual(outcome, .failed)
        XCTAssertTrue(backend.added.isEmpty)
        XCTAssertNotNil(coordinator.actionFailure)
    }
}

@MainActor private final class PickerLibrary: AlbumPhotoPickerLibrarySource {
    let item: PhotoItem
    var failure: WholeLibraryLoadFailure?
    var beforeReturn: (() async -> Void)?
    private(set) var reads = 0
    var wholeLibraryGridItems: [PhotoItem] = []
    var wholeLibraryInventoryAuthority: SourceInventoryAuthority = .hydrating
    var wholeLibraryContentRevision: UInt64 = 0
    var wholeLibraryInventoryAuthorityRevision: UInt64 = 0
    var pendingMembershipRevision: UInt64 = 0

    init(item: PhotoItem) { self.item = item }

    func loadWholeLibraryIfNeeded() async -> WholeLibraryLoadFailure? {
        reads += 1
        let failure = failure
        await beforeReturn?()
        if let failure { return failure }
        wholeLibraryGridItems = [item]
        wholeLibraryInventoryAuthority = .authoritative
        return nil
    }
}

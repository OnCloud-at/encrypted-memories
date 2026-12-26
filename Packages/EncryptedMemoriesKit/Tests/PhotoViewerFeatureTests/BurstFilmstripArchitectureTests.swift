import Foundation
import MediaByteCache
import MediaCache
import PhotoViewerCore
import PhotosCore
import XCTest

@testable import PhotoViewerFeature

final class BurstFilmstripArchitectureTests: XCTestCase {
    @MainActor
    func testContextualNavigationPrefersFilmstripThenFallsThroughToLibrary() async {
        let root = Self.cacheRoot("burst-navigation")
        let title = makeItem("b", burstMembers: ["a", "b", "c"])
        let nextLibraryItem = makeItem("d", burstMembers: [])
        var related = makeItem("a", burstMembers: ["a", "b", "c"])
        related.burstParentUID = title.uid
        var libraryPage: PhotoUID?
        let burst = [
            related,
            title,
            makeItem("c", burstMembers: ["a", "b", "c"]),
        ]
        let model = PhotoViewerModel(
            items: [title, nextLibraryItem],
            index: 0,
            feed: ThumbnailFeed(
                cache: ThumbnailCache(namespace: "burst-navigation-\(UUID().uuidString)", rootDirectory: root),
                loader: MetadataEmptyThumbnailLoader()
            ),
            media: FailingMediaProvider(),
            burstProvider: StaticBurstProvider(items: burst),
            isLibraryPage: { $0 == libraryPage }
        )
        model.start()
        defer { model.stop() }

        await model.burstTask?.value
        XCTAssertTrue(model.hasBurstFilmstrip)
        XCTAssertEqual(model.current.uid.nodeID, "b")
        XCTAssertEqual(model.index, 0)

        var requests: [[PhotoItem]] = []
        model.selectBurstIndex(0)
        model.requestTrashChange { items, _ in requests.append(items) }
        XCTAssertEqual(requests, [[title]], "A checked related frame moves with its page")
        XCTAssertEqual(model.mutations.burstMessage, L10n.string("trash.whole_burst"))
        model.selectBurstIndex(1)
        model.nextInContext()
        XCTAssertEqual(model.current.uid.nodeID, "c")
        XCTAssertEqual(model.index, 0, "Right arrow should stay inside the series before changing library item")
        requests.removeAll()
        model.requestTrashChange { items, _ in requests.append(items) }
        XCTAssertTrue(requests.isEmpty, "A displayed frame without a known parent or page cannot be trashed")
        libraryPage = model.current.uid
        model.requestTrashChange { items, _ in requests.append(items) }
        XCTAssertEqual(requests, [[burst[2]]], "A library page outside the filter stays independent")
        XCTAssertNil(model.mutations.burstMessage)
        requests.removeAll()

        model.nextInContext()
        XCTAssertEqual(model.current.uid.nodeID, "d")
        XCTAssertEqual(model.index, 1, "At the series edge, right arrow should fall through to the next library item")

        let first = makeItem("a", burstMembers: ["a", "b"])
        let second = PhotoItem(
            uid: title.uid, captureTime: first.captureTime.addingTimeInterval(0.4), mediaType: "image/jpeg",
            tags: [.bursts], burstMemberIDs: ["a", "b"])
        let independent = PhotoViewerModel(
            items: [first, second], index: 0, feed: model.thumbnailFeed, media: FailingMediaProvider())
        independent.start()
        independent.selectBurstIndex(1)
        independent.requestTrashChange { items, _ in requests.append(items) }
        XCTAssertEqual(requests, [[second]], "Photos grouped only by capture time remain independent")
        XCTAssertNil(independent.mutations.burstMessage)
        independent.stop()
    }

    @MainActor
    func testUIDPageSelectionUsesFullIdentityAndResetsNestedBurstSelection() async {
        let root = Self.cacheRoot("uid-page-selection")
        let first = makeItem("same", burstMembers: [])
        let second = PhotoItem(
            uid: PhotoUID(volumeID: "other-volume", nodeID: "same"),
            captureTime: Date(timeIntervalSince1970: 2),
            mediaType: "image/jpeg"
        )
        let model = PhotoViewerModel(
            items: [first, second],
            index: 0,
            feed: ThumbnailFeed(
                cache: ThumbnailCache(namespace: "uid-page-selection-\(UUID().uuidString)", rootDirectory: root),
                loader: MetadataEmptyThumbnailLoader()
            ),
            media: FailingMediaProvider()
        )
        model.start()
        defer { model.stop() }

        XCTAssertTrue(model.selectPage(uid: second.uid))
        XCTAssertEqual(model.index, 1)
        XCTAssertEqual(model.current.uid, second.uid)
        XCTAssertFalse(model.selectPage(uid: PhotoUID(volumeID: "missing", nodeID: "same")))
        XCTAssertEqual(model.index, 1)
    }

    @MainActor
    func testViewerDownloadAfterAFailedReadReadsTheWholeBurstAgain() async {
        let members = ["a", "b", "c"]
        // Member "b" carries no burst tags, like a series photo that is not the main photo, so
        // an export from it alone would not read the group again.
        let plainMember = PhotoItem(
            uid: PhotoUID(volumeID: "v", nodeID: "b"),
            captureTime: Date(timeIntervalSince1970: 1),
            mediaType: "image/jpeg"
        )
        let page = makeItem("a", burstMembers: members)
        var related = makeItem("c", burstMembers: members)
        related.burstParentUID = page.uid
        let complete = [page, plainMember, related]
        XCTAssertFalse(plainMember.isBurstCandidate)
        // Opened alone, and opened next to a second member, which seeds a partial filmstrip.
        let openedPages: [(String, [PhotoItem])] = [
            ("burst opened alone", [complete[0]]),
            ("burst with a partial filmstrip", Array(complete.prefix(2))),
        ]
        for (name, pages) in openedPages {
            let model = PhotoViewerModel(
                items: pages,
                index: 0,
                feed: ThumbnailFeed(
                    cache: ThumbnailCache(
                        namespace: "burst-failed-download-\(UUID().uuidString)",
                        rootDirectory: Self.cacheRoot("burst-failed-download")),
                    loader: MetadataEmptyThumbnailLoader()
                ),
                media: FailingMediaProvider(),
                burstProvider: BurstProviderAfterFailure(items: complete)
            )
            model.start()
            defer { model.stop() }
            XCTAssertTrue(model.isLoadingBurst, "opening a burst page starts its read: \(name)")
            XCTAssertFalse(model.mutations.canRequestMoveToTrash)
            var requests: [[PhotoItem]] = []
            model.requestTrashChange { items, _ in requests.append(items) }
            XCTAssertTrue(requests.isEmpty, "A pending series read cannot open a trash confirmation: \(name)")

            // The provider read throws, so wait until the filmstrip settles as failed.
            await model.burstTask?.value
            XCTAssertFalse(model.isLoadingBurst, "the failed read must end the loading state: \(name)")
            XCTAssertEqual(model.burstItems.count, pages.count > 1 ? 2 : 0, name)
            requests.removeAll()
            model.requestTrashChange { items, _ in requests.append(items) }
            XCTAssertTrue(requests.isEmpty, "A failed series read cannot open a trash confirmation: \(name)")
            XCTAssertTrue(model.mutations.canRequestMoveToTrash, "The viewer can read again on a delete tap")
            if pages.count > 1 {
                // The person steps the filmstrip to the member without burst tags.
                model.selectBurstIndex(1)
                XCTAssertEqual(model.current, plainMember, name)
                XCTAssertEqual(model.mutations.libraryItem, plainMember, "favorites and albums still follow the frame")
                model.requestTrashChange { items, _ in requests.append(items) }
                XCTAssertTrue(requests.isEmpty, "The series scope is still pending for this viewer")
            }

            // Download stays available and hands the page's main photo, never the shown member
            // or the partial filmstrip, to the export route.
            XCTAssertTrue(model.canDownloadCurrentSelection, name)
            XCTAssertEqual(model.exportItemsForDownload, [complete[0]], name)

            // The export route (`MainView.makeExportRequest`) reads the group again: with the
            // network back it exports the whole burst ...
            let recovered = await BurstExportExpansion.expand(
                sourceItems: model.exportItemsForDownload,
                preferredSeriesNameSource: model.baseCurrent,
                burstGroupReader: { _ in complete }
            )
            XCTAssertEqual(recovered, .success(items: complete, expandedSingleSeries: true), name)

            // ... and while it is still offline it reports the burst failure, which the Mac
            // shows with the existing burst export alert.
            let stillOffline = await BurstExportExpansion.expand(
                sourceItems: model.exportItemsForDownload,
                preferredSeriesNameSource: model.baseCurrent,
                burstGroupReader: { _ in throw TestError.unavailable }
            )
            XCTAssertEqual(stillOffline, .burstReadFailed(failedSources: [complete[0]]), name)

            model.rereadBurstForTrash { viewer in
                XCTAssertFalse(viewer.mutations.needsBurstReread)
                viewer.requestTrashChange { items, _ in requests.append(items) }
            }
            await model.burstTask?.value
            let shown = pages.count > 1 ? plainMember : page
            XCTAssertEqual(model.current.uid, shown.uid, "A new read keeps the shown frame")
            XCTAssertEqual(requests, [[shown]], "The read must not retarget what the person chose")
            XCTAssertEqual(model.mutations.burstMessage, shown.uid == page.uid ? L10n.string("trash.whole_burst") : nil)
        }
    }

    @MainActor
    func testViewerTrashRereadFinishesOnlyForTheShownSelection() async {
        enum DuringRead: CaseIterable, Sendable { case zoom, selectFrame, nextPage, close, fail, frameMissing }
        let members = ["a", "b", "c"]
        let group = members.map { makeItem($0, burstMembers: members) }
        let next = makeItem("next", burstMembers: [])
        for action in DuringRead.allCases {
            let gate = Gate()
            let (started, signal) = AsyncStream<Void>.makeStream()
            let answer = action == .frameMissing ? [group[0], group[2]] : group
            let provider = BurstProviderAfterFailure(items: answer) {
                signal.yield()
                await gate.wait()
                if action == .fail { throw TestError.unavailable }
            }
            var model: PhotoViewerModel? = PhotoViewerModel(
                items: [group[0], group[1], next], index: 0,
                feed: ThumbnailFeed(
                    cache: ThumbnailCache(namespace: "burst-reread", rootDirectory: Self.cacheRoot("burst-reread")),
                    loader: MetadataEmptyThumbnailLoader()),
                media: FailingMediaProvider(), burstProvider: provider)
            model?.start()
            await model?.burstTask?.value
            if action == .frameMissing { model?.selectBurstIndex(1) }

            var finished: [Bool] = []
            var requested: [PhotoUID] = []
            model?.rereadBurstForTrash { viewer in
                finished.append(viewer.mutations.needsBurstReread)
                viewer.requestTrashChange { photos, _ in requested.append(contentsOf: photos.map(\.uid)) }
            }
            guard let task = model?.burstTask, model?.isLoadingBurst == true else {
                XCTFail("The viewer must start the new read")
                return
            }
            var notifications = started.makeAsyncIterator()
            _ = await notifications.next()
            switch action {
            case .zoom:
                model?.requestOriginal(maxPixelSize: nil)
            case .selectFrame:
                model?.selectBurstIndex(1)
            case .nextPage:
                XCTAssertEqual(model?.selectPage(uid: next.uid), true)
            case .close:
                let closed = model.map(Weak.init)
                let load = model?.loadTask
                model?.stop()
                await load?.value
                model = nil
                XCTAssertNil(closed?.value, "The suspended read must release a closed viewer")
            case .fail, .frameMissing:
                break
            }
            await gate.open()
            await task.value

            switch action {
            case .zoom:
                XCTAssertEqual(finished, [false], "Loading original bytes does not replace the photo")
                XCTAssertEqual(requested, [group[0].uid])
            case .fail, .frameMissing:
                XCTAssertEqual(finished, [true], "The failed answer is reported for the current photo")
                XCTAssertTrue(requested.isEmpty)
                if action == .frameMissing { XCTAssertEqual(model?.current.uid, group[1].uid) }
            case .selectFrame, .nextPage, .close:
                XCTAssertTrue(finished.isEmpty, "\(action) invalidates the first delete tap")
                XCTAssertTrue(requested.isEmpty)
                if action == .selectFrame { XCTAssertEqual(model?.current.uid, group[1].uid) }
            }
            model?.stop()
        }
    }

    @MainActor
    func testViewerDownloadOfAPartlySeededBurstReadsAgainWhenTheGroupAnswerIsIncomplete() async {
        let members = ["a", "b", "c"]
        let complete = members.map { makeItem($0, burstMembers: members) }
        // The page holds two of the three members; the provider answers with no photo, or with
        // the page photo only.
        for (name, answer) in [("empty answer", [PhotoItem]()), ("single-photo answer", [complete[0]])] {
            let model = PhotoViewerModel(
                items: Array(complete.prefix(2)),
                index: 0,
                feed: ThumbnailFeed(
                    cache: ThumbnailCache(
                        namespace: "burst-unconfirmed-download-\(UUID().uuidString)",
                        rootDirectory: Self.cacheRoot("burst-unconfirmed-download")),
                    loader: MetadataEmptyThumbnailLoader()
                ),
                media: FailingMediaProvider(),
                burstProvider: StaticBurstProvider(items: answer)
            )
            model.start()
            defer { model.stop() }
            XCTAssertTrue(model.isLoadingBurst, "opening a partly seeded burst starts its read: \(name)")
            for _ in 0..<200 where model.isLoadingBurst {
                try? await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertFalse(model.isLoadingBurst, name)
            XCTAssertEqual(model.burstItems.count, 2, "the seed stays visible: \(name)")
            model.selectBurstIndex(1)
            XCTAssertFalse(model.canActOnCurrent, "an unconfirmed frame must not be a mutation target")

            // Download hands the page photo, never the two seeded photos, to the export route.
            XCTAssertTrue(model.canDownloadCurrentSelection, name)
            XCTAssertEqual(model.exportItemsForDownload, [complete[0]], name)

            // The same incomplete answer on the export route is a failed read, not one photo.
            let incompleteAgain = await BurstExportExpansion.expand(
                sourceItems: model.exportItemsForDownload,
                preferredSeriesNameSource: model.baseCurrent,
                burstGroupReader: { _ in answer }
            )
            XCTAssertEqual(incompleteAgain, .burstReadFailed(failedSources: [complete[0]]), name)

            // The export route reads the group again and saves the whole burst once it is known.
            let recovered = await BurstExportExpansion.expand(
                sourceItems: model.exportItemsForDownload,
                preferredSeriesNameSource: model.baseCurrent,
                burstGroupReader: { _ in complete }
            )
            XCTAssertEqual(recovered, .success(items: complete, expandedSingleSeries: true), name)
        }
    }

    @MainActor
    func testViewerOfAPhotoWhoseOnlyOtherMemberIsNoFrameDownloadsThePhoto() async {
        // The photo declares itself and the adjustment data of its edit; the read finds one frame.
        let page = makeItem("main", burstMembers: ["main", "edit-data"])
        let loneFrame = makeItem("main", burstMembers: ["main"])
        let model = PhotoViewerModel(
            items: [page],
            index: 0,
            feed: ThumbnailFeed(
                cache: ThumbnailCache(
                    namespace: "burst-lone-frame-\(UUID().uuidString)",
                    rootDirectory: Self.cacheRoot("burst-lone-frame")),
                loader: MetadataEmptyThumbnailLoader()
            ),
            media: FailingMediaProvider(),
            burstProvider: StaticBurstProvider(items: [loneFrame])
        )
        model.start()
        defer { model.stop() }
        await model.burstTask?.value
        XCTAssertFalse(model.isLoadingBurst)
        XCTAssertTrue(model.burstItems.isEmpty, "one frame shows no filmstrip")
        XCTAssertTrue(model.canDownloadCurrentSelection)
        XCTAssertNil(model.mutations.burstMessage)
        XCTAssertEqual(model.exportItemsForDownload, [page])

        let exported = await BurstExportExpansion.expand(
            sourceItems: model.exportItemsForDownload,
            preferredSeriesNameSource: model.baseCurrent,
            burstGroupReader: { _ in [loneFrame] }
        )
        XCTAssertEqual(exported, .success(items: [page], expandedSingleSeries: false))
    }

    @MainActor
    func testReturningToASelectedFrameKeepsTheSeriesAndItsConfirmation() async {
        let b = makeItem("b", burstMembers: [])
        for confirmed in [true, false] {
            let a = makeItem("a", burstMembers: confirmed ? [] : ["a", "b", "c"])
            let provider = SeriesRead(items: [a, confirmed ? b : makeItem("c", burstMembers: [])])
            let model = PhotoViewerModel(
                items: [a, b], index: 0,
                feed: ThumbnailFeed(
                    cache: ThumbnailCache(namespace: UUID().uuidString, rootDirectory: Self.cacheRoot("return")),
                    loader: MetadataEmptyThumbnailLoader()),
                media: FailingMediaProvider(), burstProvider: provider)
            defer { model.stop() }
            model.start()
            if !confirmed {
                model.selectBurstIndex(1)
                XCTAssertFalse(model.canActOnCurrent, "the selected frame has not been confirmed yet")
            }
            for await loading in Observations({ model.isLoadingBurst }) where !loading { break }
            model.selectBurstIndex(1)
            XCTAssertEqual(model.canActOnCurrent, confirmed)
            model.stop()
            model.start()
            XCTAssertFalse(model.isLoadingBurst, "returning does not read a settled series again")
            XCTAssertEqual(model.current, b)
            XCTAssertEqual(model.canActOnCurrent, confirmed)
            XCTAssertEqual(model.exportItemsForDownload, confirmed ? [a, b] : [a])
            for await loading in Observations({ model.isLoadingBurst }) where !loading { break }
            let reads = await provider.reads
            XCTAssertEqual(reads, 1)
        }
    }

    @MainActor
    func testViewerDownloadWaitsWhileTheBurstReadIsInFlight() async {
        let members = ["a", "b", "c"]
        let pages = members.prefix(2).map { makeItem($0, burstMembers: members) }
        let provider = SuspendedBurstProvider()
        let model = PhotoViewerModel(
            items: pages,
            index: 0,
            feed: ThumbnailFeed(
                cache: ThumbnailCache(
                    namespace: "burst-loading-download-\(UUID().uuidString)",
                    rootDirectory: Self.cacheRoot("burst-loading-download")),
                loader: MetadataEmptyThumbnailLoader()
            ),
            media: FailingMediaProvider(),
            burstProvider: provider
        )
        model.start()
        defer { model.stop() }

        XCTAssertTrue(model.isLoadingBurst)
        XCTAssertEqual(model.burstItems.count, 2, "two of three members are seeded")
        model.selectBurstIndex(1)
        model.stop()
        model.start()
        XCTAssertTrue(model.isLoadingBurst, "an interrupted read resumes")
        XCTAssertEqual(model.current, pages[1])
        XCTAssertFalse(model.canActOnCurrent)
        XCTAssertFalse(model.canDownloadCurrentSelection, "a partial filmstrip must not download while it loads")
        XCTAssertEqual(model.exportItemsForDownload, [])
    }

    private func makeItem(_ id: String, burstMembers: [String]) -> PhotoItem {
        PhotoItem(
            uid: PhotoUID(volumeID: "v", nodeID: id),
            captureTime: Date(timeIntervalSince1970: Double(id.unicodeScalars.first?.value ?? 0)),
            mediaType: "image/jpeg",
            tags: [.bursts],
            burstMemberIDs: burstMembers
        )
    }

    private static func cacheRoot(_ prefix: String) -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("EncryptedMemoriesKit-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}

private struct FailingMediaProvider: FullMediaProvider {
    func preview(for uid: PhotoUID) async throws -> Data { throw TestError.unavailable }
    func originalData(for uid: PhotoUID, onProgress: @escaping @Sendable (Double) -> Void) async throws -> Data {
        throw TestError.unavailable
    }
}

private actor SeriesRead: BurstGroupProvider {
    let items: [PhotoItem]
    private(set) var reads = 0
    init(items: [PhotoItem]) { self.items = items }
    func burstGroup(containing uid: PhotoUID) async throws -> [PhotoItem] {
        reads += 1
        return reads == 1 ? items : []
    }
}

private struct StaticBurstProvider: BurstGroupProvider {
    let items: [PhotoItem]
    func burstGroup(containing uid: PhotoUID) async throws -> [PhotoItem] { items }
}

private actor BurstProviderAfterFailure: BurstGroupProvider {
    let items: [PhotoItem]
    let beforeAnswer: @Sendable () async throws -> Void
    private var didFail = false
    init(items: [PhotoItem], beforeAnswer: @escaping @Sendable () async throws -> Void = {}) {
        self.items = items
        self.beforeAnswer = beforeAnswer
    }
    func burstGroup(containing uid: PhotoUID) async throws -> [PhotoItem] {
        guard didFail else {
            didFail = true
            throw TestError.unavailable
        }
        try await beforeAnswer()
        return items
    }
}

/// Never answers until its task is cancelled, so the viewer stays in the loading state.
private struct SuspendedBurstProvider: BurstGroupProvider {
    func burstGroup(containing uid: PhotoUID) async throws -> [PhotoItem] {
        try await Task.sleep(for: .seconds(3600))
        return []
    }
}

private enum TestError: Error {
    case unavailable
}

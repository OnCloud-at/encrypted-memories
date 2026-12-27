import Foundation
import PhotosCore
import ProtonAuth
import Testing
import TimelineCore

@testable import EncryptedMemoriesMobile
@testable import ProtonDriveBackend

/// What a library refresh on iPhone and iPad publishes: nothing for an equal library, the changed photo for a
/// metadata change, nothing without an admitted source inventory, nothing after sign-out, and never a photo that
/// was moved to the trash while the refresh read the library.
@MainActor @Suite struct MobileLibraryRefreshTests {
    @Test(.hostedTimeLimit)
    func anEqualLibraryPublishesNothing() async throws {
        let fixture = try await MobileSignedInFixture(itemsPerSection: 1)
        defer { fixture.removeCache() }
        let model = MobileLibraryModel()
        let sections = fixture.sections
        install(fixture, into: model) { TimelineLoadSnapshot(sections: sections, validationToken: "a") }
        let runtime = await installSourceRuntime(into: model, fixture: fixture, startingWith: .authoritative)
        let timelineRevision = model.timelineRevision
        let gridRevision = model.gridRevision
        let items = model.gridItems

        let outcome = await model.refreshIsolatedLibraryForTesting()

        #expect(outcome == .refreshed(token: "a"))
        #expect(model.timelineRevision == timelineRevision, "An equal library keeps the shown grid and its position")
        #expect(model.gridRevision == gridRevision)
        #expect(model.gridItems == items)
        await runtime.shutdown()
    }

    @Test(.hostedTimeLimit)
    func aMetadataChangeReplacesTheShownPhoto() async throws {
        let fixture = try await MobileSignedInFixture(itemsPerSection: 1)
        defer { fixture.removeCache() }
        let model = MobileLibraryModel()
        let first = fixture.items[0]
        let corrected = PhotoItem(
            uid: first.uid, captureTime: first.captureTime, mediaType: "video/quicktime", tags: [.videos])
        let correctedSections = fixture.sections.map { section in
            TimelineSection(
                id: section.id, date: section.date, title: section.title,
                items: section.items.map { $0.uid == first.uid ? corrected : $0 })
        }
        install(fixture, into: model) { TimelineLoadSnapshot(sections: correctedSections, validationToken: "b") }
        let runtime = await installSourceRuntime(into: model, fixture: fixture, startingWith: .authoritative)
        let timelineRevision = model.timelineRevision
        let gridRevision = model.gridRevision

        let outcome = await model.refreshIsolatedLibraryForTesting()

        #expect(outcome == .refreshed(token: "b"))
        #expect(model.gridItems.map(\.uid) == fixture.items.map(\.uid), "The same photos keep their order")
        #expect(model.gridItems.first { $0.uid == first.uid } == corrected)
        #expect(model.timelineRevision != timelineRevision, "A metadata change publishes a new timeline")
        #expect(model.gridRevision != gridRevision, "The grid rebuilds the changed photo")
        await runtime.shutdown()
    }

    @Test(.hostedTimeLimit)
    func aLibraryWithoutAdmittedSourcesStaysSilent() async throws {
        let fixture = try await MobileSignedInFixture(itemsPerSection: 1)
        defer { fixture.removeCache() }
        let model = MobileLibraryModel()
        let arriving = PhotoItem(
            uid: PhotoUID(volumeID: "fixture-volume", nodeID: "arriving-without-sources"),
            captureTime: .distantPast, mediaType: "image/jpeg")
        let refreshed =
            fixture.sections + [TimelineSection(id: "arriving", date: .distantPast, title: "", items: [arriving])]
        // No source runtime: the source inventory cannot admit the refreshed photos.
        install(fixture, into: model) { TimelineLoadSnapshot(sections: refreshed, validationToken: "b") }
        let loadState = model.loadState
        let timelineRevision = model.timelineRevision

        let outcome = await model.refreshIsolatedLibraryForTesting()

        #expect(outcome == .retry, "The monitor tries again later")
        #expect(!model.items.contains { $0.uid == arriving.uid }, "An unadmitted inventory never reaches the grid")
        #expect(model.timelineRevision == timelineRevision)
        #expect(model.loadState == loadState, "A failed background refresh shows nothing")
    }

    @Test(.hostedTimeLimit)
    func aRefreshThatEndsAfterSignOutPublishesNothing() async throws {
        let fixture = try await MobileSignedInFixture(itemsPerSection: 1)
        defer { fixture.removeCache() }
        let model = MobileLibraryModel()
        let read = HeldLibraryRead(snapshot: TimelineLoadSnapshot(sections: fixture.sections, validationToken: "b"))
        install(fixture, into: model) { await read.load() }
        let runtime = await installSourceRuntime(into: model, fixture: fixture, startingWith: .authoritative)
        let refresh = Task { await model.refreshIsolatedLibraryForTesting() }
        #expect(try await pollUntil { await read.isHeld })

        model.configure(session: nil, store: SessionKeychainStore())
        #expect(model.items.isEmpty)
        let timelineRevision = model.timelineRevision
        await read.release()

        #expect(await refresh.value == .retry)
        #expect(model.items.isEmpty, "The signed-out account shows no photos of the earlier one")
        #expect(model.timelineRevision == timelineRevision)
        #expect(model.backend == nil)
        await runtime.shutdown()
        await fixture.feed.stopPrefetch()
    }

    @Test(.hostedTimeLimit)
    func aCollectionRefreshKeepsHiddenPhotosOutOfTheDeleteQuestion() {
        let visible = PhotoItem(
            uid: PhotoUID(volumeID: "fixture", nodeID: "shown"),
            captureTime: .distantPast, mediaType: "image/jpeg")
        let hidden = PhotoUID(volumeID: "fixture", nodeID: "no-longer-shown")
        let snapshot = TimelineSnapshot(orderedItems: [visible])
        let model = MobileLibraryModel()
        let selection = MobileGridSelectionController()
        selection.toggleMode(reduceMotion: true)

        selection.replace(with: [visible.uid, hidden])
        selection.requestTrash(in: model, shownIn: snapshot)
        #expect(selection.selected == [visible.uid])
        #expect(selection.trashRequest?.uids == [visible.uid])
        #expect(selection.trashRequest?.count == 1)
        #expect(selection.trashRequest?.title == L10n.deleteTitle(items: [visible]))

        selection.trashRequest = nil
        selection.replace(with: [hidden])
        selection.requestTrash(in: model, shownIn: snapshot)
        #expect(selection.selected.isEmpty)
        #expect(selection.trashRequest == nil)
    }

    @Test(.hostedTimeLimit)
    func aPhotoTrashedDuringARefreshStaysHidden() async throws {
        let fixture = try await MobileSignedInFixture(itemsPerSection: 1)
        defer { fixture.removeCache() }
        let model = MobileLibraryModel()
        let trashed = fixture.items[0].uid
        // The refresh read the library before the trash reached the server, so it still lists the photo.
        let read = HeldLibraryRead(snapshot: TimelineLoadSnapshot(sections: fixture.sections, validationToken: "b"))
        install(fixture, into: model) { await read.load() }
        let runtime = await installSourceRuntime(into: model, fixture: fixture, startingWith: .authoritative)
        let refresh = Task { await model.refreshIsolatedLibraryForTesting() }
        #expect(try await pollUntil { await read.isHeld })

        let selection = MobileGridSelectionController()
        selection.toggleMode(reduceMotion: true)
        selection.replace(with: [trashed])
        selection.requestTrash(in: model)
        // SwiftUI can dismiss the alert and change the selection before its task runs.
        if let request = selection.trashRequest {
            selection.trashRequest = nil
            selection.replace(with: Set(fixture.items.dropFirst().map(\.uid)))
            selection.performTrash(request, in: model)
            await selection.trashTask?.value
            #expect(selection.actionError == nil)
        } else {
            Issue.record("The selected photo must offer a trash confirmation")
        }
        #expect(!model.items.contains { $0.uid == trashed })
        await read.release()
        _ = await refresh.value

        #expect(!model.items.contains { $0.uid == trashed }, "An older listing never brings a trashed photo back")
        #expect(model.items.count == fixture.items.count - 1)
        await runtime.shutdown()
    }

    #if DEBUG
        @Test(.hostedTimeLimit)
        func aSavedLibraryKeepsTheActivityPillUntilTheLaunchRefreshEnds() async throws {
            let fixture = try await MobileSignedInFixture(itemsPerSection: 1)
            defer { fixture.removeCache() }
            let saved = Array(fixture.sections.dropLast())
            try #require(!saved.isEmpty, "SETUP: the saved library lacks the newest photos")
            let read = HeldLibraryRead(
                snapshot: TimelineLoadSnapshot(sections: fixture.sections, validationToken: "fixture"))
            let backend = MobileFixtureBackend(
                sections: fixture.sections, thumbnails: fixture.backend.thumbnails,
                timelineLoader: { await read.load() },
                cachedTimelineLoader: { CachedTimelineSnapshot(sections: saved, validationToken: "saved") })
            let model = MobileLibraryModel()
            fixture.install(
                into: model, backend: backend, sections: [], thumbnailFeed: fixture.feed,
                thumbnailCache: fixture.cache)
            model.setApplicationActive(false)
            let runtime = await installSourceRuntime(into: model, fixture: fixture)
            let loading = Task { await model.loadIsolatedInitialTimelineForTesting(repository: backend) }
            try #require(try await pollUntil { await read.isHeld }, "SETUP: the listing is held")
            #expect(Set(model.gridItems.map(\.uid)) == Set(saved.flatMap(\.items).map(\.uid)))
            // The saved photos have their thumbnails: the thumbnail work ends, and only the launch refresh remains.
            try #require(
                try await pollUntil { !model.isBackgroundLoading },
                "SETUP: no thumbnail work holds the pill")
            #expect(
                try await pollUntil { model.showsRefreshActivity },
                "A saved library on screen is not yet current")
            #expect(!model.isBackgroundLoading)
            #expect(await read.isHeld, "The listing still runs")
            #expect(MobileTimelineSurface.library.presentsActivityBanner(connectivity: .hidden, library: model))
            #expect(
                !MobileTimelineSurface.search.presentsActivityBanner(connectivity: .hidden, library: model),
                "The search surface does not show the library notice")

            await read.release()
            await loading.value
            #expect(Set(model.gridItems.map(\.uid)) == Set(fixture.items.map(\.uid)))
            #expect(!model.showsRefreshActivity, "The launch refresh ends with the listing")
            #expect(
                try await pollUntil {
                    !MobileTimelineSurface.library.presentsActivityBanner(connectivity: .hidden, library: model)
                }, "The pill ends when the library is current")
            await runtime.shutdown()
            await fixture.feed.stopPrefetch()
        }
    #endif

    private func install(
        _ fixture: MobileSignedInFixture, into model: MobileLibraryModel,
        timeline: @escaping @Sendable () async throws -> TimelineLoadSnapshot
    ) {
        fixture.install(
            into: model,
            backend: MobileFixtureBackend(
                sections: fixture.sections, thumbnails: fixture.backend.thumbnails, timelineLoader: timeline),
            sections: fixture.sections, thumbnailFeed: fixture.feed, thumbnailCache: fixture.cache)
    }
}

/// A library read that waits until the test releases it.
private actor HeldLibraryRead {
    let snapshot: TimelineLoadSnapshot
    private(set) var isHeld = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    init(snapshot: TimelineLoadSnapshot) { self.snapshot = snapshot }

    func load() async -> TimelineLoadSnapshot {
        if !released {
            isHeld = true
            await withCheckedContinuation { continuation = $0 }
            isHeld = false
        }
        return snapshot
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

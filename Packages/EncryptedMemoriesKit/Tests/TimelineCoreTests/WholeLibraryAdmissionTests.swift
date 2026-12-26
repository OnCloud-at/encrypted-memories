import Foundation
import MediaByteCache
import Observation
import PhotosCore
import Testing

@testable import MediaFeedCore
@testable import TimelineCore

/// A host that admits the source inventory before publication (iPhone and iPad) sees a whole-library listing only
/// after the admission accepted it. A refused or superseded listing shows nothing; only a refused first load fails it,
/// and a refresh stays silent.
@Suite @MainActor struct WholeLibraryAdmissionTests {
    enum Return: CaseIterable, Sendable { case overdue, duringProbe, interrupted }

    @Test(.timeLimit(.minutes(1)), arguments: Return.allCases)
    func returningToAChangedLibraryShowsActivityOnlyForTheLoadAndItsMinimumTime(path: Return) async throws {
        let fixture = try await AdmissionFixture(
            answers: [.accepted, .accepted, path == .interrupted ? .rejected : .accepted],
            cached: true, holdsListing: true, validatesCache: true)
        let timeline = fixture.timeline
        await timeline.load()
        let added = admissionItem("arriving")
        await fixture.library.add(added)
        let clock = TimelineRefreshTestClock()
        timeline.refreshActivityClock = clock.dependency
        let monitor = LibraryChangeMonitor(clock: clock.dependency)
        let load: @MainActor @Sendable () async -> LibraryChangeRefreshOutcome = {
            var handedOff = false
            let result = await timeline.refreshLibraryInBackground(afterChangeFrom: monitor) { uids in
                handedOff = timeline.showsRefreshActivity && uids == [added.uid]
            }
            if path == .duringProbe { #expect(handedOff, "Thumbnail work takes over before the hint ends") }
            return result.monitorOutcome
        }
        if path == .interrupted {
            await monitor.restart(
                provider: fixture.library, returningFromBackground: true, initialToken: "older", onChange: load)
            try #require(await clock.waitForSleepCount(1))
            clock.advance(by: .seconds(2))
            await monitor.stop()
            await monitor.restart(provider: fixture.library, onChange: load)
            try #require(await clock.waitForSleepCount(2))
            clock.advance(by: .seconds(3))
        } else {
            await monitor.setWindowInFront(false)
            await monitor.start(
                provider: fixture.library, initialToken: "older",
                holdRefresh: {
                    if path == .duringProbe { await monitor.setWindowInFront(true) }
                    return false
                }, onChange: load)
            try #require(await clock.waitForSleepCount(1))
            #expect(clock.requestedSleeps == [.seconds(60)])
            clock.advance(by: path == .overdue ? .seconds(10) : .seconds(60))
            if path == .overdue {
                #expect(!timeline.showsRefreshActivity)
                await monitor.setWindowInFront(true)
            }
        }
        await fixture.library.waitForHeldListing()
        #expect(timeline.showsRefreshActivity)
        if path != .overdue { clock.advance(by: .seconds(2)) }
        #expect(timeline.showsRefreshActivity)
        await fixture.library.releaseListing()
        try #require(await clock.waitForSleepCount(path == .duringProbe ? 2 : 3))
        #expect(timeline.showsRefreshActivity == (path == .overdue))
        if path == .overdue {
            await withCheckedContinuation { hidden in
                withObservationTracking {
                    _ = timeline.showsRefreshActivity
                } onChange: {
                    hidden.resume()
                }
                clock.advance(by: .seconds(1))
            }
            #expect(!timeline.showsRefreshActivity)
        }
        await monitor.stop()
        await fixture.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func aRefusedFirstListingShowsNothingAndFailsTheFirstLoad() async throws {
        let fixture = try await AdmissionFixture(answers: [.rejected])
        await fixture.timeline.load()

        #expect(fixture.timeline.wholeLibraryUIDs.isEmpty, "A refused listing never reaches the grid")
        #expect(fixture.timeline.initialLibraryLoadState.failure != nil)
        #expect(fixture.admitter.authorities == [.authoritative])
        await fixture.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func aSupersededFirstListingShowsNothingAndReportsNoFailure() async throws {
        let fixture = try await AdmissionFixture(answers: [.superseded])
        await fixture.timeline.load()

        #expect(fixture.timeline.wholeLibraryUIDs.isEmpty)
        #expect(fixture.timeline.initialLibraryLoadState.failure == nil)
        #expect(fixture.timeline.initialLibraryChangeToken == "", "An unpublished listing cannot seed the monitor")
        #expect(await fixture.support.librarySnapshot(now: Date()).lastListingOutcome == .superseded)
        await fixture.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func aSavedListingIsAdmittedAsCachedBeforeTheCurrentOne() async throws {
        let fixture = try await AdmissionFixture(answers: [.accepted, .accepted], cached: true)
        await fixture.timeline.load()

        #expect(fixture.admitter.authorities == [.cached, .authoritative])
        #expect(fixture.timeline.wholeLibraryUIDs == fixture.library.uids)
        let support = await fixture.support.librarySnapshot(now: Date())
        #expect(support.lastListingOutcome == .published)
        #expect(support.shownAuthority == .authoritative)
        #expect(support.launchListingMs != nil)
        await fixture.close()
    }

    /// The whole library names the start of the complete listing that it shows; the pending grid needs it to prove that
    /// Proton lacks a photo. A listing that the sources do not admit names nothing, and a publication without a listing
    /// names no start.
    @Test(.timeLimit(.minutes(1)))
    func theWholeLibraryNamesTheStartOfTheCompleteListingThatItShows() async throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let superseded = try await AdmissionFixture(answers: [.superseded])
        await superseded.library.setListingStart(start)
        await superseded.timeline.load()
        #expect(superseded.timeline.wholeLibraryListingStartedAt == nil)
        await superseded.close()

        let fixture = try await AdmissionFixture(answers: [.accepted, .accepted])
        await fixture.library.setListingStart(start)
        await fixture.timeline.load()
        #expect(fixture.timeline.wholeLibraryListingStartedAt == start)

        // A rebuild from the local store lists nothing.
        await fixture.library.setListingStart(nil)
        await fixture.library.add(admissionItem("refresh-arriving"))
        let result = await fixture.timeline.refreshLibrary()
        #expect(result.failureReason == nil)
        #expect(fixture.timeline.wholeLibraryListingStartedAt == nil)
        await fixture.close()
    }

    /// A listing that is shown before its proof is complete (after a lost event history) is a library that can still lag
    /// the server. The sources admit it like the saved library, which deletes no thumbnail, search entry or saved
    /// place; the launch line ends all the same, because the person sees the library.
    @Test(.timeLimit(.minutes(1)))
    func anUnprovenListingIsShownAsTheSavedLibraryAndEndsTheLaunchLine() async throws {
        let fixture = try await AdmissionFixture(answers: [.accepted, .accepted], cached: true)
        await fixture.library.setProven(false)
        await fixture.timeline.load()

        #expect(fixture.admitter.authorities == [.cached, .cached], "nothing authorizes a deletion")
        #expect(fixture.timeline.wholeLibraryUIDs == fixture.library.uids, "the listing is shown")
        #expect(fixture.timeline.wholeLibraryInventoryAuthority == .cached)
        #expect(!fixture.timeline.libraryAwaitsConfirmation, "the line ends")
        #expect(fixture.timeline.wholeLibraryLocationRevision == nil, "no saved place is pruned")
        await fixture.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func theProvenListingThatFollowsIsAdmittedAsAuthoritative() async throws {
        let fixture = try await AdmissionFixture(answers: Array(repeating: .accepted, count: 5), cached: true)
        await fixture.library.setProven(false)
        await fixture.timeline.load()

        // A second listing that differs is shown, and it is still not confirmed.
        await fixture.library.add(admissionItem("corrected"))
        #expect(await fixture.timeline.refreshLibrary().failureReason == nil)
        #expect(fixture.timeline.wholeLibraryInventoryAuthority == .cached)
        #expect(fixture.timeline.wholeLibraryUIDs.contains(admissionItem("corrected").uid))

        // A listing that equals the shown library changes nothing, and it is still not confirmed.
        #expect(await fixture.timeline.refreshLibrary().failureReason == nil)
        #expect(fixture.timeline.wholeLibraryInventoryAuthority == .cached)
        #expect(fixture.timeline.wholeLibraryLocationRevision == nil)

        await fixture.library.setProven(true)
        #expect(await fixture.timeline.refreshLibrary().failureReason == nil)
        #expect(fixture.admitter.authorities == [.cached, .cached, .cached, .cached, .authoritative])
        #expect(fixture.timeline.wholeLibraryInventoryAuthority == .authoritative)
        #expect(fixture.timeline.wholeLibraryLocationRevision != nil, "the proven library is known for location work")
        await fixture.close()
    }

    /// The listing of the first load settles the whole library while another route is shown. It is still a library that
    /// can lag the server, so it is admitted like the saved library, and the launch line ends. The host that has no
    /// source inventory (macOS) takes the authority of this model straight, so the model itself must not confirm it.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func anUnprovenListingThatSettlesDuringARouteSwitchIsNotConfirmed(admits: Bool) async throws {
        let fixture = try await AdmissionFixture(
            answers: [.accepted, .accepted], cached: true, holdsListing: true, admits: admits)
        await fixture.library.setProven(false)
        let loading = Task { await fixture.timeline.load() }
        await fixture.library.waitForHeldListing()
        await fixture.timeline.select(PhotoFilter.album(id: "other", title: "Other"))
        await fixture.library.releaseListing()
        await loading.value

        #expect(fixture.timeline.wholeLibraryInventoryAuthority == .cached)
        #expect(fixture.timeline.wholeLibraryUIDs == fixture.library.uids, "the library is known for the viewer")
        #expect(fixture.timeline.wholeLibraryLocationRevision == nil, "no saved place is pruned")
        #expect(fixture.timeline.launchRefreshRetired, "the line ends")
        if admits { #expect(fixture.admitter.authorities == [.cached, .cached]) }
        await fixture.close()
    }

    /// The read for the Map and the album picker under another route has the same rule.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func anUnprovenListingThatThePickerReadsIsNotConfirmed(admits: Bool) async throws {
        let fixture = try await AdmissionFixture(
            answers: Array(repeating: .accepted, count: 6), cached: true, admits: admits)
        await fixture.library.setProven(false)
        await fixture.timeline.load()
        await fixture.timeline.select(PhotoFilter.album(id: "other", title: "Other"))

        _ = await fixture.timeline.loadWholeLibraryIfNeeded()

        #expect(fixture.timeline.wholeLibraryInventoryAuthority == .cached)
        #expect(fixture.timeline.wholeLibraryLocationRevision == nil, "no saved place is pruned")
        if admits { #expect(Set(fixture.admitter.authorities) == [.cached], "nothing authorizes a deletion") }
        await fixture.close()
    }

    /// While the library waits between two unproven listings, only an automatic reload waits.
    @Test(.timeLimit(.minutes(1)))
    func aPersonGetsTheLibraryAtOnceWhileAutomaticReloadsWait() async throws {
        let fixture = try await AdmissionFixture(answers: [], cached: true)
        let timeline = fixture.timeline
        await fixture.library.setProven(false)
        await fixture.library.setWaitsBetweenListings()
        func add(_ name: String) async -> PhotoUID {
            await fixture.library.add(admissionItem(name))
            return admissionItem(name).uid
        }

        let beforeStart = await add("before-start")
        await timeline.load()
        #expect(timeline.wholeLibraryUIDs.contains(beforeStart) && timeline.initialLibraryLoadState.failure == nil)

        let beforeRefresh = await add("before-refresh")
        #expect(await timeline.refreshLibraryInBackground().failureReason == .pendingInventoryVisibility)
        await timeline.reloadAfterConnectionReturned()
        #expect(!timeline.wholeLibraryUIDs.contains(beforeRefresh) && timeline.initialLibraryLoadState.failure == nil)
        #expect(await timeline.refreshLibrary().failureReason == nil)
        #expect(timeline.wholeLibraryUIDs.contains(beforeRefresh))

        // The album picker over All Photos and over another route.
        let beforePicker = await add("before-picker")
        #expect(await timeline.loadWholeLibraryIfNeeded() == nil)
        #expect(timeline.wholeLibraryUIDs.contains(beforePicker))
        await timeline.select(.trash)
        let beforeSecondPicker = await add("before-second-picker")
        #expect(await timeline.loadWholeLibraryIfNeeded() == nil)
        #expect(timeline.wholeLibraryUIDs.contains(beforeSecondPicker))
        await fixture.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func anUnprovenListingDoesNotLowerAConfirmedLibrary() async throws {
        let fixture = try await AdmissionFixture(answers: [.accepted, .accepted])
        await fixture.timeline.load()
        let shown = fixture.timeline.wholeLibraryUIDs
        await fixture.library.add(admissionItem("lagging"))
        await fixture.library.setProven(false)

        let result = await fixture.timeline.refreshLibrary()

        #expect(result.failureReason == .superseded)
        #expect(fixture.timeline.wholeLibraryUIDs == shown)
        #expect(fixture.timeline.wholeLibraryInventoryAuthority == .authoritative)
        #expect(fixture.admitter.authorities == [.authoritative], "the unproven listing was not even offered")
        await fixture.close()
    }

    @Test(.timeLimit(.minutes(1)), arguments: [TimelineViewModel.WholeLibraryAdmission.rejected, .superseded])
    func aRefreshThatTheSourcesDoNotAdmitShowsNothingAndStaysSilent(
        answer: TimelineViewModel.WholeLibraryAdmission
    ) async throws {
        let fixture = try await AdmissionFixture(answers: [.accepted, answer])
        await fixture.timeline.load()
        let shown = fixture.timeline.wholeLibraryUIDs
        let loadState = fixture.timeline.initialLibraryLoadState
        await fixture.library.add(admissionItem("refresh-arriving"))

        let result = await fixture.timeline.refreshLibrary()

        #expect(result.failureReason == (answer == .rejected ? .other : .superseded))
        #expect(fixture.timeline.wholeLibraryUIDs == shown, "The listing that the sources did not admit stays hidden")
        #expect(fixture.timeline.initialLibraryLoadState == loadState, "A background refresh shows no failure")
        await fixture.close()
    }

    @Test(.timeLimit(.minutes(1)), arguments: [TimelineViewModel.WholeLibraryAdmission.rejected, .superseded])
    func theNextRefreshSettlesAFirstLoadThatShowedNothing(
        firstAnswer: TimelineViewModel.WholeLibraryAdmission
    ) async throws {
        let fixture = try await AdmissionFixture(answers: [firstAnswer, .accepted])
        await fixture.timeline.load()
        #expect(fixture.timeline.wholeLibraryUIDs.isEmpty)

        let result = await fixture.timeline.refreshLibrary()

        #expect(result.failureReason == nil)
        #expect(fixture.timeline.wholeLibraryUIDs == fixture.library.uids)
        #expect(fixture.timeline.initialLibraryLoadState.failure == nil, "A refused first load recovers")
        #expect(
            fixture.timeline.initialLibraryLoadState.knownCount == fixture.library.uids.count,
            "The library leaves the preparing state with the refreshed count")
        await fixture.close()
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func pendingPhotosShowAfterAFailedFirstLoadAndAnEmptyRefresh(withPendingPhotos: Bool) async throws {
        // macOS passes no admitter. The first listing fails; the next one is an authoritative empty library.
        let fixture = try await AdmissionFixture(
            answers: [], photoCount: 0, failsFirstListing: true, admits: false)
        await fixture.timeline.load()
        #expect(fixture.timeline.initialLibraryLoadState.failure != nil)
        let pending = admissionItem("pending-after-failure")
        if withPendingPhotos {
            fixture.timeline.setPendingPresentation(
                PendingTimelinePresentation(
                    revision: 1, membershipRevision: 1,
                    snapshot: TimelineContentProjection(sections: admissionSections([pending])).snapshot,
                    localUIDs: [pending.uid], favoriteIntents: [:], uploadBadges: .empty, isCanonical: false))
        }

        _ = await fixture.timeline.refreshLibrary()

        #expect(fixture.timeline.initialLibraryLoadState == .empty)
        #expect(fixture.timeline.showsPendingPhotos == withPendingPhotos)
        if withPendingPhotos {
            if case .loaded(let sections) = fixture.timeline.gridState {
                #expect(sections.map(\.id) == ["pending-presentation"])
                #expect(sections.flatMap(\.items) == [pending])
            } else {
                Issue.record("The pending photos replace the failed grid")
            }
        } else if case .empty = fixture.timeline.gridState {
            // The authoritative empty result replaces the failed grid without pending photos too.
        } else {
            Issue.record("The authoritative empty grid replaces the failed grid")
        }
        await fixture.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func unchangedNonEmptyContentRecoversAfterAContentFailure() async throws {
        let fixture = try await AdmissionFixture(answers: [], admits: false)
        await fixture.timeline.load()
        let shown = fixture.timeline.wholeLibraryTimeline
        #expect(!shown.items.isEmpty)
        fixture.timeline.reportInitialContentFailure()
        #expect(fixture.timeline.initialLibraryLoadState.failure != nil)
        if case .failed = fixture.timeline.gridState {
        } else {
            Issue.record("The content failure must reach the grid before the refresh")
        }

        let result = await fixture.timeline.refreshLibrary()

        #expect(result.failureReason == nil)
        #expect(fixture.timeline.initialLibraryLoadState.failure == nil)
        if case .loaded(let sections) = fixture.timeline.gridState {
            #expect(sections.flatMap(\.items) == shown.items)
        } else {
            Issue.record("The unchanged non-empty listing replaces the failed grid")
        }
        await fixture.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func aRefusedSavedListingDoesNotPublishOrReadTheServer() async throws {
        let fixture = try await AdmissionFixture(answers: [.rejected], cached: true)
        await fixture.timeline.load()

        #expect(fixture.timeline.wholeLibraryUIDs.isEmpty)
        #expect(fixture.timeline.initialLibraryLoadState.failure != nil)
        #expect(fixture.admitter.authorities == [.cached], "A refused saved listing ends this first load")
        #expect(await fixture.library.fullLoads == 0)
        await fixture.close()
    }

    @Test(.timeLimit(.minutes(1)), arguments: AdmissionPhase.allCases)
    func anAdmissionOvertakenByANewerPublicationPublishesNothing(phase: AdmissionPhase) async throws {
        let fixture = try await AdmissionFixture(
            answers: [], cached: phase == .cached || phase == .validated, validatesCache: phase == .validated)
        if phase == .refresh { await fixture.timeline.load() }
        fixture.admitter.holdAdmission(after: phase == .validated ? 1 : 0)
        let older = Task {
            if phase == .refresh {
                return await fixture.timeline.refreshLibrary().failureReason
            }
            await fixture.timeline.load()
            return Optional<TimelineRefreshFailureReason>.none
        }
        let admitter = fixture.admitter
        guard await waitUntil(timeout: .seconds(5), { await admitter.isHolding }) else {
            Issue.record("The source admission did not reach its hold")
            fixture.admitter.release()
            _ = await older.value
            await fixture.close()
            return
        }
        let arriving = admissionItem("newer-publication")
        await fixture.library.add(arriving)
        let newer = await fixture.timeline.refreshLibrary()
        #expect(newer.failureReason == nil)
        let revision = fixture.timeline.wholeLibraryContentRevision
        let shown = fixture.timeline.wholeLibraryUIDs
        #expect(shown.contains(arriving.uid))

        fixture.admitter.release()
        let oldFailure = await older.value

        #expect(fixture.timeline.wholeLibraryUIDs == shown)
        #expect(
            fixture.timeline.wholeLibraryContentRevision == revision,
            "The older admission publishes no intermediate content")
        #expect(fixture.timeline.wholeLibraryInventoryAuthority == .authoritative)
        if phase == .refresh { #expect(oldFailure == .superseded) }
        await fixture.close()
    }

    #if DEBUG
        @Test(.timeLimit(.minutes(1)))
        func aTrashProjectionKeepsARouteEntryThatLoadedWhileItRan() async throws {
            let fixture = try await AdmissionFixture(answers: [.accepted], photoCount: 3)
            await fixture.timeline.load()
            fixture.timeline.markInitialContentReady()

            // While the trash projection is computing, a person opens another album, so that route's
            // sections enter the cache before the projection writes.
            let rival = PhotoFilter.album(id: "rival", title: "Rival")
            var gated = true
            fixture.timeline.afterProjectionComputedForTesting = {
                guard gated else { return }
                gated = false
                await fixture.timeline.select(rival)
            }

            let victim = try #require(fixture.timeline.wholeLibraryUIDs.first)
            await fixture.timeline.commitTrash(uids: [victim])

            // The projection may only replace the routes it projected; the album the person opened keeps
            // its cached entry.
            #expect(fixture.timeline.filterCacheForTesting.routes.contains(rival))
            await fixture.close()
        }

        @Test(.timeLimit(.minutes(1)))
        func aTrashProjectionKeepsARouteEntryThatARefreshStoredWhileItRan() async throws {
            let fixture = try await AdmissionFixture(answers: [.accepted], photoCount: 3)
            await fixture.timeline.load()
            fixture.timeline.markInitialContentReady()
            let album = PhotoFilter.album(id: "album", title: "Album")
            let member = admissionItem("album-member")
            await fixture.library.setItems([member], for: album)
            await fixture.timeline.select(album)
            #expect(fixture.timeline.filterCacheForTesting.snapshot(for: album)?.flatMap(\.items) == [member])

            // While the trash projection is computing, a photo arrives in the open album and a refresh reads it.
            let arriving = admissionItem("album-arrival")
            var gated = true
            fixture.timeline.afterProjectionComputedForTesting = {
                guard gated else { return }
                gated = false
                await fixture.library.setItems([member, arriving], for: album)
                await fixture.timeline.refreshLibrary()
            }

            let victim = try #require(fixture.timeline.wholeLibraryUIDs.first)
            await fixture.timeline.commitTrash(uids: [victim])

            // The projection removes the trashed photo from the refreshed entry instead of restoring the older one.
            let cached = fixture.timeline.filterCacheForTesting.snapshot(for: album)?.flatMap(\.items).map(\.uid)
            #expect(cached == [member.uid, arriving.uid])
            await fixture.close()
        }

        @Test(.timeLimit(.minutes(1)))
        func aRestoreProjectionKeepsATrashEntryThatARefreshStoredWhileItRan() async throws {
            let fixture = try await AdmissionFixture(answers: [.accepted], photoCount: 3)
            await fixture.timeline.load()
            fixture.timeline.markInitialContentReady()
            let restored = admissionItem("trashed-restored")
            let kept = admissionItem("trashed-kept")
            await fixture.library.setItems([restored, kept], for: .trash)
            await fixture.timeline.select(.trash)

            // While the restore projection is computing, another photo arrives in Recently Deleted and a refresh
            // reads it.
            let arriving = admissionItem("trashed-arrival")
            var gated = true
            fixture.timeline.afterProjectionComputedForTesting = {
                guard gated else { return }
                gated = false
                await fixture.library.setItems([restored, kept, arriving], for: .trash)
                await fixture.timeline.refreshLibrary()
            }

            await fixture.timeline.commitRestore([restored])

            // The projection removes the restored photo from the refreshed entry instead of restoring the older one.
            let cached = fixture.timeline.filterCacheForTesting.snapshot(for: .trash)?.flatMap(\.items).map(\.uid)
            #expect(cached.map(Set.init) == [kept.uid, arriving.uid])
            await fixture.close()
        }

        @Test(.timeLimit(.minutes(1)))
        func aTrashProjectionKeepsATrashThatWasEmptiedWhileItRan() async throws {
            let fixture = try await AdmissionFixture(answers: [.accepted], photoCount: 3)
            await fixture.timeline.load()
            fixture.timeline.markInitialContentReady()
            let emptied = admissionItem("trashed-emptied")
            await fixture.library.setItems([emptied], for: .trash)
            await fixture.timeline.select(.trash)

            // While the trash projection is computing, the person empties Recently Deleted.
            var gated = true
            fixture.timeline.afterProjectionComputedForTesting = {
                guard gated else { return }
                gated = false
                fixture.timeline.commitEmptyTrash([emptied.uid])
            }

            let victim = try #require(fixture.timeline.wholeLibraryUIDs.first)
            await fixture.timeline.commitTrash(uids: [victim])

            // Recently Deleted holds only the newly trashed photo; the emptied one does not come back.
            let cached = fixture.timeline.filterCacheForTesting.snapshot(for: .trash)?.flatMap(\.items).map(\.uid)
            #expect(cached == [victim])
            await fixture.close()
        }
    #endif

    #if DEBUG
        @Test func cancellingTheRuntimeStopsACrawlStartThatHasNotReachedTheFeed() async throws {
            let fixture = try await AdmissionFixture(answers: [], enablesCrawl: true)
            let timeline = fixture.timeline
            // The first publication creates the crawl start in the same main-actor turn. The cancellation is queued at
            // that publication, so it runs before the crawl start resumes after sorting the photos.
            withObservationTracking {
                _ = timeline.wholeLibraryUIDs
            } onChange: {
                Task { @MainActor in timeline.cancelLoadAndCrawlStart() }
            }
            await timeline.load()
            await timeline.waitForWholeLibraryCrawlStart()

            #expect(timeline.wholeLibraryUIDs.count == 4, "The first listing was published")
            #expect(await fixture.feed.workerStartCountForTesting() == 0, "No crawl starts on a retired runtime's feed")
            await fixture.close()
        }
    #endif

    @Test(.timeLimit(.minutes(1)))
    func trashingTheLastPhotoEmptiesTheLoadState() async throws {
        let fixture = try await AdmissionFixture(answers: [.accepted], photoCount: 1)
        await fixture.timeline.load()
        fixture.timeline.markInitialContentReady()

        await fixture.timeline.commitTrash(uids: Set(fixture.timeline.wholeLibraryUIDs))

        #expect(fixture.timeline.wholeLibraryUIDs.isEmpty)
        #expect(fixture.timeline.initialLibraryLoadState == .empty, "An emptied library shows its empty state")
        await fixture.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func pendingPhotosWaitWhileASavedEmptyLibraryIsChecked() async throws {
        let fixture = try await AdmissionFixture(answers: [.accepted], photoCount: 0, cached: true, holdsListing: true)
        let loading = Task { await fixture.timeline.load() }
        let library = fixture.library
        #expect(await waitUntil(timeout: .seconds(5)) { await library.isHoldingListing })
        let pending = admissionItem("pending-local")
        fixture.timeline.setPendingPresentation(
            PendingTimelinePresentation(
                revision: 1, membershipRevision: 1,
                snapshot: TimelineContentProjection(sections: admissionSections([pending])).snapshot,
                localUIDs: [pending.uid], favoriteIntents: [:], uploadBadges: .empty, isCanonical: false))

        #expect(!fixture.timeline.showsPendingPhotos, "Pending photos wait for the Proton library")
        await fixture.library.releaseListing()
        await loading.value
        await fixture.close()
    }
}

private func admissionItem(_ id: String) -> PhotoItem {
    PhotoItem(
        uid: PhotoUID(volumeID: "admission", nodeID: id), captureTime: Date(timeIntervalSince1970: 1_700_000_000),
        mediaType: "image/jpeg")
}

private func admissionSections(_ items: [PhotoItem]) -> [TimelineSection] {
    items.isEmpty ? [] : [TimelineSection(id: "admission", date: items[0].captureTime, title: "", items: items)]
}

enum AdmissionPhase: CaseIterable, Sendable, Equatable { case cached, validated, initial, refresh }

@MainActor private final class AdmissionAnswers {
    private var answers: [TimelineViewModel.WholeLibraryAdmission]
    private(set) var authorities: [SourceInventoryAuthority] = []

    init(_ answers: [TimelineViewModel.WholeLibraryAdmission]) { self.answers = answers }

    private var admissionsBeforeHold: Int?
    private var held: CheckedContinuation<Void, Never>?

    func holdAdmission(after count: Int) { admissionsBeforeHold = count }
    func release() {
        held?.resume()
        held = nil
    }
    var isHolding: Bool { held != nil }

    func admit(
        _ items: [PhotoItem], _ authority: SourceInventoryAuthority
    ) async -> TimelineViewModel.WholeLibraryAdmission {
        authorities.append(authority)
        if let count = admissionsBeforeHold {
            admissionsBeforeHold = count == 0 ? nil : count - 1
            if count == 0 { await withCheckedContinuation { held = $0 } }
        }
        return answers.isEmpty ? .accepted : answers.removeFirst()
    }
}

@MainActor private struct AdmissionFixture {
    let directory: URL
    let library: AdmissionLibrary
    let feed: ThumbnailFeedCore
    let admitter: AdmissionAnswers
    let timeline: TimelineViewModel
    let support = SupportDiagnosticsSources()

    init(
        answers: [TimelineViewModel.WholeLibraryAdmission], photoCount: Int = 4, cached: Bool = false,
        holdsListing: Bool = false, failsFirstListing: Bool = false, admits: Bool = true, enablesCrawl: Bool = false,
        validatesCache: Bool = false
    ) async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("admission-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let items = (0..<photoCount).map { admissionItem("photo-\($0)") }
        library = AdmissionLibrary(
            items: items, cached: cached, holdsListing: holdsListing, failsFirstListing: failsFirstListing,
            validatesCache: validatesCache)
        feed = ThumbnailFeedCore(cache: ThumbnailCache(rootDirectory: directory), loader: NoThumbnails())
        // Most tests check publication only; no thumbnail work runs there.
        if !enablesCrawl { await feed.setPrefetchEnabled(false) }
        let admitter = AdmissionAnswers(answers)
        self.admitter = admitter
        var admitWholeLibrary: TimelineViewModel.WholeLibraryAdmitter?
        if admits { admitWholeLibrary = { items, authority in await admitter.admit(items, authority) } }
        timeline = TimelineViewModel(
            repository: library, feed: feed, library: library, admitWholeLibrary: admitWholeLibrary,
            supportSources: support)
    }

    func close() async {
        await feed.stopPrefetchAndWait()
        try? FileManager.default.removeItem(at: directory)
    }
}

private actor AdmissionLibrary: PhotosRepository, PhotoLibraryProvider, LibraryChangeTokenProvider {
    private var items: [PhotoItem]
    private let cached: Bool
    private let validatesCache: Bool
    private(set) var fullLoads = 0
    private let holdsListing: Bool
    private var failsNextListing: Bool
    private var held: CheckedContinuation<Void, Never>?
    private var isHeld = false

    nonisolated let initialUIDs: [PhotoUID]

    init(items: [PhotoItem], cached: Bool, holdsListing: Bool, failsFirstListing: Bool, validatesCache: Bool) {
        self.items = items
        self.cached = cached
        self.validatesCache = validatesCache
        self.holdsListing = holdsListing
        failsNextListing = failsFirstListing
        initialUIDs = items.map(\.uid)
    }

    nonisolated var uids: [PhotoUID] { initialUIDs }

    func add(_ item: PhotoItem) { items.append(item) }

    private var listingStart: Date?
    func setListingStart(_ start: Date?) { listingStart = start }

    private var isProven = true
    func setProven(_ proven: Bool) { isProven = proven }

    private struct ListingMustWait: TimelineInventoryConvergenceError {}
    private var waitsBetweenListings = false
    private var personAwaits = false
    func setWaitsBetweenListings() { waitsBetweenListings = true }
    func personAwaitsLibrary() { personAwaits = true }

    private var holdWaiter: CheckedContinuation<Void, Never>?
    /// Returns when a listing is held, at once when one is held already. No clock and no polling.
    func waitForHeldListing() async {
        if held != nil { return }
        await withCheckedContinuation { holdWaiter = $0 }
    }

    func loadTimeline() async throws -> [TimelineSection] { admissionSections(items) }

    func loadTimelineSnapshot() async throws -> TimelineLoadSnapshot {
        guard !waitsBetweenListings || personAwaits else { throw ListingMustWait() }
        personAwaits = false
        fullLoads += 1
        if failsNextListing {
            failsNextListing = false
            throw URLError(.notConnectedToInternet)
        }
        if holdsListing, held == nil, !isHeld {
            isHeld = true
            await withCheckedContinuation {
                held = $0
                holdWaiter?.resume()
                holdWaiter = nil
            }
        }
        return TimelineLoadSnapshot(
            sections: admissionSections(items), validationToken: "token-\(items.count)", listingStartedAt: listingStart,
            isProven: isProven)
    }

    func cachedTimelineSnapshot() async -> CachedTimelineSnapshot? {
        cached
            ? CachedTimelineSnapshot(
                sections: admissionSections(items), validationToken: validatesCache ? "validated" : nil)
            : nil
    }

    func libraryChangeToken() async throws -> String { "validated" }
    func launchValidationToken(for snapshot: CachedTimelineSnapshot) async throws -> String { "validated" }
    func monitorBaseline(for token: String) async throws -> String { token }
    private var routeItems: [PhotoFilter: [PhotoItem]] = [:]
    func setItems(_ items: [PhotoItem], for route: PhotoFilter) { routeItems[route] = items }
    func timeline(filter: PhotoFilter) async throws -> [TimelineSection] { admissionSections(routeItems[filter] ?? []) }

    var isHoldingListing: Bool { held != nil }

    func releaseListing() {
        held?.resume()
        held = nil
    }
}

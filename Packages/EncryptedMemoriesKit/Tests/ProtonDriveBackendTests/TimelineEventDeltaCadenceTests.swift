import Foundation
import Testing

@testable import ProtonDriveBackend

/// When the update from the volume events must give way to a full listing. The clock is a value: no test waits.
@Suite struct TimelineEventDeltaCadenceTests {
    typealias Cadence = TimelineEventDeltaCadence

    static let listed = Date(timeIntervalSince1970: 1_000_000)

    @Test func oneBatchOfEventsOnlySavesRequestsForALibraryWithAtLeast1501Photos() {
        #expect(!Cadence.savesRequests(librarySize: 1500, events: 150))
        #expect(Cadence.savesRequests(librarySize: 1501, events: 150))
        #expect(!Cadence.savesRequests(librarySize: 1501, events: 151))
    }

    @Test func aLibraryThatWasJustListedMayBeUpdated() {
        let stored = Cadence(listedAt: Self.listed).stored
        #expect(Cadence.allowsUpdate(stored: stored, now: Self.listed.addingTimeInterval(60)))
    }

    @Test func anUpdateIsCountedBeforeItIsUsed() {
        var written: [String] = []
        let stored = Cadence(listedAt: Self.listed).stored
        #expect(Cadence.claimUpdate(stored: stored, now: Self.listed, write: { written.append($0) == () }))
        #expect(written.count == 1 && Cadence(stored: written[0])?.updates == 1)
    }

    @Test func anUpdateThatCannotBeCountedIsNotUsed() {
        let stored = Cadence(listedAt: Self.listed).stored
        #expect(!Cadence.claimUpdate(stored: stored, now: Self.listed, write: { _ in false }))
        // A due listing and an unknown state claim nothing and write nothing.
        var writes = 0
        let due = Cadence(listedAt: Self.listed).stored
        #expect(
            !Cadence.claimUpdate(
                stored: due, now: Self.listed.addingTimeInterval(Cadence.maximumAge),
                write: {
                    _ in
                    writes += 1
                    return true
                }))
        #expect(
            !Cadence.claimUpdate(
                stored: nil, now: Self.listed,
                write: { _ in
                    writes += 1
                    return true
                }))
        #expect(writes == 0)
    }

    @Test func aLibraryWithoutAKnownListingIsListed() {
        #expect(!Cadence.allowsUpdate(stored: nil, now: Self.listed))
        #expect(Cadence(stored: nil) == nil)
        #expect(Cadence(stored: "not a state") == nil)
        #expect(Cadence(stored: #"{"listedAt":1,"updates":-1}"#) == nil)
    }

    @Test func twentyUpdatesInARowAreTheMost() {
        var cadence = Cadence(listedAt: Self.listed)
        for _ in 0..<19 { cadence = cadence.afterUpdate(now: Self.listed) }
        // The twentieth update is still allowed; the load after it lists.
        #expect(!cadence.isListingDue(now: Self.listed))
        cadence = cadence.afterUpdate(now: Self.listed)
        #expect(cadence.updates == 20 && cadence.isListingDue(now: Self.listed))
    }

    @Test func aListingMoreThanSevenDaysAgoIsDue() {
        let cadence = Cadence(listedAt: Self.listed)
        let almost = Self.listed.addingTimeInterval(7 * 24 * 3600 - 1)
        #expect(!cadence.isListingDue(now: almost))
        #expect(cadence.isListingDue(now: almost.addingTimeInterval(1)))
    }

    @Test func aClockThatWentBackMakesTheListingDue() {
        #expect(Cadence(listedAt: Self.listed).isListingDue(now: Self.listed.addingTimeInterval(-1)))
    }

    @Test func aClockSetBackByLessThanTheElapsedTimeMakesTheListingDue() {
        // An update at day 6 saw that time. At day 3 by the clock the library is 3 days old, but the clock went back.
        let day = 24.0 * 3600
        let cadence = Cadence(listedAt: Self.listed).afterUpdate(now: Self.listed.addingTimeInterval(6 * day))
        #expect(!cadence.isListingDue(now: Self.listed.addingTimeInterval(6 * day)))
        #expect(cadence.isListingDue(now: Self.listed.addingTimeInterval(3 * day)))
    }

    @Test func aStateWhoseLatestTimeIsBeforeItsListingReadsAsTheListing() {
        let cadence = Cadence(stored: #"{"listedAt":1000000,"updates":0,"lastSeenAt":5}"#)
        #expect(cadence?.isListingDue(now: Self.listed.addingTimeInterval(-1)) == true)
        #expect(cadence?.isListingDue(now: Self.listed) == false)
    }

    @Test func aStateWithoutTheLatestTimeStillReads() {
        let cadence = Cadence(stored: #"{"listedAt":1000000,"updates":2}"#)
        #expect(cadence?.updates == 2)
        #expect(cadence?.isListingDue(now: Self.listed) == false)
    }

    @Test func onlyAListingOfTheWholeLibraryRestartsTheCount() {
        let later = Self.listed.addingTimeInterval(3_600)
        let counted = Cadence(listedAt: Self.listed).afterUpdate(now: Self.listed).afterUpdate(now: Self.listed)
        let listing = Cadence(
            stored: Cadence.stored(after: .authoritativePhotosList, previous: counted.stored, now: later))
        #expect(listing?.updates == 0 && listing?.listedAt == later.timeIntervalSince1970)
        // A load from the cache of the SDK, a rebuild from the saved library and an update list nothing.
        for source in [TimelineInventorySource.sdkCache, .localStore, .eventDelta] {
            let kept = Cadence(stored: Cadence.stored(after: source, previous: counted.stored, now: later))
            #expect(kept?.updates == 2 && kept?.listedAt == Self.listed.timeIntervalSince1970, "\(source)")
        }
    }

    @Test func aLoadThatListsNothingMovesTheLatestTimeForwardOnly() {
        let day = 24.0 * 3600
        let listed = Cadence(listedAt: Self.listed).stored
        // A cache load at day 6, then a clock set back to day 3: the listing is due although no update ran.
        let seen = Cadence(
            stored: Cadence.stored(after: .sdkCache, previous: listed, now: Self.listed.addingTimeInterval(6 * day)))
        #expect(seen?.isListingDue(now: Self.listed.addingTimeInterval(3 * day)) == true)
        // A load at an earlier time keeps the latest time.
        let again = Cadence(
            stored: Cadence.stored(after: .localStore, previous: seen?.stored, now: Self.listed.addingTimeInterval(day))
        )
        #expect(again?.lastSeenAt == seen?.lastSeenAt)
    }

    @Test func withoutAKnownListingOnlyAListingGivesAState() {
        #expect(Cadence.stored(after: .sdkCache, previous: nil, now: Self.listed) == nil)
        #expect(Cadence.stored(after: .localStore, previous: "not a state", now: Self.listed) == nil)
        #expect(Cadence.stored(after: .authoritativePhotosList, previous: nil, now: Self.listed) != nil)
    }

    @Test func theStateSurvivesTheStore() {
        let cadence = Cadence(listedAt: Self.listed).afterUpdate(now: Self.listed)
        #expect(Cadence(stored: cadence.stored) == cadence)
    }
}

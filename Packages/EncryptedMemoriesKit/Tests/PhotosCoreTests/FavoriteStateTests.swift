import XCTest

@testable import PhotosCore

final class FavoriteStateTests: XCTestCase {
    private let a = PhotoUID(volumeID: "v", nodeID: "a")
    private let b = PhotoUID(volumeID: "v", nodeID: "b")
    private let c = PhotoUID(volumeID: "v", nodeID: "c")

    private func loaded(_ favorites: Set<PhotoUID>) -> FavoriteState {
        var state = FavoriteState()
        let read = state.beginLoad()
        state.finishLoad(favorites, for: read)
        return state
    }

    /// A complete server read; `nil` is a failed one.
    private func serverRead(_ state: inout FavoriteState, _ result: Set<PhotoUID>?) {
        let read = state.beginLoad()
        state.finishLoad(result, for: read)
    }

    func testAWriteDuringARunningReadWinsOverTheDelayedResponse() throws {
        var state = loaded([])
        let read = state.beginLoad()
        let request = try XCTUnwrap(state.beginWrite(selection: [a], target: true))
        state.finishWrite(request, failed: [])

        state.finishLoad([], for: read)

        XCTAssertEqual(state.favorites, [a], "the response predates the write")
    }

    func testAWriteBeforeTheFirstReadWinsOverThatRead() throws {
        var state = FavoriteState()
        let request = try XCTUnwrap(state.beginWrite(selection: [a], target: true))
        let read = state.beginLoad()
        state.finishLoad([b], for: read)

        XCTAssertEqual(state.favorites, [a, b])
        state.finishWrite(request, failed: [])
        XCTAssertEqual(state.favorites, [a, b])
    }

    func testAFailedWriteRollsBackOnlyItsFailedPhotos() throws {
        var state = loaded([])
        let request = try XCTUnwrap(state.beginWrite(selection: [a, b], target: true))
        XCTAssertEqual(state.favorites, [a, b])
        XCTAssertEqual(state.inFlight, [a, b])

        state.finishWrite(request, failed: [b])

        XCTAssertEqual(state.favorites, [a])
        XCTAssertTrue(state.inFlight.isEmpty)
    }

    func testAWriteThatOverlapsOneInFlightIsRefused() throws {
        var state = loaded([])
        _ = try XCTUnwrap(state.beginWrite(selection: [a], target: true))

        XCTAssertNil(state.beginWrite(selection: [a, b], target: true))
        XCTAssertNotNil(state.beginWrite(selection: [c], target: true))
    }

    func testAFailedFirstReadMakesFavoritesUnavailable() {
        var state = FavoriteState()
        let read = state.beginLoad()
        XCTAssertEqual(state.availability, .loading)

        state.finishLoad(nil, for: read)

        XCTAssertEqual(state.availability, .unavailable)
    }

    func testAFailedReloadKeepsKnownFavoritesAvailable() {
        var state = loaded([a])
        let read = state.beginLoad()
        XCTAssertEqual(state.availability, .available)

        state.finishLoad(nil, for: read)

        XCTAssertEqual(state.availability, .available)
        XCTAssertEqual(state.favorites, [a])
    }

    func testAResetForgetsWritesAndCanKeepTheShownFavorites() throws {
        var state = loaded([a])
        _ = try XCTUnwrap(state.beginWrite(selection: [b], target: true))

        var retry = state
        retry.reset(keepingFavorites: true)
        XCTAssertEqual(retry.favorites, [a, b])
        XCTAssertTrue(retry.inFlight.isEmpty)
        XCTAssertEqual(retry.availability, .loading)

        state.reset(keepingFavorites: false)
        XCTAssertTrue(state.favorites.isEmpty)
        XCTAssertTrue(state.inFlight.isEmpty)
        XCTAssertEqual(state.availability, .loading)
    }

    func testAReadStartedBeforeAResetChangesNothing() {
        var state = loaded([a])
        let staleRead = state.beginLoad()
        state.reset(keepingFavorites: true)
        let read = state.beginLoad()

        state.finishLoad([b], for: staleRead)
        XCTAssertEqual(state.favorites, [a])
        XCTAssertEqual(state.availability, .loading)

        state.finishLoad([c], for: read)
        XCTAssertEqual(state.favorites, [c])
    }

    func testLoadedFavoritesAreOutdatedOnlyAfterANewLibraryToken() {
        var state = loaded([a])
        XCTAssertFalse(state.needsRead)

        state.observeLibraryToken(nil)
        XCTAssertFalse(state.isOutdated, "a refresh without a token says nothing about the favorites")

        state.observeLibraryToken("t1")
        XCTAssertTrue(state.isOutdated)
        XCTAssertTrue(state.needsRead)
        serverRead(&state, [a])
        XCTAssertFalse(state.needsRead)

        state.observeLibraryToken("t1")
        XCTAssertFalse(state.needsRead, "the same token needs no further read")
        state.observeLibraryToken("t2")
        XCTAssertTrue(state.needsRead)
        state.observeLibraryToken(nil)
        XCTAssertTrue(state.needsRead, "a refresh without a token must not clear a pending change")
    }

    func testARemoteChangeInBothDirectionsFollowsTheReadForTheNewToken() {
        var state = loaded([a, b])
        state.observeLibraryToken("a#media=opaque#media=1#order=1", proven: true)
        serverRead(&state, [a, b])
        state.observeLibraryToken("a#media=opaque#media=2#order=1", proven: true)
        XCTAssertFalse(state.needsRead)
        XCTAssertEqual(state.favorites, [a, b])
        state.observeLibraryToken("a#media=opaque#media=2#order=2", proven: true)
        XCTAssertFalse(state.needsRead)

        state.observeLibraryToken("b#media=opaque#media=2#order=2", proven: true)
        XCTAssertTrue(state.needsRead)
        serverRead(&state, [b, c])

        XCTAssertEqual(state.favorites, [b, c], "a was unfavorited and c was favorited elsewhere")
        XCTAssertFalse(state.needsRead)
        serverRead(&state, nil)
        state.observeLibraryToken("b#media=opaque#media=2#order=3", proven: true)
        XCTAssertTrue(state.needsRead, "a failed read leaves no proof for skipping")
        serverRead(&state, [b, c])
        let write = state.beginWrite(selection: [a], target: true)
        state.observeLibraryToken("b#media=opaque#media=2#order=4", proven: true)
        XCTAssertTrue(state.needsRead)
        if let write { state.finishWrite(write, failed: [a]) }
        state.observeLibraryToken("b#media=opaque#media=2#order=5")
        serverRead(&state, [b, c])
        state.observeLibraryToken("b#media=opaque#media=2#order=6", proven: true)
        XCTAssertTrue(state.needsRead, "a read for a filtered route is no proof for the whole library")
        let early = state.beginLoad()
        state.observeLibraryToken("b#media=opaque#media=2#order=7", proven: true)
        state.finishLoad([a], for: early)
        XCTAssertTrue(state.needsRead)
    }

    func testAReadThatStartedBeforeTheNewestTokenLeavesTheFavoritesOutdated() {
        var state = loaded([a])
        state.observeLibraryToken("t1")
        let early = state.beginLoad()
        state.observeLibraryToken("t2")

        state.finishLoad([a], for: early)

        XCTAssertTrue(state.needsRead, "the response may predate the change that moved the token to t2")
    }

    func testAFailedReadLeavesTheFavoritesOutdated() {
        var state = loaded([a])
        state.observeLibraryToken("t1")

        serverRead(&state, nil)
        XCTAssertTrue(state.needsRead)
        XCTAssertEqual(state.availability, .available)
        XCTAssertEqual(state.favorites, [a])

        let cancelled = state.beginLoad()
        state.cancelLoad(cancelled)
        XCTAssertTrue(state.needsRead, "a cancelled read applies nothing")
    }

    func testAnOlderResponseDoesNotMarkTheNewerTokenRead() {
        var state = loaded([a])
        state.observeLibraryToken("t1")
        let slow = state.beginLoad()
        state.observeLibraryToken("t2")
        let fast = state.beginLoad()
        state.finishLoad([b], for: fast)

        state.finishLoad([a], for: slow)

        XCTAssertEqual(state.favorites, [b])
        XCTAssertFalse(state.needsRead, "the stale response must not bring back the older token")
    }

    func testALocalWriteDuringATokenTriggeredReadSurvivesTheResponse() throws {
        var state = loaded([a])
        state.observeLibraryToken("t1")
        let read = state.beginLoad()
        let favorite = try XCTUnwrap(state.beginWrite(selection: [b], target: true))
        let unfavorite = try XCTUnwrap(state.beginWrite(selection: [a], target: false))

        state.finishLoad([a, c], for: read)

        XCTAssertEqual(state.favorites, [b, c], "the newer local writes win; the remote c is added")
        state.finishWrite(favorite, failed: [])
        state.finishWrite(unfavorite, failed: [])
        XCTAssertEqual(state.favorites, [b, c])
    }

    func testAResetForgetsTheObservedToken() {
        var state = loaded([a])
        state.observeLibraryToken("t1")

        state.reset(keepingFavorites: true)
        serverRead(&state, [a])

        XCTAssertFalse(state.needsRead)
    }

    func testAnOlderResponseThatArrivesLastIsStale() throws {
        var state = loaded([])
        let slow = state.beginLoad()
        let fast = state.beginLoad()
        state.finishLoad([b], for: fast)
        let request = try XCTUnwrap(state.beginWrite(selection: [a], target: true))
        state.finishWrite(request, failed: [])

        state.finishLoad([], for: slow)

        XCTAssertEqual(state.favorites, [a, b], "neither the older response nor its missing heart wins")
    }

    func testAWriteDuringTwoOverlappingReadsSurvivesBothResponses() throws {
        var state = loaded([])
        let first = state.beginLoad()
        let second = state.beginLoad()
        state.finishLoad([], for: first)
        // The second read is still open, so this write predates its response.
        let request = try XCTUnwrap(state.beginWrite(selection: [a], target: true))
        state.finishWrite(request, failed: [])

        state.finishLoad([], for: second)

        XCTAssertEqual(state.favorites, [a])
    }

    func testACancelledReadStopsTrackingWrites() throws {
        var state = loaded([a])
        let cancelled = state.beginLoad()
        state.cancelLoad(cancelled)
        // Another device removed the heart; this write of another photo must not bring it back.
        let request = try XCTUnwrap(state.beginWrite(selection: [b], target: true))
        state.finishWrite(request, failed: [])

        let read = state.beginLoad()
        state.finishLoad([b], for: read)

        XCTAssertEqual(state.favorites, [b])
        XCTAssertEqual(state.availability, .available)
    }

    func testAWriteThatFailsDuringAReadLetsTheServerStateWin() throws {
        var state = loaded([a])
        let read = state.beginLoad()
        let request = try XCTUnwrap(state.beginWrite(selection: [a], target: false))
        XCTAssertTrue(state.favorites.isEmpty)

        state.finishWrite(request, failed: [a])
        state.finishLoad([a], for: read)

        XCTAssertEqual(state.favorites, [a])
    }

    func testAReadDuringAWriteKeepsTheOptimisticState() throws {
        var state = loaded([a])
        let request = try XCTUnwrap(state.beginWrite(selection: [a], target: false))
        let read = state.beginLoad()

        state.finishLoad([a], for: read)
        XCTAssertTrue(state.favorites.isEmpty, "the unfavorite in flight wins over the older server state")

        state.finishWrite(request, failed: [])
        XCTAssertTrue(state.favorites.isEmpty)
    }

    func testTrashedPhotosLoseTheirHeartsWhenTheReadFails() {
        var state = loaded([a, b])

        state.removeTrashed([a])

        XCTAssertEqual(state.favorites, [b])
    }

    func testSetFavoriteReportsAFailedPendingIntentOrAPartialProtonFailure() async {
        var state = loaded([])
        let waiting = PhotoUID(localPending: .photoLibrary, identifier: "waiting")
        var calls: [String] = []

        let partial = await FavoriteState.setFavorite(
            [a, b], shown: [], pending: nil,
            remote: { _, _ in throw FavoriteMutationError(succeeded: [a], failed: [b], diagnosticMessage: "partial") },
            state: { $0(&state) })
        XCTAssertFalse(partial)
        XCTAssertEqual(state.favorites, [a])

        let pendingFailed = await FavoriteState.setFavorite(
            [waiting, c], shown: [],
            pending: { _, _ in
                calls.append("pending")
                return false
            },
            remote: { _, _ in calls.append("remote") }, state: { $0(&state) })
        XCTAssertFalse(pendingFailed)
        XCTAssertEqual(calls, ["pending", "remote"])
        XCTAssertEqual(state.favorites, [a, c])
    }
}

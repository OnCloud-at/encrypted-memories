import Foundation
import Testing

@testable import PhotosCore

/// The hidden memories of an account: each photo keeps its latest act, and the later act wins when copies join.
@Suite struct OnThisDayHiddenSetTests {
    private let first = PhotoUID(volumeID: "v", nodeID: "first")
    private let second = PhotoUID(volumeID: "v", nodeID: "second")
    private let day = Date(timeIntervalSince1970: 1_700_000_000)
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    @Test func hidingAndShowingAgainChangeOnlyThatPhoto() {
        var set = OnThisDayHiddenSet()
        set.hide(first, capturedAt: day, at: now)
        #expect(set.hiddenUIDs == [first])
        #expect(!set.isHidden(second))

        // An act that changes nothing records nothing.
        set.hide(first, capturedAt: day, at: now.addingTimeInterval(5))
        set.showAgain(second, at: now)
        #expect(set.acts[first] == OnThisDayHiddenSet.Act(isHidden: true, actedAt: now, captureTime: day))
        #expect(set.acts[second] == nil)

        set.showAgain(first, at: now.addingTimeInterval(1))
        #expect(set.hiddenUIDs.isEmpty)
        #expect(
            set.acts[first]
                == OnThisDayHiddenSet.Act(isHidden: false, actedAt: now.addingTimeInterval(1), captureTime: day))
    }

    /// An act is later than the act that it replaces, also when the clock stands still or went back.
    @Test func anActIsLaterThanTheActItReplaces() throws {
        var set = OnThisDayHiddenSet()
        set.hide(first, capturedAt: day, at: now)
        set.showAgain(first, at: now)
        let shown = try #require(set.acts[first])
        set.hide(first, capturedAt: day, at: now.addingTimeInterval(-60))
        let hiddenAgain = try #require(set.acts[first])

        #expect(shown.actedAt > now)
        #expect(hiddenAgain.actedAt > shown.actedAt)
        #expect(set.isHidden(first))
    }

    /// The list shows the latest capture first.
    @Test func theListShowsTheLatestCaptureFirst() {
        var set = OnThisDayHiddenSet()
        set.hide(first, capturedAt: day, at: now)
        set.hide(second, capturedAt: day.addingTimeInterval(60), at: now)
        #expect(set.hiddenPhotos.map(\.uid) == [second, first])
    }

    /// Of two changes of one photo the later one wins when the copies join, in either order: a show-again in one
    /// window stays when the older copy of another window joins, and a later hide wins again.
    @Test func theLaterActWinsWhenTwoCopiesJoin() throws {
        var older = OnThisDayHiddenSet()
        older.hide(first, capturedAt: day, at: now)
        var newer = older
        newer.showAgain(first, at: now.addingTimeInterval(1))
        newer.hide(second, capturedAt: day, at: now.addingTimeInterval(1))

        var newerJoinsOlder = newer
        newerJoinsOlder.join(older)
        var olderJoinsNewer = older
        olderJoinsNewer.join(newer)
        #expect(newerJoinsOlder.hiddenUIDs == [second])
        #expect(olderJoinsNewer.hiddenUIDs == [second])

        var hiddenAgain = newer
        hiddenAgain.hide(first, capturedAt: day, at: now.addingTimeInterval(2))
        newerJoinsOlder.join(hiddenAgain)
        #expect(newerJoinsOlder.hiddenUIDs == [first, second])
        let latest = try #require(hiddenAgain.acts[first])
        #expect(newerJoinsOlder.holds(latest, of: first))
        #expect(!older.holds(latest, of: first))
    }

    /// The join gives the same record in either order, also for two acts of one time that differ in their capture
    /// time (the later capture time wins) or only in hidden and shown (hidden wins).
    @Test func theJoinIsTheSameInEitherOrder() throws {
        var one = OnThisDayHiddenSet()
        one.hide(first, capturedAt: day, at: now)
        var other = OnThisDayHiddenSet()
        other.hide(first, capturedAt: day.addingTimeInterval(3600), at: now)

        var oneJoinsOther = one
        oneJoinsOther.join(other)
        var otherJoinsOne = other
        otherJoinsOne.join(one)
        #expect(oneJoinsOther == otherJoinsOne)
        #expect(oneJoinsOther.acts[first]?.captureTime == day.addingTimeInterval(3600))

        let hidden = try JSONDecoder().decode(OnThisDayHiddenSet.self, from: record(isHidden: true))
        let shown = try JSONDecoder().decode(OnThisDayHiddenSet.self, from: record(isHidden: false))
        var hiddenJoinsShown = hidden
        hiddenJoinsShown.join(shown)
        var shownJoinsHidden = shown
        shownJoinsHidden.join(hidden)
        #expect(hiddenJoinsShown == shownJoinsHidden)
        #expect(hiddenJoinsShown.hiddenUIDs == [first])
    }

    /// One act of `first` in the stored format.
    private func record(isHidden: Bool) -> Data {
        Data(
            """
            {"acts":[{"volumeID":"v","nodeID":"first"},{"isHidden":\(isHidden),"actedAt":800000000,\
            "captureTime":721000000}]}
            """.utf8)
    }

    /// The stored format of a record with a hidden and a shown photo, as this build writes it. The record has no
    /// version field, so a later build must still read this.
    @Test func aRecordInTheStoredFormatReads() throws {
        let json = Data(
            """
            {"acts":[{"volumeID":"v","nodeID":"first"},{"isHidden":true,"actedAt":800000000,"captureTime":721000000},\
            {"volumeID":"v","nodeID":"second"},{"isHidden":false,"actedAt":800000060,"captureTime":721000060}]}
            """.utf8)

        let set = try JSONDecoder().decode(OnThisDayHiddenSet.self, from: json)

        #expect(set.hiddenUIDs == [first])
        let hidden = OnThisDayHiddenSet.Act(
            isHidden: true, actedAt: Date(timeIntervalSinceReferenceDate: 800_000_000),
            captureTime: Date(timeIntervalSinceReferenceDate: 721_000_000))
        let shown = OnThisDayHiddenSet.Act(
            isHidden: false, actedAt: Date(timeIntervalSinceReferenceDate: 800_000_060),
            captureTime: Date(timeIntervalSinceReferenceDate: 721_000_060))
        #expect(set.acts[first] == hidden)
        #expect(set.acts[second] == shown)
        #expect(try JSONDecoder().decode(OnThisDayHiddenSet.self, from: JSONEncoder().encode(set)) == set)
    }
}

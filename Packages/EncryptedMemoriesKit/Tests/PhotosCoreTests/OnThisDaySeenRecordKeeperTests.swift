import Foundation
import Testing

@testable import PhotosCore

/// One read, one merge, one save: what a window keeps never replaces what the store holds, and nothing is written over
/// a record that could not be read.
@Suite struct OnThisDaySeenRecordKeeperTests {
    private let day = "gregorian-1-2026-11-28"

    /// The record was built while the read failed, and the read recovers before the save: the save joins the stored
    /// record instead of replacing it.
    @Test func aSaveJoinsTheStoredRecordThatARecoveredReadFinds() {
        let store = ScriptedStore()
        store.stored = OnThisDaySeenRecord(dayID: day, seenUIDs: [uid("x")], attentionDayID: day)
        store.failsToRead = true
        let clock = Clock()
        let keeper = OnThisDaySeenRecordKeeper(accountID: "a", store: store, now: { clock.now })
        var record = keeper.record(dayID: day)
        record.seenUIDs.insert(uid("a"))

        store.failsToRead = false
        clock.now += OnThisDaySeenRecordKeeper.unknownRetryInterval
        keeper.keep(record, saves: true)

        #expect(store.saves == 1)
        #expect(store.stored == OnThisDaySeenRecord(dayID: day, seenUIDs: [uid("x"), uid("a")], attentionDayID: day))
    }

    /// The window kept its record in memory while the file could not be read. Once the read recovers, the record that
    /// the store does not hold yet is saved, so another window or the next launch does not show it as new again.
    @Test func whatAWindowKeptWhileTheReadFailedIsSavedOnceTheReadRecovers() {
        let store = ScriptedStore()
        store.stored = OnThisDaySeenRecord(dayID: day, seenUIDs: [uid("a")])
        store.failsToRead = true
        let clock = Clock()
        let keeper = OnThisDaySeenRecordKeeper(accountID: "a", store: store, now: { clock.now })
        keeper.keep(OnThisDaySeenRecord(dayID: day, seenUIDs: [uid("a"), uid("b")], attentionDayID: day), saves: true)
        #expect(store.saves == 0)

        store.failsToRead = false
        keeper.readAgain()
        keeper.saveKept(dayID: day, saves: true)

        #expect(store.saves == 1)
        #expect(store.stored == OnThisDaySeenRecord(dayID: day, seenUIDs: [uid("a"), uid("b")], attentionDayID: day))
        keeper.saveKept(dayID: day, saves: true)
        #expect(store.saves == 1, "a record that the store holds already is saved again")
    }

    /// Sign-out or another account forgets what the window kept: a later recovered read saves none of it.
    @Test func aResetForgetsWhatTheWindowKept() {
        let store = ScriptedStore()
        store.failsToRead = true
        let keeper = OnThisDaySeenRecordKeeper(accountID: "a", store: store)
        keeper.keep(OnThisDaySeenRecord(dayID: day, seenUIDs: [uid("a")]), saves: true)

        keeper.reset()
        store.failsToRead = false
        keeper.saveKept(dayID: day, saves: true)

        #expect(store.saves == 0)
        #expect(keeper.record(dayID: day).seenUIDs.isEmpty)
    }

    /// A failed read stands for a while: every library step does not read and decrypt the file again. After the retry
    /// interval, or when asked to, the keeper reads again.
    @Test func aFailedReadIsReadAgainOnlyAfterTheRetryInterval() {
        let store = ScriptedStore()
        store.failsToRead = true
        let clock = Clock()
        let keeper = OnThisDaySeenRecordKeeper(accountID: "a", store: store, now: { clock.now })

        for _ in 0..<5 { _ = keeper.record(dayID: day) }
        #expect(store.reads == 1)

        clock.now += OnThisDaySeenRecordKeeper.unknownRetryInterval
        _ = keeper.record(dayID: day)
        #expect(store.reads == 2)

        keeper.readAgain()
        _ = keeper.record(dayID: day)
        #expect(store.reads == 3)
    }

    /// Nothing is written over a record that could not be read, and a window that must not save keeps its record only
    /// in memory.
    @Test func nothingIsWrittenOverAnUnknownRecordOrWithoutSaving() {
        let store = ScriptedStore()
        store.failsToRead = true
        let keeper = OnThisDaySeenRecordKeeper(accountID: "a", store: store)
        let record = OnThisDaySeenRecord(dayID: day, seenUIDs: [uid("a")])

        keeper.keep(record, saves: true)
        store.failsToRead = false
        keeper.readAgain()
        keeper.keep(record, saves: false)

        #expect(store.saves == 0)
        #expect(keeper.record(dayID: day).seenUIDs == [uid("a")])
    }

    /// A new day replaces the record of the day before.
    @Test func aNewDayReplacesTheRecordOfTheDayBefore() {
        let store = ScriptedStore()
        store.stored = OnThisDaySeenRecord(dayID: "yesterday", seenUIDs: [uid("old")], attentionDayID: "yesterday")
        let keeper = OnThisDaySeenRecordKeeper(accountID: "a", store: store)

        keeper.keep(OnThisDaySeenRecord(dayID: day, seenUIDs: [uid("new")]), saves: true)

        #expect(store.stored == OnThisDaySeenRecord(dayID: day, seenUIDs: [uid("new")]))
    }

    /// The store tells every window before `save` returns, the saving window too. That window already knows the
    /// joined record, so its own notice saves nothing again.
    @Test func theSavingWindowsOwnNoticeSavesNothingAgain() {
        let store = ScriptedStore()
        let keeper = OnThisDaySeenRecordKeeper(accountID: "a", store: store)
        store.onSave = { keeper.saveKept(dayID: day, saves: true) }

        keeper.keep(OnThisDaySeenRecord(dayID: day, seenUIDs: [uid("a")]), saves: true)

        #expect(store.saves == 1)
    }

    /// Another window saves a larger record while this window saves, and its notice reaches this window inside the
    /// save. This window then keeps no copy of its own write: its next save joins what the other window stored.
    @Test func aSaveOfAnotherWindowDuringThisSaveIsKept() {
        let store = ScriptedStore()
        let keeper = OnThisDaySeenRecordKeeper(accountID: "a", store: store)
        store.onSave = { [day] in
            guard var stored = store.stored, !stored.seenUIDs.contains(PhotoUID(volumeID: "v", nodeID: "b")) else {
                return
            }
            stored.seenUIDs.insert(PhotoUID(volumeID: "v", nodeID: "b"))
            store.stored = stored
            #expect(stored.dayID == day)
            keeper.readAgain()
        }
        keeper.keep(OnThisDaySeenRecord(dayID: day, seenUIDs: [uid("a")]), saves: true)

        keeper.keep(OnThisDaySeenRecord(dayID: day, seenUIDs: [uid("a"), uid("c")]), saves: true)

        // The second save itself carries the other window's photo: it joined the record that the store holds now, not
        // the copy of the first save. (The scripted store adds "b" again after each save, so its contents alone would
        // not show a stale copy.)
        #expect(store.savedRecords.last?.seenUIDs == [uid("a"), uid("b"), uid("c")])
        #expect(store.stored?.seenUIDs == [uid("a"), uid("b"), uid("c")])
        #expect(keeper.record(dayID: day).seenUIDs == [uid("a"), uid("b"), uid("c")])
    }

    /// A save that fails, for example after the purge removed the directory, leaves the record unsaved: the next use
    /// saves it.
    @Test func aFailedSaveIsSavedAtTheNextUse() {
        let store = ScriptedStore()
        store.failsToSave = true
        let keeper = OnThisDaySeenRecordKeeper(accountID: "a", store: store)
        let record = OnThisDaySeenRecord(dayID: day, seenUIDs: [uid("a")])
        keeper.keep(record, saves: true)

        store.failsToSave = false
        keeper.saveKept(dayID: day, saves: true)

        #expect(store.saves == 1)
        #expect(store.stored == record)
    }

    private func uid(_ id: String) -> PhotoUID { PhotoUID(volumeID: "v", nodeID: id) }
}

private final class Clock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
}

private final class ScriptedStore: SealedRecordStoring {
    var stored: OnThisDaySeenRecord?
    var failsToRead = false
    private(set) var reads = 0
    private(set) var saves = 0

    func record(forAccount accountID: String) -> StoreLookup<OnThisDaySeenRecord> {
        reads += 1
        guard !failsToRead else { return .unknown }
        return stored.map { .found($0) } ?? .absent
    }

    var failsToSave = false
    /// Runs inside `save`, like the notice that the sealed store posts to every window.
    var onSave: (() -> Void)?

    /// Every record that a save received, in order.
    private(set) var savedRecords: [OnThisDaySeenRecord] = []

    func save(_ record: OnThisDaySeenRecord, forAccount accountID: String) -> Bool {
        guard !failsToSave else { return false }
        savedRecords.append(record)
        stored = record
        saves += 1
        // A notice that saves again would repeat without end; three saves are enough to fail the test.
        if saves < 3 { onSave?() }
        return true
    }
}

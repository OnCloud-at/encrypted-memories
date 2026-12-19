import Foundation
import PhotosCore
import SQLite3
import XCTest

@testable import UploadCore

/// Handoffs of photos that the backup found in Proton are written in one transaction for each batch.
final class PendingFoundHandoffBatchTests: XCTestCase {
    private var directory: URL!
    private var storeURL: URL!
    private var store: PendingBackupManifestStore!
    private let date = Date(timeIntervalSince1970: 1_750_000_000)
    private let revision = UploadBackupRevision(rawValue: 7)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pending-found-handoff-batch-\(UUID().uuidString)", isDirectory: true)
        storeURL = directory.appendingPathComponent(PendingBackupManifestStore.databaseFileName)
        store = try XCTUnwrap(PendingBackupManifestStore(url: storeURL))
    }

    override func tearDownWithError() throws {
        store.close()
        try? FileManager.default.removeItem(at: directory)
    }

    private func key(_ id: String) -> PendingSourceKey {
        PendingSourceKey(kind: .photoLibraryAsset, identifier: id)
    }

    private func handoff(_ id: String, link: String? = nil) -> PendingHandoff {
        PendingHandoff(
            key: key(id), revision: revision, remote: PhotoUID(volumeID: "", nodeID: link ?? "link-\(id)"),
            kind: .deduplicated, createdAt: date)
    }

    private func stored(_ id: String) -> PendingHandoffRead {
        store.handoffRead(for: key(id), revision: revision)
    }

    private func run(_ sql: String) {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(storeURL.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, sql)
        sqlite3_close(db)
    }

    private func exclude(_ id: String) {
        let request = PendingExclusionRequest(key: key(id), presentation: nil, remote: nil)
        XCTAssertNotNil(store.exclude([request], at: date))
    }

    func testABatchRecordsEveryHandoffAndRefusesAnExcludedOrUnreadableSourceAlone() {
        exclude("excluded")
        // A stored handoff of this revision that this build cannot read stays as it is.
        run(
            "INSERT INTO handoff VALUES('photoLibraryAsset','unreadable',\(revision.rawValue),'','old','invalid',0,0);")
        let ids = ["first", "excluded", "unreadable", "last"]

        let outcomes = store.recordFoundHandoffs(ids.map { handoff($0) })

        XCTAssertEqual(outcomes, [.recorded, .failed, .failed, .recorded])
        XCTAssertEqual(stored("first"), .readable(handoff("first")))
        XCTAssertEqual(stored("last"), .readable(handoff("last")))
        XCTAssertEqual(stored("excluded"), .readable(nil), "a source that the person excluded gets no handoff")
        XCTAssertEqual(stored("unreadable"), .unreadable, "the unreadable handoff stays as it was")
    }

    func testAFailedWriteInTheBatchRollsBackEveryHandoff() {
        run(
            "CREATE TRIGGER refuse_poison BEFORE INSERT ON handoff WHEN NEW.remote_link_id='poison' "
                + "BEGIN SELECT RAISE(ABORT, 'refused'); END;")
        let batch = [handoff("first"), handoff("second", link: "poison"), handoff("third")]

        XCTAssertEqual(store.recordFoundHandoffs(batch), [.failed, .failed, .failed])

        for id in ["first", "second", "third"] {
            XCTAssertEqual(stored(id), .readable(nil), "\(id) is not written, because the batch commits as a whole")
        }
    }

    func testARecordedHandoffKeepsItsAnswerWhenTheSamePhotoIsFoundAgain() {
        XCTAssertEqual(store.recordFoundHandoffs([handoff("again")]), [.recorded])
        XCTAssertTrue(store.acknowledgeHandoffs([(key("again"), revision)]))

        XCTAssertEqual(store.recordFoundHandoffs([handoff("again")]), [.recorded])

        XCTAssertEqual(stored("again").handoff?.acknowledged, true, "the same Proton photo stays acknowledged")
        XCTAssertEqual(store.recordFoundHandoffs([]), [])
    }

    func testTheRecorderTellsTheCoordinatorOnceAboutTheHandoffsThatWereWritten() async {
        exclude("excluded")
        let recorder = PendingBackupEventRecorder(store: store, now: { [date] in date })
        let found = ["first", "excluded", "last"].map {
            BackupFoundHandoff(
                source: UploadSourceIdentity(kind: .photoLibraryAsset, identifier: $0, resource: .primary),
                revision: revision, remote: PhotoUID(volumeID: "", nodeID: "link-\($0)"))
        }

        let outcomes = recorder.recordFoundHandoffs(found)
        recorder.finish()
        var events: [PendingRuntimeEvent] = []
        for await event in recorder.events { events.append(event) }

        XCTAssertEqual(outcomes, [.recorded, .failed, .recorded])
        XCTAssertEqual(
            events,
            [
                .handoffs([
                    PendingRecordedHandoff(handoff: handoff("first"), outcome: .recorded),
                    PendingRecordedHandoff(handoff: handoff("last"), outcome: .recorded),
                ])
            ])
        XCTAssertEqual(recorder.recordedHandoffs, 2)
    }

    func testABatchKeepsWhetherThisDeviceUploadedThePhotoAndTheTimeOfItsFirstUploadRecord() async {
        let later = date.addingTimeInterval(60)
        func found(_ id: String, _ kind: PendingHandoffKind) -> BackupFoundHandoff {
            BackupFoundHandoff(
                source: UploadSourceIdentity(kind: .photoLibraryAsset, identifier: id, resource: .primary),
                revision: revision, remote: PhotoUID(volumeID: "", nodeID: "link-\(id)"), kind: kind)
        }
        let first = PendingBackupEventRecorder(store: store, now: { [date] in date })
        XCTAssertEqual(first.recordFoundHandoffs([found("mine", .uploaded)]), [.recorded])
        first.finish()

        let second = PendingBackupEventRecorder(store: store, now: { later })
        let outcomes = second.recordFoundHandoffs([found("mine", .uploaded), found("theirs", .deduplicated)])
        second.finish()
        var events: [PendingRuntimeEvent] = []
        for await event in second.events { events.append(event) }

        XCTAssertEqual(outcomes, [.recorded, .recorded])
        let mine = PendingHandoff(
            key: key("mine"), revision: revision, remote: PhotoUID(volumeID: "", nodeID: "link-mine"),
            kind: .uploaded, createdAt: date)
        let theirs = PendingHandoff(
            key: key("theirs"), revision: revision, remote: PhotoUID(volumeID: "", nodeID: "link-theirs"),
            kind: .deduplicated, createdAt: later)
        XCTAssertEqual(
            events,
            [
                .handoffs([
                    PendingRecordedHandoff(handoff: mine, outcome: .recorded),
                    PendingRecordedHandoff(handoff: theirs, outcome: .recorded),
                ])
            ], "the event carries the stored time of the upload and the kind of each photo")
        XCTAssertEqual(stored("mine"), .readable(mine))
        XCTAssertEqual(stored("theirs"), .readable(theirs))
    }

    func testAnUploadedHandoffWhoseStoredTimeCannotBeReadIsRefusedAloneAndNotPublished() async {
        run(
            "CREATE TRIGGER corrupt_uploaded AFTER INSERT ON handoff WHEN NEW.kind='uploaded' "
                + "BEGIN UPDATE handoff SET kind='invalid' WHERE rowid=NEW.rowid; END;")
        let recorder = PendingBackupEventRecorder(store: store, now: { [date] in date })
        let found = [("mine", PendingHandoffKind.uploaded), ("theirs", .deduplicated)].map { id, kind in
            BackupFoundHandoff(
                source: UploadSourceIdentity(kind: .photoLibraryAsset, identifier: id, resource: .primary),
                revision: revision, remote: PhotoUID(volumeID: "", nodeID: "link-\(id)"), kind: kind)
        }

        let outcomes = recorder.recordFoundHandoffs(found)
        recorder.finish()
        var events: [PendingRuntimeEvent] = []
        for await event in recorder.events { events.append(event) }

        XCTAssertEqual(outcomes, [.failed, .recorded])
        XCTAssertEqual(
            events, [.handoffs([PendingRecordedHandoff(handoff: handoff("theirs"), outcome: .recorded)])])
    }
}

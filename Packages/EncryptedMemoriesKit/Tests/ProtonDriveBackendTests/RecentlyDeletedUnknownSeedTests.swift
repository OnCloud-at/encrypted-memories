import Foundation
import PhotosCore
import ProtonAuth
import Testing

@testable import ProtonDriveBackend

/// A session whose stored Recently Deleted listing exists but cannot be read (#1617): the read and every dropped
/// save count in the diagnostics, and the bridge reports the trash as incomplete until a listing applies, so the
/// thumbnail cache does not sweep the thumbnails of trashed photos. An absent file and a readable file keep the
/// earlier behavior.
@Suite("Recently Deleted unknown seed")
struct RecentlyDeletedUnknownSeedTests {
    private static let trashed = RecentlyDeletedItem.make(
        volumeID: "volume", nodeID: "trashed", captureTime: Date(timeIntervalSince1970: 1), isVideo: false)

    private static func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("recently-deleted-unknown-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A store over the file that the test bridge reads.
    private static func store(_ directory: URL, diagnostics: PhotoDiagnostics) -> RecentlyDeletedListingStore {
        RecentlyDeletedListingStore(
            directory: directory, accountUID: "fixture", keyPassword: "", diagnostics: diagnostics)
    }

    private static func bridge(_ directory: URL, diagnostics: PhotoDiagnostics) async throws -> DriveSDKBridge {
        let governor = ProtonRequestGovernor()
        let session = DriveSession(
            session: ProtonSession(uid: "test", accessToken: "", refreshToken: "", keyPassword: ""),
            store: SessionKeychainStore(service: "at.oncloud.encryptedmemories.tests.never-used"),
            accountCacheDirectory: directory, requestGovernor: governor, urlProtocolClasses: [])
        return try await DriveSDKBridge.testBridge(
            directory: directory, session: session, governor: governor, protocols: [],
            seedingRecentlyDeletedWith: diagnostics)
    }

    private static func counters(_ diagnostics: PhotoDiagnostics) -> (readUnknown: Int, writeBlocked: Int) {
        (
            diagnostics.counter(RecentlyDeletedListingStore.readUnknownCounter),
            diagnostics.counter(RecentlyDeletedListingStore.writeBlockedCounter)
        )
    }

    @Test func anUnreadableListingCountsItsReadAndReportsAnIncompleteTrash() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // A file at the listing name that no key opens: the seeding read proves nothing.
        try Data("not a listing".utf8).write(to: directory.appendingPathComponent(RecentlyDeletedListingStore.fileName))
        let diagnostics = PhotoDiagnostics()

        let bridge = try await Self.bridge(directory, diagnostics: diagnostics)
        let report = await bridge.recentlyDeletedReport()
        await bridge.shutdown()

        #expect(Self.counters(diagnostics).readUnknown == 1, "the unknown seeding read counts once")
        #expect(report.uids.isEmpty)
        #expect(!report.isComplete, "an unreadable listing proves nothing about the trash, so no sweep may use it")
        let exported = diagnostics.supportSnapshot().counters
        #expect(
            exported[RecentlyDeletedListingStore.readUnknownCounter] == 1,
            "a support export shows the unknown read")
    }

    @Test func anUnreadableListingCountsEveryDroppedSaveAndKeepsTheFile() throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(RecentlyDeletedListingStore.fileName)
        try Data("not a listing".utf8).write(to: url)
        let diagnostics = PhotoDiagnostics()
        let store = Self.store(directory, diagnostics: diagnostics)

        var identities = RecentlyDeletedIdentities(seededFrom: store.seeding())
        #expect(identities.trashIsUnknown)
        identities.trashed([Self.trashed.uid], items: [Self.trashed])
        store.save(identities.persisted)
        store.save(identities.persisted)

        #expect(Self.counters(diagnostics) == (1, 2), "each save that the block drops counts")
        #expect(
            diagnostics.supportSnapshot().counters[RecentlyDeletedListingStore.writeBlockedCounter] == 2,
            "a support export shows the dropped saves")
        #expect(try Data(contentsOf: url) == Data("not a listing".utf8), "the dropped saves never touched the file")
        #expect(diagnostics.counter("recentlyDeleted.cacheWriteFailed") == 0, "a dropped save is no failed write")
    }

    @Test func theFirstAppliedListingEndsTheUnknownTrash() {
        var identities = RecentlyDeletedIdentities(seededFrom: .unknown)
        #expect(identities.trashIsUnknown)

        let overtaken = identities.beginListing()
        identities.trashed([Self.trashed.uid], items: [Self.trashed])
        #expect(identities.received([], ticket: overtaken) == .overtakenByChange)
        #expect(identities.trashIsUnknown, "a stale listing proves nothing about the trash")

        let ticket = identities.beginListing()
        #expect(identities.received([Self.trashed], ticket: ticket) == .applied)
        #expect(!identities.trashIsUnknown, "an applied listing tells what the trash holds")
        #expect(identities.ordered == [Self.trashed.uid])
    }

    @Test func anAbsentListingCountsNothingAndReportsACompleteTrash() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let diagnostics = PhotoDiagnostics()

        let bridge = try await Self.bridge(directory, diagnostics: diagnostics)
        let report = await bridge.recentlyDeletedReport()
        await bridge.shutdown()

        #expect(Self.counters(diagnostics) == (0, 0), "no file proves an empty trash state: nothing to count")
        #expect(report.uids.isEmpty)
        #expect(report.isComplete, "an absent listing keeps the earlier sweep behavior")
        let store = Self.store(directory, diagnostics: diagnostics)
        #expect(store.seeding() == .absent)
        store.save(.init(listing: [Self.trashed]))
        #expect(Self.counters(diagnostics) == (0, 0), "a session without a stored file saves without a block")
        #expect(store.seeding() == .found(.init(listing: [Self.trashed])))
    }

    @Test func aReadableListingReportsItsPhotosAsACompleteTrash() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let diagnostics = PhotoDiagnostics()
        Self.store(directory, diagnostics: diagnostics).save(.init(listing: [Self.trashed]))

        let bridge = try await Self.bridge(directory, diagnostics: diagnostics)
        let report = await bridge.recentlyDeletedReport()
        await bridge.shutdown()

        #expect(Self.counters(diagnostics) == (0, 0))
        #expect(report.uids == [Self.trashed.uid], "the stored listing keeps its thumbnails before a listing runs")
        #expect(report.isComplete)
        #expect(!RecentlyDeletedIdentities(seededFrom: .found(.init(listing: [Self.trashed]))).trashIsUnknown)
    }
}

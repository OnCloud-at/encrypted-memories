import Foundation
import PhotosCore
import Testing

@testable import ProtonDriveBackend

struct TimelineStorageUpgradeTests {
    @Test func anExistingTimelineKeepsItsRowsCursorOrderAndTrashWaits() throws {
        let resources = try #require(Bundle.module.resourceURL)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.copyItem(at: resources.appendingPathComponent("MainStorage"), to: directory)
        defer { try? FileManager.default.removeItem(at: directory) }

        let timelineURL = directory.appendingPathComponent("library.sqlite")
        let timeline = try #require(TimelineMetadataStore(url: timelineURL))
        defer { timeline.close() }
        let order = try #require(TimelineOrderMetadataStore(url: directory.appendingPathComponent("order.sqlite")))
        defer { order.close() }

        let cursor = "main-cursor"
        #expect(
            timeline.validationToken()
                == TimelineInventoryValidationTokenPolicy.persistedToken(remoteEventToken: cursor))
        #expect(TimelineInventoryValidationTokenPolicy.remoteEventToken(from: timeline.validationToken()) == cursor)
        #expect(timeline.continuityRecoveryState() == .absent)
        #expect(timeline.continuityProbeState() == .absent)
        #expect(timeline.setContinuityProbePending(true))
        #expect(timeline.continuityProbeState() == .stored("1"))
        #expect(timeline.setContinuityProbePending(false))
        #expect(timeline.continuityProbeState() == .absent)
        for suffix in ["continuity-pending", "continuity-probe", "qualification-pending"] {
            #expect(TimelineMetadataStore.recoveryMarker(at: timelineURL.appendingPathExtension(suffix)) == .absent)
        }

        let items = try timeline.load()
        #expect(Set(items.map(\.uid.nodeID)) == ["a", "b"])
        #expect(try order.readRevision() > 0)
        let ordered = try order.enrichWithVerifiedRevision(items)
        let first = try #require(ordered.first { $0.uid.nodeID == "a" })
        #expect(first.timelineOrder?.exactCaptureTime == Date(timeIntervalSince1970: 500.75))

        let qualification = try #require(
            TimelineEventDeltaQualification(read: timeline.eventDeltaQualification(), appVersion: "1.2.2-fixture"))
        #expect(qualification.attempts == 3)
        #expect(qualification.matches == 3)
        #expect(!qualification.attemptInProgress)
        #expect(qualification.allows([.added]))
        let cadence = try #require(TimelineEventDeltaCadence(stored: timeline.eventDeltaCadence()))
        #expect(cadence.updates == 1)
        #expect(cadence.listedAt == 500)

        let trash = RecentlyDeletedListingStore(directory: directory, accountUID: "fixture", keyPassword: "")
        let identities = RecentlyDeletedIdentities(seededFrom: trash.seeding())
        let local = PhotoUID(volumeID: "volume", nodeID: "local")
        let remote = PhotoUID(volumeID: "volume", nodeID: "remote")
        #expect(identities.listing?.map(\.uid.nodeID).sorted() == ["listed", "local"])
        #expect(identities.listing?.first { $0.uid.nodeID == "listed" }?.isVideo == true)
        #expect(identities.photosTrashedHereAwaitingLibrary == [local])
        let read = LibraryListingRead(listed: [local, remote], readAt: Date(timeIntervalSince1970: 501))
        #expect(identities.lagging(in: read, now: read.readAt) == [local, remote])
        #expect(!identities.hasRestoredPhotos)
    }
}

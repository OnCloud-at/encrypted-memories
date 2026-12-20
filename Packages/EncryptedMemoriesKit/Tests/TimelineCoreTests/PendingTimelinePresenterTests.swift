import Foundation
import GridCore
import PhotosCore
import Testing

@testable import TimelineCore
@testable import UploadCore

@Suite @MainActor struct PendingTimelinePresenterTests {
    private let base = Date(timeIntervalSince1970: 1_750_000_000)

    private func remote(_ node: String, second: TimeInterval) -> PhotoItem {
        PhotoItem(
            uid: PhotoUID(volumeID: "vol", nodeID: node), captureTime: base.addingTimeInterval(second),
            mediaType: "image/jpeg")
    }

    private func tile(
        _ id: String,
        second: TimeInterval,
        handoff: PhotoUID? = nil,
        settled: Bool = false,
        badge: PendingUploadBadge = .waiting,
        replaces: [PhotoUID] = []
    ) -> PendingTile {
        let key = PendingSourceKey(kind: .photoLibraryAsset, identifier: id)
        return PendingTile(
            key: key,
            item: PhotoItem(uid: key.localUID, captureTime: base.addingTimeInterval(second), mediaType: "image/heic"),
            revision: UploadBackupRevision(rawValue: 1),
            handoff: handoff,
            isSettled: settled,
            badge: badge,
            displayName: id,
            replaces: replaces
        )
    }

    private func pending(
        _ tiles: [PendingTile], membership: UInt64, progress: [PhotoUID: Int] = [:]
    )
        -> PendingBackupSnapshot
    {
        PendingBackupSnapshot(membershipRevision: membership, progressRevision: 0, tiles: tiles, progress: progress)
    }

    private func settle(_ presenter: PendingTimelinePresenter) async -> PendingTimelinePresentation {
        await presenter.waitUntilIdle()
        return presenter.current
    }

    /// A backed-up photo shows at once through its local tile; the later listing only swaps the tile (#971).
    @Test func anUploadedTileKeepsItsPositionAndStaysOpenableUntilTheProtonPhotoIsListed() async {
        let presenter = PendingTimelinePresenter()
        let older = remote("older", second: 10)
        let newer = remote("newer", second: 30)
        let uploaded = remote("uploaded", second: 20)
        let uploadedTile = tile("uploaded", second: 20, handoff: uploaded.uid, badge: .done)
        presenter.setRemote(TimelineSnapshot(orderedItems: [older, newer]))
        presenter.setPending(pending([uploadedTile], membership: 1), enabled: true)
        let shown = await settle(presenter)
        #expect(shown.items.map(\.uid) == [older.uid, uploadedTile.item.uid, newer.uid])
        #expect(shown.snapshot.index(of: uploadedTile.item.uid) == 1, "The viewer opens the local tile")
        #expect(shown.localUIDs == [uploadedTile.item.uid])
        #expect(shown.uploadBadges[uploadedTile.item.uid] == .done)
        #expect(shown.uploadBadges.handovers.isEmpty, "No Proton photo took over yet")
    }

    /// A complete listing that lacks the Proton photo of a settled tile reports that tile with the start of the
    /// listing. A listing of unknown completeness, an unsettled tile and a listed photo report nothing.
    @Test func aCompleteListingReportsTheSettledTilesWhosePhotoItLacks() async {
        let presenter = PendingTimelinePresenter()
        var reports: [(Set<PendingHandoffIdentity>, Date)] = []
        presenter.onRemoteAbsence = { reports.append(($0, $1)) }
        let listed = remote("listed", second: 10)
        presenter.setPending(
            pending(
                [
                    tile("listed", second: 10, handoff: listed.uid, settled: true, badge: .done),
                    tile("missing", second: 20, handoff: PhotoUID(volumeID: "vol", nodeID: "missing"), settled: true),
                    tile("uploading", second: 30, handoff: PhotoUID(volumeID: "vol", nodeID: "uploading")),
                ], membership: 1),
            enabled: true)
        presenter.setRemote(TimelineSnapshot(orderedItems: [listed]))
        _ = await settle(presenter)
        #expect(reports.isEmpty, "a listing of unknown completeness proves nothing")

        let start = base.addingTimeInterval(100)
        presenter.setRemote(TimelineSnapshot(orderedItems: [listed]), listedSince: start)
        _ = await settle(presenter)
        let missing = PendingSourceKey(kind: .photoLibraryAsset, identifier: "missing")
        #expect(reports.count == 1)
        #expect(reports.first?.0.map(\.key) == [missing])
        #expect(reports.first?.0.map(\.revision) == [UploadBackupRevision(rawValue: 1)])
        #expect(reports.first?.0.map(\.remote) == [PhotoUID(volumeID: "vol", nodeID: "missing")])
        #expect(reports.map(\.1) == [start])
    }

    /// The support report carries the rechecks of photos that a complete listing lacked: counts only.
    @Test func theSupportReportCarriesTheRecheckCounts() async {
        let sources = SupportDiagnosticsSources(trail: SupportEventTrail())
        let presenter = PendingTimelinePresenter(now: { Date() }, supportSources: sources)
        var counts = PendingGridCounts()
        counts.rechecksReopened = 4
        counts.rechecksStillInProton = 3
        counts.rechecksNotDone = 2
        counts.recheckEndedBackedUp = 1
        counts.recheckEndedUploaded = 5
        counts.recheckEndedSkippedDeletion = 6
        counts.oldestOpenHandoffAgeSeconds = 90
        presenter.setPending(PendingBackupSnapshot(membershipRevision: 1, counts: counts), enabled: true)
        _ = await settle(presenter)

        let grid = sources.pendingGridSnapshot()
        #expect(grid.rechecksReopened == 4)
        #expect(grid.rechecksStillInProton == 3)
        #expect(grid.rechecksNotDone == 2)
        #expect(grid.recheckEndedBackedUp == 1)
        #expect(grid.recheckEndedUploaded == 5)
        #expect(grid.recheckEndedSkippedDeletion == 6)
        #expect(grid.oldestOpenHandoffAgeSeconds == 90)
    }

    @Test func aCountOnlySnapshotUpdatesSupportWithoutAMembershipChange() async {
        let sources = SupportDiagnosticsSources(trail: SupportEventTrail())
        let presenter = PendingTimelinePresenter(now: { Date(timeIntervalSince1970: 1) }, supportSources: sources)
        presenter.setPending(PendingBackupSnapshot(membershipRevision: 1), enabled: true)
        _ = await settle(presenter)
        var counts = PendingGridCounts()
        counts.rechecksStillInProton = 1

        presenter.setPending(PendingBackupSnapshot(membershipRevision: 1, counts: counts), enabled: true)

        #expect(sources.pendingGridSnapshot().rechecksStillInProton == 1)
    }

    @Test(arguments: [false, true])
    func remoteEditBeforePendingMetadataNeverShowsBothPhotos(stalePending: Bool) async throws {
        let harness = try EditPendingHarness(date: base)
        defer { harness.closeStores() }
        let presenter = PendingTimelinePresenter(replacementLookup: { [ledger = harness.recorder.replacementLedger] in
            ledger.replacementHandoffs()
        })
        let earlier = remote("earlier", second: 10)
        let uploaded = remote("edit", second: 10)
        var presentations: [PendingTimelinePresentation] = []
        presenter.onChange = { presentations.append($0) }
        presenter.setRemote(TimelineSnapshot(orderedItems: [earlier]))
        _ = await settle(presenter)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 1), replaces: [earlier.uid])
        if stalePending {
            presenter.setPending(
                pending([tile("p", second: 10, replaces: [earlier.uid])], membership: 1), enabled: true)
            _ = await settle(presenter)
        }
        harness.handoff(revision: 1, remote: uploaded.uid)
        // No coordinator snapshot or metadata fetch has delivered this handoff.
        presenter.setRemote(TimelineSnapshot(orderedItems: [earlier, uploaded]))
        #expect(await settle(presenter).items.map(\.uid) == (stalePending ? [uploaded.uid] : [earlier.uid]))
        presenter.setPending(
            pending(
                [tile("p", second: 10, handoff: uploaded.uid, settled: true, replaces: [earlier.uid])], membership: 2),
            enabled: true)
        #expect(await settle(presenter).items.map(\.uid) == [uploaded.uid])
        #expect(!presentations.isEmpty)
        for presentation in presentations {
            let uids = Set(presentation.items.map(\.uid))
            #expect(
                !uids.contains(earlier.uid) || (!uids.contains(uploaded.uid) && !uids.contains(harness.key.localUID)))
        }
    }

    @Test func olderListedHandoffDoesNotSuppressNewerPendingEditOrItsFailureBadge() async throws {
        let harness = try EditPendingHarness(date: base)
        defer { harness.closeStores() }
        let original = remote("original", second: 10)
        let previous = remote("previous", second: 10)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 2), replaces: [original.uid])
        harness.handoff(revision: 2, remote: previous.uid)
        let presenter = PendingTimelinePresenter(
            replacementLookup: { [ledger = harness.recorder.replacementLedger] in ledger.replacementHandoffs() })
        presenter.setRemote(TimelineSnapshot(orderedItems: [original, previous]))
        let edit = PendingTile(
            key: harness.key, item: tile("p", second: 10).item, revision: UploadBackupRevision(rawValue: 3),
            handoff: nil, isSettled: false, badge: .waiting, displayName: "p", replaces: [previous.uid])
        presenter.setPending(pending([edit], membership: 1), enabled: true)
        let uploading = await settle(presenter)
        #expect(uploading.items.map(\.uid) == [edit.item.uid])
        #expect(uploading.localUIDs == [edit.item.uid])
        let failed = PendingTile(
            key: edit.key, item: edit.item, revision: edit.revision, handoff: nil, isSettled: false,
            badge: .attention, displayName: "p", replaces: edit.replaces)
        presenter.setPending(pending([failed], membership: 2), enabled: true)
        let attention = await settle(presenter)
        #expect(attention.items.map(\.uid) == [edit.item.uid])
        #expect(attention.uploadBadges[edit.item.uid] == .attention)
        presenter.reset()
    }

    @Test(arguments: [false, true])
    func newerEditWithoutListedHandoffHidesOlderCommittedRemote(unlistedHandoff: Bool) async throws {
        let harness = try EditPendingHarness(date: base)
        defer { harness.closeStores() }
        let original = remote("original", second: 10)
        let previous = remote("previous", second: 10)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 2), replaces: [original.uid])
        harness.handoff(revision: 2, remote: previous.uid)
        let presenter = PendingTimelinePresenter(
            replacementLookup: { [ledger = harness.recorder.replacementLedger] in ledger.replacementHandoffs() })
        var presentations: [PendingTimelinePresentation] = []
        presenter.onChange = { presentations.append($0) }
        let edit = PendingTile(
            key: harness.key, item: tile("p", second: 10).item, revision: UploadBackupRevision(rawValue: 3),
            handoff: unlistedHandoff ? remote("unlisted", second: 10).uid : nil,
            isSettled: false, badge: .waiting, displayName: "p")
        presenter.setPending(pending([edit], membership: 1), enabled: true)
        presenter.setRemote(TimelineSnapshot(orderedItems: [original, previous]))
        #expect(await settle(presenter).items.map(\.uid) == [edit.item.uid])
        for presentation in presentations {
            let uids = Set(presentation.items.map(\.uid))
            #expect(!uids.contains(previous.uid) || !uids.contains(edit.item.uid))
        }
        presenter.reset()
    }

    @Test(arguments: ["exclude", "missing"])
    func removedPendingSourceDropsLedgerAndShowsEarlierPhotoAgain(removal: String) async throws {
        let harness = try EditPendingHarness(date: base)
        defer { harness.closeStores() }
        let original = remote("original", second: 10)
        let previous = remote("previous", second: 10)
        let revision = UploadBackupRevision(rawValue: 2)
        harness.enqueue(revision: 2, state: .uploading)
        harness.recorder.recordUploadEvidence(source: harness.source, revision: revision, replaces: [original.uid])
        harness.handoff(revision: 2, remote: previous.uid)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 3), replaces: [original.uid])
        let other = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "other", resource: .primary)
        harness.recorder.recordUploadEvidence(source: other, revision: revision, replaces: [original.uid])
        await harness.coordinator.start()
        let presenter = PendingTimelinePresenter(
            replacementLookup: { [ledger = harness.recorder.replacementLedger] in ledger.replacementHandoffs() })
        presenter.setRemote(TimelineSnapshot(orderedItems: [original, previous]))
        presenter.setPending(await harness.coordinator.currentSnapshot(), enabled: true)
        #expect(await settle(presenter).items.map(\.uid) == [previous.uid])
        if removal == "exclude" {
            #expect(await harness.coordinator.exclude([harness.key.localUID]))
        } else {
            await harness.coordinator.noteSourcesMissing([harness.key.localUID])
        }
        let removed = await harness.wait { $0.tiles.isEmpty }
        #expect(harness.recorder.replacementLedger.evidence(for: harness.key, revision: revision) == nil)
        #expect(
            harness.recorder.replacementLedger.evidence(
                for: harness.key, revision: UploadBackupRevision(rawValue: 3)) == nil)
        #expect(harness.recorder.replacementLedger.replacementHandoffs().isEmpty)
        #expect(harness.recorder.replacementLedger.evidence(for: PendingSourceKey(other), revision: revision) != nil)
        presenter.setPending(removed, enabled: true)
        #expect(Set(await settle(presenter).items.map(\.uid)) == [original.uid, previous.uid])
        presenter.reset()
        await harness.coordinator.close()
    }

    @Test func remoteFirstHoldPrefersNewestAncestorAndKeepsItsPositionAfterDeadline() async throws {
        let harness = try EditPendingHarness(date: base)
        defer { harness.closeStores() }
        let clock = TestClock(base)
        let before = remote("a-before", second: 10)
        let original = remote("b-original", second: 10)
        let between = remote("bc-between", second: 10)
        let previous = remote("c-previous", second: 10)
        let after = remote("d-after", second: 10)
        let newest = remote("z-newest", second: 10)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 2), replaces: [original.uid])
        harness.handoff(revision: 2, remote: previous.uid)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 3), replaces: [original.uid, previous.uid])
        harness.handoff(revision: 3, remote: newest.uid)
        let presenter = PendingTimelinePresenter(
            now: { clock.now },
            replacementLookup: { [ledger = harness.recorder.replacementLedger] in ledger.replacementHandoffs() })
        presenter.setRemote(TimelineSnapshot(orderedItems: [before, original, between, previous, after, newest]))
        #expect(await settle(presenter).items.map(\.uid) == [before.uid, between.uid, previous.uid, after.uid])
        clock.now = base.addingTimeInterval(PendingTimelinePresenter.tileWaitLimit + 1)
        let other = remote("other", second: 20)
        presenter.setRemote(
            TimelineSnapshot(orderedItems: [before, original, between, previous, after, newest, other]))
        #expect(
            await settle(presenter).items.map(\.uid) == [before.uid, between.uid, newest.uid, after.uid, other.uid])
        presenter.reset()
    }

    @Test func remoteFirstHoldDoesNotRevealAnAncestorHiddenAsTrashed() async throws {
        let harness = try EditPendingHarness(date: base)
        defer { harness.closeStores() }
        let original = remote("original", second: 10)
        let previous = remote("previous", second: 10)
        let newest = remote("newest", second: 10)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 2), replaces: [original.uid])
        harness.handoff(revision: 2, remote: previous.uid)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 3), replaces: [original.uid, previous.uid])
        harness.handoff(revision: 3, remote: newest.uid)
        let presenter = PendingTimelinePresenter(
            replacementLookup: { [ledger = harness.recorder.replacementLedger] in ledger.replacementHandoffs() })
        let settled = PendingTile(
            key: harness.key, item: tile("p", second: 10).item, revision: UploadBackupRevision(rawValue: 3),
            handoff: newest.uid, isSettled: true, badge: .backedUp, displayName: "p",
            replaces: [original.uid, previous.uid])
        presenter.setPending(pending([settled], membership: 1), enabled: true)
        presenter.setRemote(TimelineSnapshot(orderedItems: [original, previous, newest]))
        #expect(await settle(presenter).items.map(\.uid) == [newest.uid])
        presenter.setPending(pending([], membership: 2), enabled: true)
        #expect(await settle(presenter).items.map(\.uid) == [newest.uid])
        presenter.reset()
    }

    @Test func duplicatePendingTileKeysKeepOneVisiblePhoto() async {
        let presenter = PendingTimelinePresenter()
        let edit = tile("p", second: 10)
        presenter.setPending(pending([edit, edit], membership: 1), enabled: true)
        #expect(await settle(presenter).items.map(\.uid) == [edit.item.uid])
        #expect(presenter.current.localUIDs == [edit.item.uid])
        presenter.reset()
    }

    @Test(arguments: [false, true])
    func successiveUnacknowledgedEditsNeverRestoreAnOlderPredecessor(previousListed: Bool) async throws {
        let harness = try EditPendingHarness(date: base)
        defer { harness.closeStores() }
        let original = remote("original", second: 10)
        let previous = remote("previous", second: 10)
        let newest = remote("newest", second: 10)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 2), replaces: [original.uid])
        harness.handoff(revision: 2, remote: previous.uid)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 3), replaces: [previous.uid])
        harness.handoff(revision: 3, remote: newest.uid)
        let presenter = PendingTimelinePresenter(
            replacementLookup: { [ledger = harness.recorder.replacementLedger] in ledger.replacementHandoffs() })
        let edit = PendingTile(
            key: harness.key, item: tile("p", second: 10).item, revision: UploadBackupRevision(rawValue: 3),
            handoff: newest.uid, isSettled: false, badge: .uploading(step: 5), displayName: "p",
            replaces: [previous.uid])
        presenter.setPending(pending([edit], membership: 1), enabled: true)
        presenter.setRemote(
            TimelineSnapshot(orderedItems: previousListed ? [original, previous, newest] : [original, newest]))
        let presentation = await settle(presenter)
        #expect(presentation.items.map(\.uid) == [newest.uid])
        #expect(presentation.uploadBadges[newest.uid] == .uploading(step: 5))
        #expect(presentation.uploadBadges.handovers[newest.uid] == edit.item.uid)
        presenter.reset()
    }

    @Test func successiveEditsKeepTheOnlyListedAncestorUntilTheNewestTileArrives() async throws {
        let harness = try EditPendingHarness(date: base)
        defer { harness.closeStores() }
        let original = remote("original", second: 10)
        let previous = remote("previous", second: 10)
        let newest = remote("newest", second: 10)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 2), replaces: [original.uid])
        harness.handoff(revision: 2, remote: previous.uid)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 3), replaces: [previous.uid])
        harness.handoff(revision: 3, remote: newest.uid)
        let presenter = PendingTimelinePresenter(
            replacementLookup: { [ledger = harness.recorder.replacementLedger] in ledger.replacementHandoffs() })
        presenter.setRemote(TimelineSnapshot(orderedItems: [original]))
        #expect(await settle(presenter).items.map(\.uid) == [original.uid])
        // Neither committed edit is listed yet, and no pending metadata has arrived.
        #expect(presenter.current.localUIDs.isEmpty)
        presenter.setRemote(TimelineSnapshot(orderedItems: [original, newest]))
        #expect(await settle(presenter).items.map(\.uid) == [original.uid])

        try harness.journal.addSuperseded(previous.uid, for: harness.source)
        try harness.journal.settle([previous.uid.nodeID], related: [], trashed: true, for: harness.source)
        harness.enqueue(revision: 1, state: .completed)
        harness.enqueue(revision: 2, state: .completed)
        harness.enqueue(revision: 3, state: .completed)
        await harness.coordinator.start()
        let settled = await harness.wait { $0.tiles.first?.revision == UploadBackupRevision(rawValue: 3) }
        #expect(settled.tiles.first?.isSettled == true)
        presenter.setPending(settled, enabled: true)
        #expect(await settle(presenter).items.map(\.uid) == [newest.uid])
        #expect(presenter.current.uploadBadges.handovers[newest.uid] == harness.key.localUID)
        presenter.reset()
        await harness.coordinator.close()
    }

    @Test func successiveEditsKeepTheNewestListedAncestorWhenTheLatestCommitIsMissing() async throws {
        let harness = try EditPendingHarness(date: base)
        defer { harness.closeStores() }
        let clock = TestClock(base)
        let original = remote("original", second: 10)
        let previous = remote("previous", second: 10)
        let newest = remote("newest", second: 10)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 2), replaces: [original.uid])
        harness.handoff(revision: 2, remote: previous.uid)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 3), replaces: [previous.uid])
        harness.handoff(revision: 3, remote: newest.uid)
        let presenter = PendingTimelinePresenter(
            now: { clock.now },
            replacementLookup: { [ledger = harness.recorder.replacementLedger] in ledger.replacementHandoffs() })
        presenter.setRemote(TimelineSnapshot(orderedItems: [original, previous]))
        #expect(await settle(presenter).items.map(\.uid) == [original.uid])
        clock.now = base.addingTimeInterval(PendingTimelinePresenter.tileWaitLimit + 1)
        // An identical snapshot does not merge again; another listed photo does.
        let other = remote("other", second: 20)
        presenter.setRemote(TimelineSnapshot(orderedItems: [original, previous, other]))
        #expect(Set(await settle(presenter).items.map(\.uid)) == [previous.uid, other.uid])
        presenter.reset()
    }

    @Test(arguments: ["restore", "listing", "limit"])
    func successiveEditAncestorsStayHiddenThroughAcknowledgmentAndRetirement(release: String) async throws {
        let harness = try EditPendingHarness(date: base)
        defer { harness.closeStores() }
        let clock = TestClock(base)
        let original = remote("original", second: 10)
        let previous = remote("previous", second: 10)
        let newest = remote("newest", second: 10)
        try harness.journal.addSuperseded(original.uid, for: harness.source)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 2), replaces: [original.uid])
        harness.handoff(revision: 2, remote: previous.uid)
        try harness.journal.settle([original.uid.nodeID], related: [], trashed: true, for: harness.source)
        harness.recorder.settleUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 2), retired: [original.uid.nodeID])
        try harness.journal.addSuperseded(previous.uid, for: harness.source)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 3), replaces: [previous.uid])
        harness.handoff(revision: 3, remote: newest.uid)
        try harness.journal.settle([previous.uid.nodeID], related: [], trashed: true, for: harness.source)
        harness.enqueue(revision: 1, state: .completed)
        harness.enqueue(revision: 2, state: .completed)
        harness.enqueue(revision: 3, state: .completed)
        await harness.coordinator.start()
        let settled = await harness.wait { $0.tiles.first?.revision == UploadBackupRevision(rawValue: 3) }
        #expect(settled.tiles.first?.isSettled == true)
        #expect(settled.tiles.first?.replaces == [previous.uid])
        let presenter = PendingTimelinePresenter(
            now: { clock.now },
            replacementLookup: { [ledger = harness.recorder.replacementLedger] in ledger.replacementHandoffs() })
        let listed = TimelineSnapshot(orderedItems: [original, previous, newest])
        presenter.setRemote(listed)
        presenter.setPending(settled, enabled: true)
        #expect(await settle(presenter).items.map(\.uid) == [newest.uid])

        let listedHandoffs = await harness.coordinator.currentSnapshot().tiles.compactMap(PendingHandoffIdentity.init)
        await harness.coordinator.noteRemotePresence(Set(listedHandoffs))
        #expect(harness.recorder.replacementLedger.replacementHandoffs().isEmpty)
        let retired = await harness.wait { $0.tiles.isEmpty }
        presenter.setPending(retired, enabled: true)
        #expect(await settle(presenter).items.map(\.uid) == [newest.uid])

        switch release {
        case "restore":
            presenter.showRestored([original.uid])
            #expect(Set(await settle(presenter).items.map(\.uid)) == [original.uid, newest.uid])
        case "listing":
            presenter.setRemote(TimelineSnapshot(orderedItems: [newest]))
            #expect(await settle(presenter).items.map(\.uid) == [newest.uid])
            presenter.setRemote(listed)
            #expect(Set(await settle(presenter).items.map(\.uid)) == [original.uid, previous.uid, newest.uid])
        default:
            clock.now = base.addingTimeInterval(PendingTimelinePresenter.trashedHideLimit + 1)
            // An identical snapshot does not merge again; another listed photo does.
            let other = remote("other", second: 20)
            presenter.setRemote(TimelineSnapshot(orderedItems: [original, previous, newest, other]))
            #expect(
                Set(await settle(presenter).items.map(\.uid)) == [original.uid, previous.uid, newest.uid, other.uid])
        }
        presenter.reset()
        await harness.coordinator.close()
    }

    @Test(arguments: [false, true])
    func bufferedEvidenceDoesNotWidenSettledReplacementAtStartup(settleAfterEventRead: Bool) async throws {
        let gate = EditMetadataGate(date: base)
        let linger = EditMembershipGate()
        let harness = try EditPendingHarness(
            date: base, doneLinger: .seconds(60), metadataProvider: gate,
            sleep: { duration in
                if duration == .seconds(60) { await linger.wait(duration) } else { try await Task.sleep(for: duration) }
            })
        var mayCloseStores = false
        defer { if mayCloseStores { harness.closeStores() } }
        let original = remote("original", second: 10)
        let previous = remote("previous", second: 10)
        let newest = remote("newest", second: 10)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 3), replaces: [original.uid, previous.uid])
        harness.handoff(revision: 3, remote: newest.uid)
        if !settleAfterEventRead {
            harness.recorder.settleUploadEvidence(
                source: harness.source, revision: UploadBackupRevision(rawValue: 3), retired: [previous.uid.nodeID])
        }
        harness.enqueue(revision: 2, state: .completed)
        harness.enqueue(revision: 3, state: .completed)

        let start = Task { await harness.coordinator.start() }
        for call in 1...2 {
            let arrived = await gate.waitForCall(call)
            #expect(arrived, "metadata call \(call) must arrive")
            if !arrived {
                await gate.releaseAll()
                let finished = await gate.finish(start)
                #expect(finished, "startup must finish after releasing metadata")
                if finished {
                    await harness.coordinator.close()
                    mayCloseStores = true
                } else {
                    start.cancel()
                }
                return
            }
        }
        if settleAfterEventRead {
            harness.recorder.settleUploadEvidence(
                source: harness.source, revision: UploadBackupRevision(rawValue: 3), retired: [previous.uid.nodeID])
        }
        // The buffered evidence is held after it was read; startup now publishes that state.
        await gate.release(1)
        let finished = await gate.finish(start)
        #expect(finished, "startup must finish after metadata is released")
        guard finished else {
            start.cancel()
            return
        }
        let snapshot = await harness.coordinator.currentSnapshot()
        #expect(snapshot.tiles.first?.revision == UploadBackupRevision(rawValue: 3))
        #expect(snapshot.tiles.first?.isSettled == true)
        #expect(snapshot.tiles.first?.replaces == [previous.uid])
        let listedHandoffs = await harness.coordinator.currentSnapshot().tiles.compactMap(PendingHandoffIdentity.init)
        await harness.coordinator.noteRemotePresence(Set(listedHandoffs))
        #expect(
            harness.recorder.replacementLedger.evidence(
                for: harness.key, revision: UploadBackupRevision(rawValue: 3)) == nil)
        #expect(await harness.coordinator.restore([harness.key.localUID]))
        let duringLinger = await harness.coordinator.currentSnapshot()
        #expect(duringLinger.tiles.first?.replaces == [previous.uid])
        await gate.releaseAll()
        await linger.release()
        await harness.coordinator.close()
        mayCloseStores = true
    }

    @Test func excludedAndReadmittedSourceDoesNotReuseOldReplacement() async throws {
        let harness = try EditPendingHarness(date: base)
        defer { harness.closeStores() }
        let original = remote("original", second: 10)
        let revision = UploadBackupRevision(rawValue: 2)
        harness.enqueue(revision: 2, state: .uploading)
        harness.recorder.recordUploadEvidence(source: harness.source, revision: revision, replaces: [original.uid])
        await harness.coordinator.start()
        let before = await harness.wait { $0.tiles.first?.replaces == [original.uid] }
        #expect(before.tiles.first?.replaces == [original.uid])
        #expect(await harness.coordinator.exclude([harness.key.localUID]))
        #expect(harness.recorder.replacementLedger.evidence(for: harness.key, revision: revision) == nil)
        #expect(await harness.coordinator.restore([harness.key.localUID]))
        let restored = await harness.wait { $0.tiles.first?.revision == revision }
        #expect(restored.tiles.first?.replaces == [])
        let replacement = remote("replacement", second: 10)
        harness.recorder.recordUploadEvidence(source: harness.source, revision: revision, replaces: [replacement.uid])
        let readmitted = await harness.wait { $0.tiles.first?.replaces == [replacement.uid] }
        #expect(readmitted.tiles.first?.replaces == [replacement.uid])
        await harness.coordinator.close()
    }

    @Test func unsettledOlderAncestorShowsAfterNewerSettledEditIsAcknowledged() async throws {
        let harness = try EditPendingHarness(date: base)
        defer { harness.closeStores() }
        let original = remote("original", second: 10)
        let previous = remote("previous", second: 10)
        let newest = remote("newest", second: 10)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 2), replaces: [original.uid])
        harness.handoff(revision: 2, remote: previous.uid)
        try harness.journal.addSuperseded(previous.uid, for: harness.source)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 3), replaces: [original.uid, previous.uid])
        harness.handoff(revision: 3, remote: newest.uid)
        try harness.journal.settle([previous.uid.nodeID], related: [], trashed: true, for: harness.source)
        harness.recorder.settleUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 3), retired: [previous.uid.nodeID])
        harness.enqueue(revision: 2, state: .completed)
        harness.enqueue(revision: 3, state: .completed)
        await harness.coordinator.start()
        let settled = await harness.wait {
            $0.tiles.first?.revision == UploadBackupRevision(rawValue: 3) && $0.tiles.first?.isSettled == true
        }
        #expect(settled.tiles.first?.replaces == [previous.uid])
        let presenter = PendingTimelinePresenter(
            replacementLookup: { [ledger = harness.recorder.replacementLedger] in ledger.replacementHandoffs() })
        presenter.setRemote(TimelineSnapshot(orderedItems: [original, previous, newest]))
        presenter.setPending(settled, enabled: true)
        #expect(await settle(presenter).items.map(\.uid) == [newest.uid])

        let listedHandoffs = await harness.coordinator.currentSnapshot().tiles.compactMap(PendingHandoffIdentity.init)
        await harness.coordinator.noteRemotePresence(Set(listedHandoffs))
        let retired = await harness.wait { $0.tiles.isEmpty }
        presenter.setPending(retired, enabled: true)
        #expect(Set(await settle(presenter).items.map(\.uid)) == [original.uid, newest.uid])
        let other = remote("other", second: 20)
        presenter.setRemote(TimelineSnapshot(orderedItems: [original, previous, newest, other]))
        #expect(Set(await settle(presenter).items.map(\.uid)) == [original.uid, newest.uid, other.uid])
        presenter.reset()
        await harness.coordinator.close()
    }

    @Test func restoredOlderCommittedRemoteShowsWhileNewerEditHasNoListedHandoff() async throws {
        let harness = try EditPendingHarness(date: base)
        defer { harness.closeStores() }
        let original = remote("original", second: 10)
        let previous = remote("previous", second: 10)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 2), replaces: [original.uid])
        harness.handoff(revision: 2, remote: previous.uid)
        let presenter = PendingTimelinePresenter(
            replacementLookup: { [ledger = harness.recorder.replacementLedger] in ledger.replacementHandoffs() })
        let edit = PendingTile(
            key: harness.key, item: tile("p", second: 10).item, revision: UploadBackupRevision(rawValue: 3),
            handoff: nil, isSettled: false, badge: .waiting, displayName: "p")
        presenter.setPending(pending([edit], membership: 1), enabled: true)
        presenter.setRemote(TimelineSnapshot(orderedItems: [original, previous]))
        #expect(await settle(presenter).items.map(\.uid) == [edit.item.uid])
        presenter.showRestored([previous.uid])
        let restored = await settle(presenter)
        #expect(Set(restored.items.map(\.uid)) == [previous.uid, edit.item.uid])
        #expect(restored.localUIDs == [edit.item.uid])
        #expect(restored.uploadBadges[edit.item.uid] == .waiting)
        presenter.reset()
    }

    @Test func missingSourceIgnoresLateHandoffAndAcceptsHigherRevision() async throws {
        let harness = try EditPendingHarness(date: base)
        defer { harness.closeStores() }
        let clock = TestClock(base)
        let original = remote("original", second: 10)
        let uploaded = remote("uploaded", second: 10)
        let revision = UploadBackupRevision(rawValue: 2)
        try harness.journal.addSuperseded(original.uid, for: harness.source)
        harness.enqueue(revision: 2, state: .uploading)
        harness.recorder.recordUploadEvidence(source: harness.source, revision: revision, replaces: [original.uid])
        await harness.coordinator.start()
        let uploading = await harness.wait { $0.tiles.first?.revision == revision && $0.tiles.first?.handoff == nil }
        let presenter = PendingTimelinePresenter(
            now: { clock.now },
            replacementLookup: { [ledger = harness.recorder.replacementLedger] in ledger.replacementHandoffs() })
        presenter.setRemote(TimelineSnapshot(orderedItems: [original]))
        presenter.setPending(uploading, enabled: true)
        #expect(await settle(presenter).items.map(\.uid) == [harness.key.localUID])
        await harness.coordinator.noteSourcesMissing([harness.key.localUID])
        presenter.setPending(await harness.wait { $0.tiles.isEmpty }, enabled: true)
        #expect(await settle(presenter).items.map(\.uid) == [original.uid])

        harness.handoff(revision: 2, remote: uploaded.uid)
        let missing = await harness.wait { $0.tiles.isEmpty }
        presenter.setPending(missing, enabled: true)
        #expect(harness.recorder.replacementLedger.evidence(for: harness.key, revision: revision) == nil)
        #expect(harness.recorder.replacementLedger.replacementHandoffs().isEmpty)
        presenter.setRemote(TimelineSnapshot(orderedItems: [original, uploaded]))
        _ = await settle(presenter)
        clock.now = base.addingTimeInterval(PendingTimelinePresenter.tileWaitLimit + 1)
        let other = remote("other", second: 20)
        presenter.setRemote(TimelineSnapshot(orderedItems: [original, uploaded, other]))
        #expect(Set(await settle(presenter).items.map(\.uid)) == [original.uid, uploaded.uid, other.uid])

        let newer = UploadBackupRevision(rawValue: 3)
        harness.recorder.recordUploadEvidence(source: harness.source, revision: newer, replaces: [original.uid])
        harness.handoff(revision: 3, remote: remote("newer", second: 10).uid)
        #expect(
            harness.recorder.replacementLedger.evidence(for: harness.key, revision: newer)?.replaces == [original.uid])
        #expect(harness.recorder.replacementLedger.replacementHandoffs().map(\.evidence.revision) == [newer])
        presenter.reset()
        await harness.coordinator.close()
    }

    @Test func explicitDisabledBackupStopsTheDurableReplacementOverlay() async throws {
        let harness = try EditPendingHarness(date: base)
        defer { harness.closeStores() }
        let presenter = PendingTimelinePresenter(replacementLookup: { [ledger = harness.recorder.replacementLedger] in
            ledger.replacementHandoffs()
        })
        let earlier = remote("earlier", second: 10)
        let uploaded = remote("edit", second: 10)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 1), replaces: [earlier.uid])
        harness.handoff(revision: 1, remote: uploaded.uid)
        presenter.setRemote(TimelineSnapshot(orderedItems: [earlier, uploaded]))
        #expect(await settle(presenter).items.map(\.uid) == [earlier.uid])
        presenter.setPending(.empty, enabled: false)
        #expect(Set(await settle(presenter).items.map(\.uid)) == [earlier.uid, uploaded.uid])
    }

    @Test func laterEditReplacesOnlyCurrentMainAndKeepsRestoredHistoryVisible() async throws {
        let harness = try EditPendingHarness(date: base)
        defer { harness.closeStores() }
        let presenter = PendingTimelinePresenter(replacementLookup: { [ledger = harness.recorder.replacementLedger] in
            ledger.replacementHandoffs()
        })
        let historical = remote("historical", second: 10)
        let current = remote("current", second: 10)
        let uploaded = remote("edit", second: 10)
        // The old journal still contains a main and its related resource, previously retired and now restored remotely.
        try harness.journal.addSuperseded(historical.uid, for: harness.source)
        try harness.journal.settle(
            [historical.uid.nodeID], related: ["historical-video"], trashed: true, for: harness.source)
        await harness.coordinator.start()
        try harness.journal.addSuperseded(current.uid, for: harness.source)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 2), replaces: [current.uid])
        try harness.journal.settle([current.uid.nodeID], related: [], trashed: true, for: harness.source)
        harness.handoff(revision: 2, remote: uploaded.uid)
        harness.enqueue(revision: 2, state: .completed)
        let settled = await harness.wait { $0.tiles.first?.isSettled == true }
        #expect(settled.tiles.first?.replaces == [current.uid])
        presenter.setPending(settled, enabled: true)
        presenter.setRemote(TimelineSnapshot(orderedItems: [historical, current, uploaded]))
        #expect(Set(await settle(presenter).items.map(\.uid)) == [historical.uid, uploaded.uid])
        await harness.coordinator.close()
    }

    @Test func uploadSettledInsideMembershipIntervalNeverShowsBothPhotos() async throws {
        let gate = EditMembershipGate()
        let harness = try EditPendingHarness(
            date: base, membershipInterval: .seconds(60),
            sleep: { duration in
                await gate.wait(duration)
            })
        defer { harness.closeStores() }
        let presenter = PendingTimelinePresenter(
            replacementLookup: { [ledger = harness.recorder.replacementLedger] in ledger.replacementHandoffs() })
        let earlier = remote("earlier", second: 10)
        let uploaded = remote("edit", second: 10)
        presenter.setRemote(TimelineSnapshot(orderedItems: [earlier]))
        _ = await settle(presenter)
        harness.enqueue(revision: 1, state: .completed)
        harness.enqueue(revision: 2, state: .queuedForUpload)
        await harness.coordinator.start()
        let initial = await harness.coordinator.currentSnapshot()
        #expect(initial.tiles.isEmpty)
        try harness.journal.addSuperseded(earlier.uid, for: harness.source)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 2), replaces: [earlier.uid])
        harness.handoff(revision: 2, remote: uploaded.uid)
        try harness.journal.settle([earlier.uid.nodeID], related: [], trashed: true, for: harness.source)
        harness.recorder.settleUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 2), retired: [earlier.uid.nodeID])
        harness.enqueue(revision: 2, state: .completed)
        presenter.setRemote(TimelineSnapshot(orderedItems: [earlier, uploaded]))
        #expect(await settle(presenter).items.map(\.uid) == [earlier.uid])
        // The coordinator handled the new rows and holds their membership publish for the rest of the 60 s interval.
        await gate.waitForSleep(in: .seconds(1) ... .seconds(60))
        #expect(await harness.coordinator.currentSnapshot().membershipRevision == initial.membershipRevision)
        await gate.release()
        let settled = await harness.wait { $0.tiles.first?.isSettled == true }
        presenter.setPending(settled, enabled: true)
        #expect(await settle(presenter).items.map(\.uid) == [uploaded.uid])
        #expect(presenter.current.uploadBadges.handovers[uploaded.uid] == harness.key.localUID)
        await harness.coordinator.close()
    }

    @Test func rebuiltRecorderCoordinatorAndPresenterKeepSettledReplacement() async throws {
        let harness = try EditPendingHarness(date: base)
        defer { harness.closeStores() }
        let earlier = remote("earlier", second: 10)
        let uploaded = remote("edit", second: 10)
        harness.enqueue(revision: 2, state: .uploading)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 2), replaces: [earlier.uid])
        harness.handoff(revision: 2, remote: uploaded.uid)
        try harness.journal.addSuperseded(earlier.uid, for: harness.source)
        try harness.journal.settle([earlier.uid.nodeID], related: [], trashed: true, for: harness.source)
        harness.enqueue(revision: 2, state: .completed)
        await harness.coordinator.start()
        let first = await harness.coordinator.currentSnapshot()
        #expect(first.tiles.first?.replaces == [earlier.uid])
        await harness.rebuild()
        let presenter = PendingTimelinePresenter(
            replacementLookup: { [ledger = harness.recorder.replacementLedger] in ledger.replacementHandoffs() })
        presenter.setPending(await harness.coordinator.currentSnapshot(), enabled: true)
        presenter.setRemote(TimelineSnapshot(orderedItems: [earlier, uploaded]))
        #expect(await settle(presenter).items.map(\.uid) == [uploaded.uid])
        await harness.coordinator.close()
    }

    @Test func keptEarlierPhotoReturnsAfterSettlement() async throws {
        let harness = try EditPendingHarness(date: base)
        defer { harness.closeStores() }
        let presenter = PendingTimelinePresenter(
            replacementLookup: { [ledger = harness.recorder.replacementLedger] in ledger.replacementHandoffs() })
        let earlier = remote("earlier", second: 10)
        let uploaded = remote("edit", second: 10)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 1), replaces: [earlier.uid])
        harness.handoff(revision: 1, remote: uploaded.uid)
        presenter.setRemote(TimelineSnapshot(orderedItems: [earlier, uploaded]))
        presenter.setPending(pending([tile("p", second: 10, replaces: [earlier.uid])], membership: 1), enabled: true)
        #expect(await settle(presenter).items.map(\.uid) == [uploaded.uid])
        harness.recorder.settleUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 1), retired: [])
        // A stale snapshot must still use the recorder's narrowed replacement record.
        presenter.setPending(
            pending([tile("p", second: 10, settled: true, replaces: [earlier.uid])], membership: 2), enabled: true)
        #expect(Set(await settle(presenter).items.map(\.uid)) == [earlier.uid, uploaded.uid])
    }

    // MARK: - Edits of backed-up photos

    /// Proton photos in the same second as the edited photo, so only the anchor decides the place.
    private func sameSecond(_ nodes: [String]) -> [PhotoItem] {
        nodes.map { remote($0, second: 10) }.sorted(by: TimelineOrder.areInIncreasingOrder)
    }

    @Test(arguments: [UploadBackupSyncQueueState.checking, .discovered])
    func anEditWaitsForItsReplacementIdentity(
        state: UploadBackupSyncQueueState
    ) async throws {
        let harness = try EditPendingHarness(date: base)
        defer { harness.closeStores() }
        let presenter = PendingTimelinePresenter()
        let earlier = remote("earlier", second: 10)
        let uploaded = remote("edit", second: 10)
        var presentations: [PendingTimelinePresentation] = []
        presenter.onChange = { presentations.append($0) }
        presenter.setRemote(TimelineSnapshot(orderedItems: [earlier]))
        _ = await settle(presenter)

        // An older retired revision does not prove that this edit replaces the currently listed photo.
        try harness.journal.addSuperseded(PhotoUID(volumeID: "vol", nodeID: "older"), for: harness.source)
        try harness.journal.settle(["older"], related: [], trashed: true, for: harness.source)
        harness.enqueue(revision: 1, state: .completed)
        harness.enqueue(revision: 2, state: state)
        await harness.coordinator.start()
        let checking = await harness.wait { $0.tiles.isEmpty }
        presenter.setPending(checking, enabled: true)
        #expect(await settle(presenter).items.map(\.uid) == [earlier.uid])

        try harness.journal.addSuperseded(earlier.uid, for: harness.source)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 2), replaces: [earlier.uid])
        harness.enqueue(revision: 2, state: .uploading)
        let uploading = await harness.wait { $0.tiles.first?.revision == UploadBackupRevision(rawValue: 2) }
        presenter.setPending(uploading, enabled: true)
        #expect(await settle(presenter).items.map(\.uid) == [harness.key.localUID])

        // The new main may be listed before the runner trashes the earlier main.
        harness.handoff(revision: 2, remote: uploaded.uid)
        let committed = await harness.wait { $0.tiles.first?.handoff == uploaded.uid }
        presenter.setPending(committed, enabled: true)
        presenter.setRemote(TimelineSnapshot(orderedItems: [earlier, uploaded]))
        #expect(await settle(presenter).items.map(\.uid) == [uploaded.uid])

        try harness.journal.settle([earlier.uid.nodeID], related: [], trashed: true, for: harness.source)
        harness.enqueue(revision: 2, state: .completed)
        let settled = await harness.wait { $0.tiles.first?.isSettled == true }
        #expect(
            settled.tiles.first?.replaces == [earlier.uid], "this revision never recovers the older retired history")
        presenter.setPending(settled, enabled: true)
        _ = await settle(presenter)
        let listedHandoffs = await harness.coordinator.currentSnapshot().tiles.compactMap(PendingHandoffIdentity.init)
        await harness.coordinator.noteRemotePresence(Set(listedHandoffs))
        presenter.setPending(await harness.wait { $0.tiles.isEmpty }, enabled: true)
        #expect(await settle(presenter).items.map(\.uid) == [uploaded.uid])

        for presentation in presentations {
            let uids = Set(presentation.items.map(\.uid))
            #expect(!uids.isEmpty, "the earlier photo stays until the edit can take its place")
            #expect(
                !uids.contains(earlier.uid)
                    || (!uids.contains(harness.key.localUID) && !uids.contains(uploaded.uid)),
                "no published snapshot shows the earlier photo beside the edit")
        }
        await harness.coordinator.close()
    }

    @Test(arguments: [UploadBackupSyncQueueState.uploading, .completed])
    func anEditThatRetiresBeforeItsFirstTilePublicationNeverShowsBesideItsEarlierPhoto(
        state: UploadBackupSyncQueueState
    ) async throws {
        let harness = try EditPendingHarness(date: base)
        defer { harness.closeStores() }
        let presenter = PendingTimelinePresenter()
        let earlier = remote("earlier", second: 10)
        let uploaded = remote("edit", second: 10)
        var presentations: [PendingTimelinePresentation] = []
        presenter.onChange = { presentations.append($0) }
        presenter.setRemote(TimelineSnapshot(orderedItems: [earlier]))
        _ = await settle(presenter)

        await harness.coordinator.start()
        // The runner retires the earlier photo before this process consumes its upload evidence.
        // No pending tile has read the superseded identity yet.
        try harness.journal.addSuperseded(earlier.uid, for: harness.source)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 2), replaces: [earlier.uid])
        try harness.journal.settle([earlier.uid.nodeID], related: [], trashed: true, for: harness.source)
        harness.handoff(revision: 2, remote: uploaded.uid)
        harness.enqueue(revision: 2, state: state)
        presenter.setPending(
            await harness.wait { $0.tiles.first?.handoff == uploaded.uid && $0.tiles.first?.replaces.isEmpty == false },
            enabled: true)
        #expect(await settle(presenter).items.map(\.uid) == [harness.key.localUID])

        presenter.setRemote(TimelineSnapshot(orderedItems: [earlier, uploaded]))
        #expect(await settle(presenter).items.map(\.uid) == [uploaded.uid])
        harness.enqueue(revision: 2, state: .completed)
        presenter.setPending(await harness.wait { $0.tiles.first?.isSettled == true }, enabled: true)
        _ = await settle(presenter)
        let listedHandoffs = await harness.coordinator.currentSnapshot().tiles.compactMap(PendingHandoffIdentity.init)
        await harness.coordinator.noteRemotePresence(Set(listedHandoffs))
        presenter.setPending(await harness.wait { $0.tiles.isEmpty }, enabled: true)
        #expect(await settle(presenter).items.map(\.uid) == [uploaded.uid])

        for presentation in presentations {
            let uids = Set(presentation.items.map(\.uid))
            #expect(!uids.isEmpty)
            #expect(
                !uids.contains(earlier.uid)
                    || (!uids.contains(harness.key.localUID) && !uids.contains(uploaded.uid)))
        }
        await harness.coordinator.close()
    }

    @Test func anUnchangedRecheckDoesNotHideARestoredEarlierPhoto() async throws {
        let harness = try EditPendingHarness(date: base)
        defer { harness.closeStores() }
        let presenter = PendingTimelinePresenter()
        let earlier = remote("earlier", second: 10)
        let uploaded = remote("edit", second: 10)
        presenter.setRemote(TimelineSnapshot(orderedItems: [earlier]))
        harness.enqueue(revision: 1, state: .completed)
        try harness.journal.addSuperseded(earlier.uid, for: harness.source)
        harness.enqueue(revision: 2, state: .uploading)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 2), replaces: [earlier.uid])
        await harness.coordinator.start()
        presenter.setPending(await harness.coordinator.currentSnapshot(), enabled: true)
        #expect(await settle(presenter).items.map(\.uid) == [harness.key.localUID])

        try harness.journal.settle([earlier.uid.nodeID], related: [], trashed: true, for: harness.source)
        harness.handoff(revision: 2, remote: uploaded.uid)
        harness.enqueue(revision: 2, state: .completed)
        presenter.setPending(await harness.wait { $0.tiles.first?.isSettled == true }, enabled: true)
        presenter.setRemote(TimelineSnapshot(orderedItems: [uploaded]))
        #expect(await settle(presenter).items.map(\.uid) == [uploaded.uid])
        let listedHandoffs = await harness.coordinator.currentSnapshot().tiles.compactMap(PendingHandoffIdentity.init)
        await harness.coordinator.noteRemotePresence(Set(listedHandoffs))
        presenter.setPending(await harness.wait { $0.tiles.isEmpty }, enabled: true)
        _ = await settle(presenter)

        presenter.showRestored([earlier.uid])
        presenter.setRemote(TimelineSnapshot(orderedItems: [earlier, uploaded]))
        #expect(Set(await settle(presenter).items.map(\.uid)) == [earlier.uid, uploaded.uid])

        // The manifest fast path settles a later recheck of B without uploading or replacing anything.
        harness.enqueue(revision: 3, state: .checking)
        harness.handoff(revision: 3, remote: uploaded.uid, kind: .deduplicated)
        harness.enqueue(revision: 3, state: .alreadyBackedUp)
        let rechecked = await harness.wait {
            $0.tiles.first?.revision == UploadBackupRevision(rawValue: 3) && $0.tiles.first?.isSettled == true
        }
        #expect(rechecked.tiles.first?.replaces.isEmpty == true)
        presenter.setPending(rechecked, enabled: true)
        #expect(Set(await settle(presenter).items.map(\.uid)) == [earlier.uid, uploaded.uid])
        await harness.coordinator.close()
    }

    @Test func aRemoteFirstEditReplacesTheEarlierPhotoAfterTheListingDropsIt() async throws {
        let harness = try EditPendingHarness(date: base)
        defer { harness.closeStores() }
        let clock = TestClock(base)
        let presenter = PendingTimelinePresenter(
            now: { clock.now },
            replacementLookup: { [ledger = harness.recorder.replacementLedger] in
                ledger.replacementHandoffs()
            })
        let earlier = remote("earlier", second: 10)
        let uploaded = remote("edit", second: 10)
        presenter.setRemote(TimelineSnapshot(orderedItems: [earlier]))
        _ = await settle(presenter)
        harness.recorder.recordUploadEvidence(
            source: harness.source, revision: UploadBackupRevision(rawValue: 1), replaces: [earlier.uid])
        harness.handoff(revision: 1, remote: uploaded.uid)
        presenter.setRemote(TimelineSnapshot(orderedItems: [uploaded]))
        _ = await settle(presenter)
        clock.now = base.addingTimeInterval(PendingTimelinePresenter.tileWaitLimit + 1)
        presenter.setPending(pending([], membership: 1), enabled: true)
        let presentation = await settle(presenter)

        #expect(presentation.items.map(\.uid) == [uploaded.uid])
        #expect(presentation.replacements[earlier.uid] == uploaded.uid, "an open viewer follows the edit")
    }

    @Test func theSupportReportCountsWhatTheGridHidesWithoutIdentifiers() async {
        let sources = SupportDiagnosticsSources(trail: SupportEventTrail())
        let presenter = PendingTimelinePresenter(now: { Date() }, supportSources: sources)
        let earlier = PhotoUID(volumeID: "vol", nodeID: "earlier")
        let uploaded = PhotoUID(volumeID: "vol", nodeID: "0-new")
        presenter.setRemote(TimelineSnapshot(orderedItems: sameSecond(["a", "earlier", "0-new"])))
        let done = tile("p", second: 10, handoff: uploaded, settled: true, badge: .done, replaces: [earlier])
        presenter.setPending(pending([done], membership: 1), enabled: true)
        _ = await settle(presenter)

        let grid = sources.pendingGridSnapshot()
        #expect(grid.merges >= 1)
        #expect(grid.pendingTiles == 1)
        #expect(grid.remotePhotosListed == 3)
        #expect(grid.remotePhotosHidden == 1)
        #expect(grid.trashedEarlierPhotosHidden == 1)
        #expect(grid.lastMergeAt != nil)
    }

    /// The support report carries the parked photos of the pending grid: counts only.
    @Test func theSupportReportCarriesTheParkedPhotoCounts() async {
        let sources = SupportDiagnosticsSources(trail: SupportEventTrail())
        let presenter = PendingTimelinePresenter(now: { Date() }, supportSources: sources)
        var counts = PendingGridCounts()
        counts.parkedSources = 3
        counts.parkedAdmitted = true
        counts.earlierRevisionsUnknown = 2
        presenter.setPending(PendingBackupSnapshot(membershipRevision: 1, counts: counts), enabled: true)
        _ = await settle(presenter)

        let grid = sources.pendingGridSnapshot()
        #expect(grid.parkedSources == 3)
        #expect(grid.parkedAdmitted)
        #expect(grid.earlierRevisionsUnknown == 2)
    }

    @Test func aTrashedEarlierPhotoStaysHiddenUntilTheListingDropsIt() async {
        let presenter = PendingTimelinePresenter()
        let earlier = PhotoUID(volumeID: "vol", nodeID: "earlier")
        let uploaded = PhotoUID(volumeID: "vol", nodeID: "0-new")
        let listed = sameSecond(["a", "earlier", "0-new"])
        presenter.setRemote(TimelineSnapshot(orderedItems: listed))
        let done = tile("p", second: 10, handoff: uploaded, settled: true, badge: .done, replaces: [earlier])
        presenter.setPending(pending([done], membership: 1), enabled: true)
        _ = await settle(presenter)

        // The tile retires, but the listing still returns the trashed photo.
        presenter.setPending(pending([], membership: 2), enabled: true)
        let lagging = await settle(presenter)
        #expect(!lagging.items.map(\.uid).contains(earlier))
        #expect(lagging.items.map(\.uid).contains(uploaded))

        let withoutEarlier = listed.filter { $0.uid != earlier }
        presenter.setRemote(TimelineSnapshot(orderedItems: withoutEarlier))
        _ = await settle(presenter)
        // The person restores it from Recently Deleted: it shows again.
        presenter.setRemote(TimelineSnapshot(orderedItems: listed))
        let restored = await settle(presenter)
        #expect(restored.items.map(\.uid).contains(earlier))
    }

    @Test func aTrashedPhotoThatThePersonRestoredShowsAgainAtTheLatestAfterTheLimit() async {
        let clock = TestClock(Date(timeIntervalSince1970: 1_000))
        let presenter = PendingTimelinePresenter(now: { clock.now })
        let earlier = PhotoUID(volumeID: "vol", nodeID: "earlier")
        let uploaded = PhotoUID(volumeID: "vol", nodeID: "0-new")
        let listed = sameSecond(["earlier", "0-new"])
        presenter.setRemote(TimelineSnapshot(orderedItems: listed))
        presenter.setPending(
            pending(
                [tile("p", second: 10, handoff: uploaded, settled: true, badge: .done, replaces: [earlier])],
                membership: 1),
            enabled: true)
        _ = await settle(presenter)
        presenter.setPending(pending([], membership: 2), enabled: true)
        let hidden = await settle(presenter)
        #expect(hidden.items.map(\.uid) == [uploaded])

        // Restored on another device before the listing dropped it: the listing keeps returning it.
        clock.now = clock.now.addingTimeInterval(PendingTimelinePresenter.trashedHideLimit + 1)
        presenter.setRemote(TimelineSnapshot(orderedItems: listed + [remote("b", second: 20)]))
        let restored = await settle(presenter)
        #expect(restored.items.map(\.uid).contains(earlier))
    }

    @Test func aTrashedPhotoRestoredInThisAppShowsAtOnce() async {
        let presenter = PendingTimelinePresenter()
        let earlier = PhotoUID(volumeID: "vol", nodeID: "earlier")
        let uploaded = PhotoUID(volumeID: "vol", nodeID: "0-new")
        let listed = sameSecond(["earlier", "0-new"])
        presenter.setRemote(TimelineSnapshot(orderedItems: listed))
        let done = tile("p", second: 10, handoff: uploaded, settled: true, badge: .done, replaces: [earlier])
        presenter.setPending(pending([done], membership: 1), enabled: true)
        #expect(await settle(presenter).items.map(\.uid) == [uploaded])

        presenter.showRestored([earlier])
        #expect(Set(await settle(presenter).items.map(\.uid)) == [earlier, uploaded], "while the tile still shows")
        presenter.setPending(pending([], membership: 2), enabled: true)
        #expect(Set(await settle(presenter).items.map(\.uid)) == [earlier, uploaded], "and after it retired")
    }

    @Test func aRestoreKeepsOnlyTheEditsOfItsMomentFromHidingThePhoto() async {
        let presenter = PendingTimelinePresenter()
        let photo = PhotoUID(volumeID: "vol", nodeID: "photo")
        presenter.setRemote(TimelineSnapshot(orderedItems: sameSecond(["a", "photo"])))
        // Restored before any edit replaced it.
        presenter.showRestored([photo])
        _ = await settle(presenter)

        let edit = tile("p", second: 10, replaces: [photo])
        presenter.setPending(pending([edit], membership: 1), enabled: true)
        let edited = await settle(presenter)
        #expect(!edited.items.map(\.uid).contains(photo), "a later edit replaces it")

        presenter.showRestored([photo])
        let restored = await settle(presenter)
        #expect(restored.items.map(\.uid).contains(photo), "restored while this edit replaced it")

        let secondEdit = PendingTile(
            key: edit.key, item: edit.item, revision: UploadBackupRevision(rawValue: 2), handoff: nil,
            isSettled: false, badge: .waiting, displayName: "p", replaces: [photo])
        presenter.setPending(pending([secondEdit], membership: 2), enabled: true)
        let editedAgain = await settle(presenter)
        #expect(!editedAgain.items.map(\.uid).contains(photo), "a second edit replaces it again")
    }

    @Test func anEarlierPhotoThatTheReplacementKeptShowsAgain() async {
        let presenter = PendingTimelinePresenter()
        let earlier = PhotoUID(volumeID: "vol", nodeID: "earlier")
        let uploaded = PhotoUID(volumeID: "vol", nodeID: "0-new")
        let listed = sameSecond(["earlier", "0-new"])
        presenter.setRemote(TimelineSnapshot(orderedItems: listed))
        presenter.setPending(
            pending(
                [tile("p", second: 10, handoff: uploaded, badge: .uploading(step: 5), replaces: [earlier])],
                membership: 1),
            enabled: true)
        let uploading = await settle(presenter)
        #expect(uploading.items.map(\.uid) == [uploaded])

        presenter.setPending(
            pending([tile("p", second: 10, handoff: uploaded, settled: true, badge: .done)], membership: 2),
            enabled: true)
        let kept = await settle(presenter)
        #expect(Set(kept.items.map(\.uid)) == [earlier, uploaded])
    }

    @Test func linkOnlyHandoffResolvesToThePhotosVolume() async {
        let presenter = PendingTimelinePresenter()
        let uploaded = PhotoUID(volumeID: "vol", nodeID: "dup")
        presenter.setRemote(
            TimelineSnapshot(orderedItems: [PhotoItem(uid: uploaded, captureTime: base, mediaType: "image/jpeg")]))
        presenter.setPending(
            pending(
                [tile("d", second: 0, handoff: PhotoUID(volumeID: "", nodeID: "dup"), settled: true, badge: .done)],
                membership: 1),
            enabled: true)
        let presentation = await settle(presenter)
        #expect(presentation.items.map(\.uid) == [uploaded])
        #expect(presentation.uploadBadges[uploaded] == .done)
    }
}

@MainActor private final class EditPendingHarness {
    let source = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "p", resource: .primary)
    var key: PendingSourceKey { PendingSourceKey(source) }
    let journal: EditReplacementJournalFileStore
    var recorder: PendingBackupEventRecorder
    var coordinator: PendingBackupCoordinator
    private let directory: URL
    private let queue: UploadBackupSyncQueueManifestStore
    let store: PendingBackupManifestStore
    private let date: Date

    init(
        date: Date, membershipInterval: Duration = .zero, doneLinger: Duration = .zero,
        metadataProvider: (any PendingSourceMetadataProviding)? = nil,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) throws {
        self.date = date
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("edit-pending-\(UUID().uuidString)")
        queue = try #require(
            UploadBackupSyncQueueManifestStore(
                url: directory.appendingPathComponent(UploadBackupSyncQueueManifestStore.databaseFileName)))
        store = try #require(
            PendingBackupManifestStore(
                url: directory.appendingPathComponent(PendingBackupManifestStore.databaseFileName)))
        journal = try #require(EditReplacementJournalFileStore(accountDataDirectory: directory))
        recorder = PendingBackupEventRecorder(
            store: store, replacementLedger: .shared(accountDataDirectory: directory), replacementJournal: journal,
            now: { date })
        coordinator = PendingBackupCoordinator(
            store: store, queues: [.photoLibraryAsset: queue],
            metadataProvider: metadataProvider ?? EditPendingMetadata(date: date),
            effects: EditPendingEffects(), recorder: recorder, replacementJournal: journal,
            configuration: .init(
                membershipInterval: membershipInterval, doneLinger: doneLinger, checkmarkDuration: .seconds(3600)),
            now: { date }, sleep: sleep)
    }

    func rebuild() async {
        await coordinator.close()
        recorder.finish()
        let date = date
        recorder = PendingBackupEventRecorder(
            store: store, replacementLedger: .shared(accountDataDirectory: directory), replacementJournal: journal,
            now: { date })
        coordinator = PendingBackupCoordinator(
            store: store, queues: [.photoLibraryAsset: queue], metadataProvider: EditPendingMetadata(date: date),
            effects: EditPendingEffects(), recorder: recorder, replacementJournal: journal,
            configuration: .init(membershipInterval: .zero, doneLinger: .zero, checkmarkDuration: .seconds(3600)),
            now: { date })
        await coordinator.start()
    }

    func enqueue(revision: Int64, state: UploadBackupSyncQueueState, source: UploadSourceIdentity? = nil) {
        let source = source ?? self.source
        let revision = UploadBackupRevision(rawValue: revision)
        #expect(
            queue.upsert(
                UploadBackupSyncQueueEntry(
                    source: source, revision: revision, originalFilename: "p.heic",
                    state: state, updatedAt: date)))
        #expect(
            queue.updateState(
                source: source, revision: revision, state: state, attempts: nil, lastError: nil, updatedAt: date))
    }

    func handoff(revision: Int64, remote: PhotoUID, kind: PendingHandoffKind = .uploaded) {
        #expect(
            recorder.recordHandoff(
                source: source, revision: UploadBackupRevision(rawValue: revision), remote: remote, kind: kind)
                == .recorded)
    }

    func wait(
        _ predicate: @escaping @Sendable (PendingBackupSnapshot) -> Bool,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async -> PendingBackupSnapshot {
        let coordinator = coordinator
        let matched = await withTaskGroup(of: PendingBackupSnapshot?.self) { group in
            group.addTask {
                let current = await coordinator.currentSnapshot()
                if predicate(current) { return current }
                for await snapshot in coordinator.snapshots {
                    if predicate(snapshot) { return snapshot }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(30))
                return nil
            }
            let result = await group.next() ?? nil
            group.cancelAll()
            return result
        }
        if let matched { return matched }
        let snapshot = await coordinator.currentSnapshot()
        #expect(
            predicate(snapshot),
            "the coordinator must reach the requested phase; last snapshot: \(Self.describe(snapshot))",
            sourceLocation: sourceLocation)
        return snapshot
    }

    private static func describe(_ snapshot: PendingBackupSnapshot) -> String {
        let tiles = snapshot.tiles.map {
            "revision=\($0.revision.map { String($0.rawValue) } ?? "-") settled=\($0.isSettled) replaces=\($0.replaces.count)"
        }
        return "membershipRevision=\(snapshot.membershipRevision) tiles=\(tiles)"
    }

    func closeStores() {
        PendingReplacementLedger.clearForSignOut(accountDataDirectory: directory)
        recorder.finish()
        queue.close()
        store.close()
        try? FileManager.default.removeItem(at: directory)
    }
}

private actor EditMetadataGate: PendingSourceMetadataProviding {
    // Startup enqueues its metadata request before the buffered event can request metadata.
    private nonisolated let queue = DispatchSerialQueue(label: "PendingTimelinePresenterTests.EditMetadataGate")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    let date: Date
    private var calls = 0
    private var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var open = false

    init(date: Date) { self.date = date }

    func metadataAnswer(for keys: [PendingSourceKey]) async -> PendingSourceMetadataAnswer {
        PendingSourceMetadataAnswer(metadata: await metadata(for: keys))
    }

    func metadata(for keys: [PendingSourceKey]) async -> [PendingSourceKey: PendingPresentationMetadata] {
        calls += 1
        let call = calls
        if !open { await withCheckedContinuation { waiters[call] = $0 } }
        return Dictionary(
            uniqueKeysWithValues: keys.map {
                ($0, PendingPresentationMetadata(captureTime: date, mediaType: "image/heic", displayName: "p.heic"))
            })
    }

    func waitForCall(_ count: Int) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while calls < count && ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(2)) }
        return calls >= count
    }

    func release(_ call: Int) { waiters.removeValue(forKey: call)?.resume() }
    func finish(_ task: Task<Void, Never>) async -> Bool {
        let (results, continuation) = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingNewest(1))
        let observer = Task {
            await task.value
            continuation.yield(true)
        }
        let timer = Task {
            do {
                try await Task.sleep(for: .seconds(10))
                continuation.yield(false)
            } catch {}
        }
        var iterator = results.makeAsyncIterator()
        let finished = await iterator.next() ?? false
        if !finished { releaseAll() }
        observer.cancel()
        timer.cancel()
        continuation.finish()
        return finished
    }
    func releaseAll() {
        open = true
        for waiter in waiters.values { waiter.resume() }
        waiters.removeAll()
    }
}

private struct EditPendingMetadata: PendingSourceMetadataProviding {
    let date: Date

    func metadata(for keys: [PendingSourceKey]) async -> [PendingSourceKey: PendingPresentationMetadata] {
        Dictionary(
            uniqueKeysWithValues: keys.map {
                ($0, PendingPresentationMetadata(captureTime: date, mediaType: "image/heic", displayName: "p.heic"))
            })
    }
}

private struct EditPendingEffects: PendingBackupEffects {
    func removeFromBackup(kind: UploadSourceIdentity.Kind, identifiers: [String]) async -> Bool { true }
    func returnToBackup(_ keys: [PendingSourceKey]) async -> Set<PendingSourceKey> { Set(keys) }
    func photosVolumeID() async -> String? { "vol" }
    func trashRemote(_ uids: [PhotoUID]) async -> PendingBatchEffectResult { .done }
    func restoreRemote(_ uids: [PhotoUID]) async -> PendingBatchEffectResult { .done }
    func setFavorite(_ uid: PhotoUID, favorite: Bool) async -> PendingEffectResult { .done }
    func addToAlbum(_ uid: PhotoUID, albumID: String) async -> PendingEffectResult { .done }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    private var nextValue: Date?

    init(_ start: Date) { value = start }

    var now: Date {
        get {
            lock.withLock {
                let current = value
                if let nextValue {
                    value = nextValue
                    self.nextValue = nil
                }
                return current
            }
        }
        set { lock.withLock { value = newValue } }
    }
}

private actor EditMembershipGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var released = false
    private var requested: [Duration] = []

    func wait(_ duration: Duration = .zero) async {
        requested.append(duration)
        guard !released else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// Returns once a sleep with a duration in `range` was requested, or after 5 seconds without one.
    func waitForSleep(in range: ClosedRange<Duration>) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !requested.contains(where: range.contains), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    func release() {
        released = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

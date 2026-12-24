import Foundation
import Observation
import PhotosCore
import XCTest
import os

@testable import UploadCore

@MainActor
final class ExactDuplicatesModelTests: XCTestCase {
    private let a1 = PhotoUID(volumeID: "v", nodeID: "a1")
    private let a2 = PhotoUID(volumeID: "v", nodeID: "a2")
    private let a3 = PhotoUID(volumeID: "v", nodeID: "a3")
    private let b1 = PhotoUID(volumeID: "v", nodeID: "b1")
    private let b2 = PhotoUID(volumeID: "v", nodeID: "b2")

    private var groupA: ExactDuplicateGroup {
        ExactDuplicateGroup(contentHash: "A", hashKeyEpoch: "e", members: [a1, a2, a3])
    }
    private var groupB: ExactDuplicateGroup {
        ExactDuplicateGroup(contentHash: "B", hashKeyEpoch: "e", members: [b1, b2])
    }

    private func makeModel(_ finder: FakeDuplicateFinder) -> (ExactDuplicatesModel, TrashLog) {
        let log = TrashLog()
        let model = ExactDuplicatesModel(finder: finder, didTrash: { log.calls.append($0) })
        return (model, log)
    }

    // MARK: - States

    func testTheScreenProgressNeverCountsCandidatesAsDuplicatesOrMovesBackwards() async {
        let candidates = manyGroups(100)
        let finder = FakeDuplicateFinder(scans: [.init(groups: candidates, coverage: .complete)])
        for group in candidates {
            for (index, member) in group.members.enumerated() {
                finder.fingerprints[member] = ExactDuplicateFingerprint(
                    captureTime: Date(timeIntervalSince1970: Double(index)))
            }
        }
        let (model, _) = makeModel(finder)
        var fractions: [Double] = []
        finder.afterRankingPage = { [weak model] in
            guard let model else { return }
            XCTAssertTrue(model.isCheckingGroups)
            XCTAssertEqual(model.visibleGroups, [])
            let line = model.checkingGroupsLine
            if let fraction = line.fraction {
                fractions.append(fraction)
                XCTAssertEqual(line.detail, fraction.formatted(.percent.precision(.fractionLength(0))))
            }
        }
        await model.load(checkAllGroups: true)
        XCTAssertEqual(fractions, [0.24, 0.48, 0.72, 0.96, 1])
        XCTAssertEqual(fractions, fractions.sorted())
        XCTAssertTrue(fractions.allSatisfy { (0...1).contains($0) })
        XCTAssertEqual(model.content, .noDuplicates)
        XCTAssertFalse(model.isCheckingGroups)
        finder.afterRankingPage = nil
    }

    func testAnUnreadableCandidateStaysHiddenAndOffersRetryAfterTheWorkerFinishes() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        finder.unreadableGroups = ["A"]
        let (model, _) = makeModel(finder)
        await model.load(checkAllGroups: true)
        XCTAssertFalse(model.isCheckingGroups)
        XCTAssertNil(model.rankingProgress)
        XCTAssertEqual(model.visibleGroups.map(\.id), ["B"])
        XCTAssertEqual(model.checkFailedNote, L10n.string("duplicates.check_failed"))
        XCTAssertNil(model.metadataCheckNote)
        XCTAssertEqual(finder.rankedGroups.flatMap { $0 }, ["A", "B"], "a failed read is attempted only once")
        finder.unreadableGroups = []
        await model.load()
        XCTAssertEqual(model.visibleGroups.map(\.id), ["A", "B"])
        XCTAssertNil(model.checkFailedNote)
        XCTAssertEqual(finder.rankedGroups.last, ["A"], "retry does not reread checked copies")
    }

    /// The screen goes away as SwiftUI ends it: it disappears, and its load task is cancelled.
    private func leaveScreen(_ model: ExactDuplicatesModel, load: Task<Void, Never>) {
        model.screenDisappeared()
        load.cancel()
    }

    func testReopeningTheScreenWhileTheLibraryCheckRunsShowsItsLiveProgress() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: manyGroups(10), coverage: .indexing)])
        finder.buildProgress = [.init(phase: .indexing, completed: 400, total: 1_000)]
        finder.buildGate.close()
        let (model, _) = makeModel(finder)
        let firstLoad = Task { await model.load(checkAllGroups: true) }
        await assertEventually(
            { finder.buildGate.hasWaiters && !model.isCheckingGroups }, "the candidates are checked, the build runs")
        let beforeLeaving = try XCTUnwrap(model.checkLine)
        XCTAssertEqual(beforeLeaving.fraction, 0.4)
        leaveScreen(model, load: firstLoad)

        finder.scanGate.close()
        let reopened = Task { await model.load(checkAllGroups: true) }
        await assertEventually({ finder.scanGate.hasWaiters }, "the reopened screen reads the groups")
        XCTAssertTrue(model.isCheckingGroups)
        XCTAssertEqual(model.checkingGroupsLine, beforeLeaving, "the screen shows the build that still runs")
        let joinedBefore = PhotoDiagnostics.shared.counter("duplicates.indexBuildJoined")
        finder.scanGate.open()
        await assertEventually(
            { PhotoDiagnostics.shared.counter("duplicates.indexBuildJoined") > joinedBefore },
            "the reopened screen waits for the running build")
        XCTAssertEqual(finder.buildCalls, 1, "the build continued and did not start again")
        XCTAssertEqual(model.checkLine, beforeLeaving)
        finder.buildGate.open()
        await reopened.value
        await firstLoad.value
    }

    func testScreenDisappearanceRevokesAnEnteredRankingPage() async {
        await assertCancellationDropsAnEnteredPage(.screen)
    }

    func testStoppingMergeAllRevokesAnEnteredRankingPage() async {
        await assertCancellationDropsAnEnteredPage(.stop)
    }

    func testPausingMergeAllRevokesAnEnteredRankingPage() async {
        await assertCancellationDropsAnEnteredPage(.pause)
    }

    func testCancellingAMergeRevokesAnEnteredRankingPage() async {
        await assertCancellationDropsAnEnteredPage(.task)
    }

    func testCancellingARankingCallerRevokesAnEnteredRankingPage() async {
        await assertCancellationDropsAnEnteredPage(.caller)
    }

    func testPublicationIsRevokedSynchronouslyBeforeTaskCancellation() async {
        let publication = ExactDuplicateRankingPublication()
        let worker = UUID()
        let merge = UUID()
        publication.worker = worker
        publication.merge = merge
        let entered = BuildGate()
        entered.close()
        let task = Task {
            await withTaskCancellationHandler {
                await entered.pass()
            } onCancel: {
                XCTAssertFalse(publication.owns(worker), "cancellation must observe revoked publication ownership")
            }
        }
        await assertEventually({ entered.hasWaiters }, "the cancellation handler is installed")
        publication.cancel(task, token: worker)
        XCTAssertFalse(publication.owns(worker), "no MainActor hop can delay revocation")
        XCTAssertTrue(publication.owns(merge), "cancelling a scroll worker preserves the merge owner")
        let replacement = UUID()
        publication.worker = replacement
        publication.revoke(worker)
        XCTAssertTrue(publication.owns(replacement), "an old cancellation cannot revoke a replacement worker")
        publication.revoke(merge)
        XCTAssertFalse(publication.owns(merge))
        XCTAssertTrue(publication.owns(replacement))
        entered.open()
        await task.value
    }

    private enum PageCancellation: Equatable { case screen, stop, pause, task, caller }

    private func assertCancellationDropsAnEnteredPage(_ cancellation: PageCancellation) async {
        let candidates = manyGroups(60)
        let pending = Array(candidates.dropFirst(48))
        let affected = pending[0]
        let finder = FakeDuplicateFinder(scans: [.init(groups: candidates, coverage: .complete)])
        let (model, _) = makeModel(finder)
        await model.load()
        let entered = BuildGate()
        let delivered = BuildGate()
        entered.close()
        delivered.close()
        for group in pending {
            finder.fingerprints[group.members[0]] = ExactDuplicateFingerprint(pixelWidth: 1)
            finder.fingerprints[group.members[1]] = ExactDuplicateFingerprint(pixelWidth: 2)
        }
        finder.beforeRankingPage = { _ in await entered.pass() }
        finder.afterRankingPage = {
            XCTAssertTrue(Task.isCancelled, "the entered receiver resumes in the cancelled worker")
            await delivered.pass()
        }
        let merge: Task<Void, Never>?
        if cancellation == .screen {
            merge = nil
            model.groupAppeared(affected.id)
        } else if cancellation == .caller {
            merge = Task { await model.load(checkAllGroups: true) }
        } else {
            finder.mergeGate.close()
            merge = Task { await model.mergeAll() }
        }
        await assertEventually({ entered.hasWaiters }, "the receiver holds the captured metadata page")
        let attempts = finder.rankCalls
        let completed = model.rankingProgress?.completed ?? 0
        switch cancellation {
        case .screen: model.screenDisappeared()
        case .stop:
            model.stopMergeAll()
            XCTAssertEqual(model.mergeProgressLine(in: nil)?.detail, L10n.string("duplicates.stopping"))
        case .pause: model.pauseMerging()
        case .task, .caller: merge?.cancel()
        }
        entered.open()
        await assertEventually({ delivered.hasWaiters }, "the cancelled receiver reaches publication before teardown")
        XCTAssertEqual(model.rankingProgress?.completed ?? 0, completed, "a cancelled page publishes no progress")
        XCTAssertEqual(model.groups.filter { pending.map(\.id).contains($0.id) }.map(\.scanGroup), pending)
        XCTAssertEqual(model.groups.filter { !$0.isRanked }.map(\.id), pending.map(\.id))
        XCTAssertNil(model.groups.first { $0.id == affected.id }?.scanGroup.fingerprint)

        finder.beforeRankingPage = nil
        finder.afterRankingPage = nil
        finder.fingerprints = [:]
        delivered.open()
        if cancellation == .pause {
            await model.runningMergeWorkEnded()
            model.resumeMerging()
            await assertEventually(
                { finder.mergeGate.hasWaiters }, "a fresh pause round publishes the remaining groups")
            XCTAssertEqual(finder.rankCalls, attempts + 1)
            XCTAssertEqual(model.groups.filter(\.isRanked).map(\.id), candidates.map(\.id))
            finder.mergeGate.open()
        }
        if let merge { await merge.value }
        if cancellation != .pause {
            await assertEventually({ finder.activeRankings == 0 }, "the old worker finishes")
            finder.replaceScans([.init(groups: [affected], coverage: .complete)])
            finder.rankGate.close()
            let scans = finder.scanCalls
            let reload = Task { await model.load(checkAllGroups: true) }
            // The fake counts the scan before the model publishes it; the replacement list is out once its check waits.
            await assertEventually(
                { finder.scanCalls == scans + 1 && finder.rankGate.hasWaiters },
                "a replacement scan tests the fingerprint cache")
            XCTAssertEqual(model.groups.map(\.scanGroup), [affected], "cancelled fingerprints cannot split a new scan")
            finder.rankGate.open()
            await reload.value
            XCTAssertEqual(model.visibleGroups.map(\.id), [affected.id], "a fresh worker can publish")
        }
        XCTAssertEqual(finder.maximumConcurrentRankings, 1)
    }

    /// A scroll page that read the metadata before a merge can resume while the merge reports its trash, before the
    /// reload starts. Its old metadata must not decide the group of the replacement scan.
    func testARankingPageThatResumesBeforeTheReloadCannotRefillForgottenMetadata() async {
        let three = ExactDuplicateGroup(contentHash: "A", hashKeyEpoch: "e", members: [a1, a2, a3])
        let left = ExactDuplicateGroup(contentHash: "A", hashKeyEpoch: "e", members: [a1, a3])
        // The opening ranks the first two pages; the group sits after them, so only a scroll page reads it.
        var initial = manyGroups(60)
        initial[48] = three
        let finder = FakeDuplicateFinder(scans: [
            .init(groups: initial, coverage: .complete), .init(groups: [left], coverage: .complete),
        ])
        // The merge trashes a2, and a3 stays because its details changed since the ranking.
        finder.outcomes[three.id] = .merged(kept: a1, trashed: [a2], keptDuplicates: [a3: .differentDetails])
        let trashReport = BuildGate()
        let model = ExactDuplicatesModel(finder: finder) { _ in await trashReport.pass() }
        await model.load()
        let delivery = BuildGate()
        delivery.close()
        finder.beforeRankingPage = { _ in await delivery.pass() }
        model.groupAppeared(three.id)
        await assertEventually({ delivery.hasWaiters }, "a scroll page has read the old metadata")
        finder.beforeRankingPage = nil
        finder.mergeGate.close()
        let merge = Task { await model.merge(groupID: three.id) }
        await assertEventually({ finder.mergeGate.hasWaiters }, "the merge ranked the group")
        finder.fingerprints[a3] = ExactDuplicateFingerprint(pixelWidth: 42)
        trashReport.close()
        finder.mergeGate.open()
        await assertEventually({ trashReport.hasWaiters }, "the merge reports its trash before the reload")

        delivery.open()
        await assertEventually({ finder.activeRankings == 0 }, "the scroll page finishes before the reload")
        finder.rankGate.close()
        trashReport.open()
        await assertEventually(
            { finder.scanCalls == 2 && model.groups.map(\.members) == [[a1, a3]] }, "the reload shows the copies left")

        XCTAssertFalse(model.groups[0].isRanked, "the old metadata cannot check the copies left")
        XCTAssertNil(model.knownDuplicateCount)
        finder.rankGate.open()
        await merge.value
        XCTAssertEqual(model.groups, [], "fresh metadata shows that the copies left have different details")
    }

    func testALateRankingPageCannotCheckAGroupAfterAnInvalidatingMergeReload() async {
        let initial = manyGroups(60)
        let affected = initial[48]
        for outcome: ExactDuplicateMergeOutcome in [
            .merged(kept: affected.members[0], trashed: [], keptDuplicates: [affected.members[1]: .differentDetails]),
            .skipped(.preselectionChanged),
        ] {
            let finder = FakeDuplicateFinder(scans: [
                .init(groups: initial, coverage: .complete), .init(groups: [affected], coverage: .complete),
            ])
            finder.outcomes[affected.id] = outcome
            let (model, _) = makeModel(finder)
            await model.load()
            let delivery = BuildGate()
            delivery.close()
            finder.beforeRankingPage = { _ in await delivery.pass() }
            model.groupAppeared(affected.id)
            await assertEventually({ delivery.hasWaiters }, "a scroll page has read its old metadata")
            finder.beforeRankingPage = nil
            finder.mergeGate.close()
            let merge = Task { await model.mergeAll() }
            await assertEventually({ finder.mergeGate.hasWaiters }, "Merge All accepts its current ranking")
            finder.rankGate.close()
            finder.fingerprints[affected.members[1]] = ExactDuplicateFingerprint(pixelWidth: 42)
            finder.mergeGate.open()
            await assertEventually(
                { finder.scanCalls == 2 && finder.rankGate.hasWaiters }, "the reload checks fresh metadata")
            XCTAssertFalse(model.groups[0].isRanked)
            delivery.open()
            await assertEventually({ finder.activeRankings == 1 }, "the cancelled scroll callback finishes")

            XCTAssertFalse(model.groups[0].isRanked, "old metadata cannot mark the replacement group checked")
            XCTAssertNil(model.knownDuplicateCount)
            XCTAssertEqual(model.visibleGroups, [])
            finder.rankGate.open()
            await merge.value
            XCTAssertEqual(model.groups, [], "fresh metadata shows that these copies have different details")
            XCTAssertNil(model.knownDuplicateCount)
        }
    }

    func testAnInvalidatedScreenScanFailureShowsRetryInsteadOfStaleRows() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        finder.outcomes = ["A": .skipped(.preselectionChanged)]
        let (model, _) = makeModel(finder)
        await model.load(checkAllGroups: true)
        finder.scanError = URLError(.notConnectedToInternet)
        await model.merge(groupID: "A")
        XCTAssertFalse(model.isCheckingGroups)
        XCTAssertFalse(model.canMerge, "the invalidated list remains hidden until a successful retry")
        XCTAssertEqual(model.visibleGroups, [])
        XCTAssertNil(model.totalFreedText)
        XCTAssertNotNil(model.checkFailedNote)
        finder.scanError = nil
        await model.load()
        XCTAssertEqual(model.visibleGroups.map(\.id), ["A"])
        XCTAssertTrue(model.canMerge)
        XCTAssertNil(model.checkFailedNote)
    }

    func testLoadingUntilTheFirstScanFinishes() async {
        let (model, _) = makeModel(FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)]))
        XCTAssertEqual(model.content, .loading)
        XCTAssertNil(model.knownDuplicateCount)
        await model.load()
        XCTAssertEqual(model.content, .groups)
        XCTAssertEqual(model.groups.map(\.id), ["A"])
        XCTAssertEqual(model.knownDuplicateCount, 2)
    }

    func testAnEmptyCompleteScanHasNoDuplicates() async {
        let (model, _) = makeModel(FakeDuplicateFinder(scans: [.init(groups: [], coverage: .complete)]))
        await model.load()
        XCTAssertEqual(model.content, .noDuplicates)
        XCTAssertNil(model.stillCheckingNote)
        XCTAssertFalse(model.canMerge)
    }

    func testAFinishedCheckNeverWaitsAndNamesThePhotosItCouldNotRead() async {
        let (incomplete, _) = makeModel(
            FakeDuplicateFinder(scans: [.init(groups: [], coverage: .incomplete(unresolvedCount: 3))]))
        await incomplete.load()
        XCTAssertEqual(incomplete.content, .noDuplicates, "a finished check shows its result")
        XCTAssertEqual(incomplete.emptyStateCopy.title, L10n.string("duplicates.none_title"))
        XCTAssertEqual(incomplete.emptyStateCopy.description, L10n.string("duplicates.unchecked \(3)"))
        XCTAssertNil(incomplete.checkFailedNote, "a retry cannot read those photos")

        let (unbuilt, _) = makeModel(FakeDuplicateFinder(scans: [.init(groups: [], coverage: .indexing)]))
        await unbuilt.load()
        guard case .failed = unbuilt.content else {
            return XCTFail("a build that left no index offers a retry, got \(unbuilt.content)")
        }

        let (complete, _) = makeModel(FakeDuplicateFinder(scans: [.init(groups: [], coverage: .complete)]))
        await complete.load()
        XCTAssertEqual(complete.emptyStateCopy, PhotoFilter.duplicates.emptyStateCopy)
        XCTAssertNil(complete.uncheckedNote)
    }

    func testAFailedScanShowsAShortReasonAndKeepsShownGroups() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        let (model, _) = makeModel(finder)
        finder.scanError = URLError(.notConnectedToInternet)
        await model.load()
        guard case .failed(let reason) = model.content else {
            return XCTFail("expected a failure, got \(model.content)")
        }
        XCTAssertFalse(reason.isEmpty)

        finder.scanError = nil
        await model.load()
        finder.scanError = URLError(.notConnectedToInternet)
        await model.load()
        XCTAssertEqual(model.content, .groups, "a failed refresh must not hide the groups already shown")
    }

    func testCheckedCountsStayVisibleDuringAReloadAndAfterItFails() async throws {
        let finder = FakeDuplicateFinder(
            scans: [.init(groups: [groupA, groupB], coverage: .complete, byteSizes: ["A": 1_000_000, "B": 10])])
        let (model, _) = makeModel(finder)
        await model.load()
        let freed = try XCTUnwrap(model.totalFreedText)
        let title = model.mergeAllTitle
        let message = model.mergeAllMessage
        let confirm = model.mergeAllConfirmTitle
        finder.scanGate.close()
        let reload = Task { await model.load() }
        await assertEventually({ finder.scanGate.hasWaiters }, "the reload scans while checked groups stay")

        XCTAssertFalse(model.canMerge, "the reload is still running")
        XCTAssertEqual(model.knownDuplicateCount, 3)
        XCTAssertEqual(model.copyCountText, L10n.string("duplicates.copy_count \(5)"))
        XCTAssertEqual(model.totalFreedText, freed)
        XCTAssertEqual(model.mergeAllTitle, title)
        XCTAssertEqual(model.mergeAllMessage, message)
        XCTAssertEqual(model.mergeAllConfirmTitle, confirm)

        finder.scanError = URLError(.notConnectedToInternet)
        finder.scanGate.open()
        await reload.value

        XCTAssertEqual(model.content, .groups, "a failed reload keeps the checked groups")
        XCTAssertEqual(model.knownDuplicateCount, 3)
        XCTAssertEqual(model.copyCountText, L10n.string("duplicates.copy_count \(5)"))
        XCTAssertEqual(model.totalFreedText, freed)
        XCTAssertEqual(model.mergeAllTitle, title)
        XCTAssertEqual(model.mergeAllMessage, message)
        XCTAssertEqual(model.mergeAllConfirmTitle, confirm)
    }

    func testInvalidatedMergeCountsStayHiddenUntilASuccessfulReload() async {
        let smaller = ExactDuplicateGroup(contentHash: "A", hashKeyEpoch: "e", members: [a1, a2])
        for outcome: ExactDuplicateMergeOutcome in [
            .merged(kept: a1, trashed: [], keptDuplicates: [a3: .differentDetails]),
            .skipped(.preselectionChanged),
        ] {
            let finder = FakeDuplicateFinder(scans: [
                .init(groups: [groupA], coverage: .complete), .init(groups: [smaller], coverage: .complete),
            ])
            finder.outcomes = ["A": outcome]
            let (model, _) = makeModel(finder)
            await model.load()
            XCTAssertEqual(model.knownDuplicateCount, 2)
            finder.scanGate.close()
            let merge = Task { await model.mergeAll() }
            await assertEventually({ finder.scanGate.hasWaiters }, "the merge reloads invalidated groups")

            XCTAssertNil(model.knownDuplicateCount)
            XCTAssertNil(model.copyCountText)
            XCTAssertEqual(model.mergeAllTitle, L10n.string("duplicates.merge_all_title_unchecked"))
            XCTAssertEqual(model.mergeAllMessage, L10n.string("duplicates.merge_all_message_unchecked"))
            XCTAssertEqual(model.mergeAllConfirmTitle, L10n.string("duplicates.merge"))
            finder.scanError = URLError(.notConnectedToInternet)
            finder.scanGate.open()
            await merge.value

            XCTAssertNil(model.knownDuplicateCount)
            XCTAssertNil(model.copyCountText)
            XCTAssertEqual(model.mergeAllConfirmTitle, L10n.string("duplicates.merge"))
            finder.scanError = nil
            await model.load()

            XCTAssertEqual(model.knownDuplicateCount, 1)
            XCTAssertEqual(model.copyCountText, L10n.string("duplicates.copy_count \(2)"))
        }
    }

    func testInvalidatedMergeHidesTheCheckedGroupsNoteUntilItsReload() async {
        let smaller = ExactDuplicateGroup(contentHash: "A", hashKeyEpoch: "e", members: [a1, a3])
        let finder = FakeDuplicateFinder(scans: [
            .init(groups: [groupA], coverage: .complete),
            .init(groups: [smaller] + manyGroups(60), coverage: .complete),
        ])
        finder.outcomes = ["A": .merged(kept: a1, trashed: [a2], keptDuplicates: [a3: .differentDetails])]
        let trashGate = BuildGate()
        trashGate.close()
        let model = ExactDuplicatesModel(finder: finder) { _ in await trashGate.pass() }
        await model.load()
        let merge = Task { await model.merge(groupID: "A") }
        await assertEventually({ trashGate.hasWaiters }, "the invalidated merge waits before its reload")

        XCTAssertNil(model.metadataCheckNote)
        XCTAssertNil(model.rankingLine)
        XCTAssertNil(model.knownDuplicateCount)
        trashGate.open()
        await merge.value

        XCTAssertEqual(model.groups.filter(\.isRanked).count, 48)
        XCTAssertEqual(
            model.metadataCheckNote, L10n.string("duplicates.groups_checked \(48.formatted()) \(61.formatted())"))
        XCTAssertNil(model.rankingLine)
    }

    func testInvalidatedMergeHidesAnActiveScrollRankingLine() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA] + manyGroups(100), coverage: .complete)])
        finder.outcomes = ["A": .merged(kept: a1, trashed: [a2], keptDuplicates: [a3: .differentDetails])]
        let trashGate = BuildGate()
        trashGate.close()
        let model = ExactDuplicatesModel(finder: finder) { _ in await trashGate.pass() }
        await model.load()
        finder.rankGate.close()
        model.groupAppeared(model.groups[72].id)
        await assertEventually({ finder.rankGate.hasWaiters }, "scroll ranking runs before the merge")
        XCTAssertNotNil(model.rankingLine)
        let merge = Task { await model.merge(groupID: "A") }
        await assertEventually({ trashGate.hasWaiters }, "the invalidated merge waits while scrolling still ranks")

        XCTAssertNotNil(model.rankingProgress, "the presentation does not stop scroll ranking")
        XCTAssertNil(model.rankingLine)
        finder.rankGate.open()
        await assertEventually({ model.rankingProgress == nil }, "scroll ranking finishes while the merge waits")
        XCTAssertNil(model.metadataCheckNote)
        trashGate.open()
        await merge.value

        XCTAssertNotNil(model.metadataCheckNote, "the successful reload restores current checked-group progress")
    }

    func testAFailedRankingKeepsTheFallbackOrderAndShowsTheGroups() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        finder.rankError = URLError(.timedOut)
        finder.fallback = ["A": [a2, a1, a3]]
        let (model, _) = makeModel(finder)
        await model.load()
        XCTAssertEqual(model.content, .groups)
        XCTAssertEqual(model.groups.first?.members, [a2, a1, a3])
        XCTAssertEqual(model.groups.first?.kept, a2)
        XCTAssertEqual(model.groups.first?.isRanked, false)
    }

    func testTheGroupsShowBeforeTheRankingWithProgressAndNoUncheckedCount() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        finder.fallback = ["A": [a2, a1, a3]]
        finder.ranked = ["A": [a3, a1, a2]]
        finder.rankGate.close()
        let (model, _) = makeModel(finder)
        let load = Task { await model.load() }
        await assertEventually({ finder.rankGate.hasWaiters }, "the load ranks the groups")

        XCTAssertEqual(model.content, .groups, "the list never waits for the ranking")
        XCTAssertEqual(model.groups.first?.kept, a2, "the fallback order chooses the photo to keep until then")
        XCTAssertNil(model.copyCountText, "an unchecked count is hidden")
        XCTAssertNotNil(model.rankingLine, "the metadata check shows progress")
        XCTAssertTrue(model.canMerge)

        finder.rankGate.open()
        await load.value
        XCTAssertEqual(model.groups.first?.members, [a3, a1, a2])
        XCTAssertEqual(model.groups.first?.kept, a3, "a checkmark that nobody chose moves once to the ranked photo")
        XCTAssertNil(model.rankingLine)
    }

    func testAChosenCheckmarkStaysWhenTheFactsArrive() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        finder.fallback = ["A": [a1, a2, a3]]
        finder.ranked = ["A": [a3, a1, a2]]
        finder.rankGate.close()
        let (model, _) = makeModel(finder)
        let load = Task { await model.load() }
        await assertEventually({ finder.rankGate.hasWaiters }, "the load ranks the groups")
        model.keep(a2, inGroup: "A")

        finder.rankGate.open()
        await load.value

        XCTAssertEqual(model.groups.first?.members, [a3, a1, a2], "the ranked order arrives")
        XCTAssertEqual(model.groups.first?.kept, a2, "the photo that the person chose stays checked")
    }

    func testAGroupWhoseFactsCannotBeReadKeepsItsFallbackOrderAndTheOthersAreRanked() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        finder.fallback = ["A": [a2, a1, a3], "B": [b2, b1]]
        finder.ranked = ["A": [a3, a1, a2], "B": [b1, b2]]
        finder.unreadableGroups = ["A"]
        let (model, _) = makeModel(finder)
        await model.load()
        XCTAssertEqual(model.content, .groups)
        XCTAssertEqual(model.groups.map(\.kept), [a2, b1])
        XCTAssertEqual(model.groups.map(\.isRanked), [false, true])
    }

    func testMergeAllReadsTheFactsOfAnUnrankedGroupAndKeepsTheFirstRankedOrTheChosenPhoto() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        finder.fallback = ["A": [a2, a1, a3], "B": [b2, b1]]
        finder.ranked = ["A": [a3, a1, a2], "B": [b1, b2]]
        finder.unreadableGroups = ["A", "B"]
        let (model, _) = makeModel(finder)
        await model.load()
        finder.unreadableGroups = []
        model.keep(b2, inGroup: "B")

        await model.mergeAll()

        XCTAssertEqual(
            finder.rankedGroups.last, ["A", "B"],
            "Merge All reads the facts and the metadata of every unranked group first, a chosen one too")
        XCTAssertEqual(
            finder.merges, [.init(group: "A", kept: a3), .init(group: "B", kept: b2)],
            "the merge keeps the copy that ranks first, as every device does, unless the person chose another")
        XCTAssertEqual(finder.choices, ["A": false, "B": true], "the ranked copy stays a preselection")
    }

    func testMergeAllKeepsASharedMemberInsteadOfTheShownPhotoAndShowsIt() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        finder.fallback = ["A": [a2, a1, a3]]
        finder.ranked = ["A": [a3, a1, a2]]
        finder.unreadableGroups = ["A"]
        let (model, _) = makeModel(finder)
        await model.load()
        finder.unreadableGroups = []
        finder.shared = ["A": [a3]]
        finder.rankGate.close()
        let merge = Task { await model.mergeAll() }
        await assertEventually({ finder.rankGate.hasWaiters }, "Merge All ranks")
        finder.rankGate.open()
        await assertEventually({ !finder.merges.isEmpty }, "the merge runs")
        XCTAssertEqual(finder.merges, [.init(group: "A", kept: a3)], "a trash would end the sharing of a3")
        await merge.value
    }

    func testMergingOneUnrankedGroupKeepsTheCopyThatTheRuleRanksFirst() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        finder.fallback = ["A": [a2, a1, a3]]
        finder.ranked = ["A": [a3, a1, a2]]
        finder.unreadableGroups = ["A"]
        let (model, _) = makeModel(finder)
        await model.load()
        finder.unreadableGroups = []
        let ranksBefore = finder.rankCalls
        XCTAssertEqual(model.groups.first?.kept, a2)

        await model.merge(groupID: "A")

        XCTAssertEqual(
            finder.merges, [.init(group: "A", kept: a3)],
            "the person saw no ranking, so the copy that every device ranks first stays")
        XCTAssertEqual(finder.choices, ["A": false], "the ranked copy stays a preselection")
        XCTAssertEqual(finder.rankCalls, ranksBefore + 1, "the merge reads the metadata of the copies first")
        XCTAssertEqual(model.notice, nil)
    }

    func testAnIncompleteOrIndexingScanShowsTheStillCheckingNoteWithItsGroupsWhileTheCheckRuns() async {
        for coverage in [ExactDuplicateCoverage.indexing, .incomplete(unresolvedCount: 3)] {
            let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: coverage)])
            finder.buildGate.close()
            let (model, _) = makeModel(finder)
            let load = Task { await model.load() }
            await assertEventually({ finder.buildGate.hasWaiters }, "the load builds the index")
            XCTAssertEqual(model.content, .groups, "\(coverage)")
            XCTAssertNotNil(model.stillCheckingNote, "\(coverage)")
            finder.buildGate.open()
            await load.value
            XCTAssertNil(model.stillCheckingNote, "no waiting text after the check: \(coverage)")
            if case .incomplete = coverage {
                XCTAssertEqual(model.uncheckedNote, L10n.string("duplicates.unchecked \(3)"))
                XCTAssertNil(model.checkFailedNote)
            } else {
                XCTAssertEqual(model.checkFailedNote, L10n.string("duplicates.check_failed"))
                XCTAssertNil(model.uncheckedNote)
            }
        }
        let (complete, _) = makeModel(FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)]))
        await complete.load()
        XCTAssertNil(complete.stillCheckingNote)
    }

    // MARK: - The library check

    /// Waits until `condition` holds, for at most two seconds.

    func testTheCheckShowsTheProgressOfTheBuild() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [], coverage: .indexing)])
        finder.buildProgress = [.init(phase: .loading), .init(phase: .indexing, completed: 1_234, total: 15_000)]
        finder.buildGate.close()
        let (model, _) = makeModel(finder)
        let load = Task { await model.load() }
        await assertEventually({ finder.buildGate.hasWaiters }, "the load builds the index")

        XCTAssertEqual(model.checkProgress, .counted(completed: 1_234, total: 15_000))
        XCTAssertEqual(
            model.checkProgressText,
            L10n.string("duplicates.checking_progress \(1_234.formatted()) \(15_000.formatted())"))
        finder.buildGate.open()
        await load.value
        XCTAssertNil(model.checkProgress, "no progress once the build finished")
        XCTAssertNil(model.checkProgressText)
    }

    func testALoadWhileTheIndexBuildsWaitsForThatBuildInsteadOfStartingASecondOne() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [], coverage: .indexing)])
        finder.buildGate.close()
        let (model, _) = makeModel(finder)
        let first = Task { await model.load() }
        await assertEventually({ finder.buildGate.hasWaiters }, "the load builds the index")
        // The gate opens only when the second load has joined the running build; its scan says nothing about that, and
        // a build that ends before the join leaves nothing to wait for.
        let joinedBefore = PhotoDiagnostics.shared.counter("duplicates.indexBuildJoined")
        let second = Task { await model.load() }
        await assertEventually(
            { PhotoDiagnostics.shared.counter("duplicates.indexBuildJoined") > joinedBefore },
            "the second load waits for the running build")
        finder.buildGate.open()
        await first.value
        await second.value
        XCTAssertEqual(finder.buildCalls, 1)
    }

    func testAFailedBuildWithoutGroupsOffersARetryAndKeepsACompleteIndex() async {
        let building = FakeDuplicateFinder(scans: [.init(groups: [], coverage: .indexing)])
        building.buildError = URLError(.notConnectedToInternet)
        let (model, _) = makeModel(building)
        await model.load()
        guard case .failed = model.content else { return XCTFail("expected a failure, got \(model.content)") }

        let complete = FakeDuplicateFinder(scans: [.init(groups: [], coverage: .complete)])
        complete.buildError = URLError(.notConnectedToInternet)
        let (completeModel, _) = makeModel(complete)
        await completeModel.load()
        XCTAssertEqual(completeModel.content, .noDuplicates, "the complete index still answers")
    }

    // MARK: - Freed space

    func testEachGroupAndTheTotalShowTheFreedSpaceInTheSystemByteFormat() async {
        let finder = FakeDuplicateFinder(
            scans: [.init(groups: [groupA, groupB], coverage: .complete, byteSizes: ["A": 1_000_000])])
        let (model, _) = makeModel(finder)
        await model.load()
        let a = model.groups.first { $0.id == "A" }
        XCTAssertEqual(a?.freedBytes, 2_000_000, "one size for each of the two duplicates")
        XCTAssertEqual(
            a?.freedText,
            L10n.string("duplicates.group_frees \(Int64(2_000_000).formatted(.byteCount(style: .file)))"))
        XCTAssertNil(model.groups.first { $0.id == "B" }?.freedText, "an unknown size shows nothing")
        XCTAssertEqual(model.totalFreedBytes, 2_000_000)
        XCTAssertEqual(
            model.totalFreedText,
            L10n.string("duplicates.total_frees \(Int64(2_000_000).formatted(.byteCount(style: .file)))"))
    }

    func testTheTotalGrowsWhileTheCheckFindsGroupsAndSizes() async {
        let finder = FakeDuplicateFinder(scans: [
            .init(groups: [groupA], coverage: .indexing, byteSizes: ["A": 100]),
            .init(groups: [groupA, groupB], coverage: .complete, byteSizes: ["A": 100]),
        ])
        finder.buildChanged = true
        finder.rankSizes = ["B": 50]
        finder.buildGate.close()
        let (model, _) = makeModel(finder)
        let load = Task { await model.load() }
        // The build and the check of the first group run at the same time; the total needs the checked group.
        await assertEventually(
            { finder.buildGate.hasWaiters && model.visibleGroups.map(\.id) == ["A"] },
            "the load builds the index after it checked the first group")
        XCTAssertEqual(model.totalFreedBytes, 200)
        finder.buildGate.open()
        await load.value
        XCTAssertEqual(model.totalFreedBytes, 250, "the new group and the size from the ranking add up")
        XCTAssertEqual(model.groups.first { $0.id == "B" }?.freedBytes, 50)
    }

    func testARescanKeepsTheMemberMissingFromAnEarlierRankingPage() async throws {
        let earlier = ExactDuplicateGroup(contentHash: "A", hashKeyEpoch: "e", members: [a1, a2])
        let finder = FakeDuplicateFinder(scans: [
            .init(groups: [earlier], coverage: .indexing), .init(groups: [groupA], coverage: .complete),
        ])
        finder.buildChanged = true
        finder.buildGate.close()
        let delivery = BuildGate()
        delivery.close()
        finder.beforeRankingPage = { page in
            if page.fingerprints["A"]?.count == 2 { await delivery.pass() }
        }
        let (model, _) = makeModel(finder)
        let load = Task { await model.load() }
        await delivery.waitForArrival()
        let (coverageChanges, signal) = AsyncStream<Void>.makeStream()
        withObservationTracking {
            _ = model.coverage
        } onChange: {
            signal.finish()
        }
        finder.buildGate.open()
        for await _ in coverageChanges {}
        delivery.open()
        await load.value

        let ranked = try XCTUnwrap(model.visibleGroups.first)
        XCTAssertEqual(Set(ranked.members), Set(groupA.members))
    }

    func testNoGroupHasASizeWhenNothingKnowsIt() async {
        let (model, _) = makeModel(FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)]))
        await model.load()
        XCTAssertNil(model.groups.first?.byteSize)
        XCTAssertEqual(model.totalFreedBytes, 0)
        XCTAssertNil(model.totalFreedText)
    }

    // MARK: - One change for each page

    func testMergeAllCountDoesNotObserveAChangedKeeper() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        let (model, _) = makeModel(finder)
        await model.load(checkAllGroups: true)
        let group = try XCTUnwrap(model.visibleGroups.first)
        let other = try XCTUnwrap(group.members.first { $0 != group.kept })
        let changes = OSAllocatedUnfairLock(initialState: 0)
        let title = withObservationTracking {
            model.mergeAllTitle
        } onChange: {
            changes.withLock { $0 += 1 }
        }

        model.keep(other, inGroup: group.id)

        XCTAssertEqual(model.visibleGroups.first?.kept, other)
        XCTAssertEqual(model.mergeAllTitle, title)
        XCTAssertEqual(changes.withLock { $0 }, 0)
    }

    func testARankedPagePublishesOneChangeForAllItsGroups() async {
        let groupC = ExactDuplicateGroup(contentHash: "C", hashKeyEpoch: "e", members: [b1, a1])
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB, groupC], coverage: .complete)])
        finder.ranked = ["A": [a3, a1, a2], "B": [b2, b1], "C": [a1, b1]]
        finder.rankSizes = ["A": 10, "B": 20, "C": 30]
        finder.rankGate.close()
        let (model, _) = makeModel(finder)
        let load = Task { await model.load() }
        await assertEventually({ finder.rankGate.hasWaiters }, "the load ranks the groups")
        let before = model.groupChanges

        finder.rankGate.open()
        await load.value

        XCTAssertEqual(model.groups.filter(\.isRanked).count, 3, "the page ranked every group")
        XCTAssertEqual(model.groupChanges - before, 1, "the screen sees one change for the whole page")
    }

    func testARankedPageLeavesTheOtherGroupsUnchanged() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        finder.unreadableGroups = ["B"]
        finder.ranked = ["A": [a3, a1, a2]]
        finder.facts = ["A": [a3: facts(favorite: true)]]
        finder.rankGate.close()
        let (model, _) = makeModel(finder)
        let load = Task { await model.load() }
        await assertEventually({ finder.rankGate.hasWaiters }, "the load ranks the groups")
        let unchanged = model.groups.first { $0.id == "B" }

        finder.rankGate.open()
        await load.value

        XCTAssertEqual(model.groups.first { $0.id == "A" }?.kept, a3, "the page ranked group A")
        XCTAssertEqual(model.groups.first { $0.id == "B" }, unchanged, "the row of group B has nothing to redraw")
    }

    func testKeepingAnotherCopyPublishesOneChange() async {
        let (model, _) = makeModel(FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)]))
        await model.load()
        let before = model.groupChanges
        model.keep(a2, inGroup: "A")
        XCTAssertEqual(model.groupChanges - before, 1)
        XCTAssertEqual(model.groups[0].kept, a2)
    }

    // MARK: - The viewer of a group

    func testARankingThatLandsDuringAMergeKeepsTheCheckmarkThatTheMergeKeeps() async {
        let groups = manyGroups(60)
        let late = groups[50]
        let finder = FakeDuplicateFinder(scans: [.init(groups: groups, coverage: .complete)])
        let (model, _) = makeModel(finder)
        await model.load()
        let shownKept = model.groups.first { $0.id == late.id }?.kept
        // A scroll ranking of the late group starts first and lands only after Merge All read the same group.
        finder.ranked = [late.id: Array(late.members.reversed())]
        finder.heldGroups = [late.id]
        finder.holdGate.close()
        model.groupAppeared(late.id)
        await assertEventually({ finder.holdGate.hasWaiters }, "the scroll ranking reads the late group")
        finder.heldGroups = []
        finder.mergeGate.close()
        let merge = Task { await model.mergeAll() }
        await assertEventually({ finder.mergeGate.hasWaiters }, "the merge runs")
        // The person saw no ranking of the late group, so Merge All keeps the copy that its own ranking puts first.
        let mergeKept = late.members.last
        XCTAssertNotEqual(mergeKept, shownKept)
        XCTAssertEqual(model.groups.first { $0.id == late.id }?.kept, mergeKept, "Merge All keeps the first copy")

        // The held scroll ranking lands with another order.
        finder.ranked = [late.id: late.members]
        finder.holdGate.open()
        await assertEventually({ finder.activeRankings == 0 }, "the scroll ranking lands")

        XCTAssertEqual(
            model.groups.first { $0.id == late.id }?.kept, mergeKept, "the screen shows what the merge keeps")
        finder.mergeGate.open()
        await merge.value
        XCTAssertEqual(finder.merges.first { $0.group == late.id }?.kept, mergeKept)
    }

    func testAPhotoTrashedElsewhereLeavesItsGroupAndASingleCopyLeavesTheList() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        let (model, log) = makeModel(finder)
        await model.load()
        model.keep(a2, inGroup: "A")

        model.didTrashElsewhere([a2, b1])

        XCTAssertEqual(model.groups.map(\.id), ["A"], "group B has one copy left")
        XCTAssertEqual(model.groups[0].members, [a1, a3])
        XCTAssertEqual(model.groups[0].kept, a1, "the next copy takes the checkmark of the trashed one")
        XCTAssertFalse(model.groups[0].isKeptChosen)
        XCTAssertTrue(log.calls.isEmpty, "the library already removed the photos")
        XCTAssertTrue(finder.merges.isEmpty)
    }

    func testTheViewerOpensTheMembersThatTheLibraryShowsAndWaitsForTheTappedOne() async {
        let (model, _) = makeModel(FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)]))
        await model.load()
        let shown = [a1, a3].map { PhotoItem(uid: $0, captureTime: date(0), mediaType: "image/jpeg") }
        let item = { (uid: PhotoUID) in shown.first { $0.uid == uid } }

        let opened = model.viewerItems(opening: a3, inGroup: "A", item: item)
        XCTAssertEqual(opened?.items.map(\.uid), [a1, a3], "a copy that the library does not show yet stays out")
        XCTAssertEqual(opened?.index, 1)
        XCTAssertNil(model.viewerItems(opening: a2, inGroup: "A", item: item), "the tapped copy is not ready")
        XCTAssertNil(model.viewerItems(opening: b1, inGroup: "A", item: item))
    }

    // MARK: - Facts of each copy

    private func date(_ offset: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_700_000_000 + offset) }

    private func facts(
        shared: Bool = false, sharedAlbum: Bool = false, album: Bool = false, favorite: Bool = false,
        backedUp: Bool = false, date: Date? = nil
    ) -> ExactDuplicateKeepFacts {
        ExactDuplicateKeepFacts(
            isInOwnAlbum: album, isFavorite: favorite, isNamedByManifest: backedUp, captureDate: date, isShared: shared,
            isInSharedAlbum: sharedAlbum)
    }

    /// A ranked group of `a1` and `a2` that keeps `a1`.
    private func rankedPair(
        _ first: ExactDuplicateKeepFacts, _ second: ExactDuplicateKeepFacts
    ) -> ExactDuplicatesModel.Group {
        let pair = ExactDuplicateGroup(contentHash: "P", hashKeyEpoch: "e", members: [a1, a2])
        var group = ExactDuplicatesModel.Group(scanGroup: pair, members: [a1, a2], kept: a1)
        group.rank([a1, a2], shared: [], facts: [a1: first, a2: second])
        return group
    }

    func testTheRankingGivesEachCopyItsBadgesInRankingOrderAndNoBadgeBefore() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        finder.ranked = ["A": [a3, a1, a2]]
        finder.facts = ["A": [a3: facts(shared: true, album: true, favorite: true, backedUp: true), a1: facts()]]
        finder.rankGate.close()
        let (model, _) = makeModel(finder)
        let load = Task { await model.load() }
        await assertEventually({ finder.rankGate.hasWaiters }, "the load ranks the groups")
        XCTAssertEqual(model.groups.first?.badges(of: a3), [], "no badge before the ranking read the facts")
        XCTAssertNil(model.groups.first?.stayReason)

        finder.rankGate.open()
        await load.value
        let group = model.groups.first
        XCTAssertEqual(group?.badges(of: a3), [.shared, .album, .favorite, .backedUpHere])
        XCTAssertEqual(group?.badges(of: a1), [], "no badge means only in the library")
        XCTAssertEqual(group?.badges(of: a2), [], "a member without facts has no badge")
    }

    func testTheKeptCopyStaysForTheFirstFactThatSetsItApartThenForItsAge() {
        let early = date(0)
        let late = date(60 * 60 * 24)
        let cases: [(ExactDuplicateKeepFacts, ExactDuplicateKeepFacts, ExactDuplicateStayReason)] = [
            (facts(shared: true, album: true), facts(album: true), .badge(.shared)),
            (facts(sharedAlbum: true, album: true), facts(album: true), .badge(.shared)),
            (facts(album: true, favorite: true), facts(favorite: true), .badge(.album)),
            (facts(favorite: true, backedUp: true), facts(backedUp: true), .badge(.favorite)),
            (facts(backedUp: true, date: early), facts(date: late), .oldest),
            (facts(favorite: true, date: early), facts(favorite: true, date: late), .oldest),
            (facts(album: true, date: early), facts(album: true, date: early), .identical),
            (facts(date: early), facts(), .identical),
        ]
        for (index, (first, second, reason)) in cases.enumerated() {
            XCTAssertEqual(rankedPair(first, second).stayReason, reason, "case \(index)")
        }
        XCTAssertEqual(
            rankedPair(facts(sharedAlbum: true), facts()).badges(of: a1), [.shared],
            "a copy in a shared album shows the badge that its stay line names")
    }

    func testTheStayReasonNeverNamesTheBackupOfThisDevice() {
        let early = date(0)
        let late = date(60)
        for kept in [facts(backedUp: true), facts(backedUp: true, date: early), facts(backedUp: true, date: late)] {
            for other in [facts(), facts(date: early), facts(date: late), facts(backedUp: true)] {
                let reason = rankedPair(kept, other).stayReason
                XCTAssertNotEqual(reason, .badge(.backedUpHere), "\(kept) against \(other)")
                XCTAssertNotEqual(reason?.text, "Stays: backed up from this device")
            }
        }
        XCTAssertEqual(rankedPair(facts(backedUp: true), facts()).stayReason, .identical)
        let badges = rankedPair(facts(backedUp: true), facts()).badges(of: a1)
        XCTAssertEqual(badges, [.backedUpHere], "the badge stays as information")
    }

    func testAChosenCopyWithoutAnAdvantageStaysBecauseTheCopiesAreIdentical() {
        var group = rankedPair(facts(favorite: true), facts())
        group.kept = a2
        XCTAssertEqual(group.stayReason, .identical, "the merge carries the favorite over, so any copy can stay")
        XCTAssertEqual(group.stayReason?.text, L10n.string("duplicates.stays_any"))
    }

    func testTheFooterJoinsTheReasonAndTheFreedSpaceAndAnUnrankedGroupShowsOnlyTheFreedSpace() async {
        let finder = FakeDuplicateFinder(
            scans: [.init(groups: [groupA, groupB], coverage: .complete, byteSizes: ["A": 1_000_000, "B": 10])])
        finder.unreadableGroups = ["B"]
        finder.facts = ["A": [a1: facts(album: true), a2: facts(), a3: facts()]]
        let (model, _) = makeModel(finder)
        await model.load()
        let frees = L10n.string("duplicates.group_frees \(ExactDuplicatesModel.byteText(2_000_000))")
        XCTAssertEqual(
            model.groups.first { $0.id == "A" }?.footerText,
            "\(L10n.string("duplicates.stays_album")) · \(frees)")
        XCTAssertEqual(
            model.groups.first { $0.id == "B" }?.footerText,
            L10n.string("duplicates.group_frees \(ExactDuplicatesModel.byteText(10))"),
            "before the ranking, only the freed space")
        XCTAssertEqual(
            model.totalFreedText,
            L10n.string("duplicates.total_frees \(ExactDuplicatesModel.byteText(2_000_010))"))
    }

    func testEachCopyHasItsOwnSizeAndTheMergeFreesTheSizesOfTheOtherCopies() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete, byteSizes: ["A": 100])])
        finder.memberSizes = ["A": [a1: 100, a2: 200, a3: 300]]
        let (model, _) = makeModel(finder)
        await model.load()
        XCTAssertEqual(model.groups[0].byteSize(of: a2), 200)
        XCTAssertEqual(model.groups[0].freedBytes, 500, "a1 stays, so a2 and a3 are freed")
        model.keep(a3, inGroup: "A")
        XCTAssertEqual(model.groups[0].freedBytes, 300, "a3 stays, so a1 and a2 are freed")
    }

    func testTheScreenCountsEveryCopyAndOffersToKeepAnyOther() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        let (model, _) = makeModel(finder)
        await model.load()
        XCTAssertEqual(model.copyCount, 5)
        XCTAssertEqual(model.mergeAllTitle, L10n.string("duplicates.merge_all_title \(5)"))
        XCTAssertEqual(model.mergeAllConfirmTitle, L10n.string("duplicates.merge"))
        XCTAssertEqual(model.mergeAllMessage, L10n.string("duplicates.merge_all_message \(3)"))
        XCTAssertEqual(model.keepTitle(for: a1), L10n.string("duplicates.kept"))
        XCTAssertEqual(model.keepTitle(for: a2), L10n.string("duplicates.keep_this_copy"))
        model.keep(a2, inGroup: "A")
        XCTAssertEqual(model.keepTitle(for: a2), L10n.string("duplicates.kept"))
        let group = model.groups[0]
        XCTAssertEqual(group.keepTitle(for: a2), L10n.string("duplicates.kept"), "a row reads its title from its group")
        XCTAssertEqual(group.keepTitle(for: a1), L10n.string("duplicates.keep_this_copy"))
    }

    // MARK: - Ranking only what the screen shows

    private func manyGroups(_ count: Int) -> [ExactDuplicateGroup] {
        (0..<count).map { index in
            ExactDuplicateGroup(
                contentHash: String(format: "G%04d", index), hashKeyEpoch: "e",
                members: [
                    PhotoUID(volumeID: "v", nodeID: "g\(index)-1"), PhotoUID(volumeID: "v", nodeID: "g\(index)-2"),
                ])
        }
    }

    func testOpeningRanksTwoPagesAndScrollingRanksTheShownPageAndTheNext() async {
        let groups = manyGroups(1_500)
        let finder = FakeDuplicateFinder(scans: [.init(groups: groups, coverage: .complete)])
        let (model, _) = makeModel(finder)
        await model.load()
        let size = ExactDuplicatesModel.rankingPageSize
        XCTAssertEqual(Set(finder.rankedGroups.joined()), Set(groups.prefix(2 * size).map(\.id)))
        XCTAssertEqual(model.groups.filter(\.isRanked).count, 2 * size)

        model.groupAppeared(groups[5 * size + 3].id)
        await assertEventually({ model.groups.filter(\.isRanked).count == 4 * size }, "the shown pages rank")
        let expected = groups.prefix(2 * size).map(\.id) + groups[(5 * size)..<(7 * size)].map(\.id)
        XCTAssertEqual(Set(finder.rankedGroups.joined()), Set(expected))
        XCTAssertEqual(finder.rankedGroups.joined().count, 4 * size, "no group is read twice")
    }

    func testTheRankingQueueKeepsTheNewestPagesAndAnOlderPageRanksWhenShownAgain() async {
        let groups = manyGroups(1_500)
        let finder = FakeDuplicateFinder(scans: [.init(groups: groups, coverage: .complete)])
        let (model, _) = makeModel(finder)
        await model.load()
        let size = ExactDuplicatesModel.rankingPageSize
        // The scroll ranking shows no progress row, so the test reads the queue that the model keeps for it.
        func progress(_ total: Int) -> ExactDuplicateScanProgress {
            ExactDuplicateScanProgress(completed: 0, total: total)
        }
        finder.rankGate.close()
        model.groupAppeared(groups[10 * size].id)
        await assertEventually({ finder.rankGate.hasWaiters }, "page 10 ranks")
        model.groupAppeared(groups[20 * size].id)
        await assertEventually({ model.rankingProgress == progress(4 * size) }, "pages 20 and 21 wait")
        model.groupAppeared(groups[30 * size].id)
        // Pages 11, 20, 21, 30, and 31 exceed the queue; page 11 gives way.
        await assertEventually({ model.rankingProgress == progress(5 * size) }, "pages 30 and 31 wait")
        finder.rankGate.open()
        await assertEventually({ model.rankingProgress == nil }, "the ranking finishes")
        let ranked = Set(model.groups.filter(\.isRanked).map(\.id))
        for page in [0, 1, 10, 20, 21, 30, 31] {
            XCTAssertTrue(
                groups[(page * size)..<((page + 1) * size)].allSatisfy { ranked.contains($0.id) }, "page \(page)")
        }
        XCTAssertFalse(ranked.contains(groups[11 * size].id), "the oldest queued page gave way")

        model.groupAppeared(groups[11 * size].id)
        await assertEventually({ model.groups[11 * size].isRanked }, "page 11 ranks when shown again")
    }

    func testAFinishedDegradedCheckShowsNoRetryWithRetainedRankedGroups() async {
        let finder = FakeDuplicateFinder(
            scans: [.init(groups: [groupA], coverage: .incomplete(unresolvedCount: 3))])
        let (model, _) = makeModel(finder)
        await model.load(checkAllGroups: true)

        XCTAssertEqual(finder.buildCalls, 1)
        XCTAssertEqual(model.visibleGroups.map(\.id), ["A"])
        XCTAssertNil(model.checkProgress)
        XCTAssertNil(model.checkFailedNote, "a successfully finished degraded check has no useful Retry")
        XCTAssertEqual(model.uncheckedNote, L10n.string("duplicates.unchecked \(3)"))
    }

    func testTwoServiceInterruptionsOfferRetryInsteadOfWaitingWithoutABuild() async {
        for candidates in [[], [groupA]] {
            let finder = FakeDuplicateFinder(scans: [.init(groups: candidates, coverage: .indexing)])
            finder.buildError = CancellationError()
            let (model, _) = makeModel(finder)
            await model.load(checkAllGroups: true)

            XCTAssertEqual(finder.buildCalls, 2, "the load restarts only once")
            XCTAssertNil(model.checkProgress)
            XCTAssertFalse(model.isCheckingGroups)
            if candidates.isEmpty {
                XCTAssertEqual(model.content, .failed(L10n.string("duplicates.load_failed")))
            } else {
                XCTAssertEqual(model.checkFailedNote, L10n.string("duplicates.check_failed"))
            }
            finder.buildError = nil
            finder.buildChanged = true
            finder.replaceScans([.init(groups: candidates, coverage: .complete)])
            await model.load()
            XCTAssertEqual(finder.buildCalls, 3, "Retry can start a fresh build")
            XCTAssertNil(model.checkFailedNote)
            XCTAssertNotEqual(model.content, .stillChecking)
            XCTAssertTrue(model.isComplete)
        }
    }

    func testAScreenThatOpensAgainReadsNothingForUnchangedGroups() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: manyGroups(60), coverage: .complete)])
        let (model, _) = makeModel(finder)
        await model.load()
        let reads = finder.rankCalls
        await model.load()
        XCTAssertEqual(finder.rankCalls, reads, "the ranked facts stay for the session")
    }

    func testSmallLibraryPublishesTheCheckedCountWithoutScrolling() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: manyGroups(48), coverage: .complete)])
        let (model, _) = makeModel(finder)
        await model.load()
        XCTAssertEqual(model.knownDuplicateCount, 48)
        XCTAssertNil(model.metadataCheckNote)
        XCTAssertEqual(finder.scanCalls, 1)
        XCTAssertEqual(finder.rankedGroups.joined().count, 48)
    }

    func testTheEntryNeverShowsAnUnrankedPageAsChecked() async {
        let groups = manyGroups(60)
        let finder = FakeDuplicateFinder(scans: [.init(groups: groups, coverage: .complete)])
        let (model, _) = makeModel(finder)
        await model.load()

        XCTAssertEqual(model.groups.filter(\.isRanked).count, 48)
        XCTAssertNil(model.knownDuplicateCount)
        XCTAssertNil(model.copyCountText)
        XCTAssertEqual(model.mergeAllTitle, L10n.string("duplicates.merge_all_title_unchecked"))
        XCTAssertEqual(model.mergeAllConfirmTitle, L10n.string("duplicates.merge"))
    }

    func testCheckedMetadataSplitsPublishOnlyTheRemainingCount() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        finder.fingerprints = [a1: described, a2: described, a3: other, b1: described, b2: other]
        let (model, _) = makeModel(finder)
        await model.load()

        XCTAssertEqual(model.groups.map(\.members), [[a1, a2]])
        XCTAssertEqual(model.knownDuplicateCount, 1)
        XCTAssertEqual(model.copyCountText, L10n.string("duplicates.copy_count \(2)"))
    }

    func testEmptyAndMetadataRejectedScansHaveNoEntryCount() async {
        for scanned in [[], [groupB]] {
            let finder = FakeDuplicateFinder(scans: [.init(groups: scanned, coverage: .complete)])
            finder.fingerprints = [b1: described, b2: other]
            let (model, _) = makeModel(finder)
            await model.load()

            XCTAssertEqual(model.groups, [])
            XCTAssertNil(model.knownDuplicateCount)
            XCTAssertNil(model.copyCountText)
        }
    }

    func testAMergePublishesOnlyTheRemainingCheckedCount() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        finder.outcomes["A"] = .merged(kept: a1, trashed: [a2], keptDuplicates: [a3: .neededByLocalSource])
        let (model, _) = makeModel(finder)
        await model.load()
        await model.mergeAll()

        XCTAssertEqual(model.groups.map(\.members), [[a1, a3]])
        XCTAssertEqual(model.knownDuplicateCount, 1)
        XCTAssertEqual(model.copyCountText, L10n.string("duplicates.copy_count \(2)"))
    }

    // MARK: - The photo to keep

    func testTheRankedFirstMemberIsKeptByDefault() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        finder.ranked = ["A": [a3, a1, a2]]
        let (model, _) = makeModel(finder)
        await model.load()
        XCTAssertEqual(model.groups.first?.members, [a3, a1, a2])
        XCTAssertEqual(model.groups.first?.kept, a3)
    }

    /// A merge gives up details of the other copies only after the confirmation of the copy that is still chosen.
    func testChoosingAnotherMemberKeepsItAndOnlyItsConfirmationGivesUpDetails() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        let (model, _) = makeModel(finder)
        await model.load()
        XCTAssertNil(ExactDuplicatesModel.chosenKeep(of: model.groups[0]), "the preselection asks for no confirmation")
        model.keep(a2, inGroup: "A")
        model.keep(b1, inGroup: "A")
        let choice = try XCTUnwrap(ExactDuplicatesModel.chosenKeep(of: model.groups[0]))
        XCTAssertEqual(choice.keep, a2, "a photo of another group is never kept")

        model.keep(a3, inGroup: "A")
        await model.merge(confirming: choice)
        XCTAssertEqual(finder.merges, [], "the choice changed after the confirmation opened")
        model.keep(a2, inGroup: "A")
        await model.merge(confirming: choice)
        model.keep(b2, inGroup: "B")
        await model.merge(groupID: "B")

        XCTAssertEqual(finder.merges, [.init(group: "A", kept: a2), .init(group: "B", kept: b2)])
        let bare = ExactDuplicateFingerprint()
        XCTAssertEqual(finder.requests["A"]?.details, .chosen(shown: [a1: bare, a2: bare, a3: bare], givenUp: []))
        XCTAssertEqual(finder.requests["B"]?.details, .equal, "without a confirmation no detail may leave")
    }

    func testAChoiceSurvivesAReloadUntilTheGroupChanges() async {
        let a4 = PhotoUID(volumeID: a1.volumeID, nodeID: "a4")
        let shrunk = ExactDuplicateGroup(contentHash: "A", hashKeyEpoch: "e", members: [a2, a4])
        let grown = ExactDuplicateGroup(contentHash: "A", hashKeyEpoch: "e", members: [a1, a2, a3, a4])
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        // The shared copy has other details, so each load reads the group again.
        finder.fingerprints = [a1: other]
        finder.shared = ["A": [a1]]
        let (model, _) = makeModel(finder)
        await model.load()
        model.keep(a3, inGroup: "A")
        await model.load()
        XCTAssertEqual(model.groups.first?.kept, a3)
        XCTAssertEqual(model.groups.first?.isKeptChosen, true)

        for member in [a2, a3, a4] { finder.fingerprints[member] = described }
        await model.load()
        XCTAssertEqual(model.groups.first?.isKeptChosen, false, "the details changed since the choice")

        model.keep(a3, inGroup: "A")
        // The saved details of the new copy equal the others, so only its arrival ends the choice.
        finder.stored = finder.fingerprints
        finder.replaceScans([.init(groups: [grown], coverage: .complete)])
        await model.load()
        XCTAssertEqual(model.groups.first.map { Set($0.members) }, [a2, a3, a4])
        XCTAssertEqual(model.groups.first?.isKeptChosen, false, "a copy joined after the choice")

        model.keep(a3, inGroup: "A")
        finder.replaceScans([.init(groups: [shrunk], coverage: .complete)])
        await model.load()
        XCTAssertEqual(model.groups.first?.kept, a2, "a choice that left the group falls back to the ranking")
    }

    // MARK: - Merge

    func testMergingOneGroupRemovesOnlyThatGroupAndHidesTheTrashedPhotos() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        let (model, log) = makeModel(finder)
        await model.load()
        await model.merge(groupID: "B")
        XCTAssertEqual(finder.merges.map(\.group), ["B"])
        XCTAssertEqual(model.groups.map(\.id), ["A"])
        XCTAssertEqual(log.calls, [[b2]])
        XCTAssertNil(model.notice)
        XCTAssertEqual(model.knownDuplicateCount, 2)
        XCTAssertFalse(model.isMerging)
    }

    func testMergeAllMergesEveryGroupAndReportsTheTrashOnce() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        let (model, log) = makeModel(finder)
        await model.load()
        XCTAssertEqual(model.duplicateCount, 3, "Merge All asks for the photos that move to Recently Deleted")
        await model.mergeAll()
        XCTAssertEqual(Set(finder.merges.map(\.group)), ["A", "B"])
        XCTAssertEqual(model.content, .noDuplicates)
        XCTAssertEqual(log.calls.count, 1)
        XCTAssertEqual(Set(log.calls.first ?? []), [a2, a3, b2])
    }

    func testMergeAllHandsEveryGroupToTheFinderInOneBatch() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        let (model, _) = makeModel(finder)
        await model.load()
        await model.mergeAll()
        XCTAssertEqual(finder.batches, [["A", "B"]], "the finder reads the facts that the groups share once")
    }

    // MARK: - Merge All in batches

    /// A loaded model with `count` groups. Merge All ranks the groups after the first two pages itself.
    private func loadedModel(groups count: Int) async -> (ExactDuplicatesModel, FakeDuplicateFinder, TrashLog) {
        let finder = FakeDuplicateFinder(scans: [.init(groups: manyGroups(count), coverage: .complete)])
        let (model, log) = makeModel(finder)
        await model.load()
        return (model, finder, log)
    }

    func testMergeAllHandsTheGroupsToTheFinderInBatchesInTheirOrder() async {
        let (model, finder, log) = await loadedModel(groups: 60)
        let ids = model.groups.map(\.id)
        await model.mergeAll()
        let size = ExactDuplicatesModel.mergeBatchSize
        XCTAssertEqual(size, 25)
        XCTAssertEqual(finder.batches, [Array(ids[0..<25]), Array(ids[25..<50]), Array(ids[50..<60])])
        XCTAssertEqual(log.calls.count, 3, "the library stops showing the photos of each batch")
        XCTAssertEqual(model.content, .noDuplicates)
        XCTAssertNil(model.notice)
        XCTAssertNil(model.mergeAllLine)
        XCTAssertFalse(model.isMergingAll)
    }

    func testABatchInWhichNoGroupMergedStopsMergeAll() async {
        let (model, finder, log) = await loadedModel(groups: 75)
        let ids = model.groups.map(\.id)
        for id in ids[25..<50] { finder.mergeErrors[id] = URLError(.timedOut) }
        await model.mergeAll()
        XCTAssertEqual(finder.batches.count, 2, "no batch follows a batch that failed completely")
        XCTAssertEqual(model.groups.count, 50)
        XCTAssertEqual(log.calls.count, 1)
        XCTAssertEqual(model.notice, .partialFailure(failed: 50, total: 75, canRetry: true))
    }

    func testPartialMergeFailureReportsCountsAndOffersTransientRetry() async {
        let (model, finder, _) = await loadedModel(groups: 60)
        finder.mergeErrors[model.groups[3].id] = URLError(.timedOut)
        await model.mergeAll()
        XCTAssertEqual(model.notice, .partialFailure(failed: 1, total: 60, canRetry: true))
        XCTAssertEqual(model.groups.count, 1)
        XCTAssertEqual(finder.batches.count, 3)
    }

    func testPartialMergeFailureDoesNotOfferRetryForPermanentOrUnknownErrors() async {
        let errors: [any Error] = [
            URLError(.userAuthenticationRequired), URLError(.badURL),
            UploadError.permissionDenied("fixture"), UploadError.backend("fixture"),
        ]
        for error in errors {
            let (model, finder, _) = await loadedModel(groups: 2)
            finder.mergeErrors[model.groups[0].id] = error
            await model.mergeAll()
            XCTAssertEqual(model.notice, .partialFailure(failed: 1, total: 2, canRetry: false))
        }
    }

    func testSuccessfulMergeAllHasNoPartialFailureWarning() async {
        let (model, _, _) = await loadedModel(groups: 3)
        await model.mergeAll()
        XCTAssertNil(model.notice)
    }

    func testPartialMergeFailureRetryUsesOnlyTheRetryableFailedGroups() async {
        let (model, finder, _) = await loadedModel(groups: 4)
        let originalIDs = model.groups.map(\.id)
        let temporary = model.groups[0].id
        let permanent = model.groups[1].id
        finder.mergeErrors[temporary] = URLError(.timedOut)
        finder.mergeErrors[permanent] = UploadError.permissionDenied("fixture")
        await model.mergeAll()
        XCTAssertEqual(model.notice, .partialFailure(failed: 2, total: 4, canRetry: true))
        XCTAssertTrue(model.canRetryFailedMerges)
        finder.mergeErrors[temporary] = nil
        // SwiftUI dismisses its alert before the asynchronous button task starts.
        model.dismissNotice()

        await model.retryFailedMerges()

        XCTAssertEqual(finder.batches, [originalIDs, [temporary]])
        XCTAssertEqual(model.groups.map(\.id), [permanent])
        XCTAssertEqual(model.notice, .partialFailure(failed: 1, total: 4, canRetry: false))
        XCTAssertFalse(model.canRetryFailedMerges)
    }

    func testPartialMergeFailureRecognizesTypedTransientErrors() async {
        let errors: [any Error] = [
            UploadError.transport(code: URLError.timedOut.rawValue, message: "fixture"),
            UploadError.retryableBackend(code: 503, message: "fixture"),
            UploadError.retryableBackend(code: 423, message: "fixture"),
            UploadError.retryableBackend(code: 425, message: "fixture"),
        ]
        for error in errors {
            let (model, finder, _) = await loadedModel(groups: 2)
            finder.mergeErrors[model.groups[0].id] = error
            await model.mergeAll()
            XCTAssertEqual(model.notice, .partialFailure(failed: 1, total: 2, canRetry: true))
            XCTAssertTrue(model.canRetryFailedMerges)
        }
    }

    func testPartialMergeFailureNeverRetriesPermanentFailuresOrARetiredAccount() async {
        for retired in [false, true] {
            let (model, finder, _) = await loadedModel(groups: 2)
            finder.mergeErrors[model.groups[0].id] =
                retired
                ? URLError(.timedOut) : UploadError.permissionDenied("fixture")
            await model.mergeAll()
            if retired { model.retire() }
            XCTAssertFalse(model.canRetryFailedMerges)
            let batches = finder.batches
            await model.retryFailedMerges()
            XCTAssertEqual(finder.batches, batches)
        }
    }

    func testPartialMergeFailureWarnsWhenTransportCancelsAnActiveRun() async {
        let errors: [any Error] = [CancellationError(), URLError(.cancelled), UploadError.cancelled]
        for error in errors {
            let (model, finder, _) = await loadedModel(groups: 2)
            finder.mergeErrors[model.groups[0].id] = error
            await model.mergeAll()
            XCTAssertNotNil(model.notice)
            XCTAssertFalse(model.canRetryFailedMerges)
        }
    }

    func testPartialMergeFailureRetryCanFinishWithoutAWarning() async {
        let (model, finder, _) = await loadedModel(groups: 3)
        let failed = model.groups[0].id
        finder.mergeErrors[failed] = URLError(.timedOut)
        await model.mergeAll()
        finder.mergeErrors[failed] = nil
        await model.retryFailedMerges()
        XCTAssertEqual(finder.batches.last, [failed])
        XCTAssertEqual(model.groups.count, 0)
        XCTAssertNil(model.notice)
    }

    func testPartialMergeFailureDismissalHidesTheRetryOffer() async {
        let (model, finder, _) = await loadedModel(groups: 2)
        finder.mergeErrors[model.groups[0].id] = URLError(.timedOut)
        await model.mergeAll()
        XCTAssertTrue(model.canRetryFailedMerges)
        model.dismissNotice()
        XCTAssertNil(model.notice)
        XCTAssertFalse(model.canRetryFailedMerges)
    }

    func testPartialMergeFailureDoesNotReplaceTheSingleGroupNotice() async {
        let (model, finder, _) = await loadedModel(groups: 2)
        let failed = model.groups[0].id
        finder.mergeErrors[failed] = URLError(.timedOut)
        await model.merge(groupID: failed)
        XCTAssertEqual(model.notice, .failed)
        XCTAssertFalse(model.canRetryFailedMerges)
    }

    func testMergeAllShowsIncompleteNoticeWhenAConfirmedGroupMovesNothing() async {
        let (model, finder, _) = await loadedModel(groups: 2)
        let group = model.groups[0]
        finder.outcomes[group.id] = .merged(kept: group.kept, trashed: [], keptDuplicates: [:])

        await model.mergeAll()

        XCTAssertNotNil(model.notice)
    }

    func testTransportCancellationOfAWholeBatchLeavesALibraryWarning() async {
        let (model, finder, _) = await loadedModel(groups: 60)
        for group in model.groups.prefix(25) { finder.mergeErrors[group.id] = CancellationError() }
        await model.mergeAll()
        XCTAssertEqual(model.notice, .partialFailure(failed: 60, total: 60, canRetry: false))
        XCTAssertFalse(model.canRetryFailedMerges)
        XCTAssertEqual(finder.batches.count, 1)
    }

    func testPartialMergeFailureStopsOnPermanentBatchWithoutOfferingRetry() async {
        let (model, finder, _) = await loadedModel(groups: 60)
        for group in model.groups.prefix(25) { finder.mergeErrors[group.id] = UploadError.permissionDenied("fixture") }
        await model.mergeAll()
        XCTAssertEqual(model.notice, .partialFailure(failed: 60, total: 60, canRetry: false))
        XCTAssertFalse(model.canRetryFailedMerges)
        XCTAssertEqual(finder.batches.count, 1)
    }

    func testPartialMergeFailureRetryKeepsPermanentFailuresWhenACopyOrKeeperStays() async {
        for unreadableKeeper in [false, true] {
            let (model, finder, _) = await loadedModel(groups: 2)
            let temporary = model.groups[0]
            let permanent = model.groups[1].id
            finder.mergeErrors[temporary.id] = URLError(.timedOut)
            finder.mergeErrors[permanent] = UploadError.permissionDenied("fixture")
            await model.mergeAll()
            finder.mergeErrors[temporary.id] = nil
            finder.outcomes[temporary.id] =
                unreadableKeeper
                ? .skipped(.keptUnreadable)
                : .merged(
                    kept: temporary.kept, trashed: [],
                    keptDuplicates: [temporary.members.last!: .copyFailed])

            await model.retryFailedMerges()

            XCTAssertEqual(model.notice, .partialFailure(failed: 1, total: 2, canRetry: false))
            XCTAssertFalse(model.canRetryFailedMerges)
            XCTAssertTrue(model.groups.contains { $0.id == permanent })
        }
    }

    func testPartialMergeFailureRetryExcludesPermanentPartsOfTheSameContentHash() async throws {
        let a4 = PhotoUID(volumeID: "v", nodeID: "a4")
        let four = ExactDuplicateGroup(contentHash: "A", hashKeyEpoch: "e", members: [a1, a2, a3, a4])
        let finder = FakeDuplicateFinder(scans: [.init(groups: [four], coverage: .complete)])
        finder.fingerprints = [a1: described, a2: described, a3: other, a4: other]
        let (model, _) = makeModel(finder)
        await model.load(checkAllGroups: true)
        XCTAssertEqual(model.groups.count, 2, "the real ranking splits the content hash by metadata")
        let temporary = try XCTUnwrap(model.groups.first)
        let permanent = try XCTUnwrap(model.groups.last)
        XCTAssertNotEqual(temporary.id, permanent.id)
        XCTAssertEqual(temporary.scanGroup.contentHash, permanent.scanGroup.contentHash)
        finder.mergeErrors[temporary.id] = URLError(.timedOut)
        finder.mergeErrors[permanent.id] = UploadError.permissionDenied("fixture")
        await model.mergeAll()
        finder.mergeErrors[temporary.id] = nil

        await model.retryFailedMerges()

        XCTAssertEqual(finder.batches.last, [temporary.id], "the same hash never reselects the permanent failure")
        XCTAssertEqual(model.groups.map(\.id), [permanent.id])
        XCTAssertEqual(model.notice, .partialFailure(failed: 1, total: 2, canRetry: false))
    }

    func testPartialMergeFailureUsesOnlyTheStoppingBatchForUnattemptedRetryAdmission() async {
        let (model, finder, _) = await loadedModel(groups: 75)
        let ids = model.groups.map(\.id)
        finder.mergeErrors[ids[0]] = URLError(.timedOut)
        for id in ids[25..<50] { finder.mergeErrors[id] = UploadError.permissionDenied("fixture") }
        await model.mergeAll()
        XCTAssertEqual(model.notice, .partialFailure(failed: 51, total: 75, canRetry: true))
        finder.mergeErrors[ids[0]] = nil

        await model.retryFailedMerges()

        XCTAssertEqual(finder.batches.last, [ids[0]], "a permanent stopping batch does not admit unattempted groups")
        XCTAssertEqual(model.groups.count, 50)
        XCTAssertEqual(model.notice, .partialFailure(failed: 50, total: 75, canRetry: false))
    }

    func testPartialMergeFailurePreservesSingleGroupTransportCancellationNotice() async {
        let (model, finder, _) = await loadedModel(groups: 2)
        let id = model.groups[0].id
        finder.mergeErrors[id] = URLError(.cancelled)
        await model.merge(groupID: id)
        XCTAssertEqual(model.notice, .failed)
    }

    func testPartialMergeFailureKeepsUserStopAsStopped() async {
        let (model, finder, _) = await loadedModel(groups: 60)
        finder.mergeErrors[model.groups[0].id] = URLError(.timedOut)
        finder.mergeGate.close()
        let merge = Task { await model.mergeAll() }
        await assertEventually({ finder.mergeGate.hasWaiters }, "the batch runs")
        model.stopMergeAll()
        XCTAssertEqual(model.mergeProgressLine(in: nil)?.detail, L10n.string("duplicates.stopping"))
        finder.mergeGate.open()
        await merge.value
        XCTAssertEqual(model.notice, .stopped(merged: 24, total: 60))
        XCTAssertFalse(model.canRetryFailedMerges)
    }

    func testOneFailedGroupDoesNotStopMergeAll() async {
        let (model, finder, _) = await loadedModel(groups: 60)
        finder.mergeErrors[model.groups[3].id] = URLError(.timedOut)
        await model.mergeAll()
        XCTAssertEqual(finder.batches.count, 3)
        XCTAssertEqual(model.groups.count, 1)
        XCTAssertEqual(model.notice, .partialFailure(failed: 1, total: 60, canRetry: true))
    }

    /// A connection that stays away longer than a request waits for it stops Merge All, as Stop does.
    func testALostConnectionStopsMergeAllAndLeavesTheOtherGroupsAsTheyAre() async {
        let (model, finder, log) = await loadedModel(groups: 60)
        finder.mergeErrors[model.groups[27].id] = URLError(.notConnectedToInternet)
        await model.mergeAll()
        XCTAssertEqual(finder.merges.count, 28, "no group is tried after the failed one")
        XCTAssertEqual(model.groups.count, 33)
        XCTAssertEqual(log.calls.flatMap { $0 }.count, 27)
        XCTAssertEqual(model.notice, .connectionLost(merged: 27, total: 60))
        XCTAssertEqual(model.notice?.message, L10n.string("backup.issue_network"))
        XCTAssertFalse(model.canRetryFailedMerges, "the untouched groups did not fail")

        let (unranked, unrankedFinder, _) = await loadedModel(groups: 60)
        unrankedFinder.rankError = URLError(.notConnectedToInternet)
        await unranked.mergeAll()
        XCTAssertEqual(unrankedFinder.merges, [], "the loss came while the groups were read")
        XCTAssertEqual(unranked.notice, .connectionLost(merged: 0, total: 60))
        XCTAssertFalse(unranked.isMerging)
    }

    // MARK: - A request that the suspension of the app ended

    /// Merge All with 60 groups. The app goes to the background while the first batch runs; the batch ends with
    /// `failures` and stays paused until `beforeResume` ran. Returns after the run ended.
    private func mergeAllAcrossAPause(
        groups count: Int = 60,
        failures: @MainActor (ExactDuplicatesModel, FakeDuplicateFinder) -> Void,
        beforeResume: @MainActor (ExactDuplicatesModel, FakeDuplicateFinder) async -> Void = { model, _ in
            model.resumeMerging()
        }
    ) async -> (ExactDuplicatesModel, FakeDuplicateFinder) {
        let (model, finder, _) = await loadedModel(groups: count)
        failures(model, finder)
        finder.mergeGate.close()
        let merge = Task { await model.mergeAll() }
        await finder.mergeGate.waitForArrival()
        model.pauseMerging()
        finder.mergeGate.open()
        await model.runningMergeWorkEnded()
        XCTAssertEqual(finder.batches.count, 1, "nothing merges again before the app is active")
        await beforeResume(model, finder)
        await merge.value
        return (model, finder)
    }

    func testAGroupThatFailedWhileTheAppWasAwayMergesOnceMoreAfterTheReturn() async {
        // A read through the SDK fails with an error that names no timeout.
        let errors: [any Error] = [
            URLError(.timedOut), URLError(.networkConnectionLost), UploadError.backend("SDK read failed"),
        ]
        for error in errors {
            var failed = ""
            let (model, finder) = await mergeAllAcrossAPause { model, finder in
                failed = model.groups[3].id
                finder.nextMergeErrors[failed] = error
                finder.failedBeforeWriting.insert(failed)
            }
            // A lost connection ends its batch early, so the rest of that batch follows as one more.
            XCTAssertEqual(
                finder.batches.count, ConnectionLossWait.isConnectionFailure(error) ? 5 : 4, "\(error)")
            XCTAssertEqual(finder.batches.dropFirst().first, [failed], "only the failed group merges again, \(error)")
            XCTAssertEqual(model.groups.count, 0, "\(error)")
            XCTAssertNil(model.notice, "no failed merge, \(error)")
        }
    }

    func testAnAmbiguousWriteDoesNotMergeAgainOnResume() async {
        var failed = ""
        let (model, finder) = await mergeAllAcrossAPause(groups: 4) { model, finder in
            failed = model.groups[0].id
            finder.nextMergeErrors[failed] = UploadError.backend("Trash response was lost")
        }

        XCTAssertEqual(finder.batches.filter { $0.contains(failed) }.count, 1)
        XCTAssertEqual(model.groups.map(\.id), [failed])
        XCTAssertNotNil(model.notice)
    }

    func testABatchThatTheSuspensionEndedCompletelyContinuesMergeAll() async {
        let (model, finder) = await mergeAllAcrossAPause { model, finder in
            for group in model.groups.prefix(25) {
                finder.nextMergeErrors[group.id] = URLError(.timedOut)
                finder.failedBeforeWriting.insert(group.id)
            }
        }
        XCTAssertEqual(finder.batches.count, 4, "the run does not stop after the interrupted batch")
        XCTAssertEqual(model.groups.count, 0)
        XCTAssertNil(model.notice)
    }

    func testAnInterruptedGroupThatFailsAgainStillReportsTheFailedMerge() async {
        let (model, finder) = await mergeAllAcrossAPause { model, finder in
            finder.mergeErrors[model.groups[3].id] = URLError(.timedOut)
            finder.failedBeforeWriting.insert(model.groups[3].id)
        }
        XCTAssertEqual(finder.batches.count, 4, "one more try only")
        XCTAssertEqual(model.groups.count, 1)
        XCTAssertEqual(model.notice, .partialFailure(failed: 1, total: 60, canRetry: true))
    }

    func testACancelledGroupDuringThePauseMergesNoSecondTime() async {
        let (_, finder) = await mergeAllAcrossAPause { model, finder in
            finder.nextMergeErrors[model.groups[3].id] = CancellationError()
        }
        XCTAssertEqual(finder.batches.count, 3, "a cancellation is no failure to try again")
    }

    func testATimeoutWithoutAPauseMergesNoSecondTime() async {
        let (model, finder, _) = await loadedModel(groups: 60)
        finder.nextMergeErrors[model.groups[3].id] = URLError(.timedOut)
        await model.mergeAll()
        XCTAssertEqual(finder.batches.count, 3)
        XCTAssertEqual(model.groups.count, 1)
        XCTAssertEqual(model.notice, .partialFailure(failed: 1, total: 60, canRetry: true))
    }

    func testAStopDuringThePauseMergesNoInterruptedGroupAgain() async {
        let (model, finder) = await mergeAllAcrossAPause(
            failures: { model, finder in finder.nextMergeErrors[model.groups[3].id] = URLError(.timedOut) },
            beforeResume: { model, _ in model.stopMergeAll() })
        XCTAssertEqual(finder.batches.count, 1)
        XCTAssertEqual(model.notice, .stopped(merged: 24, total: 60))
    }

    func testAFailureInALaterBatchAfterThePauseMergesNoSecondTime() async {
        let (model, finder) = await mergeAllAcrossAPause { model, finder in
            finder.nextMergeErrors[model.groups[30].id] = URLError(.timedOut)
        }
        XCTAssertEqual(finder.batches.count, 3, "only the batch that ran during the pause tries again")
        XCTAssertEqual(model.notice, .partialFailure(failed: 1, total: 60, canRetry: true))
    }

    func testCancellingMergeAllDuringThePauseMergesNoInterruptedGroupAgain() async {
        let (model, finder, _) = await loadedModel(groups: 60)
        finder.nextMergeErrors[model.groups[3].id] = URLError(.timedOut)
        finder.mergeGate.close()
        let merge = Task { await model.mergeAll() }
        await finder.mergeGate.waitForArrival()
        model.pauseMerging()
        finder.mergeGate.open()
        await model.runningMergeWorkEnded()
        merge.cancel()
        await merge.value
        XCTAssertEqual(finder.batches.count, 1)
    }

    func testAccountRetirementWhileASingleMergeRanksStartsNoBatch() async throws {
        for replacing in [false, true] {
            let finder = FakeDuplicateFinder(scans: [.init(groups: manyGroups(100), coverage: .complete)])
            let lifetime = ExactDuplicatesAccountLifetime()
            var model = lifetime.replace(with: finder)
            weak var released = model
            await model?.load()
            let group = try XCTUnwrap(model?.groups.first { !$0.isRanked })
            finder.rankGate.close()
            let merge = Task { [model] in await model?.merge(groupID: group.id) }
            await assertEventually({ finder.rankGate.hasWaiters }, "The single merge ranks before its batch")
            XCTAssertTrue(model?.isMerging ?? false)
            XCTAssertFalse(model?.isMergingAll ?? true)

            if replacing {
                _ = lifetime.replace(with: FakeDuplicateFinder(scans: []))
            } else {
                lifetime.retire()
            }
            finder.rankGate.open()
            await merge.value

            XCTAssertEqual(finder.cancelledRankings, 1, "Account retirement cancels single-merge ranking")
            XCTAssertTrue(
                finder.batches.isEmpty, "No old-account batch starts after retirement, even with a late ranking page")
            XCTAssertEqual(model?.groups.count, 100)
            XCTAssertFalse(model?.isMerging ?? true)
            XCTAssertFalse(model?.canMerge ?? true)
            model?.screenDisappeared()
            model = nil
            XCTAssertNil(released, "The completed single merge releases its retired model")
        }
    }

    func testAQueuedMergeCannotStartAfterAccountRetirement() async throws {
        for all in [false, true] {
            for replacing in [false, true] {
                let finder = FakeDuplicateFinder(scans: [.init(groups: manyGroups(1), coverage: .complete)])
                let lifetime = ExactDuplicatesAccountLifetime()
                let model = try XCTUnwrap(lifetime.replace(with: finder))
                await model.load()
                let group = try XCTUnwrap(model.groups.first)
                XCTAssertTrue(model.canMerge)
                // This task cannot start until the synchronous retirement below yields the main actor.
                let merge = Task {
                    if all {
                        await model.mergeAll()
                    } else {
                        await model.merge(groupID: group.id)
                    }
                }
                if replacing {
                    _ = lifetime.replace(with: FakeDuplicateFinder(scans: []))
                } else {
                    lifetime.retire()
                }
                XCTAssertFalse(model.canMerge, "A retired account cannot admit another merge")
                await merge.value
                XCTAssertTrue(finder.batches.isEmpty, "A queued UI task cannot merge the retired account")
                XCTAssertEqual(model.groups.count, 1)
            }
        }
    }

    func testCurrentAccountReceivesEveryCompletedMergeBatch() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: manyGroups(60), coverage: .complete)])
        let lifetime = ExactDuplicatesAccountLifetime()
        var published = 0
        let model = lifetime.replace(
            with: finder,
            didTrash: { _, token in
                XCTAssertTrue(lifetime.isCurrent(token))
                published += 1
            })!
        await model.load()
        await model.mergeAll()
        XCTAssertEqual(published, 3)
    }

    func testAKeptDuplicateGivesOneShortReasonAndTheGroupStaysWithIt() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        finder.outcomes["A"] = .merged(
            kept: a1, trashed: [], keptDuplicates: [a2: .unreadable, a3: .neededByLocalSource])
        finder.outcomes["B"] = .merged(kept: b1, trashed: [], keptDuplicates: [b2: .relatedFileWithoutTwin])
        let (model, log) = makeModel(finder)
        await model.load()
        await model.merge(groupID: "A")
        XCTAssertEqual(model.notice, .keptDuplicates(count: 2, reason: .neededByLocalSource))
        XCTAssertEqual(model.groups.map(\.id), ["A", "B"])
        XCTAssertEqual(model.groups.first?.keptReason, .neededByLocalSource)
        XCTAssertEqual(
            model.groups.first?.footerText,
            "\(L10n.string("duplicates.not_merged_title")): \(model.notice?.message ?? "")",
            "the footer shows only why the copies stayed")
        XCTAssertTrue(log.calls.isEmpty, "nothing moved to Recently Deleted")
        model.dismissNotice()
        XCTAssertNil(model.notice)
        XCTAssertEqual(model.groups.first?.keptReason, .neededByLocalSource, "the reason stays with its group")

        await model.mergeAll()
        XCTAssertEqual(model.notice, .keptDuplicates(count: 3, reason: .relatedFileWithoutTwin))
        XCTAssertEqual(model.groups.last?.keptReason, .relatedFileWithoutTwin)
    }

    /// Proton takes no file for a kept copy in an album. Merge All does not try such a group again, and the review
    /// list preselects a copy that has the file.
    func testAGroupThatAnAlbumKeepsFromMergingLeavesMergeAllAndThePreselectionAvoidsIt() async throws {
        // Two groups of the same bytes with other details.
        let a4 = PhotoUID(volumeID: "v", nodeID: "a4")
        let a5 = PhotoUID(volumeID: "v", nodeID: "a5")
        let five = ExactDuplicateGroup(contentHash: "A", hashKeyEpoch: "e", members: [a1, a2, a3, a4, a5])
        let finder = FakeDuplicateFinder(scans: [.init(groups: [five], coverage: .complete)])
        finder.fingerprints = [a1: described, a2: described, a3: other, a4: other, a5: other]
        let (exact, _) = makeModel(finder)
        await exact.load(checkAllGroups: true)
        let refused = try XCTUnwrap(exact.groups.first { $0.members.contains(a1) })
        let open = try XCTUnwrap(exact.groups.first { $0.id != refused.id })
        let another = try XCTUnwrap(refused.members.first { $0 != refused.kept })
        finder.outcomes[refused.id] = .merged(
            kept: refused.kept, trashed: [], keptDuplicates: [another: .albumRefusesFile])
        await exact.merge(groupID: refused.id)
        XCTAssertEqual(exact.notice?.message, L10n.string("duplicates.kept_reason_copy_failed"))
        XCTAssertEqual(exact.copyCount, 5)
        XCTAssertEqual(exact.mergeAllTitle, L10n.string("duplicates.merge_all_title \(3)"))
        XCTAssertEqual(exact.mergeAllMessage, L10n.string("duplicates.merge_all_message \(2)"))
        await exact.mergeAll()
        XCTAssertEqual(finder.merges.map(\.group), [refused.id, open.id])
        XCTAssertFalse(exact.canMergeAll, "no group is left for it")
        exact.keep(another, inGroup: refused.id)
        XCTAssertEqual(exact.mergeAllTitle, L10n.string("duplicates.merge_all_title \(2)"))
        await exact.mergeAll()
        XCTAssertEqual(
            finder.merges.last, .init(group: refused.id, kept: another), "another copy can take the group along")

        // Only a1 has a file. The copy with every detail stays when it can take the file or needs none.
        for (inAlbum, files, kept) in [(true, 1, a1), (false, 1, a2), (true, 0, a2)] {
            let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
            let model = makeSuggestionModel(finder)
            let facts = { (isInAlbum: Bool, missing: Int) in
                ExactDuplicateKeepFacts(
                    isInOwnAlbum: isInAlbum, isFavorite: false, isNamedByManifest: false, captureDate: nil,
                    fileLoss: .init(missing: missing))
            }
            finder.facts = ["A": [a1: facts(false, 0), a2: facts(inAlbum, files), a3: facts(true, files)]]
            await model.load(checkAllGroups: true)

            let suggestions = model.keepSuggestions(in: .differing, item: libraryItem())
            XCTAssertEqual(suggestions.map(\.keep), [kept])
            XCTAssertEqual(suggestions.map(\.givesUpDetails), [kept == a1])
        }
    }

    func testAMergeRemovesOnlyTheTrashedMembersAndThePersonCanKeepAnotherPhoto() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        finder.outcomes["A"] = .merged(kept: a1, trashed: [a2], keptDuplicates: [a3: .pendingEditReplacement])
        let (model, log) = makeModel(finder)
        await model.load()
        await model.merge(groupID: "A")
        XCTAssertEqual(log.calls, [[a2]])
        XCTAssertEqual(model.groups.first?.members, [a1, a3])
        XCTAssertEqual(model.groups.first?.scanGroup.members, [a1, a3])
        XCTAssertEqual(model.groups.first?.kept, a1)
        XCTAssertEqual(model.groups.first?.keptReason, .pendingEditReplacement)
        XCTAssertEqual(model.knownDuplicateCount, 1)

        finder.outcomes["A"] = nil
        model.keep(a3, inGroup: "A")
        await model.merge(groupID: "A")
        XCTAssertEqual(finder.merges.last, .init(group: "A", kept: a3))
        XCTAssertEqual(log.calls, [[a2], [a1]])
        XCTAssertEqual(model.content, .noDuplicates)
    }

    func testAMergeThatSwapsThePreselectionRemovesTheGroupWithoutANotice() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupB], coverage: .complete)])
        finder.outcomes["B"] = .merged(kept: b2, trashed: [b1], keptDuplicates: [:])
        let (model, log) = makeModel(finder)
        await model.load()
        XCTAssertEqual(model.groups.first?.kept, b1)

        await model.merge(groupID: "B")

        XCTAssertEqual(model.groups, [])
        XCTAssertEqual(model.content, .noDuplicates)
        XCTAssertEqual(log.calls, [[b1]])
        XCTAssertNil(model.notice)
    }

    func testAPartialMergeShowsTheReturnedKeeperWhenThePreselectionWasTrashed() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        finder.memberSizes["A"] = [a1: 10, a2: 20, a3: 30]
        finder.facts["A"] = [
            a1: .init(isInOwnAlbum: false, isFavorite: false, isNamedByManifest: false, captureDate: nil),
            a2: .init(isInOwnAlbum: false, isFavorite: false, isNamedByManifest: false, captureDate: nil),
            a3: .init(isInOwnAlbum: false, isFavorite: true, isNamedByManifest: false, captureDate: nil),
        ]
        finder.outcomes["A"] = .merged(kept: a3, trashed: [a1], keptDuplicates: [a2: .neededByLocalSource])
        let (model, _) = makeModel(finder)
        await model.load()
        XCTAssertEqual(model.groups.first?.kept, a1)

        await model.mergeAll()

        let group = try XCTUnwrap(model.groups.first)
        XCTAssertEqual(group.kept, a3)
        XCTAssertEqual(group.members, [a2, a3])
        XCTAssertEqual(group.keptReason, .neededByLocalSource)
        XCTAssertFalse(group.isKeptChosen)
        XCTAssertEqual(group.freedBytes, 20)
        XCTAssertEqual(group.stayReason, .badge(.favorite))
        XCTAssertEqual(group.keepTitle(for: a3), L10n.string("duplicates.kept"))
        XCTAssertTrue(group.accessibilityLabel(of: a3).contains(L10n.string("duplicates.member_kept")))
        XCTAssertFalse(group.accessibilityLabel(of: a2).contains(L10n.string("duplicates.member_kept")))
    }

    func testAPartialMergeShowsTheReturnedKeeperWhenThePreselectionStays() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        finder.outcomes["A"] = .merged(kept: a3, trashed: [a2], keptDuplicates: [a1: .pendingEditReplacement])
        let (model, _) = makeModel(finder)
        await model.load()

        await model.mergeAll()

        let group = try XCTUnwrap(model.groups.first)
        XCTAssertEqual(group.kept, a3)
        XCTAssertEqual(group.members, [a1, a3])
        XCTAssertEqual(group.keptReason, .pendingEditReplacement)
        XCTAssertFalse(group.isKeptChosen)
    }

    func testAnOversizedOrdinaryGroupShowsTheExistingRefusalNotice() async {
        let members = (0...(ExactDuplicateFinder.maximumTrashRequestSize + 1)).map {
            PhotoUID(volumeID: "v", nodeID: "copy-\($0)")
        }
        let group = ExactDuplicateGroup(contentHash: "many", hashKeyEpoch: "e", members: members)
        let finder = FakeDuplicateFinder(scans: [.init(groups: [group], coverage: .complete)])
        finder.outcomes[group.id] = .skipped(.groupChanged)
        let (model, _) = makeModel(finder)
        await model.load(checkAllGroups: true)

        await model.mergeAll()

        XCTAssertEqual(model.notice, .keptDuplicates(count: members.count - 1, reason: .keptWithItsGroup))
    }

    func testAFailedMergeKeepsTheGroupAndSaysSo() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        finder.mergeErrors["A"] = URLError(.timedOut)
        let (model, log) = makeModel(finder)
        await model.load()
        await model.mergeAll()
        XCTAssertEqual(model.groups.map(\.id), ["A"])
        XCTAssertEqual(model.notice, .partialFailure(failed: 1, total: 2, canRetry: true))
        XCTAssertEqual(log.calls, [[b2]], "the merged group still leaves the library")
    }

    // MARK: - Only copies with equal metadata

    private let described = ExactDuplicateFingerprint(
        captureTime: Date(timeIntervalSince1970: 1_700_000_000), latitude: 10.5, longitude: -20.25,
        device: "Test Camera", pixelWidth: 4000, pixelHeight: 3000, mimeType: "image/heic")
    private let other = ExactDuplicateFingerprint(
        captureTime: Date(timeIntervalSince1970: 1_700_000_001), mimeType: "image/heic")

    func testARankedPageSplitsAGroupByMetadataAndTheCountsFollowInOneChange() async {
        let finder = FakeDuplicateFinder(
            scans: [.init(groups: [groupA, groupB], coverage: .complete, byteSizes: ["A": 100, "B": 10])])
        // The copy that the fallback order checks has no metadata, as an upload without them.
        finder.fingerprints = [a1: ExactDuplicateFingerprint(), a2: described, a3: described]
        finder.rankGate.close()
        let (model, _) = makeModel(finder)
        let load = Task { await model.load() }
        await assertEventually({ finder.rankGate.hasWaiters }, "the load ranks")
        XCTAssertEqual(model.copyCount, 5)
        XCTAssertEqual(model.totalFreedBytes, 0, "unchecked candidates claim no freed space")
        XCTAssertEqual(model.groups.first?.kept, a1)
        let before = model.groupChanges

        finder.rankGate.open()
        await load.value

        XCTAssertEqual(model.groupChanges - before, 1, "the split is part of the one change of the page")
        XCTAssertEqual(model.groups.map(\.id), ["A", "B"], "the part keeps the place and the ID of its group")
        XCTAssertEqual(model.groups.first.map { Set($0.members) }, [a2, a3], "the copy without metadata leaves")
        XCTAssertEqual(model.groups.first?.kept, a2)
        XCTAssertEqual(model.groups.first?.scanGroup.fingerprint, described)
        XCTAssertEqual(model.copyCount, 4)
        XCTAssertEqual(model.duplicateCount, 2)
        XCTAssertEqual(model.totalFreedBytes, 110)
    }

    func testASplitKeepsThePersonsChoiceAndAGroupWithoutTwoEqualCopiesLeaves() async {
        let a4 = PhotoUID(volumeID: "v", nodeID: "a4")
        let four = ExactDuplicateGroup(contentHash: "A", hashKeyEpoch: "e", members: [a1, a2, a3, a4])
        let finder = FakeDuplicateFinder(scans: [.init(groups: [four, groupB], coverage: .complete)])
        finder.unreadableGroups = ["A", "B"]
        let (model, _) = makeModel(finder)
        await model.load()
        model.keep(a3, inGroup: "A")
        finder.unreadableGroups = []
        finder.fingerprints = [a1: described, a2: described, a3: other, a4: other, b1: described, b2: other]
        finder.ranked = ["A": [a1, a2, a4, a3]]

        await model.load()

        XCTAssertEqual(model.groups.map(\.scanGroup.contentHash), ["A", "A"], "group B left: its copies differ")
        let chosen = model.groups.first
        XCTAssertEqual(chosen?.id, "A", "the part with the chosen copy keeps the ID and the place of the group")
        XCTAssertEqual(chosen.map { Set($0.members) }, [a3, a4])
        XCTAssertEqual(chosen?.kept, a3, "the checkmark of the person stays")
        XCTAssertEqual(chosen?.isKeptChosen, true)
        let rest = model.groups.last
        XCTAssertNotEqual(rest?.id, "A")
        XCTAssertEqual(rest?.members, [a1, a2])
        XCTAssertEqual(rest?.kept, a1)
        XCTAssertEqual(rest?.isKeptChosen, false)
        XCTAssertEqual(rest?.isRanked, true)
    }

    func testMergeAllNeverMergesAGroupWhoseMetadataCouldNotBeRead() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        finder.unreadableGroups = ["A"]
        let (model, _) = makeModel(finder)
        await model.load()

        await model.mergeAll()

        XCTAssertEqual(finder.merges.map(\.group), ["B"])
        XCTAssertEqual(model.groups.map(\.id), ["A"], "the group stays for a later try")
        XCTAssertEqual(model.notice, .partialFailure(failed: 1, total: 2, canRetry: false))
    }

    func testMergingOneGroupThatSplitsWhileItsMetadataArriveMergesNothing() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        finder.unreadableGroups = ["A"]
        let (model, _) = makeModel(finder)
        await model.load()
        finder.unreadableGroups = []
        finder.fingerprints = [a1: ExactDuplicateFingerprint(), a2: described, a3: described]

        await model.merge(groupID: "A")

        XCTAssertEqual(finder.merges, [], "the person sees the new group before a merge")
        XCTAssertEqual(model.groups.map { Set($0.members) }, [[a2, a3]])
        XCTAssertNil(model.notice)
    }

    func testAMergeWhoseKeptPhotoChangedItsMetadataReadsTheGroupAgain() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        finder.fingerprints = [a1: described, a2: described, a3: described]
        let (model, _) = makeModel(finder)
        await model.load()
        finder.fingerprints[a1] = other
        finder.outcomes = ["A": .skipped(.keptDetailsChanged)]

        await model.merge(groupID: "A")

        XCTAssertEqual(model.groups.map { Set($0.members) }, [[a2, a3]])
        XCTAssertNil(model.notice)
    }

    func testAScreenThatOpensAgainSplitsAtOnceAndReadsNothingAgain() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        finder.fingerprints = [a1: ExactDuplicateFingerprint(), a2: described, a3: described]
        let (model, _) = makeModel(finder)
        await model.load()
        model.keep(a3, inGroup: "A")
        let ranks = finder.rankCalls
        finder.scanGate.close()
        let reload = Task { await model.load() }
        await assertEventually({ finder.scanGate.hasWaiters }, "the screen scans again")
        let before = model.groupChanges

        finder.scanGate.open()
        await reload.value

        XCTAssertEqual(model.groupChanges - before, 1, "the scan shows the parts at once")
        XCTAssertEqual(finder.rankCalls, ranks, "the metadata that the screen read already split the group")
        XCTAssertEqual(model.groups.map { Set($0.members) }, [[a2, a3], [b1, b2]])
        XCTAssertEqual(model.groups.first?.kept, a3)
    }

    func testTheViewerActsOnTheGroupOfThePhotoOnScreenAfterTheGroupSplit() async throws {
        let a4 = PhotoUID(volumeID: "v", nodeID: "a4")
        let four = ExactDuplicateGroup(contentHash: "A", hashKeyEpoch: "e", members: [a1, a2, a3, a4])
        let finder = FakeDuplicateFinder(scans: [.init(groups: [four, groupB], coverage: .complete)])
        finder.unreadableGroups = ["A"]
        let (model, _) = makeModel(finder)
        await model.load()
        // The viewer opened group A on a3; the metadata arrive while it is open.
        XCTAssertEqual(model.group(containing: a3)?.id, "A")
        finder.unreadableGroups = []
        finder.fingerprints = [a1: described, a2: described, a3: other, a4: other]
        await model.load()
        let part = try XCTUnwrap(model.group(containing: a3))
        XCTAssertNotEqual(part.id, "A", "group A kept its ID for the part with its checked copy a1")
        XCTAssertEqual(Set(part.members), [a3, a4])

        XCTAssertEqual(model.keepSymbol(for: a3), "checkmark.circle.fill", "a3 is the kept copy of its part")
        XCTAssertTrue(model.canKeep(a4))
        XCTAssertTrue(model.canMerge(containing: a3))
        await model.merge(containing: a3)

        XCTAssertEqual(finder.merges, [.init(group: part.id, kept: a3)], "the merge takes the group of the photo shown")
    }

    func testAPageWithoutTheMetadataOfAGroupLeavesItWholeAndUnranked() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        finder.withoutFingerprints = ["A"]
        let (model, _) = makeModel(finder)
        await model.load()

        XCTAssertEqual(model.group(withID: "A")?.members.count, 3, "no copy leaves without its metadata")
        XCTAssertEqual(model.group(withID: "A")?.isRanked, false)
        XCTAssertEqual(model.group(withID: "B")?.isRanked, true)
        await model.mergeAll()
        XCTAssertEqual(finder.merges.map(\.group), ["B"], "no merge takes a group whose metadata are unknown")
    }

    func testAReloadAfterTheFirstPartMergedKeepsTheChoiceAndTheRankingOfTheOtherPart() async throws {
        let a4 = PhotoUID(volumeID: "v", nodeID: "a4")
        let four = ExactDuplicateGroup(contentHash: "A", hashKeyEpoch: "e", members: [a1, a2, a3, a4])
        let afterMerge = ExactDuplicateGroup(contentHash: "A", hashKeyEpoch: "e", members: [a1, a3, a4])
        let finder = FakeDuplicateFinder(
            scans: [.init(groups: [four], coverage: .complete), .init(groups: [afterMerge], coverage: .complete)])
        finder.fingerprints = [a1: described, a2: described, a3: other, a4: other]
        let (model, _) = makeModel(finder)
        await model.load()
        let part = try XCTUnwrap(model.group(containing: a3))
        model.keep(a4, inGroup: part.id)
        await model.merge(groupID: "A")
        XCTAssertNil(model.group(withID: "A"), "the first part merged")
        let ranks = finder.rankCalls

        await model.load()

        XCTAssertEqual(model.groups.count, 1)
        let kept = try XCTUnwrap(model.groups.first)
        XCTAssertEqual(kept.id, part.id, "the part keeps its ID")
        XCTAssertEqual(kept.kept, a4, "the checkmark of the person stays")
        XCTAssertTrue(kept.isKeptChosen)
        XCTAssertTrue(kept.isRanked)
        XCTAssertEqual(finder.rankCalls, ranks, "the screen reads nothing again")
    }

    // MARK: - Copies with the same bytes and other details

    private let differences: [ExactDuplicateDetail] = [.date, .place, .camera, .dimensions]

    func testCopiesWithTheSameBytesAndOtherDetailsAreListedApartFromTheDuplicates() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupB], coverage: .complete)])
        finder.fingerprints = [b1: described, b2: other]
        let (model, _) = makeModel(finder)
        await model.load()

        XCTAssertEqual(model.groups, [], "no merge takes copies whose details differ")
        XCTAssertNil(model.knownDuplicateCount)
        XCTAssertNil(model.copyCountText)
        XCTAssertEqual(model.content, .noDuplicates, "the screen says that no identical copies exist")
        XCTAssertEqual(model.reviewRowCount(.differing), L10n.string("duplicates.group_count \(1)"))
        XCTAssertEqual(
            model.differingGroups,
            [ExactDuplicateReviewGroup(id: "B", members: [b1, b2], differences: differences)])
        XCTAssertEqual(model.reviewGroup(.differing, id: "B"), model.reviewGroups(.differing).first)
        XCTAssertNil(model.reviewGroup(.differing, id: "A"))
        let group = try XCTUnwrap(model.reviewGroups(.differing).first)
        XCTAssertEqual(
            group.members.map { model.accessibilityLabel(of: $0, in: group, of: .differing) },
            [L10n.string("duplicates.member_label \(1) \(2)"), L10n.string("duplicates.member_label \(2) \(2)")])
    }

    func testTheRouteShowsTheDifferingListUntilItsLastGroupLeftAndKeepsItClosedAfterARescan() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        finder.fingerprints = [a1: described, a2: described, a3: other, b1: described, b2: other]
        let (model, _) = makeModel(finder)
        var route = ExactDuplicatesRoute()
        route.show(.differing, of: model)
        XCTAssertFalse(route.shows(.differing, of: model), "nothing opens before the check lists a group")
        await model.load()

        route.show(.differing, of: model)
        XCTAssertTrue(route.shows(.differing, of: model))
        XCTAssertTrue(route.offersMergeAll(of: model), "Merge All keeps every suggested copy")
        route.back()
        XCTAssertFalse(route.shows(.differing, of: model))
        XCTAssertTrue(route.offersMergeAll(of: model))

        route.show(.differing, of: model)
        model.didTrashElsewhere([a3, b2])
        route.follow(model)
        XCTAssertFalse(route.shows(.differing, of: model), "the list closes when its last group left")
        // A rescan lists both groups again, as the deleted copies came back.
        await model.load()
        route.follow(model)
        XCTAssertNotNil(model.reviewRowCount(.differing))
        XCTAssertFalse(route.shows(.differing, of: model), "the list opens again only when the person opens it")
    }

    func testACopyWithOtherDetailsIsListedWithEveryCopyOfItsBytes() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        finder.fingerprints = [a1: described, a2: described, a3: other]
        let (model, _) = makeModel(finder)
        await model.load()

        XCTAssertEqual(model.groups.map(\.members), [[a1, a2]], "the equal copies stay one duplicate group")
        XCTAssertEqual(
            model.differingGroups,
            [ExactDuplicateReviewGroup(id: "A", members: [a1, a2, a3], differences: differences)])
    }

    func testDifferingCopiesJoinNoMergeNoCountAndNoFreedSpace() async {
        let finder = FakeDuplicateFinder(
            scans: [.init(groups: [groupA, groupB], coverage: .complete, byteSizes: ["A": 100, "B": 10])])
        finder.fingerprints = [a1: described, a2: described, a3: other, b1: described, b2: other]
        let (model, _) = makeModel(finder)
        await model.load()

        XCTAssertEqual(model.differingGroups.map(\.id), ["A", "B"])
        // The numbers are the ones that the screen showed before it listed differing copies.
        XCTAssertEqual(model.knownDuplicateCount, 1)
        XCTAssertEqual(model.copyCount, 2)
        XCTAssertEqual(model.duplicateCount, 1)
        XCTAssertEqual(model.totalFreedBytes, 100)
        XCTAssertTrue(model.canMerge(containing: a1))
        XCTAssertFalse(model.canMerge(containing: a3))
        XCTAssertFalse(model.canMerge(containing: b1))
        XCTAssertFalse(model.canMerge(containing: b2))

        await model.mergeAll()

        XCTAssertEqual(finder.merges, [.init(group: "A", kept: a1)], "Merge All takes only the equal copies")
    }

    func testCopiesWhoseDetailsAreUnknownAreNotListed() async {
        for setUp: (FakeDuplicateFinder) -> Void in [
            { $0.unreadableGroups = ["B"] },
            { $0.withoutFingerprints = ["B"] },
            { $0.fingerprints.merge([self.b1: .matchingOnly(self.b1), self.b2: self.described]) { _, new in new } },
        ] {
            let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
            finder.fingerprints = [a1: .matchingOnly(a1), a2: described, a3: other]
            setUp(finder)
            let (model, _) = makeModel(finder)
            await model.load()

            XCTAssertEqual(
                model.differingGroups,
                [ExactDuplicateReviewGroup(id: "A", members: [a2, a3], differences: differences)],
                "a copy without photo details is left out, and B has no two copies with known details")
        }
    }

    func testCopiesWithEqualDetailsAreNotListed() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        finder.fingerprints = [a1: described, a2: described, a3: described]
        let (model, _) = makeModel(finder)
        await model.load()

        XCTAssertEqual(model.groups.map(\.id), ["A", "B"])
        XCTAssertEqual(model.differingGroups, [])
    }

    func testADeletedCopyLeavesTheDifferingListAfterTheReload() async {
        let afterDelete = ExactDuplicateGroup(contentHash: "A", hashKeyEpoch: "e", members: [a1, a2])
        let finder = FakeDuplicateFinder(scans: [
            .init(groups: [groupA, groupB], coverage: .complete), .init(groups: [afterDelete], coverage: .complete),
        ])
        finder.fingerprints = [a1: described, a2: described, a3: other, b1: described, b2: other]
        let (model, _) = makeModel(finder)
        await model.load()
        XCTAssertEqual(model.differingGroups.map(\.id), ["A", "B"])

        // The person deleted a3 and b2 in the library; B has one copy left, so the scan no longer finds it.
        await model.load()

        XCTAssertEqual(model.differingGroups, [])
        XCTAssertEqual(model.groups.map(\.members), [[a1, a2]])
    }

    func testACopyDeletedInTheLibraryLeavesTheDifferingListAtOnce() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        finder.fingerprints = [a1: described, a2: described, a3: other, b1: described, b2: other]
        let (model, _) = makeModel(finder)
        await model.load()
        let scans = finder.scanCalls

        model.didTrashElsewhere([a1])

        XCTAssertEqual(
            model.differingGroups,
            [
                ExactDuplicateReviewGroup(id: "A", members: [a2, a3], differences: differences),
                ExactDuplicateReviewGroup(id: "B", members: [b1, b2], differences: differences),
            ])

        model.didTrashElsewhere([a3, b2])

        XCTAssertEqual(model.differingGroups, [], "A keeps only equal copies, and B keeps one copy")
        XCTAssertEqual(finder.scanCalls, scans, "the list follows without a new scan")
    }

    func testCopiesThatAMergeMovedToRecentlyDeletedLeaveTheDifferingList() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        finder.fingerprints = [a1: described, a2: described, a3: other]
        let (model, _) = makeModel(finder)
        await model.load()

        await model.merge(groupID: "A")

        XCTAssertEqual(finder.merges, [.init(group: "A", kept: a1)])
        XCTAssertEqual(
            model.differingGroups,
            [ExactDuplicateReviewGroup(id: "A", members: [a1, a3], differences: differences)])
    }

    func testLivePhotoIsADifferenceOnlyBesideADetailThatDiffers() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        // A's copies differ only in Live Photo, B's also in their details.
        finder.fingerprints = [b1: described, b2: other]
        let (model, _) = makeModel(finder)
        await model.load()
        let live: Set<PhotoUID> = [a1, b1]
        let item = { (uid: PhotoUID) in
            PhotoItem(uid: uid, captureTime: Date(), mediaType: "image/heic", isLivePhoto: live.contains(uid))
        }

        XCTAssertEqual(model.groups.map(\.id), ["A"], "copies that differ only in Live Photo stay duplicates")
        XCTAssertEqual(model.differingGroups.map(\.id), ["B"])
        XCTAssertEqual(model.reviewGroups(.differing).first?.differences(with: item), differences + [.livePhoto])
        XCTAssertEqual(
            model.reviewGroups(.differing).first?.differences(with: { _ in nil }), differences,
            "without the library items, Live Photo is not named")
    }

    func testTheViewerOfDifferingCopiesShowsEveryCopyOfItsBytesAndNoOtherGroup() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        finder.fingerprints = [a1: described, a2: described, a3: other]
        let (model, _) = makeModel(finder)
        await model.load()
        let item = { (uid: PhotoUID) in
            uid == self.a2 ? nil : PhotoItem(uid: uid, captureTime: Date(), mediaType: "image/heic")
        }

        let opened = model.viewerItems(opening: a3, in: .differing, groupID: "A", item: item)

        XCTAssertEqual(opened?.items.map(\.uid), [a1, a3], "the copies that the library shows, a2 not yet")
        XCTAssertEqual(opened?.index, 1)
        XCTAssertNil(
            model.viewerItems(opening: a2, in: .differing, groupID: "A", item: item), "the tapped copy is not ready")
        XCTAssertNil(model.viewerItems(opening: a1, in: .differing, groupID: "B", item: item))
        XCTAssertEqual(
            model.viewerItems(opening: a1, inGroup: "A", item: item)?.items.map(\.uid), [a1],
            "the identical group shows only its own copies")
    }

    func testTheMetadataOfAnEarlierLaunchListTheDifferingCopiesWithoutAReading() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        finder.stored = [a1: described, a2: described, a3: other, b1: described, b2: other]
        // The node reads fail, so only the saved metadata can list the copies.
        finder.unreadableGroups = ["A", "B"]
        let (model, _) = makeModel(finder)
        await model.load()

        XCTAssertEqual(
            model.differingGroups,
            [
                ExactDuplicateReviewGroup(id: "A", members: [a1, a2, a3], differences: differences),
                ExactDuplicateReviewGroup(id: "B", members: [b1, b2], differences: differences),
            ])
    }

    func testAReopenedScreenListsTheDifferingCopiesWithoutReadingThemAgain() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        finder.fingerprints = [a1: described, a2: described, a3: other, b1: described, b2: other]
        let (model, _) = makeModel(finder)
        await model.load()
        let listed = model.differingGroups
        XCTAssertEqual(listed.map(\.id), ["A", "B"])
        let ranks = finder.rankCalls

        await model.load()

        XCTAssertEqual(model.differingGroups, listed)
        XCTAssertEqual(finder.rankCalls, ranks, "the screen reads nothing again")
    }

    // MARK: - Possibly the same photo

    private let x1 = PhotoUID(volumeID: "v", nodeID: "x1")
    private let x2 = PhotoUID(volumeID: "v", nodeID: "x2")
    private let x3 = PhotoUID(volumeID: "v", nodeID: "x3")
    private let shape = PossibleDuplicatePolicy(rule: .sameShape, includesVideos: true)

    /// x1 and x2 are JPEGs and x3 a HEIC of the same moment.
    private var threeFiles: PossibleDuplicateScan {
        PossibleDuplicateScan(
            groups: [PossibleDuplicateGroup(members: [x1, x2, x3], differences: [.fileType])],
            byteSizes: [x1: 3, x2: 2, x3: 1],
            fingerprints: [
                x1: .possiblePhoto(type: "image/jpeg"), x2: .possiblePhoto(type: "image/jpeg"),
                x3: .possiblePhoto(type: "image/heic"),
            ])
    }

    func testACopyTrashedInTheLibraryLeavesThePossibleGroupsAtOnce() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [], coverage: .complete)])
        finder.possible = threeFiles
        let (model, _) = makeModel(finder)
        await model.checkPossibleDuplicates(policy: shape)

        model.didTrashElsewhere([x3])

        XCTAssertEqual(
            model.possibleGroups, [PossibleDuplicateGroup(members: [x1, x2], differences: [])],
            "two different files with equal details stay possibly the same photo")

        model.didTrashElsewhere([x2])

        XCTAssertEqual(model.possibleGroups, [], "one file is left")
        XCTAssertEqual(model.possibleSizes, [:])
        XCTAssertEqual(finder.possibleRequests.count, 1, "the list follows without a new check")
    }

    func testTheGroupOfTheFirstCopyFollowsWhenTheFirstCopyLeaves() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [], coverage: .complete)])
        finder.possible = threeFiles
        let (model, _) = makeModel(finder)
        await model.checkPossibleDuplicates(policy: shape)

        model.didTrashElsewhere([x1])

        XCTAssertEqual(model.possibleGroups, [PossibleDuplicateGroup(members: [x2, x3], differences: [.fileType])])
        XCTAssertEqual(model.possibleSizes, [x2: 2, x3: 1])
    }

    func testACopyTrashedWhileTheCheckRunsIsNotListed() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [], coverage: .complete)])
        finder.possible = threeFiles
        finder.possibleGate.close()
        let (model, _) = makeModel(finder)
        let check = Task { await model.checkPossibleDuplicates(policy: shape) }
        await assertEventually({ finder.possibleGate.hasWaiters }, "the check reads")
        XCTAssertTrue(model.isCheckingPossibleDuplicates)

        model.didTrashElsewhere([x1])
        finder.possibleGate.open()
        await check.value

        XCTAssertEqual(model.possibleGroups, [PossibleDuplicateGroup(members: [x2, x3], differences: [.fileType])])
        XCTAssertFalse(model.isCheckingPossibleDuplicates)
    }

    /// The comparison of pictures can wait for a cool device. The load ends without it, and a newer load replaces it.
    func testALoadNeverWaitsForThePicturesAndANewerLoadReplacesTheirCheck() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [], coverage: .complete)])
        finder.possible = threeFiles
        let context = try XCTUnwrap(
            CGContext(
                data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 4, height: 8))
        let same = try XCTUnwrap(PictureSignature(try XCTUnwrap(context.makeImage())))
        let gate = BuildGate()
        gate.close()
        let model = ExactDuplicatesModel(finder: finder, possibleDuplicatePolicy: shape) { _ in
        } picture: { _ in
            await gate.pass()
            return same
        }

        await model.load(checkAllGroups: true)
        await assertEventually({ gate.hasWaiters }, "the pictures wait")
        XCTAssertFalse(model.isCheckingPossibleDuplicates)
        XCTAssertEqual(model.possibleGroups, [])

        let older = try XCTUnwrap(finder.possible)
        finder.possible = PossibleDuplicateScan(
            groups: [PossibleDuplicateGroup(members: [x2, x3], differences: [.fileType])], byteSizes: older.byteSizes,
            fingerprints: older.fingerprints)
        await model.load(checkAllGroups: true)
        model.didTrashElsewhere([x1])
        gate.open()

        await assertEventually({ !model.possibleGroups.isEmpty }, "the newer check shows its groups")
        XCTAssertEqual(model.possibleGroups, [PossibleDuplicateGroup(members: [x2, x3], differences: [.fileType])])
    }

    func testAnUnreadableLibraryKeepsTheLastPossibleGroupsAndSaysSo() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [], coverage: .complete)])
        finder.possible = threeFiles
        let (model, _) = makeModel(finder)
        await model.checkPossibleDuplicates(policy: shape)

        finder.possible = nil
        await model.checkPossibleDuplicates(policy: shape)

        XCTAssertEqual(model.possibleGroups, threeFiles.groups)
        XCTAssertTrue(model.possibleCheckFailed)
    }

    func testThePossibleListHasItsRowLineSizesAndViewerGroup() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [], coverage: .complete)])
        finder.possible = threeFiles
        let (model, _) = makeModel(finder)
        await model.load()
        XCTAssertNil(model.reviewRowCount(.possible), "no row before the check")

        await model.checkPossibleDuplicates(policy: shape)

        XCTAssertEqual(model.reviewRowCount(.possible), L10n.string("duplicates.group_count \(1)"))
        XCTAssertNotEqual(L10n.string("duplicates.possible_title"), "duplicates.possible_title")
        let group = try XCTUnwrap(model.reviewGroups(.possible).first)
        XCTAssertEqual(
            group, ExactDuplicateReviewGroup(id: "v/x1", members: [x1, x2, x3], differences: [.fileType, .fileSize]))
        XCTAssertEqual(
            model.differenceLine(of: group, item: { _ in nil }),
            L10n.string(
                "duplicates.differing_line \(ListFormatter.localizedString(byJoining: [L10n.string("duplicates.detail_file_type"), L10n.string("duplicates.detail_file_size")]))"
            ))
        XCTAssertEqual(model.byteSize(of: x2, in: .possible), 2)
        let item = { (uid: PhotoUID) in PhotoItem(uid: uid, captureTime: Date(), mediaType: "image/jpeg") }
        let opened = model.viewerItems(opening: x2, in: .possible, groupID: "v/x1", item: item)
        XCTAssertEqual(opened?.items.map(\.uid), [x1, x2, x3])
        XCTAssertEqual(opened?.index, 1)
    }

    func testCopiesOfTheSameSizeNameNoFileSize() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [], coverage: .complete)])
        finder.possible = PossibleDuplicateScan(
            groups: [PossibleDuplicateGroup(members: [x1, x3], differences: [.fileType])], byteSizes: [x1: 5, x3: 5],
            fingerprints: [x1: .possiblePhoto(type: "image/jpeg"), x3: .possiblePhoto(type: "image/heic")])
        let (model, _) = makeModel(finder)

        await model.checkPossibleDuplicates(policy: shape)

        XCTAssertEqual(model.reviewGroups(.possible).first?.differences, [.fileType])
    }

    func testAPossibleGroupWithoutADifferenceShowsNoLine() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [], coverage: .complete)])
        let details = ExactDuplicateFingerprint.possiblePhoto()
        finder.possible = PossibleDuplicateScan(
            groups: [
                PossibleDuplicateGroup(members: [x1, x2], differences: []),
                PossibleDuplicateGroup(members: [a1, b1], differences: []),
            ],
            byteSizes: [x1: 5, x2: 5], fingerprints: [x1: details, x2: details, a1: details, b1: details])
        let (model, _) = makeModel(finder)

        await model.checkPossibleDuplicates(policy: shape)

        let groups = model.reviewGroups(.possible)
        XCTAssertEqual(groups.map(\.differences), [[], []])
        XCTAssertNil(model.differenceLine(of: groups[0], item: { _ in nil }), "equal sizes name nothing")
        XCTAssertNil(model.differenceLine(of: groups[1], item: { _ in nil }), "unknown sizes name nothing")
        let livePhoto = x1
        let live = { (uid: PhotoUID) in
            PhotoItem(uid: uid, captureTime: Date(), mediaType: "image/jpeg", isLivePhoto: uid == livePhoto)
        }
        XCTAssertEqual(
            model.differenceLine(of: groups[0], item: live),
            L10n.string("duplicates.differing_line \(L10n.string("duplicates.detail_live_photo"))"),
            "a Live Photo among photos that are not one still names its line")
    }

    func testTheReviewListsFollowATrashedCopyWithTheirSizes() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [], coverage: .complete)])
        finder.possible = threeFiles
        let (model, _) = makeModel(finder)
        await model.checkPossibleDuplicates(policy: shape)

        model.didTrashElsewhere([x3])

        XCTAssertEqual(
            model.reviewGroups(.possible),
            [ExactDuplicateReviewGroup(id: "v/x1", members: [x1, x2], differences: [.fileSize])])
        XCTAssertEqual(model.reviewGroup(.possible, id: "v/x1")?.members, [x1, x2])
        XCTAssertNil(model.byteSize(of: x3, in: .possible), "the trashed copy has no tile")

        model.didTrashElsewhere([x2])

        XCTAssertEqual(model.reviewGroups(.possible), [])
        XCTAssertNil(model.reviewRowCount(.possible))
    }

    func testThePossibleListDoesNotOpenWithoutItsRow() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        finder.possible = threeFiles
        let (model, _) = makeModel(finder)
        await model.load()
        var route = ExactDuplicatesRoute()

        route.show(.possible, of: model)

        XCTAssertNil(route.opened, "no check listed a group yet")
        XCTAssertFalse(route.shows(.possible, of: model))
        XCTAssertTrue(route.offersMergeAll(of: model))
    }

    func testThePossibleListStaysClosedWhenALaterCheckListsGroupsAgain() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [], coverage: .complete)])
        finder.possible = threeFiles
        let (model, _) = makeModel(finder)
        await model.checkPossibleDuplicates(policy: shape)
        var route = ExactDuplicatesRoute()
        route.show(.possible, of: model)
        model.didTrashElsewhere([x1, x2])
        route.follow(model)
        XCTAssertNil(route.opened)

        finder.possible = PossibleDuplicateScan(
            groups: [PossibleDuplicateGroup(members: [a1, b1], differences: [.fileType])], byteSizes: [a1: 4, b1: 3],
            fingerprints: [a1: .possiblePhoto(type: "image/jpeg"), b1: .possiblePhoto(type: "image/heic")])
        await model.checkPossibleDuplicates(policy: shape)
        route.follow(model)

        XCTAssertNotNil(model.reviewRowCount(.possible), "the later check lists a group")
        XCTAssertNil(route.opened, "the list waits until the person opens it again")
        XCTAssertFalse(route.shows(.possible, of: model))
    }

    func testTheTilesOfTheDifferingCopiesShowTheSizeOfTheirBytes() async {
        let finder = FakeDuplicateFinder(
            scans: [.init(groups: [groupA, groupB], coverage: .complete, byteSizes: ["B": 500])])
        finder.fingerprints = [a1: described, a2: described, a3: described, b1: described, b2: other]
        let (model, _) = makeModel(finder)

        await model.load()

        XCTAssertEqual(model.reviewGroups(.differing).map(\.id), ["B"])
        XCTAssertEqual(model.byteSize(of: b2, in: .differing), 500)
        XCTAssertNil(model.byteSize(of: a1, in: .differing), "a copy of no differing group has no size there")
        XCTAssertEqual(
            model.reviewGroups(.differing).first?.differences.contains(.fileSize), false,
            "copies with the same bytes have the same size")
    }

    func testTheRouteOpensThePossibleListAloneAndClosesItWithItsLastGroup() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        finder.fingerprints = [a1: described, a2: described, a3: other]
        finder.possible = threeFiles
        let (model, _) = makeModel(finder)
        await model.load()
        await model.checkPossibleDuplicates(policy: shape)
        var route = ExactDuplicatesRoute()

        route.show(.possible, of: model)

        XCTAssertTrue(route.shows(.possible, of: model))
        XCTAssertFalse(route.shows(.differing, of: model), "one list at a time")
        XCTAssertEqual(route.opened, .possible)
        XCTAssertFalse(route.offersMergeAll(of: model))

        model.didTrashElsewhere([x1, x2])
        route.follow(model)

        XCTAssertNil(route.opened, "the list closes when its last group left")
        XCTAssertTrue(route.offersMergeAll(of: model))
    }

    func testACopyThatAMergeMovedToRecentlyDeletedLeavesThePossibleGroups() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        let scanned = PossibleDuplicateScan(
            groups: [PossibleDuplicateGroup(members: [a1, x1], differences: [.fileType])],
            byteSizes: [:],
            fingerprints: [a1: .possiblePhoto(type: "image/jpeg"), x1: .possiblePhoto(type: "image/heic")])
        finder.possible = scanned
        let (model, _) = makeModel(finder)
        await model.load()
        await model.checkPossibleDuplicates(policy: shape)
        model.keep(a2, inGroup: "A")

        await model.merge(groupID: "A")

        XCTAssertEqual(finder.merges, [.init(group: "A", kept: a2)])
        XCTAssertEqual(model.possibleGroups, [], "the merge moved a1 to Recently Deleted")
    }

    // MARK: - The keep suggestion of the different-details list

    /// Every copy as the library shows it, none a Live Photo except `live`.
    private func libraryItem(live: Set<PhotoUID> = []) -> (PhotoUID) -> PhotoItem? {
        { uid in PhotoItem(uid: uid, captureTime: Date(), mediaType: "image/heic", isLivePhoto: live.contains(uid)) }
    }

    /// Group A, in which copy `a2` carries every detail of `a1` and `a3`, and more.
    private func makeSuggestionModel(
        _ finder: FakeDuplicateFinder, log: TrashLog = TrashLog()
    ) -> ExactDuplicatesModel {
        finder.fingerprints[a1] = ExactDuplicateFingerprint()
        finder.fingerprints[a2] = described
        finder.keepSuggestionItems = groupA.members.compactMap(libraryItem())
        finder.fingerprints[a3] = ExactDuplicateFingerprint()
        return ExactDuplicatesModel(finder: finder, didTrash: { log.calls.append($0) })
    }

    func testConfirmMergesOnTheMergePathAndKeepsTheCopyWithEveryDetail() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        let log = TrashLog()
        let model = makeSuggestionModel(finder, log: log)
        await model.load(checkAllGroups: true)
        let suggestions = model.keepSuggestions(in: .differing, item: libraryItem(live: [a2]))
        XCTAssertEqual(suggestions, [KeepSuggestion(groupID: "A", members: [a1, a2, a3], keep: a2)])
        XCTAssertEqual(
            ExactDuplicatesModel.keepButtonAccessibilityLabel(for: suggestions[0]),
            L10n.string("duplicates.keep_suggested") + ", " + L10n.string("duplicates.member_label \(2) \(3)"),
            "the button names the copy of its group that stays")

        let outcome = await model.confirm(suggestions, in: .differing, item: libraryItem(live: [a2]))

        XCTAssertEqual(outcome, ReviewKeepOutcome(moved: [a1, a3]), "the suggested copy never moves")
        XCTAssertEqual(finder.merges, [.init(group: "A", kept: a2)], "the Duplicates merge reads and writes")
        XCTAssertEqual(finder.choices["A"], true, "the person chose the copy to keep")
        let request = try XCTUnwrap(finder.requests["A"])
        XCTAssertEqual(request.details, .keptCarriesEvery)
        XCTAssertEqual(request.group.members, [a1, a2, a3])
        XCTAssertEqual(request.group.fingerprint, described, "the merge writes nothing when the kept copy changed")
        XCTAssertEqual(log.calls, [[a1, a3]], "the host removes the trashed copies once")
        XCTAssertEqual(model.reviewGroups(.differing), [], "the group leaves the list once one copy remains")
        XCTAssertNil(model.keepResult(for: .differing), "every copy moved, so nothing needs saying")
    }

    /// The best copy lacks a stored field of another one, such as the orientation. The list still marks it, Merge All
    /// leaves the group, and the confirmation of the group gives up the field.
    func testAGroupThatLosesADetailMergesOnlyWithItsOwnConfirmation() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        let model = makeSuggestionModel(finder)
        let orientation = StoredDetail(section: "Camera", field: "Orientation", value: Data("[6]".utf8))
        finder.storedDetails = [a1: [orientation], a2: [], a3: []]
        await model.load(checkAllGroups: true)
        let group = try XCTUnwrap(model.reviewGroup(.differing, id: "A"))

        let suggestion = try XCTUnwrap(model.keepSuggestions(in: .differing, item: libraryItem()).first)

        XCTAssertEqual(suggestion.keep, a2)
        XCTAssertNil(model.keepAbsenceLine(of: group, in: .differing, item: libraryItem()))
        XCTAssertEqual(model.mergeAllSuggestions(in: .differing, libraryRevision: 1, item: libraryItem()), [])
        XCTAssertEqual(model.keepConfirmationMessage(for: suggestion), L10n.string("duplicates.keep_chosen_message"))
        let outcome = await model.confirm([suggestion], in: .differing, item: libraryItem())
        XCTAssertEqual(outcome, ReviewKeepOutcome(moved: [a1, a3]))
        XCTAssertEqual(
            finder.requests["A"]?.details,
            .chosen(
                shown: [a1: ExactDuplicateFingerprint(), a2: described, a3: ExactDuplicateFingerprint()], givenUp: []))
    }

    func testAGroupWithStoredFieldsOfOnlySomeCopiesHasNoSuggestion() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        let model = makeSuggestionModel(finder)
        let orientation = StoredDetail(section: "Camera", field: "Orientation", value: Data("[6]".utf8))
        finder.storedDetails = [a1: [orientation], a2: []]
        await model.load(checkAllGroups: true)

        let suggestions = model.keepSuggestions(in: .differing, item: libraryItem(live: [a2]))

        XCTAssertTrue(suggestions.isEmpty)
    }

    func testCachedDifferingCopiesCannotSuggestAKeeperWithoutStoredFields() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        let model = makeSuggestionModel(finder)
        finder.stored = [
            a1: ExactDuplicateFingerprint(), a2: described, a3: ExactDuplicateFingerprint(mimeType: "image/heic"),
        ]
        finder.storedDetails = [a1: [], a2: []]
        await model.load(checkAllGroups: true)
        let group = try XCTUnwrap(model.reviewGroup(.differing, id: "A"))

        XCTAssertEqual(model.keepAbsence(of: group, in: .differing, item: libraryItem()), .detailsUnknown)
        XCTAssertTrue(model.keepSuggestions(in: .differing, item: libraryItem()).isEmpty)
    }

    /// The person marks another copy than the suggested one. Merge All then leaves the group, and only the confirmed
    /// choice merges it, without the detail comparison.
    func testAChosenCopyReplacesTheSuggestionAndMergesOnlyAfterItsOwnConfirmation() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        let model = makeSuggestionModel(finder)
        await model.load(checkAllGroups: true)
        let item = libraryItem(live: [a2])
        let group = try XCTUnwrap(model.reviewGroup(.differing, id: "A"))
        XCTAssertTrue(model.canChoose(in: group, of: .differing, item: item))
        XCTAssertFalse(
            model.canChoose(in: group, of: .differing, item: { [a1] in $0 == a1 ? nil : item($0) }),
            "the person cannot see one copy")
        XCTAssertNil(model.chosenKeep(of: group, in: .differing, item: item))

        model.choose(a1, in: group)

        XCTAssertEqual(model.keepSuggestions(in: .differing, item: item), [], "Merge All leaves the group")
        let choice = try XCTUnwrap(model.chosenKeep(of: group, in: .differing, item: item))
        let shown = [a1: ExactDuplicateFingerprint(), a2: described, a3: ExactDuplicateFingerprint()]
        XCTAssertEqual(choice, KeepSuggestion(groupID: "A", members: [a1, a2, a3], keep: a1, shown: shown))
        XCTAssertEqual(model.keepConfirmationMessage(for: choice), L10n.string("duplicates.keep_chosen_message"))
        let outcome = await model.confirm([choice], in: .differing, item: item)
        XCTAssertEqual(outcome, ReviewKeepOutcome(moved: [a2, a3]))
        XCTAssertEqual(finder.merges, [.init(group: "A", kept: a1)])
        XCTAssertEqual(finder.requests["A"]?.details, .chosen(shown: shown, givenUp: []))
    }

    /// Another device changed copies after the lists showed them, and the saved details of an earlier launch are
    /// outdated. The merge skips the groups, the marks go, and a choice from the fresh details merges.
    func testAChoiceThatMissedAChangeCanBeMadeAgainFromTheFreshDetails() async throws {
        // The first check refuses the group, or the last check before the trash does.
        for refusal: ExactDuplicateMergeOutcome in [
            .skipped(.groupChanged), .merged(kept: a1, trashed: [], keptDuplicates: [a2: .differentDetails]),
        ] {
            let pair = ExactDuplicateGroup(contentHash: "A", hashKeyEpoch: "e", members: [a1, a2])
            let finder = FakeDuplicateFinder(scans: [.init(groups: [pair, groupB], coverage: .complete)])
            let (model, _) = makeModel(finder)
            finder.stored = [a1: other, a2: described, b1: described, b2: described]
            finder.fingerprints = finder.stored
            await model.load(checkAllGroups: true)
            let item = libraryItem()
            let choose = { [a1, b2] () throws -> (KeepSuggestion, KeepSuggestion) in
                let group = try XCTUnwrap(model.reviewGroup(.differing, id: "A"))
                model.choose(a1, in: group)
                model.keep(b2, inGroup: "B")
                return (
                    try XCTUnwrap(model.chosenKeep(of: group, in: .differing, item: item)),
                    try XCTUnwrap(ExactDuplicatesModel.chosenKeep(of: try XCTUnwrap(model.group(withID: "B"))))
                )
            }
            let missed = try choose()
            let changed = ExactDuplicateFingerprint(latitude: 1, longitude: 2)
            finder.fingerprints = [a1: other, a2: changed, b1: changed, b2: changed]
            finder.outcomes = ["A": refusal, "B": .skipped(.groupChanged)]

            _ = await model.confirm([missed.0], in: .differing, item: item)
            await model.merge(confirming: missed.1)

            let group = try XCTUnwrap(model.reviewGroup(.differing, id: "A"))
            XCTAssertNil(model.chosenKeep(of: group, in: .differing, item: item))
            XCTAssertEqual(model.group(withID: "B")?.isKeptChosen, false)
            finder.outcomes = [:]
            let fresh = try choose()
            _ = await model.confirm([fresh.0], in: .differing, item: item)
            await model.merge(confirming: fresh.1)
            XCTAssertEqual(finder.requests["A"]?.details, .chosen(shown: [a1: other, a2: changed], givenUp: []))
            XCTAssertEqual(finder.requests["B"]?.details, .chosen(shown: [b1: changed, b2: changed], givenUp: []))
            XCTAssertEqual(model.groups, [])
            XCTAssertEqual(model.reviewGroups(.differing), [])
        }
    }

    /// A later launch shows two copies with different details from saved ones and reads the stored fields again.
    func testCachedCopiesWithConflictingDetailsGetAPreselectedCopy() async throws {
        let pair = ExactDuplicateGroup(contentHash: "A", hashKeyEpoch: "e", members: [a1, a2])
        let finder = FakeDuplicateFinder(scans: [.init(groups: [pair], coverage: .complete)])
        let model = makeSuggestionModel(finder)
        finder.fingerprints = [a1: other, a2: described]
        finder.stored = finder.fingerprints
        await model.load(checkAllGroups: true)

        XCTAssertEqual(
            model.keepSuggestions(in: .differing, item: libraryItem()).map(\.givesUpDetails), [true])
    }

    func testCachedDifferingPairCanSuggestAfterACompleteFreshRead() async {
        let pair = ExactDuplicateGroup(contentHash: "A", hashKeyEpoch: "e", members: [a1, a2])
        let finder = FakeDuplicateFinder(scans: [.init(groups: [pair, groupB], coverage: .complete)])
        let model = makeSuggestionModel(finder)
        finder.stored = [a1: ExactDuplicateFingerprint(), a2: described, b1: described, b2: described]
        finder.fingerprints[b1] = described
        finder.fingerprints[b2] = described
        // The saved details show both lists at once. Merge All of the review list waits for every group of it, and one
        // progress covers both checks.
        let steps = PageSteps()
        finder.beforeRankingPage = { [weak model, b2] _ in
            guard let model else { return }
            // The person moves a copy of another group to the trash in the viewer, which voids the page of the review list.
            if await steps.add(model) == 2 { await model.didTrashElsewhere([b2]) }
        }

        await model.load(checkAllGroups: true)

        XCTAssertEqual(
            steps.fractions, [0, 0.5, 1], "the identical copies first, then the review list, and its page again")
        XCTAssertEqual(steps.confirmable, [false, false, false], "neither list merges before the end")
        XCTAssertNil(model.rankingLine)
        XCTAssertTrue(model.canConfirmKeepSuggestions)
        XCTAssertEqual(finder.rankedGroups.flatMap { $0 }, ["B", "A", "A"])
        finder.beforeRankingPage = nil
        let item = libraryItem()
        var reads = 0
        let counted: (PhotoUID) -> PhotoItem? = { uid in
            reads += 1
            return item(uid)
        }
        let first = model.presentedKeepSuggestions(in: .differing, libraryRevision: 1, item: counted)
        XCTAssertEqual(first.values.map(\.keep), [a2])
        let firstReads = reads
        let second = model.presentedKeepSuggestions(in: .differing, libraryRevision: 1, item: counted)
        XCTAssertEqual(second, first)
        XCTAssertEqual(reads, firstReads)
        let third = model.presentedKeepSuggestions(in: .differing, libraryRevision: 2, item: { _ in nil })
        XCTAssertTrue(third.isEmpty)
    }

    func testCachedDifferingPairMovesToExactWhenFreshFingerprintsMatch() async {
        let pair = ExactDuplicateGroup(contentHash: "A", hashKeyEpoch: "e", members: [a1, a2])
        let finder = FakeDuplicateFinder(scans: [.init(groups: [pair], coverage: .complete)])
        let model = makeSuggestionModel(finder)
        finder.stored = [a1: ExactDuplicateFingerprint(), a2: described]
        finder.fingerprints[a2] = .init()

        await model.load(checkAllGroups: true)

        XCTAssertEqual(model.visibleGroups.map { Set($0.members) }, [Set([a1, a2])])
        XCTAssertTrue(model.differingGroups.isEmpty)
    }

    func testFreshMatchingFingerprintsExpandAnOccupiedExactGroup() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        let model = makeSuggestionModel(finder)
        finder.stored = [a1: .init(), a2: .init(), a3: described]
        finder.fingerprints = [a1: .init(), a2: .init(), a3: .init()]

        await model.load(checkAllGroups: true)

        XCTAssertEqual(model.visibleGroups.map { Set($0.members) }, [Set([a1, a2, a3])])
        XCTAssertTrue(model.differingGroups.isEmpty)
    }

    /// The merge refused a suggestion because the group changed. The read that follows replaces the stored fields of
    /// the group, so a field that another device added since the first read is no longer kept without a question.
    func testTheFreshReadAfterARefusedKeepReplacesTheStoredFieldsOfTheGroup() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        let model = makeSuggestionModel(finder)
        let orientation = StoredDetail(section: "Camera", field: "Orientation", value: Data("[6]".utf8))
        finder.storedDetails = [a1: [], a2: [], a3: []]
        await model.load(checkAllGroups: true)
        let suggestion = try XCTUnwrap(model.keepSuggestions(in: .differing, item: libraryItem(live: [a2])).first)
        finder.storedDetails?[a1] = [orientation]
        finder.outcomes["A"] = .skipped(.groupChanged)

        _ = await model.confirm([suggestion], in: .differing, item: libraryItem(live: [a2]))

        XCTAssertEqual(
            model.keepSuggestions(in: .differing, item: libraryItem(live: [a2])).map(\.givesUpDetails), [true])
    }

    /// Merge All finds other metadata in a group and forgets what it knew of the group, the stored fields included.
    /// A later partial read leaves the stored details unknown.
    func testForgettingAGroupAfterMergeAllAlsoForgetsItsStoredFields() async throws {
        let finder = FakeDuplicateFinder(scans: [
            .init(groups: [groupA], coverage: .complete), .init(groups: [groupA], coverage: .complete),
        ])
        let model = makeSuggestionModel(finder)
        let orientation = StoredDetail(section: "Camera", field: "Orientation", value: Data("[6]".utf8))
        finder.storedDetails = [a1: [], a2: [], a3: []]
        await model.load(checkAllGroups: true)
        finder.outcomes["A"] = .merged(
            kept: a2, trashed: [], keptDuplicates: [a1: .differentDetails, a3: .keptWithItsGroup])
        finder.storedDetails = [a1: [orientation]]

        await model.merge(groupID: "A")

        XCTAssertEqual(
            model.keepSuggestions(in: .differing, item: libraryItem(live: [a2])), [])
        let group = try XCTUnwrap(model.differingGroups.first)
        XCTAssertEqual(
            model.keepAbsenceLine(of: group, in: .differing, item: libraryItem(live: [a2])),
            L10n.string("duplicates.keep_none_unknown_details"))
    }

    func testAGroupWithACopyThatTheLibraryDoesNotShowHasNoSuggestionAndMovesNothing() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        let model = makeSuggestionModel(finder)
        await model.load(checkAllGroups: true)
        let shown = try XCTUnwrap(model.keepSuggestions(in: .differing, item: libraryItem()).first)
        // Right after launch the library does not show a1 yet.
        let withoutA1: (PhotoUID) -> PhotoItem? = { [a1] uid in uid == a1 ? nil : self.libraryItem()(uid) }
        let withoutKept: (PhotoUID) -> PhotoItem? = { [a2] uid in uid == a2 ? nil : self.libraryItem()(uid) }

        XCTAssertEqual(model.keepSuggestions(in: .differing, item: withoutA1), [])
        XCTAssertEqual(model.keepSuggestions(in: .differing, item: { _ in nil }), [])
        let missingCopy = await model.confirm([shown], in: .differing, item: withoutA1)
        let missingKept = await model.confirm([shown], in: .differing, item: withoutKept)

        // A group skipped before the merge counts its copies as stayed, with no reason of the merge.
        let skippedA = ReviewKeepOutcome(stayed: [a1, a3], skipped: ["A"], reason: .refused(nil))
        XCTAssertEqual(missingCopy, skippedA)
        XCTAssertEqual(missingKept, skippedA, "the kept copy must be in the library")
        XCTAssertEqual(finder.merges, [], "no copy moved")
        XCTAssertEqual(
            model.keepSuggestions(in: .differing, item: libraryItem(live: [a1])), [shown],
            "the merge carries the Live Photo of a1 to a2")

        // Every group without a suggestion says why in one sentence, from the reason of the core rule.
        let group = try XCTUnwrap(model.reviewGroup(.differing, id: "A"))
        XCTAssertEqual(
            model.keepAbsenceLine(of: group, in: .differing, item: withoutA1),
            L10n.string("duplicates.keep_none_unknown_details"))
        XCTAssertNil(model.keepAbsenceLine(of: group, in: .differing, item: libraryItem()), "it has a suggestion")
        XCTAssertNil(model.keepAbsenceLine(of: group, in: .possible, item: withoutA1), "only the differing list")
        // A copy whose metadata match only its own node is left out of the list, so the group gets no suggestion.
        let nodeOnlyFinder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        nodeOnlyFinder.fingerprints = [a1: ExactDuplicateFingerprint(), a2: described, a3: .matchingOnly(a3)]
        let (nodeOnly, _) = makeModel(nodeOnlyFinder)
        await nodeOnly.load(checkAllGroups: true)
        let shortGroup = try XCTUnwrap(nodeOnly.reviewGroup(.differing, id: "A"))
        XCTAssertEqual(shortGroup.members, [a1, a2])
        XCTAssertEqual(nodeOnly.keepSuggestions(in: .differing, item: libraryItem()), [])
        XCTAssertEqual(
            nodeOnly.keepAbsenceLine(of: shortGroup, in: .differing, item: libraryItem()),
            L10n.string("duplicates.keep_none_unknown_details"))
        let forced = await nodeOnly.confirm(
            [KeepSuggestion(groupID: "A", members: [a1, a2], keep: a2)], in: .differing, item: libraryItem())
        XCTAssertEqual(forced, ReviewKeepOutcome(stayed: [a1], skipped: ["A"], reason: .refused(nil)))
        XCTAssertEqual(nodeOnlyFinder.merges, [], "the node-only copy is never part of a request")
    }

    func testAKeepThatTheMergeRefusesTellsWhyAndHidesTheSuggestionUntilTheGroupChanges() async throws {
        let refusals: [ExactDuplicateMergeOutcome] =
            [
                ExactDuplicateKeepReason.shared, .unreadable, .relatedFileWithoutTwin, .albumRefusesFile,
                .neededByLocalSource, .pendingEditReplacement, .waitingForWiFi,
            ].map { .merged(kept: a2, trashed: [], keptDuplicates: [a1: $0, a3: .keptWithItsGroup]) }
            + [.skipped(.keptDetailsChanged), .skipped(.groupChanged), .skipped(.keptUnreadable)]
        for refusal in refusals {
            let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
            let model = makeSuggestionModel(finder)
            await model.load(checkAllGroups: true)
            let suggestion = try XCTUnwrap(model.keepSuggestions(in: .differing, item: libraryItem()).first)
            finder.outcomes["A"] = refusal
            let changesDetails = refusal == .skipped(.keptDetailsChanged)
            // The server holds other metadata of a1 than the list showed; the reload after the refusal reads them.
            if changesDetails { finder.fingerprints[a1] = ExactDuplicateFingerprint(mimeType: "image/heic") }
            let scansBefore = finder.scanCalls
            var listedDuringRead: Bool?
            finder.beforeScan = { [weak model] in listedDuringRead = model?.reviewGroup(.differing, id: "A") != nil }

            let outcome = await model.confirm([suggestion], in: .differing, item: libraryItem())

            XCTAssertEqual(outcome.stayed, [a1, a3], "\(refusal)")
            XCTAssertFalse(outcome.failed)
            XCTAssertNil(model.notice, "only the screen that confirmed shows the notice")
            if case .merged = refusal {
                XCTAssertEqual(
                    finder.scanCalls, scansBefore, "a reason that holds keeps the list, and its screen, open")
            }
            // The review list alone shows the result, and keeps it until the person closes it. It counts both copies
            // that stayed and names the first reason in the sentence of a group.
            let sentences: [ExactDuplicateKeepReason: String] = [
                .shared: "duplicates.keep_none_shared", .unreadable: "duplicates.keep_none_unreadable",
                .relatedFileWithoutTwin: "duplicates.keep_none_related_file",
                .albumRefusesFile: "duplicates.keep_none_refused",
                .neededByLocalSource: "duplicates.keep_none_needed_here",
                .pendingEditReplacement: "duplicates.kept_reason_pending_edit",
                .waitingForWiFi: "duplicates.kept_reason_waiting_for_wifi",
            ]
            let message: String
            switch refusal {
            case .skipped(.keptUnreadable): message = L10n.string("duplicates.keep_none_unreadable")
            case .skipped: message = L10n.string("duplicates.keep_none_refused")
            case .merged(_, _, let kept):
                message = try L10n.string(dynamicKey: XCTUnwrap(sentences[XCTUnwrap(kept[a1])]))
            }
            XCTAssertEqual(
                model.keepResult(for: .differing),
                KeepResult(title: L10n.string("duplicates.kept_title \(2)"), message: message), "\(refusal)")
            XCTAssertNil(model.keepResult(for: .possible), "only the list that confirmed shows it")
            model.dismissKeepResult()
            XCTAssertNil(model.keepResult(for: .differing))
            if changesDetails {
                XCTAssertEqual(listedDuringRead, true, "the group stays listed while its fresh metadata arrive")
                XCTAssertEqual(
                    model.keepSuggestions(in: .differing, item: libraryItem()).map(\.keep), [a2],
                    "new metadata of a copy end the refusal, although no copy left the group")
                continue
            }
            if case .merged(_, _, let kept) = refusal, kept[a1] == .waitingForWiFi {
                XCTAssertEqual(
                    model.keepSuggestions(in: .differing, item: libraryItem()), [suggestion], "a copy can work later")
                continue
            }
            XCTAssertEqual(
                model.keepSuggestions(in: .differing, item: libraryItem()), [], "the same button does not come back")
            let group = try XCTUnwrap(model.reviewGroup(.differing, id: "A"))
            let sentence: String
            switch refusal {
            case .merged(_, _, let kept):
                sentence = try L10n.string(dynamicKey: XCTUnwrap(sentences[XCTUnwrap(kept[a1])]))
            case .skipped: sentence = L10n.string("duplicates.keep_none_refused")
            }
            XCTAssertEqual(
                model.keepAbsenceLine(of: group, in: .differing, item: libraryItem()), sentence, "it says why")
            if case .merged(_, _, let kept) = refusal, kept[a1] == .shared {
                let withVideo: (PhotoUID) -> PhotoItem? = { [a2] uid in
                    PhotoItem(
                        uid: uid, captureTime: Date(), mediaType: "image/heic",
                        relatedVideoID: uid == a2 ? "video" : nil)
                }
                XCTAssertEqual(model.keepSuggestions(in: .differing, item: withVideo), [])
            }
            model.didTrashElsewhere([a3])
            XCTAssertEqual(
                model.keepSuggestions(in: .differing, item: libraryItem()).map(\.members), [[a1, a2]],
                "a changed group gets its suggestion again")
        }
    }

    func testASharedCopyIsPreselectedOnTheFirstRanking() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        let unshared = ExactDuplicateKeepFacts(
            isInOwnAlbum: false, isFavorite: false, isNamedByManifest: false, captureDate: nil)
        var shared = unshared
        shared.isShared = true
        finder.facts["A"] = [a1: shared, a2: unshared, a3: unshared]
        let model = makeSuggestionModel(finder)
        await model.load(checkAllGroups: true)

        let suggestions = model.keepSuggestions(in: .differing, item: libraryItem())
        XCTAssertEqual(suggestions.map(\.keep), [a1], "the trash of a1 would end its sharing")
        XCTAssertEqual(suggestions.map(\.givesUpDetails), [true])
    }

    func testReloadDoesNotClearAPendingEditRefusalUsingOnlySharingFacts() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        let unshared = ExactDuplicateKeepFacts(
            isInOwnAlbum: false, isFavorite: false, isNamedByManifest: false, captureDate: nil)
        finder.facts["A"] = [a1: unshared, a2: unshared, a3: unshared]
        let model = makeSuggestionModel(finder)
        await model.load(checkAllGroups: true)
        let suggestion = try XCTUnwrap(model.keepSuggestions(in: .differing, item: libraryItem()).first)
        finder.outcomes["A"] = .merged(
            kept: a2, trashed: [], keptDuplicates: [a1: .pendingEditReplacement, a3: .keptWithItsGroup])
        _ = await model.confirm([suggestion], in: .differing, item: libraryItem())

        await model.load(checkAllGroups: true)

        XCTAssertEqual(model.keepSuggestions(in: .differing, item: libraryItem()), [])
    }

    func testReturningGroupDoesNotInheritTheRefusalOfADisappearedGroup() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        let model = makeSuggestionModel(finder)
        await model.load(checkAllGroups: true)
        let suggestion = try XCTUnwrap(model.keepSuggestions(in: .differing, item: libraryItem()).first)
        finder.outcomes[groupA.id] = .merged(
            kept: a2, trashed: [], keptDuplicates: [a1: .pendingEditReplacement, a3: .keptWithItsGroup])
        _ = await model.confirm([suggestion], in: .differing, item: libraryItem())
        XCTAssertTrue(model.keepSuggestions(in: .differing, item: libraryItem()).isEmpty)

        finder.replaceScans([.init(groups: [], coverage: .complete)])
        await model.load(checkAllGroups: true)
        XCTAssertEqual(model.reviewGroupCount(.differing), 0)
        finder.replaceScans([.init(groups: [groupA], coverage: .complete)])
        await model.load(checkAllGroups: true)

        XCTAssertEqual(model.keepSuggestions(in: .differing, item: libraryItem()), [suggestion])
    }

    #if DEBUG
        func testTrashingACopyUpdatesOnlyItsDifferingGroup() async {
            let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
            let model = makeSuggestionModel(finder)
            finder.fingerprints[b2] = described
            await model.load(checkAllGroups: true)
            var inspected = 0
            model.onDifferingProjectionProbeForTesting = { inspected += 1 }

            model.didTrashElsewhere([b1])

            XCTAssertEqual(model.differingGroups.map(\.id), [groupA.id])
            XCTAssertEqual(inspected, 1)
        }

    #endif

    func testTheFirstRankingDoesNotReadRawCategoryGroupsTwice() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        finder.rawCategoryMembers = Set(groupA.members)
        let unshared = ExactDuplicateKeepFacts(
            isInOwnAlbum: false, isFavorite: false, isNamedByManifest: false, captureDate: nil)
        finder.facts[groupA.id] = Dictionary(uniqueKeysWithValues: groupA.members.map { ($0, unshared) })
        let model = makeSuggestionModel(finder)

        await model.load(checkAllGroups: true)

        XCTAssertEqual(finder.rankedGroups.flatMap { $0 }, [groupA.id])
    }

    func testReloadChecksTheNewSuggestedKeeperAfterAnEditRefusal() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        let unshared = ExactDuplicateKeepFacts(
            isInOwnAlbum: false, isFavorite: false, isNamedByManifest: false, captureDate: nil)
        finder.facts["A"] = [a1: unshared, a2: unshared, a3: unshared]
        let model = makeSuggestionModel(finder)
        await model.load(checkAllGroups: true)
        let suggestion = try XCTUnwrap(model.keepSuggestions(in: .differing, item: libraryItem()).first)
        finder.outcomes["A"] = .merged(
            kept: a2, trashed: [], keptDuplicates: [a1: .pendingEditReplacement, a3: .keptWithItsGroup])
        _ = await model.confirm([suggestion], in: .differing, item: libraryItem())
        finder.fingerprints = [a1: described, a2: ExactDuplicateFingerprint(), a3: ExactDuplicateFingerprint()]
        finder.eligibleKeepRetries.insert("A")
        finder.requiredRetryKeeper = a1

        await model.load(checkAllGroups: true)

        XCTAssertEqual(model.keepSuggestions(in: .differing, item: libraryItem()).map(\.keep), [a1])
    }

    func testAReloadAfterARefusalPreselectsByTheSharingOfNow() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        let unshared = ExactDuplicateKeepFacts(
            isInOwnAlbum: false, isFavorite: false, isNamedByManifest: false, captureDate: nil)
        var shared = unshared
        shared.isShared = true
        finder.facts["A"] = [a1: unshared, a2: unshared, a3: unshared]
        let model = makeSuggestionModel(finder)
        await model.load(checkAllGroups: true)
        let suggestion = try XCTUnwrap(model.keepSuggestions(in: .differing, item: libraryItem()).first)
        finder.facts["A"]?[a1] = shared
        finder.eligibleKeepRetries.insert("A")
        finder.outcomes["A"] = .merged(
            kept: a2, trashed: [], keptDuplicates: [a1: .shared, a3: .keptWithItsGroup])
        _ = await model.confirm([suggestion], in: .differing, item: libraryItem())
        XCTAssertEqual(model.keepSuggestions(in: .differing, item: libraryItem()), [])

        finder.rankError = URLError(.notConnectedToInternet)
        await model.load(checkAllGroups: true)
        XCTAssertEqual(model.keepSuggestions(in: .differing, item: libraryItem()), [], "a failed read tells nothing")
        finder.rankError = nil
        await model.load(checkAllGroups: true)
        XCTAssertEqual(
            model.keepSuggestions(in: .differing, item: libraryItem()).map(\.keep), [a1], "the shared copy stays")

        finder.facts["A"]?[a1] = unshared
        await model.load(checkAllGroups: true)

        XCTAssertEqual(model.keepSuggestions(in: .differing, item: libraryItem()), [suggestion])
    }

    #if DEBUG
        func testRankingPagesProjectOnlyTheGroupsWhoseFactsArrived() async {
            let groups = manyGroups(120)
            let finder = FakeDuplicateFinder(scans: [.init(groups: groups, coverage: .complete)])
            for group in groups { finder.fingerprints[group.members[1]] = described }
            let (model, _) = makeModel(finder)
            var visits = 0
            model.onDifferingProjectionProbeForTesting = { visits += 1 }

            await model.load(checkAllGroups: true)

            XCTAssertEqual(model.differingGroups.count, groups.count)
            XCTAssertLessThanOrEqual(visits, 2 * groups.count)
        }

        func testSuggestionRedrawChecksOnlyTheRankingPageThatChanged() async {
            let groups = manyGroups(120)
            let finder = FakeDuplicateFinder(scans: [.init(groups: groups, coverage: .complete)])
            let item = libraryItem()
            for group in groups { finder.fingerprints[group.members[1]] = described }
            let (model, _) = makeModel(finder)
            var visits = 0
            model.onScannedGroupProbeForTesting = { _ in visits += 1 }
            finder.afterRankingPage = { [weak model] in
                _ = model?.presentedKeepSuggestions(in: .differing, libraryRevision: 1, item: item)
            }

            await model.load(checkAllGroups: true)

            XCTAssertEqual(model.differingGroups.count, groups.count)
            XCTAssertLessThanOrEqual(visits, 2 * groups.count)
        }

        func testEachKeepSuggestionLooksUpItsScannedGroupOnce() async {
            let groups = manyGroups(40)
            let finder = FakeDuplicateFinder(scans: [.init(groups: groups, coverage: .complete)])
            for group in groups {
                finder.fingerprints[group.members[1]] = described
            }
            let (model, _) = makeModel(finder)
            await model.load(checkAllGroups: true)
            var inspected: [String] = []
            model.onScannedGroupProbeForTesting = { inspected.append($0) }

            let suggestions = model.keepSuggestions(in: .differing, item: libraryItem())

            XCTAssertEqual(suggestions.count, groups.count)
            XCTAssertEqual(inspected, suggestions.map(\.groupID))
        }
    #endif

    func testConfirmMovesNothingWhenTheGroupOrTheSuggestionChangedSinceItWasShown() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        let model = makeSuggestionModel(finder)
        await model.load(checkAllGroups: true)
        let shown = try XCTUnwrap(model.keepSuggestions(in: .differing, item: libraryItem()).first)

        let otherCopy = KeepSuggestion(groupID: "A", members: [a1, a2, a3], keep: a3)
        let outcomeOfOtherCopy = await model.confirm([otherCopy], in: .differing, item: libraryItem())
        XCTAssertEqual(outcomeOfOtherCopy.skipped, ["A"], "the rule no longer suggests the copy that was shown")
        XCTAssertEqual(
            model.keepResult(for: .differing),
            KeepResult(
                title: L10n.string("duplicates.kept_title \(2)"), message: L10n.string("duplicates.keep_none_refused")),
            "a run in which every group was skipped does not end silently")

        model.didTrashElsewhere([a1])
        let outcomeOfChangedGroup = await model.confirm([shown], in: .differing, item: libraryItem())
        XCTAssertEqual(outcomeOfChangedGroup.skipped, ["A"], "the group lost a copy since it was shown")

        model.didTrashElsewhere([a3])
        let outcomeOfLeftGroup = await model.confirm([shown], in: .differing, item: libraryItem())
        XCTAssertEqual(outcomeOfLeftGroup.skipped, ["A"], "the group left the list")
        XCTAssertEqual(finder.merges, [], "no copy moved")
    }

    func testThePossibleListOffersAndConfirmsNoKeepSuggestion() async throws {
        // The content hash of these bytes equals the ID of the possible group, so only the list tells them apart.
        let sameID = ExactDuplicateGroup(contentHash: "v/a1", hashKeyEpoch: "e", members: [a1, a2, a3])
        let finder = FakeDuplicateFinder(scans: [.init(groups: [sameID, groupB], coverage: .complete)])
        finder.fingerprints = [b1: ExactDuplicateFingerprint(), b2: described]
        // a1 has no details and b2 has all, so the rule alone would keep b2 of these different files.
        finder.possible = PossibleDuplicateScan(
            groups: [PossibleDuplicateGroup(members: [a1, b2], differences: [.fileType])], byteSizes: [:],
            fingerprints: [a1: .possiblePhoto(type: "image/jpeg"), b2: .possiblePhoto(type: "image/heic")])
        let model = makeSuggestionModel(finder)
        await model.load(checkAllGroups: true)
        await model.checkPossibleDuplicates(policy: shape)
        let possible = try XCTUnwrap(model.reviewGroups(.possible).first)
        XCTAssertEqual(possible.id, sameID.contentHash)

        XCTAssertEqual(model.keepSuggestions(in: .possible, item: libraryItem()), [])
        let shown = KeepSuggestion(groupID: possible.id, members: possible.members, keep: b2)
        let outcome = await model.confirm([shown], in: .possible, item: libraryItem())

        XCTAssertEqual(outcome, ReviewKeepOutcome(stayed: [a1], skipped: [possible.id], reason: .refused(nil)))
        XCTAssertEqual(finder.merges, [])
    }

    func testAFailedTrashCountsTheCopiesThatTheLibraryStillHolds() async throws {
        // The direct read after the failure finds a1 in the trash and a3 still in the library.
        let partlyMoved = ExactDuplicateGroup(contentHash: "A", hashKeyEpoch: "e", members: [a2, a3])
        let finder = FakeDuplicateFinder(
            scans: [
                .init(groups: [groupA, groupB], coverage: .complete),
                .init(groups: [partlyMoved], coverage: .complete),
            ])
        finder.fingerprints = [b1: ExactDuplicateFingerprint(), b2: described]
        let log = TrashLog()
        let model = makeSuggestionModel(finder, log: log)
        await model.load(checkAllGroups: true)
        let suggestions = model.keepSuggestions(in: .differing, item: libraryItem())
        XCTAssertEqual(suggestions.map(\.keep), [a2, b2])
        let summary = ExactDuplicatesModel.keepAllSummary(of: suggestions)
        finder.mergeErrors["A"] = URLError(.timedOut)

        finder.activeAfterFailedMerge = [a3]
        let outcome = await model.confirm(suggestions, in: .differing, item: libraryItem())

        XCTAssertEqual(outcome, ReviewKeepOutcome(moved: [b1], stayed: [a3], failed: true))
        XCTAssertEqual(finder.failedMergeVisibilityRequests.map(Set.init), [Set([a1, a2, a3])])
        XCTAssertEqual(log.calls, [[b1]], "only the confirmed trash leaves the library at once")
        XCTAssertEqual(model.reviewGroups(.differing).map(\.members), [[a2, a3]], "the list shows the real state")
        XCTAssertEqual(
            model.keepResult(for: .differing)?.message, L10n.string("duplicates.keep_suggested_failed_count \(1)"))
        XCTAssertEqual(
            summary,
            L10n.string("duplicates.keep_suggested_all_stay \(2)") + " "
                + L10n.string("duplicates.keep_suggested_all_move \(3)"),
            "two copies stay, and three move")
    }

    /// Confirms the suggestions that `shown` picks for groups A and B, after `configure` set their outcomes. b2
    /// carries every detail of b1. Returns the model, the outcome, and where the run showed its progress: in the
    /// confirming list and on the Duplicates screen.
    private func confirmMixed(
        configure: (FakeDuplicateFinder) -> Void, shown: (ExactDuplicatesModel) -> [KeepSuggestion]
    ) async -> (ExactDuplicatesModel, ReviewKeepOutcome, (inList: Bool, onDuplicatesScreen: Bool)?) {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        finder.fingerprints = [b1: ExactDuplicateFingerprint(), b2: described]
        let model = makeSuggestionModel(finder)
        await model.load(checkAllGroups: true)
        configure(finder)
        var progress: (inList: Bool, onDuplicatesScreen: Bool)?
        finder.beforeMerge = { [weak model] in
            guard let model else { return }
            progress = (
                model.mergeProgressLine(in: .differing) != nil, model.mergeProgressLine(in: nil) != nil
            )
        }
        let outcome = await model.confirm(shown(model), in: .differing, item: libraryItem())
        return (model, outcome, progress)
    }

    func testAMixedConfirmationCountsEveryGroupByItsOutcome() async throws {
        let kept = { (count: Int, key: String) in
            KeepResult(title: L10n.string("duplicates.kept_title \(count)"), message: L10n.string(dynamicKey: key))
        }
        let suggested = { [libraryItem] (model: ExactDuplicatesModel) in
            model.keepSuggestions(in: .differing, item: libraryItem([]))
        }

        // (a) A is kept for a shared copy, B is skipped: every copy that stayed counts.
        let (refusedAndSkipped, _, _) = await confirmMixed(
            configure: { [a1, a2, a3] finder in
                finder.outcomes["A"] = .merged(
                    kept: a2, trashed: [], keptDuplicates: [a1: .shared, a3: .keptWithItsGroup])
                finder.outcomes["B"] = .skipped(.keptDetailsChanged)
            }, shown: suggested)
        XCTAssertEqual(refusedAndSkipped.keepResult(for: .differing), kept(3, "duplicates.keep_none_shared"))

        // (b) A merges, B is skipped: the run still says what stayed, in its own list only.
        let (mergedAndSkipped, outcome, progress) = await confirmMixed(
            configure: { $0.outcomes["B"] = .skipped(.groupChanged) }, shown: suggested)
        XCTAssertEqual(outcome.moved, [a1, a3])
        XCTAssertEqual(mergedAndSkipped.keepResult(for: .differing), kept(1, "duplicates.kept_reason_copy_failed"))
        XCTAssertNil(mergedAndSkipped.keepResult(for: .possible), "the other list shows no result")
        XCTAssertEqual(progress?.inList, true, "the confirming list shows the progress and Stop")
        XCTAssertEqual(progress?.onDuplicatesScreen, false, "the Duplicates screen shows no progress of a keep run")
        XCTAssertNil(mergedAndSkipped.keepRunList)
        // The fake rescan brings the merged copies back, so they leave as well.
        mergedAndSkipped.didTrashElsewhere([a1, a3, b1])
        XCTAssertNil(mergedAndSkipped.keepResult(for: .differing), "a list without groups keeps no result")

        // (c) A fails, B is dropped before the merge: the failure counts the copies of both.
        let (failedAndDropped, _, _) = await confirmMixed(
            configure: { [a1, a3] finder in
                finder.mergeErrors["A"] = URLError(.timedOut)
                finder.activeAfterFailedMerge = [a1, a3]
            },
            shown: { [b1, b2] model in
                [suggested(model)[0], KeepSuggestion(groupID: "B", members: [b1, b2], keep: b1)]
            })
        XCTAssertEqual(
            failedAndDropped.keepResult(for: .differing)?.message,
            L10n.string("duplicates.keep_suggested_failed_count \(3)"))

        failedAndDropped.didTrashElsewhere([a1, a3, b1])
        XCTAssertNil(failedAndDropped.keepResult(for: .differing))
        XCTAssertEqual(failedAndDropped.notice, .keepConfirmationFailed(stayed: 3))
        failedAndDropped.dismissNotice()
        XCTAssertNil(failedAndDropped.notice)

        // (d) A merges, the kept copy of B cannot be read: A merged, so the title counts the copy that stayed.
        let (mergedAndUnread, _, _) = await confirmMixed(
            configure: { $0.outcomes["B"] = .skipped(.keptUnreadable) }, shown: suggested)
        XCTAssertEqual(mergedAndUnread.keepResult(for: .differing), kept(1, "duplicates.keep_none_unreadable"))

        // (e) Another device removed the other copy of the only group before the merge: the read after the skip
        // leaves no group, the list closes, and no result waits for a later list.
        let closing = FakeDuplicateFinder(
            scans: [.init(groups: [groupB], coverage: .complete), .init(groups: [], coverage: .complete)])
        closing.fingerprints = [b1: ExactDuplicateFingerprint(), b2: described]
        let (closingModel, _) = makeModel(closing)
        await closingModel.load(checkAllGroups: true)
        let only = try XCTUnwrap(closingModel.keepSuggestions(in: .differing, item: libraryItem()).first)
        closing.outcomes["B"] = .skipped(.groupChanged)
        _ = await closingModel.confirm([only], in: .differing, item: libraryItem())
        XCTAssertEqual(closingModel.reviewGroups(.differing), [])
        XCTAssertNil(closingModel.keepResult(for: .differing), "a closed list keeps no result")
    }

    func testAFailedTrashWhoseLibraryCannotBeReadAgainSaysTheNumberIsUnknown() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        let model = makeSuggestionModel(finder)
        await model.load(checkAllGroups: true)
        let suggestion = try XCTUnwrap(model.keepSuggestions(in: .differing, item: libraryItem()).first)
        finder.mergeErrors["A"] = URLError(.timedOut)
        finder.scanError = URLError(.notConnectedToInternet)

        let outcome = await model.confirm([suggestion], in: .differing, item: libraryItem())

        XCTAssertEqual(outcome, ReviewKeepOutcome(stayed: nil, failed: true))
        XCTAssertEqual(
            model.keepResult(for: .differing)?.message, L10n.string("duplicates.keep_suggested_failed_unknown"))
        XCTAssertNil(
            ExactDuplicatesModel.keepResult(for: ReviewKeepOutcome(moved: [a1, a3], stayed: [], failed: true)),
            "a failed read after a trash that moved every copy names no failure")

        finder.mergeErrors["A"] = URLError(.networkConnectionLost)
        finder.scanError = nil
        _ = await model.confirm([suggestion], in: .differing, item: libraryItem())
        XCTAssertEqual(model.keepResult(for: .differing)?.message, L10n.string("backup.issue_network"))
    }

    func testAFailedKeepWithAnEmptyRescanReportsUnknownOnTheParentScreen() async throws {
        for active: Set<PhotoUID>? in [nil, [a3], []] {
            let finder = FakeDuplicateFinder(
                scans: [.init(groups: [groupA], coverage: .complete), .init(groups: [], coverage: .complete)])
            let model = makeSuggestionModel(finder)
            await model.load(checkAllGroups: true)
            let suggestion = try XCTUnwrap(model.keepSuggestions(in: .differing, item: libraryItem()).first)
            finder.mergeErrors["A"] = URLError(.timedOut)
            finder.activeAfterFailedMerge = active

            let outcome = await model.confirm([suggestion], in: .differing, item: libraryItem())

            let stayed = active.flatMap { $0.isEmpty ? nil : Array($0) }
            XCTAssertEqual(outcome, ReviewKeepOutcome(stayed: stayed, failed: true))
            XCTAssertTrue(model.reviewGroups(.differing).isEmpty)
            XCTAssertNil(model.keepResult(for: .differing))
            XCTAssertEqual(model.notice?.title, L10n.string("duplicates.keep_suggested_failed_title"))
            let expected =
                stayed == nil
                ? L10n.string("duplicates.keep_suggested_failed_unknown")
                : L10n.string("duplicates.keep_suggested_failed_count \(1)")
            XCTAssertEqual(model.notice?.message, expected)
        }
    }

    func testALoneActiveKeeperCannotProveAFailedMergeResolved() async throws {
        for resolved in [false, true] {
            let finder = FakeDuplicateFinder(
                scans: [.init(groups: [groupA], coverage: .complete), .init(groups: [], coverage: .complete)])
            let model = makeSuggestionModel(finder)
            await model.load(checkAllGroups: true)
            let suggestion = try XCTUnwrap(model.keepSuggestions(in: .differing, item: libraryItem()).first)
            finder.mergeErrors["A"] = URLError(.timedOut)
            finder.activeAfterFailedMerge = [a2]
            finder.confirmsResolvedMerges = resolved

            let outcome = await model.confirm([suggestion], in: .differing, item: libraryItem())

            XCTAssertEqual(outcome, ReviewKeepOutcome(stayed: nil, failed: true))
            XCTAssertEqual(model.notice, .keepConfirmationFailed(stayed: nil))
        }
    }

    func testASecondConfirmationCannotStartDuringFailedTrashReconciliation() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        let model = makeSuggestionModel(finder)
        await model.load(checkAllGroups: true)
        let suggestion = try XCTUnwrap(model.keepSuggestions(in: .differing, item: libraryItem()).first)
        finder.mergeErrors["A"] = URLError(.timedOut)
        let gate = BuildGate()
        gate.close()
        defer { gate.open() }
        finder.beforeFailedMergeVisibility = { await gate.pass() }
        let first = Task { await model.confirm([suggestion], in: .differing, item: libraryItem()) }
        await gate.waitForArrival()

        XCTAssertFalse(model.canConfirmKeepSuggestions)
        _ = await model.confirm([suggestion], in: .differing, item: libraryItem())
        XCTAssertEqual(finder.merges.count, 1)
        gate.open()
        _ = await first.value
    }

    func testASkippedGroupAndAFailedGroupInOneConfirmationReportBoth() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        finder.fingerprints = [b1: ExactDuplicateFingerprint(), b2: described]
        let model = makeSuggestionModel(finder)
        await model.load(checkAllGroups: true)
        let suggestions = model.keepSuggestions(in: .differing, item: libraryItem())
        finder.mergeErrors["B"] = URLError(.timedOut)
        finder.activeAfterFailedMerge = [b1]
        model.didTrashElsewhere([a1])

        let outcome = await model.confirm(suggestions, in: .differing, item: libraryItem())

        XCTAssertEqual(outcome.skipped, ["A"], "the changed group keeps its copies")
        XCTAssertTrue(outcome.failed)
        XCTAssertEqual(outcome.moved, [])
        XCTAssertEqual(
            outcome.stayed, [a1, a3, b1],
            "the copies of the changed group stay, and the visibility read finds b1 of the failed one")
        XCTAssertEqual(finder.merges.map(\.group), ["B"])

        // A first batch in which every group fails ends the run early; that is no stop, so no count is shown.
        let groups = manyGroups(30)
        let failing = FakeDuplicateFinder(scans: [.init(groups: groups, coverage: .complete)])
        for group in groups {
            failing.fingerprints[group.members[0]] = ExactDuplicateFingerprint()
            failing.fingerprints[group.members[1]] = described
            failing.mergeErrors[group.id] = URLError(.notConnectedToInternet)
        }
        let (offline, _) = makeModel(failing)
        await offline.load(checkAllGroups: true)
        let all = offline.keepSuggestions(in: .differing, item: libraryItem())
        let ended = await offline.confirm(all, in: .differing, item: libraryItem())
        XCTAssertEqual(failing.batches.count, 1, "the next batch would fail, too")
        XCTAssertTrue(ended.failed)
        XCTAssertNil(ended.stop, "the failure message speaks, not a false count of merged groups")
        XCTAssertEqual(
            offline.keepResult(for: .differing)?.title, L10n.string("duplicates.keep_suggested_failed_title"))
    }

    func testNoConfirmationStartsWhileAMergeRuns() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        finder.fingerprints = [b1: described, b2: described]
        var model: ExactDuplicatesModel?
        var suggestion: KeepSuggestion?
        var outcome: ReviewKeepOutcome?
        let item = libraryItem()
        finder.fingerprints[a1] = ExactDuplicateFingerprint()
        finder.fingerprints[a2] = described
        finder.fingerprints[a3] = ExactDuplicateFingerprint()
        let merging = ExactDuplicatesModel(
            finder: finder,
            didTrash: { _ in
                // The merge reports its trash while it still runs.
                guard let model, let suggestion else { return }
                outcome = await model.confirm([suggestion], in: .differing, item: item)
            })
        model = merging
        await merging.load(checkAllGroups: true)
        suggestion = try XCTUnwrap(merging.keepSuggestions(in: .differing, item: libraryItem()).first)

        await merging.merge(groupID: "B")

        XCTAssertEqual(finder.merges.map(\.group), ["B"], "the review list merged nothing during the merge")
        XCTAssertEqual(outcome, ReviewKeepOutcome(stayed: [a1, a3], skipped: ["A"], reason: .refused(nil)))

        // A load that runs while the old groups still show allows no confirmation either.
        var canConfirmDuringLoad: Bool?
        finder.beforeScan = { canConfirmDuringLoad = model?.canConfirmKeepSuggestions }
        await merging.load(checkAllGroups: true)
        XCTAssertEqual(canConfirmDuringLoad, false)
    }

    func testNoMergeStartsWhileAConfirmationRuns() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        let model = makeSuggestionModel(finder)
        finder.fingerprints[b1] = described
        finder.fingerprints[b2] = described
        await model.load(checkAllGroups: true)
        let suggestion = try XCTUnwrap(model.keepSuggestions(in: .differing, item: libraryItem()).first)
        var canMergeDuringConfirmation: Bool?
        finder.beforeMerge = { [weak model] in
            guard let model, canMergeDuringConfirmation == nil else { return }
            canMergeDuringConfirmation = model.canMerge
            await model.merge(groupID: "B")
        }

        _ = await model.confirm([suggestion], in: .differing, item: libraryItem())

        XCTAssertEqual(canMergeDuringConfirmation, false)
        XCTAssertEqual(finder.merges.map(\.group), ["A"], "the merge of B waited for the confirmation")
    }
}

@MainActor
private final class TrashLog {
    var calls: [[PhotoUID]] = []
}

/// What the screen shows while each ranking page arrives.
@MainActor
private final class PageSteps {
    private(set) var fractions: [Double?] = []
    private(set) var confirmable: [Bool] = []

    /// Returns the number of pages so far.
    func add(_ model: ExactDuplicatesModel) -> Int {
        fractions.append(model.rankingLine?.fraction)
        confirmable.append(model.canConfirmKeepSuggestions || model.canMerge)
        return fractions.count
    }
}

/// Answers from memory. Without a configured outcome, a merge trashes every member except the kept one.
private final class FakeDuplicateFinder: ExactDuplicateMerging, @unchecked Sendable {
    func confirmNoPendingMerges() async -> Bool { true }
    func excludingMerges(_ body: () async throws -> Void) async throws { try await body() }
    struct Merge: Equatable {
        let group: String
        let kept: PhotoUID
    }

    private let lock = NSLock()
    private var scans: [ExactDuplicateScan]
    private var _scanCalls = 0
    private var _rankCalls = 0
    private var _merges: [Merge] = []
    private var _choices: [String: Bool] = [:]
    private var _requests: [String: ExactDuplicateMergeRequest] = [:]
    private var _batches: [[String]] = []
    private var _buildCalls = 0
    private var _rankedGroups: [[String]] = []
    private var _activeRankings = 0
    private var _maximumConcurrentRankings = 0
    private var _cancelledRankings = 0
    /// A cancelled ranking reports no page, as the finder does.
    var reportsNothingWhenCancelled = false
    var scanProgress: [ExactDuplicateScanProgress] = []
    var fallback: [String: [PhotoUID]] = [:]
    /// Groups whose facts cannot be read.
    var unreadableGroups: Set<String> = []
    /// A ranking that reads one of these groups waits at `holdGate` before it reports its page.
    var heldGroups: Set<String> = []
    let holdGate = BuildGate()
    /// Shared members that the ranking reports.
    var shared: [String: Set<PhotoUID>] = [:]
    /// Sizes that the node reads of the ranking report.
    var rankSizes: [String: Int64] = [:]
    /// The facts of each member that the ranking reports.
    var facts: [String: [PhotoUID: ExactDuplicateKeepFacts]] = [:]
    /// The size of each member that the ranking reports.
    var memberSizes: [String: [PhotoUID: Int64]] = [:]
    /// The metadata of members that the ranking reports. Every other member has a fingerprint without values.
    var fingerprints: [PhotoUID: ExactDuplicateFingerprint] = [:]
    /// The stored fields of the members that the ranking reports. A member without an entry reports none.
    var storedDetails: [PhotoUID: Set<StoredDetail>]?
    var failedBeforeWriting: Set<String> = []
    /// Groups whose page carries an order but no metadata.
    var withoutFingerprints: Set<String> = []
    /// The capture dates that the device knows.
    var dates: [PhotoUID: Date] = [:]
    /// The metadata that an earlier launch saved.
    var stored: [PhotoUID: ExactDuplicateFingerprint] = [:]
    /// Holds the scan while it is closed.
    let scanGate = BuildGate()
    /// Holds the ranking while it is closed.
    let rankGate = BuildGate()
    var buildProgress: [UploadRemoteIndexPreparationProgress] = []
    var buildChanged = false
    var buildError: Error?
    /// Holds the build while it is closed.
    let buildGate = BuildGate()
    struct PossibleRequest: Equatable {
        let sameBytes: [String]
        let policy: PossibleDuplicatePolicy
    }
    /// The result of the check of possibly identical photos; nil for an unreadable library.
    var possible: PossibleDuplicateScan?
    private var _possibleRequests: [PossibleRequest] = []
    var possibleRequests: [PossibleRequest] { lock.withLock { _possibleRequests } }
    private var _rankCallsBeforePossibleChecks: [Int] = []
    /// Holds the check of possibly identical photos while it is closed.
    let possibleGate = BuildGate()

    func possibleDuplicates(
        excluding sameBytes: [ExactDuplicateGroup], policy: PossibleDuplicatePolicy
    ) async -> PossibleDuplicateScan? {
        lock.withLock {
            _possibleRequests.append(PossibleRequest(sameBytes: sameBytes.map(\.id), policy: policy))
            _rankCallsBeforePossibleChecks.append(_rankCalls)
        }
        await possibleGate.pass()
        return lock.withLock { possible }
    }
    /// Holds the merge while it is closed.
    let mergeGate = BuildGate()
    var ranked: [String: [PhotoUID]] = [:]
    var outcomes: [String: ExactDuplicateMergeOutcome] = [:]
    var mergeErrors: [String: Error] = [:]
    var activeAfterFailedMerge: Set<PhotoUID>?
    var confirmsResolvedMerges = false
    var keepSuggestionItems: [PhotoItem]?
    var eligibleKeepRetries: Set<String> = []
    var requiredRetryKeeper: PhotoUID?
    var rawCategoryMembers: Set<PhotoUID> = []

    func confirmsNoPendingMerges(overlapping members: Set<PhotoUID>) -> Bool {
        lock.withLock { confirmsResolvedMerges }
    }

    func currentKeepSuggestionItems() async -> [PhotoItem]? { lock.withLock { keepSuggestionItems } }

    func canRetryKeepSuggestion(_ request: ExactDuplicateMergeRequest) async -> Bool {
        lock.withLock {
            eligibleKeepRetries.contains(request.group.id)
                && (requiredRetryKeeper == nil || requiredRetryKeeper == request.kept)
        }
    }
    var beforeFailedMergeVisibility: (@Sendable () async -> Void)?
    private var visibilityRequests: [[PhotoUID]] = []
    var failedMergeVisibilityRequests: [[PhotoUID]] { lock.withLock { visibilityRequests } }
    /// Errors of the next merge of a group only.
    var nextMergeErrors: [String: Error] = [:]
    var scanError: Error?
    var rankError: Error?
    var beforeRankingPage: (@Sendable (ExactDuplicateRankingPage) async -> Void)?
    var afterRankingPage: (@MainActor @Sendable () async -> Void)?
    /// Runs when a merge of several requests starts, before it writes.
    var beforeMerge: (@MainActor @Sendable () async -> Void)?
    /// Runs when a scan starts.
    var beforeScan: (@MainActor @Sendable () async -> Void)?

    init(scans: [ExactDuplicateScan]) { self.scans = scans }

    func replaceScans(_ replacement: [ExactDuplicateScan]) { lock.withLock { scans = replacement } }

    var scanCalls: Int { lock.withLock { _scanCalls } }
    var rankCalls: Int { lock.withLock { _rankCalls } }
    var merges: [Merge] { lock.withLock { _merges } }
    /// Whether the person chose the photo to keep, by group, as the last merge of the group told.
    var choices: [String: Bool] { lock.withLock { _choices } }
    /// The last merge request of each group.
    var requests: [String: ExactDuplicateMergeRequest] { lock.withLock { _requests } }
    var batches: [[String]] { lock.withLock { _batches } }
    var buildCalls: Int { lock.withLock { _buildCalls } }
    var rankedGroups: [[String]] { lock.withLock { _rankedGroups } }
    var maximumConcurrentRankings: Int { lock.withLock { _maximumConcurrentRankings } }
    var activeRankings: Int { lock.withLock { _activeRankings } }
    /// The rankings that were cancelled while they waited at `rankGate`.
    var cancelledRankings: Int { lock.withLock { _cancelledRankings } }

    func duplicateGroups(
        progress: @escaping @Sendable (ExactDuplicateScanProgress) async -> Void
    ) async throws -> ExactDuplicateScan {
        if let beforeScan { await beforeScan() }
        let steps = lock.withLock { scanProgress }
        for step in steps { await progress(step) }
        await scanGate.pass()
        return try lock.withLock {
            _scanCalls += 1
            if let scanError { throw scanError }
            return scans.count > 1 ? scans.removeFirst() : scans[0]
        }
    }

    func activeCopiesAfterFailedMerge(_ members: [PhotoUID]) async -> Set<PhotoUID>? {
        let (before, active) = lock.withLock {
            visibilityRequests.append(members)
            defer { beforeFailedMergeVisibility = nil }
            return (beforeFailedMergeVisibility, activeAfterFailedMerge)
        }
        await before?()
        return active
    }

    func captureDates(of members: [PhotoUID]) async -> [PhotoUID: Date] {
        lock.withLock { dates.filter { members.contains($0.key) } }
    }

    func storedFingerprints(of groups: [ExactDuplicateGroup]) async -> [PhotoUID: ExactDuplicateFingerprint] {
        let members = Set(groups.flatMap(\.members))
        return lock.withLock { stored.filter { members.contains($0.key) } }
    }

    func fallbackMembers(of groups: [ExactDuplicateGroup]) async -> [String: [PhotoUID]] {
        lock.withLock {
            Dictionary(uniqueKeysWithValues: groups.map { ($0.id, fallback[$0.id] ?? $0.members) })
        }
    }

    func prepareIndex(
        progress: @escaping @Sendable (UploadRemoteIndexPreparationProgress) async -> Void
    ) async throws -> Bool {
        let (steps, error, changed) = lock.withLock {
            _buildCalls += 1
            return (buildProgress, buildError, buildChanged)
        }
        for step in steps { await progress(step) }
        await buildGate.pass()
        if let error { throw error }
        return changed
    }

    func rankMembers(
        of groups: [ExactDuplicateGroup], ranked report: @escaping @Sendable (ExactDuplicateRankingPage) async -> Void
    ) async {
        lock.withLock {
            _rankCalls += 1
            _rankedGroups.append(groups.map(\.id))
            _activeRankings += 1
            _maximumConcurrentRankings = max(_maximumConcurrentRankings, _activeRankings)
        }
        defer { lock.withLock { _activeRankings -= 1 } }
        let held = lock.withLock { !heldGroups.isDisjoint(with: groups.map(\.id)) }
        await rankGate.pass()
        if Task.isCancelled {
            let reportsNothing = lock.withLock {
                _cancelledRankings += 1
                return reportsNothingWhenCancelled
            }
            // The finder ends a cancelled ranking before its next page.
            if reportsNothing { return }
        }
        if held { await holdGate.pass() }
        let page = lock.withLock { () -> ExactDuplicateRankingPage in
            if let rankError {
                return ExactDuplicateRankingPage(
                    members: [:], groupCount: groups.count,
                    connectionLost: ConnectionLossWait.isConnectionFailure(rankError))
            }
            var members: [String: [PhotoUID]] = [:]
            for group in groups where !unreadableGroups.contains(group.id) {
                members[group.id] = ranked[group.id] ?? group.members
            }
            let sizes = rankSizes.filter { size in groups.contains { $0.id == size.key } }
            let sharedMembers = shared.filter { entry in groups.contains { $0.id == entry.key } }
            // A test that sets no facts of a group is about copies without any.
            let pageFacts = members.reduce(into: [String: [PhotoUID: ExactDuplicateKeepFacts]]()) { page, group in
                page[group.key] =
                    facts[group.key]
                    ?? Dictionary(
                        uniqueKeysWithValues: group.value.map {
                            (
                                $0,
                                .init(
                                    isInOwnAlbum: false, isFavorite: false, isNamedByManifest: false, captureDate: nil)
                            )
                        })
            }
            let pageSizes = memberSizes.filter { entry in members[entry.key] != nil }
            let pageFingerprints = Dictionary(
                uniqueKeysWithValues: groups.filter { members[$0.id] != nil && !withoutFingerprints.contains($0.id) }
                    .map {
                        group in
                        (
                            group.id,
                            Dictionary(
                                uniqueKeysWithValues: group.members.map {
                                    ($0, fingerprints[$0] ?? ExactDuplicateFingerprint())
                                })
                        )
                    })
            let pageStoredDetails = Dictionary(
                uniqueKeysWithValues: groups.filter { members[$0.id] != nil }.map { group in
                    (
                        group.id,
                        Dictionary(
                            uniqueKeysWithValues: group.members.compactMap { member in
                                (storedDetails == nil ? [] : storedDetails?[member]).map { (member, $0) }
                            })
                    )
                })
            return ExactDuplicateRankingPage(
                members: members, groupCount: groups.count, byteSizes: sizes, shared: sharedMembers,
                facts: pageFacts, memberByteSizes: pageSizes, fingerprints: pageFingerprints,
                storedDetails: pageStoredDetails, checkedRawTagMembers: rawCategoryMembers,
                rawTags: Dictionary(uniqueKeysWithValues: rawCategoryMembers.map { ($0, []) }))
        }
        let beforeReport = lock.withLock { beforeRankingPage }
        await beforeReport?(page)
        await report(page)
        await afterRankingPage?()
    }

    func merge(_ group: ExactDuplicateGroup, keeping kept: PhotoUID) async throws -> ExactDuplicateMergeOutcome {
        try lock.withLock {
            _merges.append(Merge(group: group.id, kept: kept))
            if let error = nextMergeErrors.removeValue(forKey: group.id) ?? mergeErrors[group.id] { throw error }
            return outcomes[group.id]
                ?? .merged(kept: kept, trashed: group.members.filter { $0 != kept }, keptDuplicates: [:])
        }
    }

    func merge(
        _ requests: [ExactDuplicateMergeRequest], in run: ExactDuplicateMergeRun
    ) async -> [Result<ExactDuplicateMergeOutcome, any Error>] {
        let results = await merge(requests)
        for (request, result) in zip(requests, results) {
            if case .failure = result, lock.withLock({ failedBeforeWriting.contains(request.group.id) }) {
                run.noteUnchangedFailures([request.group.id])
            }
        }
        return results
    }

    func merge(_ requests: [ExactDuplicateMergeRequest]) async -> [Result<ExactDuplicateMergeOutcome, any Error>] {
        lock.withLock {
            _batches.append(requests.map(\.group.id))
            for request in requests {
                _choices[request.group.id] = request.isKeptChosen
                _requests[request.group.id] = request
            }
        }
        if let beforeMerge { await beforeMerge() }
        await mergeGate.pass()
        var results: [Result<ExactDuplicateMergeOutcome, any Error>] = []
        for request in requests {
            do {
                results.append(.success(try await merge(request.group, keeping: request.kept)))
            } catch {
                results.append(.failure(error))
                // The finder tries no request after a lost connection.
                if ConnectionLossWait.isConnectionFailure(error) { break }
            }
        }
        return results
    }
}

/// Lets callers pass while open and holds them while closed.
private final class BuildGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = true
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []

    func waitForArrival() async {
        await withCheckedContinuation { continuation in
            let arrived = lock.withLock {
                if waiters.isEmpty {
                    arrivalWaiters.append(continuation)
                    return false
                }
                return true
            }
            if arrived { continuation.resume() }
        }
    }

    var hasWaiters: Bool { lock.withLock { !waiters.isEmpty } }

    func close() { lock.withLock { isOpen = false } }

    func open() {
        let held = lock.withLock {
            isOpen = true
            defer { waiters = [] }
            return waiters
        }
        held.forEach { $0.resume() }
    }

    func pass() async {
        await withCheckedContinuation { continuation in
            let (passes, arrivals) = lock.withLock {
                guard !isOpen else { return (true, [CheckedContinuation<Void, Never>]()) }
                waiters.append(continuation)
                defer { arrivalWaiters.removeAll() }
                return (false, arrivalWaiters)
            }
            arrivals.forEach { $0.resume() }
            if passes { continuation.resume() }
        }
    }
}

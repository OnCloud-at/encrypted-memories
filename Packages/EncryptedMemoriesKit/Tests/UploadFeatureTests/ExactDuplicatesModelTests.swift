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
        model.runtimeState = LibraryRuntimeState()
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
        XCTAssertEqual(model.content, .groups)
        XCTAssertEqual(model.differingGroups.count, candidates.count)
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

    func testCancellingARankingCallerRevokesAnEnteredRankingPage() async {
        await assertCancellationDropsAnEnteredPage(.caller)
    }

    func testPublicationIsRevokedSynchronouslyBeforeTaskCancellation() async {
        let publication = ExactDuplicateRankingPublication()
        let worker = UUID()
        publication.worker = worker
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
        let replacement = UUID()
        publication.worker = replacement
        publication.revoke(worker)
        XCTAssertTrue(publication.owns(replacement), "an old cancellation cannot revoke a replacement worker")
        XCTAssertTrue(publication.owns(replacement))
        entered.open()
        await task.value
    }

    private enum PageCancellation: Equatable { case screen, caller }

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
        let checking = Task { await model.load(checkAllGroups: true) }
        await assertEventually({ entered.hasWaiters }, "the receiver holds the captured metadata page")
        let completed = model.rankingProgress?.completed ?? 0
        switch cancellation {
        case .screen: model.screenDisappeared()
        case .caller: checking.cancel()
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
        await checking.value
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
        XCTAssertEqual(finder.maximumConcurrentRankings, 1)
    }

    func testALateRankingPageCannotCheckAGroupAfterAnInvalidatingMergeReload() async {
        let initial = manyGroups(60)
        let affected = initial[0]
        for outcome: ExactDuplicateMergeOutcome in [
            .merged(kept: affected.members[0], trashed: [], keptDuplicates: [affected.members[1]: .differentDetails]),
            .skipped(.preselectionChanged),
        ] {
            let finder = FakeDuplicateFinder(scans: [
                .init(groups: initial, coverage: .complete),
                .init(groups: [affected, initial[48]], coverage: .complete),
                .init(groups: [affected], coverage: .complete),
            ])
            finder.outcomes[affected.id] = outcome
            let (model, _) = makeModel(finder)
            await model.load()
            let delivery = BuildGate()
            delivery.close()
            finder.beforeRankingPage = { _ in await delivery.pass() }
            let check = Task { await model.load() }
            await assertEventually({ delivery.hasWaiters }, "the new page has read its old metadata")
            finder.beforeRankingPage = nil
            finder.mergeGate.close()
            let merge = Task { await model.mergeAll() }
            await assertEventually({ finder.mergeGate.hasWaiters }, "Merge All accepts its current ranking")
            finder.rankGate.close()
            finder.fingerprints[affected.members[1]] = ExactDuplicateFingerprint(pixelWidth: 42)
            finder.mergeGate.open()
            await assertEventually(
                { finder.scanCalls == 3 && finder.rankGate.hasWaiters }, "the reload checks fresh metadata")
            XCTAssertFalse(model.groups[0].isRanked)
            delivery.open()
            await check.value
            XCTAssertEqual(finder.activeRankings, 1, "the cancelled callback finished")

            XCTAssertFalse(model.groups[0].isRanked, "old metadata cannot mark the replacement group checked")
            XCTAssertNil(model.knownDuplicateCount)
            XCTAssertEqual(model.visibleGroups, [])
            finder.rankGate.open()
            await merge.value
            XCTAssertEqual(model.groups, [], "fresh metadata shows that these copies have different details")
            XCTAssertEqual(model.differingGroups.map(\.members), [affected.members])
            XCTAssertEqual(model.knownDuplicateCount, 1)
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
        XCTAssertEqual(model.groups, [])
        XCTAssertNil(model.knownDuplicateCount)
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

        XCTAssertTrue(model.canRetryRead)
        finder.scanError = UploadError.permissionDenied("fixture")
        await model.load()
        XCTAssertFalse(model.canRetryRead)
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
        let confirm = model.mergeAllConfirmTitle
        finder.scanGate.close()
        let reload = Task { await model.load() }
        await assertEventually({ finder.scanGate.hasWaiters }, "the reload scans while checked groups stay")

        XCTAssertFalse(model.canMerge, "the reload is still running")
        XCTAssertEqual(model.knownDuplicateCount, 3)
        XCTAssertEqual(model.copyCountText, L10n.string("duplicates.copy_count \(3)"))
        XCTAssertEqual(model.mergeAllConfirmTitle, confirm)

        finder.scanError = URLError(.notConnectedToInternet)
        finder.scanGate.open()
        await reload.value

        XCTAssertEqual(model.content, .groups, "a failed reload keeps the checked groups")
        XCTAssertEqual(model.knownDuplicateCount, 3)
        XCTAssertEqual(model.copyCountText, L10n.string("duplicates.copy_count \(3)"))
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
            XCTAssertFalse(model.isMergingAll)
            XCTAssertNotNil(model.mergeResult)
            XCTAssertFalse(model.canConfirmKeepSuggestions)

            XCTAssertNil(model.knownDuplicateCount)
            XCTAssertNil(model.copyCountText)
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
            XCTAssertEqual(model.copyCountText, L10n.string("duplicates.copy_count \(1)"))
        }
    }

    func testInvalidatedMergeHidesTheCheckedGroupsNoteUntilItsReload() async {
        let smaller = ExactDuplicateGroup(contentHash: "A", hashKeyEpoch: "e", members: [a1, a3])
        let finder = FakeDuplicateFinder(scans: [
            .init(groups: [groupA], coverage: .complete),
            .init(groups: [groupA, groupB], coverage: .complete),
            .init(groups: [smaller] + manyGroups(60), coverage: .complete),
        ])
        finder.outcomes = ["A": .merged(kept: a1, trashed: [a2], keptDuplicates: [a3: .differentDetails])]
        let trashGate = BuildGate()
        trashGate.close()
        let model = ExactDuplicatesModel(finder: finder) { _ in await trashGate.pass() }
        await model.load()
        finder.rankGate.close()
        let checking = Task { await model.load() }
        await finder.rankGate.waitForArrival()
        XCTAssertNotNil(model.rankingLine)
        let merge = Task { await model.merge(groupID: "A") }
        await assertEventually({ trashGate.hasWaiters }, "the invalidated merge waits before its reload")

        XCTAssertNil(model.metadataCheckNote)
        XCTAssertNil(model.rankingLine)
        XCTAssertNil(model.knownDuplicateCount)
        XCTAssertNotNil(model.rankingProgress)
        finder.rankGate.open()
        await checking.value
        XCTAssertNil(model.rankingProgress)
        XCTAssertNil(model.metadataCheckNote)
        trashGate.open()
        await merge.value

        XCTAssertEqual(model.groups.filter(\.isRanked).count, 48)
        XCTAssertEqual(
            model.metadataCheckNote, L10n.string("duplicates.groups_checked \(48.formatted()) \(61.formatted())"))
        XCTAssertNil(model.rankingLine)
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

        finder.shared = ["A": [a3]]
        finder.unreadableGroups = ["A", "B"]
        finder.replaceScans([.init(groups: [groupA], coverage: .complete)])
        await model.load()
        finder.unreadableGroups = []
        await model.mergeAll()
        await model.merge(groupID: "A")
        XCTAssertTrue(finder.merges.isEmpty)
        finder.replaceScans([.init(groups: [groupA, groupB], coverage: .complete)])
        await model.load(checkAllGroups: true)
        await model.mergeAll()
        XCTAssertEqual(finder.merges, [.init(group: "A", kept: a3), .init(group: "B", kept: b1)])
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
    }

    // MARK: - One change for each page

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

    // MARK: - The viewer of a group

    func testARankingThatLandsDuringAMergeKeepsTheCheckmarkThatTheMergeKeeps() async {
        let groups = manyGroups(60)
        let late = groups[50]
        let finder = FakeDuplicateFinder(scans: [.init(groups: groups, coverage: .complete)])
        let (model, _) = makeModel(finder)
        await model.load()
        let shownKept = model.groups.first { $0.id == late.id }?.kept
        // A new scan brings the late group into the first page after the previous check.
        finder.ranked = [late.id: Array(late.members.reversed())]
        finder.heldGroups = [late.id]
        finder.holdGate.close()
        finder.replaceScans([.init(groups: [late] + groups.prefix(48), coverage: .complete)])
        let check = Task { await model.load() }
        await assertEventually({ finder.holdGate.hasWaiters }, "the next check reads the late group")
        finder.heldGroups = []
        finder.mergeGate.close()
        let merge = Task { await model.mergeAll() }
        await assertEventually({ finder.mergeGate.hasWaiters }, "the merge runs")
        XCTAssertEqual(model.group(withID: late.id)?.kept, shownKept)
        finder.holdGate.open()
        await check.value
        XCTAssertEqual(finder.activeRankings, 0)
        XCTAssertEqual(model.group(withID: late.id)?.kept, late.members.last)
        finder.mergeGate.open()
        await merge.value
        XCTAssertFalse(finder.merges.contains { $0.group == late.id }, "a later ranking cannot add a group")
    }

    func testAPhotoTrashedElsewhereLeavesItsGroupAndASingleCopyLeavesTheList() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        let (model, log) = makeModel(finder)
        await model.load()

        model.didTrashElsewhere([a1, b1])

        XCTAssertEqual(model.groups.map(\.id), ["A"], "group B has one copy left")
        XCTAssertEqual(model.groups[0].members, [a2, a3])
        XCTAssertEqual(model.groups[0].kept, a2, "the next copy takes the checkmark of the trashed one")
        XCTAssertTrue(log.calls.isEmpty, "the library already removed the photos")
        XCTAssertTrue(finder.merges.isEmpty)
    }

    func testTheViewerOpensTheMembersThatTheLibraryShowsAndWaitsForTheTappedOne() async {
        let (model, _) = makeModel(FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)]))
        await model.load()
        let shown = [a1, a3].map { PhotoItem(uid: $0, captureTime: date(0), mediaType: "image/jpeg") }
        let item = { (uid: PhotoUID) in shown.first { $0.uid == uid } }

        let lookup = { (ids: Set<PhotoUID>) in ids.compactMap(item) }
        let opened = model.viewerItems(opening: a3, groupID: "A", lookup: lookup)
        XCTAssertEqual(opened?.items.map(\.uid), [a1, a3], "a copy that the library does not show yet stays out")
        XCTAssertEqual(opened?.group?.offersMerge, true)
        XCTAssertEqual(opened?.index, 1)
        XCTAssertNil(model.viewerItems(opening: a2, groupID: "A", lookup: lookup), "the tapped copy is not ready")
        XCTAssertNil(model.viewerItems(opening: b1, groupID: "A", lookup: lookup))
    }

    // MARK: - Facts of each copy

    private func date(_ offset: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_700_000_000 + offset) }

    private func facts(
        shared: Bool = false, sharedAlbum: Bool = false, album: Bool = false, favorite: Bool = false,
        backedUp: Bool = false, date: Date? = nil, givenUp: Set<Data> = []
    ) -> ExactDuplicateKeepFacts {
        ExactDuplicateKeepFacts(
            isInOwnAlbum: album, isFavorite: favorite, isNamedByManifest: backedUp, captureDate: date, isShared: shared,
            isInSharedAlbum: sharedAlbum, givenUp: givenUp)
    }

    func testTheRankingGivesEachCopyItsBadgesInRankingOrderAndNoBadgeBefore() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete, byteSizes: ["A": 100])])
        finder.memberSizes = ["A": [a1: 100, a2: 200, a3: 300]]
        finder.ranked = ["A": [a3, a1, a2]]
        finder.facts = ["A": [a3: facts(shared: true, album: true, favorite: true, backedUp: true), a1: facts()]]
        finder.rankGate.close()
        let (model, _) = makeModel(finder)
        let load = Task { await model.load() }
        await assertEventually({ finder.rankGate.hasWaiters }, "the load ranks the groups")
        XCTAssertEqual(model.groups.first?.badges(of: a3), [], "no badge before the ranking read the facts")

        finder.rankGate.open()
        await load.value
        let group = model.groups.first
        XCTAssertEqual(group?.byteSize(of: a2), 200)
        XCTAssertEqual(group?.badges(of: a3), [.shared, .album, .favorite, .backedUpHere])
        XCTAssertEqual(group?.badges(of: a1), [], "no badge means only in the library")
        XCTAssertEqual(group?.badges(of: a2), [], "a member without facts has no badge")
    }

    // MARK: - Ranking pages

    private func manyGroups(_ count: Int) -> [ExactDuplicateGroup] {
        (0..<count).map { index in
            ExactDuplicateGroup(
                contentHash: String(format: "G%04d", index), hashKeyEpoch: "e",
                members: [
                    PhotoUID(volumeID: "v", nodeID: "g\(index)-1"), PhotoUID(volumeID: "v", nodeID: "g\(index)-2"),
                ])
        }
    }

    func testLosingTheConnectionStopsTheScreenUntilTheNextLoad() async {
        let size = ExactDuplicatesModel.rankingPageSize
        let groups = manyGroups(2 * size + 1)
        let scan = ExactDuplicateScan(groups: groups, coverage: .complete)
        let finder = FakeDuplicateFinder(scans: [scan, scan, scan])
        let (model, _) = makeModel(finder)
        finder.afterRankingPage = {
            finder.rankError = finder.rankedGroups.count == 1 ? URLError(.networkConnectionLost) : nil
        }
        await model.load(checkAllGroups: true)
        finder.afterRankingPage = nil
        XCTAssertEqual(finder.rankedGroups.count, 2)
        XCTAssertEqual(model.groups.filter(\.isRanked).count, size)
        finder.rankError = UploadError.retryableBackend(code: 503, message: "")
        await model.load(checkAllGroups: true)
        XCTAssertEqual(finder.rankedGroups.count, 3, "a service outage also stops the next page")
        XCTAssertNotNil(model.checkFailedNote)
        finder.rankError = nil
        await model.load(checkAllGroups: true)
        XCTAssertEqual(model.groups.filter(\.isRanked).count, groups.count)

        for detail in [false, true] {
            let stale = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
            let (screen, _) = makeModel(stale)
            if detail {
                stale.stored = [a1: described, a2: described, a3: ExactDuplicateFingerprint()]
                stale.afterRankingPage = { [weak stale] in
                    stale?.rankError = UploadError.retryableBackend(code: 429, message: "")
                }
            } else {
                stale.rankError = UploadError.retryableBackend(code: 503, message: "")
            }
            stale.beforeRankingPage = { [weak screen, b2] page in
                if page.interruption != nil { await screen?.didTrashElsewhere([b2]) }
            }
            await screen.load(checkAllGroups: true)
            XCTAssertEqual(stale.rankedGroups.count, detail ? 2 : 1, "an older page still stops its own worker")
            XCTAssertNotNil(screen.checkFailedNote)
        }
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
        let groups = manyGroups(1_500)
        let finder = FakeDuplicateFinder(scans: [.init(groups: groups, coverage: .complete)])
        let (model, _) = makeModel(finder)
        await model.load()

        XCTAssertEqual(model.groups.filter(\.isRanked).count, 48)
        XCTAssertEqual(Array(finder.rankedGroups.joined()), groups.prefix(48).map(\.id))
        XCTAssertNil(model.knownDuplicateCount)
        XCTAssertNil(model.copyCountText)
        XCTAssertEqual(model.mergeAllConfirmTitle, L10n.string("duplicates.merge"))
        await model.load(checkAllGroups: true)
        XCTAssertEqual(Array(finder.rankedGroups.joined()), groups.map(\.id), "every page exactly once")
        XCTAssertEqual(model.knownDuplicateCount, groups.count)
    }

    func testCheckedMetadataSplitsPublishOnlyTheRemainingCount() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        finder.fingerprints = [a1: described, a2: described, a3: other, b1: described, b2: other]
        let (model, _) = makeModel(finder)
        await model.load()

        XCTAssertEqual(model.groups.map(\.members), [[a1, a2]])
        XCTAssertEqual(model.knownDuplicateCount, 3)
        XCTAssertEqual(model.copyCountText, L10n.string("duplicates.copy_count \(3)"))
    }

    func testAMergePublishesOnlyTheRemainingCheckedCount() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        finder.outcomes["A"] = .merged(kept: a1, trashed: [a2], keptDuplicates: [a3: .neededByLocalSource])
        let (model, _) = makeModel(finder)
        await model.load()
        let plan = model.mergePlan(libraryRevision: 0, item: libraryItem())
        XCTAssertEqual(model.copyCount, 5)
        XCTAssertEqual(plan.title, L10n.string("duplicates.merge_all_title \(5)"))
        XCTAssertEqual(model.mergeAllConfirmTitle, L10n.string("duplicates.merge"))
        XCTAssertEqual(plan.message, L10n.string("duplicates.merge_all_message \(3)"))
        await model.mergeAll(plan, item: libraryItem())

        XCTAssertEqual(model.groups.map(\.members), [[a1, a3]])
        XCTAssertEqual(model.knownDuplicateCount, 1)
        XCTAssertEqual(model.copyCountText, L10n.string("duplicates.copy_count \(1)"))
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

    /// A merge gives up details of the other copies only for the marked copy, after its confirmation.
    func testOnlyTheMarkedCopyAfterConfirmationGivesUpDetails() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        let leaving: Set<Data> = [Data([1])]
        finder.facts = [
            "A": [a1: facts(givenUp: leaving), a2: facts(), a3: facts()],
            "B": [b1: facts(givenUp: leaving), b2: facts()],
        ]
        let orientation = StoredDetail(section: "Camera", field: "Orientation", value: Data("[6]".utf8))
        finder.storedDetails = [a1: [], a2: [], a3: [], b1: [], b2: [orientation]]
        let (model, _) = makeModel(finder)
        await model.load()
        let marked = try XCTUnwrap(ExactDuplicatesModel.keepToConfirm(of: model.groups[0]))
        XCTAssertEqual(marked.keep, a1)
        await model.merge(groupID: "A")
        XCTAssertNil(finder.requests["A"], "a loss needs its own confirmation")
        await model.merge(confirming: marked)
        let group = try XCTUnwrap(model.group(withID: "B"))
        let card = try XCTUnwrap(model.checkedCards(revision: 1, item: libraryItem()).first)
        XCTAssertEqual(card.rotated, [b2])
        XCTAssertTrue(card.needsReview)
        XCTAssertFalse(card.canMerge)
        let item = libraryItem()
        let opened = model.viewerItems(opening: b2, groupID: group.id) { $0.compactMap(item) }
        XCTAssertEqual(opened?.group?.filmstripLabel, L10n.string("duplicates.viewer_filmstrip_label"))
        XCTAssertEqual(opened?.group?.offersMerge, false)
        XCTAssertFalse(model.canMerge(containing: b2))
        XCTAssertTrue(model.mergePlan(libraryRevision: 1, item: libraryItem()).isEmpty)
        await model.merge(groupID: "B")
        XCTAssertNil(finder.requests["B"])
        let current = try XCTUnwrap(ExactDuplicatesModel.keepToConfirm(of: group))
        let stale = KeepSuggestion(groupID: current.groupID, members: current.members, keep: current.keep)
        await model.merge(confirming: stale)
        XCTAssertNil(finder.requests["B"])
        await model.merge(confirming: current)

        XCTAssertEqual(finder.merges, [.init(group: "A", kept: a1), .init(group: "B", kept: b1)])
        let bare = ExactDuplicateFingerprint()
        XCTAssertEqual(finder.requests["B"]?.details, .chosen(shown: [b1: bare, b2: bare], givenUp: leaving))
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
        XCTAssertEqual(
            model.mergeResult,
            ExactDuplicateMergeResult(title: L10n.string("duplicates.merged_count \(3)"), message: ""))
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

    /// A loaded model with `count` groups. The screen ranks every page before confirmation.
    private func loadedModel(groups count: Int) async -> (ExactDuplicatesModel, FakeDuplicateFinder, TrashLog) {
        let finder = FakeDuplicateFinder(scans: [.init(groups: manyGroups(count), coverage: .complete)])
        let (model, log) = makeModel(finder)
        await model.load(checkAllGroups: true)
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
        model.checkSummary(25, of: 75, retry: false)
        XCTAssertEqual(model.counts, .init(merged: 25, waiting: 25, failed: 25))
    }

    func testPartialMergeFailureReportsCountsWithoutRepeatingAnUncertainWrite() async {
        let (model, finder, _) = await loadedModel(groups: 60)
        finder.mergeErrors[model.groups[3].id] = URLError(.timedOut)
        await model.mergeAll()
        model.checkSummary(59, of: 60, retry: false)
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
            model.checkSummary(1, of: 2, retry: false)
        }
    }

    func testSuccessfulMergeAllHasNoPartialFailureWarning() async {
        let (model, _, _) = await loadedModel(groups: 3)
        await model.mergeAll()
        XCTAssertNil(model.notice)
    }

    private func mergeAcrossNetworkLoss(
        _ model: ExactDuplicatesModel, _ finder: FakeDuplicateFinder, failed id: String
    ) async {
        finder.failedBeforeWriting.insert(id)
        let state = model.runtimeState
        finder.beforeMerge = { state.update { $0.network = LibraryNetworkState(isReachable: false) } }
        await model.mergeAll()
        finder.beforeMerge = nil
        XCTAssertFalse(model.canRetryFailedMerges)
        state.update { $0.network = LibraryNetworkState() }
    }

    func testPartialMergeFailureRetryUsesOnlyTheRetryableFailedGroups() async {
        let (model, finder, _) = await loadedModel(groups: 4)
        let originalIDs = model.groups.map(\.id)
        let temporary = model.groups[0].id
        let permanent = model.groups[1].id
        finder.mergeErrors[temporary] = URLError(.timedOut)
        finder.mergeErrors[permanent] = UploadError.permissionDenied("fixture")
        await mergeAcrossNetworkLoss(model, finder, failed: temporary)
        model.checkSummary(2, of: 4, retry: true)
        finder.mergeErrors[temporary] = nil

        await model.retryFailedMerges()

        XCTAssertEqual(finder.batches, [originalIDs, [temporary]])
        XCTAssertEqual(model.groups.map(\.id), [permanent])
        model.checkSummary(3, of: 4, retry: false)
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
            let id = model.groups[0].id
            finder.failedBeforeWriting.insert(id)
            finder.mergeErrors[id] = error
            await model.mergeAll()
            model.checkSummary(1, of: 2, retry: false)
            XCTAssertEqual(finder.batches.last, [id])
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
            XCTAssertGreaterThan(model.counts.failed, 0)
            XCTAssertFalse(model.canRetryFailedMerges)
        }
    }

    func testPartialMergeFailureRetryCanFinishWithoutAWarning() async {
        let (model, finder, _) = await loadedModel(groups: 3)
        let failed = model.groups[0].id
        finder.mergeErrors[failed] = URLError(.timedOut)
        await mergeAcrossNetworkLoss(model, finder, failed: failed)
        finder.mergeErrors[failed] = nil
        await model.retryFailedMerges()
        XCTAssertEqual(finder.batches.last, [failed])
        XCTAssertEqual(model.groups.count, 0)
        XCTAssertNil(model.notice)
        XCTAssertEqual(model.mergeResult?.title, L10n.string("duplicates.merged_count \(3)"))
    }

    func testPartialMergeFailureDismissalHidesTheRetryOffer() async {
        let (model, finder, _) = await loadedModel(groups: 2)
        finder.mergeErrors[model.groups[0].id] = URLError(.timedOut)
        await mergeAcrossNetworkLoss(model, finder, failed: model.groups[0].id)
        XCTAssertTrue(model.canRetryFailedMerges)
        model.dismissMergeResult()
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

        XCTAssertGreaterThan(model.counts.failed, 0)
    }

    func testPartialMergeFailureStopsOnPermanentBatchWithoutOfferingRetry() async {
        let (model, finder, _) = await loadedModel(groups: 60)
        for group in model.groups.prefix(25) {
            finder.mergeErrors[group.id] = UploadError.retryableBackend(code: 503, message: "Unavailable")
            finder.failedBeforeWriting.insert(group.id)
        }
        await model.mergeAll()
        XCTAssertEqual(finder.batches.count, 1)
        XCTAssertEqual(model.counts, .init(merged: 0, waiting: 60, failed: 0))
        XCTAssertFalse(model.canRetryFailedMerges)
        for error: any Error in [CancellationError(), UploadError.permissionDenied("fixture")] {
            let (model, finder, _) = await loadedModel(groups: 60)
            for group in model.groups.prefix(25) { finder.mergeErrors[group.id] = error }
            await model.mergeAll()
            model.checkSummary(0, of: 60, retry: false)
            XCTAssertFalse(model.canRetryFailedMerges)
            XCTAssertEqual(finder.batches.count, 1)
        }
    }

    func testPartialMergeFailureRetryKeepsPermanentFailuresWhenACopyOrKeeperStays() async {
        for unreadableKeeper in [false, true] {
            let (model, finder, _) = await loadedModel(groups: 2)
            let temporary = model.groups[0]
            let permanent = model.groups[1].id
            finder.mergeErrors[temporary.id] = URLError(.timedOut)
            finder.mergeErrors[permanent] = UploadError.permissionDenied("fixture")
            await mergeAcrossNetworkLoss(model, finder, failed: temporary.id)
            finder.mergeErrors[temporary.id] = nil
            finder.outcomes[temporary.id] =
                unreadableKeeper
                ? .skipped(.keptUnreadable)
                : .merged(
                    kept: temporary.kept, trashed: [],
                    keptDuplicates: [temporary.members.last!: .copyFailed])

            await model.retryFailedMerges()

            model.checkSummary(0, of: 2, retry: false)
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
        await model.mergeAll()
        XCTAssertTrue(finder.batches.isEmpty)
        let pair = ExactDuplicateGroup(contentHash: "A", hashKeyEpoch: "e", members: [a1, a2])
        finder.fingerprints = [:]
        finder.replaceScans([.init(groups: [pair], coverage: .complete)])
        await model.load(checkAllGroups: true)
        finder.nextMergeErrors["A"] = URLError(.timedOut)
        await mergeAcrossNetworkLoss(model, finder, failed: "A")
        XCTAssertFalse(model.mergeAllReachedItsEnd)
        XCTAssertEqual(model.mergeResult?.title, L10n.string("duplicates.none_merged"))
        XCTAssertTrue(model.canRetryFailedMerges)
        finder.replaceScans([.init(groups: [groupA], coverage: .complete)])
        await model.load(checkAllGroups: true)
        XCTAssertFalse(model.canRetryFailedMerges)
        await model.retryFailedMerges()
        XCTAssertEqual(finder.batches, [["A"]], "a retry cannot admit a new copy")
        XCTAssertEqual(model.groups.first?.members, groupA.members)
    }

    func testPartialMergeFailureUsesOnlyTheStoppingBatchForUnattemptedRetryAdmission() async {
        let (model, finder, _) = await loadedModel(groups: 75)
        let ids = model.groups.map(\.id)
        finder.mergeErrors[ids[0]] = URLError(.timedOut)
        for id in ids[25..<50] { finder.mergeErrors[id] = UploadError.permissionDenied("fixture") }
        await mergeAcrossNetworkLoss(model, finder, failed: ids[0])
        model.checkSummary(24, of: 75, retry: true)
        finder.mergeErrors[ids[0]] = nil

        await model.retryFailedMerges()

        XCTAssertEqual(finder.batches.last, [ids[0]], "a permanent stopping batch does not admit unattempted groups")
        XCTAssertEqual(model.groups.count, 50)
        model.checkSummary(25, of: 75, retry: false)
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
        XCTAssertEqual(model.mergeProgressLine?.detail, L10n.string("duplicates.stopping"))
        finder.mergeGate.open()
        await merge.value
        model.checkSummary(24, of: 60, retry: false)
        XCTAssertFalse(model.canRetryFailedMerges)
    }

    /// A connection that stays away longer than a request waits for it stops Merge All, as Stop does.
    func testALostConnectionStopsMergeAllAndLeavesTheOtherGroupsAsTheyAre() async {
        let (model, finder, log) = await loadedModel(groups: 60)
        finder.mergeErrors[model.groups[27].id] = URLError(.notConnectedToInternet)
        await mergeAcrossNetworkLoss(model, finder, failed: model.groups[27].id)
        XCTAssertEqual(finder.merges.count, 28, "no group is tried after the failed one")
        XCTAssertEqual(model.groups.count, 33)
        XCTAssertEqual(log.calls.flatMap { $0 }.count, 27)
        model.checkSummary(27, of: 60, retry: true)
        XCTAssertEqual(model.checkedCards().first?.reason, L10n.string("backup.issue_network"))
        XCTAssertTrue(model.canRetryFailedMerges)
        finder.mergeErrors.removeAll()
        await model.retryFailedMerges()
        XCTAssertEqual(finder.batches.last, [finder.merges[27].group], "only the failed group can retry")
        XCTAssertEqual(model.counts, .init(merged: 28, waiting: 32, failed: 0))
    }

    // MARK: - A continued processing task

    private func continuedMerge(
        of model: ExactDuplicatesModel, reported: ContinuedMergeReports
    ) -> ExactDuplicatesContinuedMerge {
        let completion = BackgroundWindowCompletion(
            kind: .duplicatesMerge, ledger: BackgroundWindowLedger(fileURL: nil, isPurgePending: { false })
        ) { reported.results.append($0) }
        return ExactDuplicatesContinuedMerge(
            model: model, completion: completion, settlementWait: {}, report: { reported.cards.append($0) })
    }

    private func mergeAllWithATask() async throws -> (
        model: ExactDuplicatesModel, finder: FakeDuplicateFinder, session: ExactDuplicatesContinuedMerge,
        run: Task<Void, Never>, merge: Task<Void, Never>, reported: ContinuedMergeReports
    ) {
        let (model, finder, _) = await loadedModel(groups: 60)
        let reported = ContinuedMergeReports()
        var session: ExactDuplicatesContinuedMerge?
        var run: Task<Void, Never>?
        model.mergeAllStarted = { [unowned model] in
            let current = self.continuedMerge(of: model, reported: reported)
            session = current
            run = Task { await current.run() }
        }
        finder.mergeGate.close()
        let merge = Task { await model.mergeAll() }
        await finder.mergeGate.waitForArrival()
        model.mergeAllStarted = nil
        return (model, finder, try XCTUnwrap(session), try XCTUnwrap(run), merge, reported)
    }

    func testATaskCarriesMergeAllThroughTheBackgroundToItsEnd() async throws {
        let started = try await mergeAllWithATask()
        let nextBatch = BuildGate()
        nextBatch.close()
        started.finder.beforeMerge = { await nextBatch.pass() }
        var cards = Observations { started.reported.cards.last }.compactMap { $0 }.makeAsyncIterator()
        let first = await cards.next()
        XCTAssertEqual(first?.progress.completedUnitCount, 0)
        started.model.pauseMerging()
        started.finder.mergeGate.open()
        let progress = await cards.next()
        XCTAssertEqual(progress?.progress, BackupExecutionProgress(completedUnitCount: 41, totalUnitCount: 100))
        XCTAssertEqual(progress?.subtitle, started.model.mergeProgressLine?.detail)
        XCTAssertTrue(started.reported.results.isEmpty)
        if started.model.isMergePaused { started.model.stopMergeAll() }
        nextBatch.open()
        await started.run.value
        await started.merge.value

        XCTAssertEqual(started.finder.batches.count, 3)
        XCTAssertEqual(started.reported.results, [true])
        XCTAssertEqual(started.reported.cards.last?.title, L10n.string("duplicates.merged_count \(60)"))
        XCTAssertEqual(started.reported.cards.last?.progress.completedUnitCount, 100)
        XCTAssertFalse(started.model.continuesInBackground)
    }

    func testTheTaskOfAKeepConfirmationEndsWithItsResultEvenForOneGroup() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        finder.fingerprints = [b1: ExactDuplicateFingerprint(), b2: described]
        let model = makeSuggestionModel(finder)
        await model.load(checkAllGroups: true)
        finder.replaceScans([.init(groups: [groupB], coverage: .complete)])
        finder.mergeErrors["B"] = URLError(.timedOut)
        finder.activeAfterFailedMerge = [b1]
        let reported = ContinuedMergeReports()
        var runs: [Task<Void, Never>] = []
        model.mergeAllStarted = { [unowned model] in
            let session = self.continuedMerge(of: model, reported: reported)
            runs.append(Task { await session.run() })
        }
        await model.mergeAll()
        await runs.first?.value
        XCTAssertEqual(reported.results, [false])
        XCTAssertEqual(reported.cards.last?.title, ExactDuplicateMergeNotice.summary(merged: 1, total: 2))
        XCTAssertEqual(reported.cards.last?.subtitle, model.mergeResult?.message)
        await model.mergeAll()
        await runs.last?.value
        XCTAssertEqual(runs.count, 2, "one group in Merge All gets its own task")
        XCTAssertEqual(reported.results.last, false)
        XCTAssertLessThan(try XCTUnwrap(reported.cards.last?.progress.completedUnitCount), 100)
        XCTAssertEqual(model.mergeResult?.title, L10n.string("duplicates.none_merged"))
    }

    func testTheEndOfTheTaskStopsOnlyItsOwnMergeAll() async throws {
        let started = try await mergeAllWithATask()
        started.session.expire()
        await started.run.value
        XCTAssertEqual(started.reported.results, [false], "the system hears the end before the group finished")
        started.finder.mergeGate.open()
        await started.merge.value
        started.model.checkSummary(25, of: 60, retry: false)
        let late = ContinuedMergeReports()
        let session = continuedMerge(of: started.model, reported: late)
        started.finder.mergeGate.close()
        let next = Task { await started.model.mergeAll() }
        await started.finder.mergeGate.waitForArrival()
        await session.run()
        session.expire()
        XCTAssertEqual(late.results, [false])
        XCTAssertFalse(started.model.isStoppingMergeAll)
        started.finder.mergeGate.open()
        await next.value
        XCTAssertEqual(started.finder.merges.count, 60)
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
            XCTAssertEqual(finder.batches.last, [failed], "only the failed group merges again, \(error)")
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
        XCTAssertGreaterThan(model.counts.failed, 0)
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
        model.checkSummary(59, of: 60, retry: false)
    }

    func testACancelledGroupDuringThePauseMergesNoSecondTime() async {
        let (_, finder) = await mergeAllAcrossAPause { model, finder in
            finder.nextMergeErrors[model.groups[3].id] = CancellationError()
        }
        XCTAssertEqual(finder.batches.count, 3, "a cancellation is no failure to try again")
    }

    func testOneFailedGroupDoesNotStopMergeAll() async {
        let (model, finder, _) = await loadedModel(groups: 60)
        let ids = model.groups.map(\.id)
        finder.nextMergeErrors[ids[3]] = URLError(.timedOut)
        finder.nextMergeErrors[ids[7]] = URLError(.timedOut)
        finder.nextMergeErrors[ids[32]] = UploadError.retryableBackend(code: 503, message: "fixture")
        finder.failedBeforeWriting = [ids[3], ids[32]]
        let retry = BuildGate()
        retry.close()
        finder.beforeMerge = { [weak finder] in
            if finder?.batches.count == 4 { await retry.pass() }
        }
        let merge = Task { await model.mergeAll() }
        await retry.waitForArrival()
        XCTAssertEqual(model.mergeAllProgress?.completed, 58)
        XCTAssertEqual(model.mergeAllFraction, 58.0 / 60)
        retry.open()
        await merge.value
        XCTAssertEqual(
            finder.batches,
            [
                Array(ids[..<25]), Array(ids[25..<50]), Array(ids[50...]), [ids[3], ids[32]],
            ])
        XCTAssertEqual(model.groups.map(\.id), [ids[7]], "an uncertain write is never repeated")
        model.checkSummary(59, of: 60, retry: false)
    }

    func testAStopDuringThePauseMergesNoInterruptedGroupAgain() async {
        let (model, finder) = await mergeAllAcrossAPause(
            failures: { model, finder in finder.nextMergeErrors[model.groups[3].id] = URLError(.timedOut) },
            beforeResume: { model, _ in model.stopMergeAll() })
        XCTAssertEqual(finder.batches.count, 1)
        model.checkSummary(24, of: 60, retry: false)
    }

    func testAFailureInALaterBatchAfterThePauseMergesNoSecondTime() async {
        let (model, finder) = await mergeAllAcrossAPause { model, finder in
            finder.nextMergeErrors[model.groups[30].id] = URLError(.timedOut)
        }
        XCTAssertEqual(finder.batches.count, 3, "only the batch that ran during the pause tries again")
        model.checkSummary(59, of: 60, retry: false)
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

    func testCurrentAccountReceivesEveryCompletedMergeBatch() async throws {
        let ready = manyGroups(60)
        for replace in [false, true] {
            let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA] + ready, coverage: .complete)])
            finder.rawCategoryMembers = [a2]
            let lifetime = ExactDuplicatesAccountLifetime()
            var published = 0
            var refreshed = 0
            let favorites = BuildGate()
            if !replace { favorites.close() }
            weak var owner: ExactDuplicatesModel?
            let model = try XCTUnwrap(
                lifetime.replace(
                    with: finder,
                    didTrash: { _, token in
                        XCTAssertTrue(lifetime.isCurrent(token))
                        published += 1
                        XCTAssertEqual(owner?.canStopMergeAll, published < 3)
                    },
                    refreshFavorites: { _ in
                        refreshed += 1
                        await favorites.pass()
                    }))
            owner = model
            await model.load(checkAllGroups: true)
            let earlier = model.mergePlan(libraryRevision: 0, item: libraryItem())
            finder.heldGroups = ["A"]
            finder.holdGate.close()
            let check = Task { await model.load() }
            await finder.holdGate.waitForArrival()
            let item = libraryItem()
            let plan = model.mergePlan(libraryRevision: 1, item: item)
            XCTAssertTrue(model.hasMergeCandidates(libraryRevision: 1, item: item))
            XCTAssertEqual(plan.title, L10n.string("duplicates.merge_all_title \(2 * ready.count)"))
            XCTAssertEqual(plan.message, L10n.string("duplicates.merge_all_message \(ready.count)"))
            finder.beforeMerge = {
                if replace { _ = lifetime.replace(with: FakeDuplicateFinder(scans: [])) }
            }
            finder.mergeGate.close()
            let changed = libraryItem(live: [ready[0].members[0]])
            let merge = Task { await model.mergeAll(replace ? earlier : plan, item: changed) }
            await finder.mergeGate.waitForArrival()
            leaveScreen(model, load: check)
            finder.holdGate.open()
            await check.value
            finder.replaceScans([.init(groups: [groupA], coverage: .complete)])
            finder.mergeGate.open()
            if !replace { await favorites.waitForArrival() }
            let reopen = Task.immediate { await model.load(checkAllGroups: true) }
            favorites.open()
            await merge.value
            await reopen.value
            XCTAssertEqual(finder.scanCalls, replace ? 2 : 3)
            XCTAssertEqual(model.hasMergeCandidates(libraryRevision: 2, item: changed), !replace)

            let dispatched = replace ? ExactDuplicatesModel.mergeBatchSize - 1 : ready.count
            XCTAssertEqual(finder.merges.map(\.group), ready.prefix(dispatched).dropFirst().map(\.id))
            XCTAssertEqual(published, replace ? 0 : 3)
            XCTAssertEqual(refreshed, replace ? 0 : 1)
            XCTAssertEqual(finder.rankedGroups.last, ["A"])
        }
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
        XCTAssertEqual(model.refusals["A"], .refused(.neededByLocalSource))
        XCTAssertEqual(model.checkedCards().first { $0.id == "A" }?.reason, model.notice?.message)
        XCTAssertEqual(model.mergeResult?.message, "")
        XCTAssertTrue(log.calls.isEmpty, "nothing moved to Recently Deleted")
        model.dismissMergeResult()
        XCTAssertNil(model.notice)
        XCTAssertEqual(model.refusals["A"], .refused(.neededByLocalSource), "the reason stays with its group")

        XCTAssertFalse(model.canMerge(containing: a1))
        XCTAssertEqual(
            model.mergePlan(libraryRevision: 0, item: libraryItem()).title,
            L10n.string("duplicates.merge_all_title \(2)"))
        await model.mergeAll()
        XCTAssertEqual(finder.merges.map(\.group), ["A", "B"])
        XCTAssertEqual(model.refusals["B"], .refused(.relatedFileWithoutTwin))
    }

    /// Proton takes no file for a kept copy in an album. Merge All does not try such a group again, and the review
    /// list preselects a copy that has the file.
    func testAGroupThatAnAlbumKeepsFromMergingLeavesMergeAllAndThePreselectionAvoidsIt() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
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
        XCTAssertEqual(
            exact.mergePlan(libraryRevision: 0, item: { _ in nil }).title,
            L10n.string("duplicates.merge_all_title \(2)"))
        XCTAssertEqual(
            exact.mergePlan(libraryRevision: 0, item: { _ in nil }).message,
            L10n.string("duplicates.merge_all_message \(1)"))
        await exact.mergeAll()
        XCTAssertEqual(finder.merges.map(\.group), [refused.id, open.id])
        XCTAssertFalse(exact.hasMergeCandidates(libraryRevision: 0, item: libraryItem()))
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

    func testAMergeRemovesOnlyTheTrashedMembers() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        finder.outcomes["A"] = .merged(kept: a1, trashed: [a2], keptDuplicates: [a3: .pendingEditReplacement])
        let (model, log) = makeModel(finder)
        await model.load()
        await model.mergeAll()
        XCTAssertFalse(model.mergeAllReachedItsEnd)
        XCTAssertEqual(model.mergeResult?.title, L10n.string("duplicates.merged_count \(1)"))
        XCTAssertEqual(log.calls, [[a2]])
        await model.reranking?.value
        XCTAssertEqual(model.groups.first?.members, [a1, a3])
        XCTAssertEqual(model.groups.first?.scanGroup.members, [a1, a3])
        XCTAssertEqual(model.groups.first?.kept, a1)
        XCTAssertEqual(model.checkedCards().first?.reason, L10n.string("duplicates.kept_reason_pending_edit"))
        XCTAssertEqual(model.knownDuplicateCount, 1)
        finder.outcomes["A"] = nil
        finder.replaceScans([.init(groups: [model.groups[0].scanGroup], coverage: .complete)])
        finder.keepSuggestionItems = [a1, a3].compactMap(libraryItem())
        finder.rankError = URLError(.timedOut)
        await model.load()
        XCTAssertFalse(model.canMerge(containing: a1))
        finder.rankError = nil
        finder.eligibleKeepRetries = ["A"]
        await model.load()
        await model.merge(groupID: "A")
        XCTAssertEqual(finder.merges.last, .init(group: "A", kept: a1))
        XCTAssertEqual(log.calls, [[a2], [a3]])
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
        XCTAssertEqual(model.refusals["A"], .refused(.neededByLocalSource))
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
        XCTAssertEqual(model.refusals["A"], .refused(.pendingEditReplacement))
    }

    func testALargeGroupConfirmsOnceWithTheFullCount() async {
        let members = (0...(ExactDuplicateFinder.maximumTrashRequestSize + 1)).map {
            PhotoUID(volumeID: "v", nodeID: "copy-\($0)")
        }
        let group = ExactDuplicateGroup(contentHash: "many", hashKeyEpoch: "e", members: members)
        let finder = FakeDuplicateFinder(scans: [.init(groups: [group], coverage: .complete)])
        let (model, _) = makeModel(finder)
        await model.load(checkAllGroups: true)
        let plan = model.mergePlan(libraryRevision: 0, item: libraryItem())
        XCTAssertEqual(plan.title, L10n.string("duplicates.merge_all_title \(members.count)"))
        XCTAssertEqual(plan.message, L10n.string("duplicates.merge_all_message \(members.count - 1)"))
        await model.mergeAll(plan, item: libraryItem())
        XCTAssertEqual(finder.merges.count, 1)
        XCTAssertEqual(finder.requests[group.id]?.group.members, members)
        XCTAssertEqual(model.counts, .init(merged: 1))
        XCTAssertEqual(model.mergeResult?.title, L10n.string("duplicates.merged_count \(members.count - 1)"))
    }

    func testAFailedMergeKeepsTheGroupAndSaysSo() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        finder.mergeErrors["A"] = URLError(.timedOut)
        let (model, log) = makeModel(finder)
        await model.load()
        await model.mergeAll()
        XCTAssertEqual(model.groups.map(\.id), ["A"])
        model.checkSummary(1, of: 2, retry: false)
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
    }

    func testASplitRanksEachPartAndAGroupWithoutTwoEqualCopiesLeaves() async throws {
        let a4 = PhotoUID(volumeID: "v", nodeID: "a4")
        let four = ExactDuplicateGroup(contentHash: "A", hashKeyEpoch: "e", members: [a1, a2, a3, a4])
        let finder = FakeDuplicateFinder(scans: [.init(groups: [four, groupB], coverage: .complete)])
        finder.unreadableGroups = ["A", "B"]
        let (model, _) = makeModel(finder)
        await model.load()
        finder.unreadableGroups = []
        finder.fingerprints = [a1: described, a2: described, a3: other, a4: other, b1: described, b2: other]
        finder.ranked = ["A": [a1, a2, a4, a3]]

        await model.load()

        XCTAssertEqual(model.groups.map(\.scanGroup.contentHash), ["A", "A"], "group B left: its copies differ")
        XCTAssertEqual(model.groups.first?.id, "A")
        XCTAssertEqual(model.groups.map(\.kept), [a1, a4])
        XCTAssertEqual(model.groups.last?.members, [a4, a3])
        let part = try XCTUnwrap(model.group(containing: a3))
        await model.merge(groupID: "A")
        XCTAssertTrue(finder.merges.isEmpty, "the group requires a single decision")
        let split = FakeDuplicateFinder(scans: [.init(groups: [four], coverage: .complete)])
        split.fingerprints = finder.fingerprints
        let (pair, _) = makeModel(split)
        await pair.load()
        pair.didTrashElsewhere([a1, a2])
        await pair.reranking?.value
        let id = try XCTUnwrap(pair.group(containing: a3)?.id)
        XCTAssertNotEqual(id, "A")
        split.replaceScans([.init(groups: [four.keeping([a3, a4])], coverage: .complete)])
        split.outcomes[id] = .merged(kept: a3, trashed: [], keptDuplicates: [a4: .pendingEditReplacement])
        await pair.merge(groupID: id)
        XCTAssertEqual(pair.refusals["A"], .refused(.pendingEditReplacement))
        split.eligibleKeepRetries = [id]
        split.rankError = URLError(.timedOut)
        await pair.load()
        XCTAssertFalse(pair.canMerge(containing: a3))
        split.rankError = nil
        await pair.load()
        XCTAssertTrue(pair.canMerge(containing: a3))
        XCTAssertNil(pair.refusals["A"])

        let ranks = finder.rankCalls
        finder.ranked = [:]
        let remaining = ExactDuplicateGroup(contentHash: "A", hashKeyEpoch: "e", members: [a1, a3, a4])
        finder.replaceScans([.init(groups: [remaining], coverage: .complete)])
        await model.load()
        XCTAssertEqual(model.groups.count, 1)
        let kept = try XCTUnwrap(model.groups.first)
        XCTAssertEqual(Set(kept.members), Set(part.members), "the other two copies are still equal")
        XCTAssertEqual(kept.kept, a3)
        XCTAssertTrue(kept.isRanked)
        XCTAssertGreaterThan(finder.rankCalls, ranks, "the changed group needs fresh facts")
    }

    func testMergeAllNeverMergesAGroupWhoseMetadataCouldNotBeRead() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        finder.unreadableGroups = ["A"]
        let (model, _) = makeModel(finder)
        await model.load()

        await model.mergeAll()

        XCTAssertEqual(finder.merges.map(\.group), ["B"])
        XCTAssertEqual(model.groups.map(\.id), ["A"], "the group stays for a later try")
        XCTAssertNil(model.notice, "the unreadable group was never confirmed")

        finder.replaceScans([.init(groups: [groupA], coverage: .complete)])
        finder.unreadableGroups = []
        finder.facts["A"] = [a1: facts(shared: true), a2: facts(), a3: facts()]
        await model.load(checkAllGroups: true)
        finder.unreadableGroups = ["A"]
        let calls = finder.rankCalls
        await model.load()
        XCTAssertEqual(finder.rankCalls, calls + 1, "an empty answer does not start another read")
        XCTAssertTrue(model.mergePlan(libraryRevision: 1, item: libraryItem()).isEmpty)
        XCTAssertTrue(model.canMerge(containing: a1))
        await model.merge(groupID: "A")
        XCTAssertEqual(finder.merges.map(\.group), ["B", "A"], "a single merge checks the copies again")
    }

    func testMergingOneGroupThatSplitsWhileItsMetadataArriveMergesNothing() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        finder.unreadableGroups = ["A"]
        let (model, _) = makeModel(finder)
        await model.load()
        finder.unreadableGroups = []
        finder.fingerprints = [a1: ExactDuplicateFingerprint(), a2: described, a3: described]

        await model.merge(groupID: "A")
        await model.load()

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
        XCTAssertEqual(model.groups.first?.kept, a2)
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

        XCTAssertFalse(model.canMerge(containing: a3))
        await model.merge(containing: a3)
        XCTAssertTrue(finder.merges.isEmpty, "no action on an equal subset")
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

    // MARK: - Copies with the same bytes and other details

    private let differences: [ExactDuplicateDetail] = [.date, .place, .camera, .dimensions]

    func testCopiesWithDifferentDetailsCountAsDuplicates() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupB], coverage: .complete)])
        finder.fingerprints = [b1: described, b2: other]
        let (model, _) = makeModel(finder)
        await model.load()

        XCTAssertEqual(model.groups, [], "no merge takes copies whose details differ")
        XCTAssertEqual(model.knownDuplicateCount, 1)
        XCTAssertEqual(model.copyCountText, L10n.string("duplicates.copy_count \(1)"))
        XCTAssertEqual(model.content, .groups)
        XCTAssertTrue(model.isListed(.differing))
        XCTAssertEqual(
            model.differingGroups,
            [ExactDuplicateReviewGroup(id: "B", members: [b1, b2], differences: differences)])
        XCTAssertEqual(model.reviewGroup(.differing, id: "B"), model.reviewGroups(.differing).first)
        XCTAssertNil(model.reviewGroup(.differing, id: "A"))
        let group = try XCTUnwrap(model.reviewGroups(.differing).first)
        XCTAssertEqual(
            group.members.map { model.accessibilityLabel(of: $0, in: group, of: .differing) },
            [L10n.string("duplicates.member_label \(1) \(2)"), L10n.string("duplicates.member_label \(2) \(2)")])
        let marked = model.accessibilityLabel(of: b1, in: group, of: .differing, suggested: true)
        XCTAssertTrue(marked.contains(L10n.string("duplicates.member_kept")))

        finder.fingerprints.merge([a1: described, a2: described, a3: other]) { _, new in new }
        finder.replaceScans([.init(groups: [groupA, groupB], coverage: .complete)])
        await model.load()
        XCTAssertEqual(model.differingGroups.map(\.id), ["A", "B"])
        XCTAssertEqual(model.knownDuplicateCount, 3)
        let cards = model.checkedCards(revision: 0, item: libraryItem())
        XCTAssertEqual(cards.map(\.members), [[a1, a2, a3], [b1, b2]])
        XCTAssertEqual(
            cards.first?.suggestion.map(model.keepConfirmationMessage), L10n.string("duplicates.keep_chosen_message"))
        XCTAssertFalse(model.canMerge(containing: a1))
        XCTAssertFalse(model.canMerge(containing: a3))
        XCTAssertFalse(model.canMerge(containing: b1))
        XCTAssertFalse(model.canMerge(containing: b2))

        let plan = model.mergePlan(libraryRevision: 0, item: libraryItem())
        await model.mergeAll(plan, item: libraryItem())

        XCTAssertTrue(finder.merges.isEmpty, "no hidden subset moves")
        let remaining = model.checkedCards(revision: 1, item: libraryItem())
        XCTAssertEqual(remaining.map(\.members), [[a1, a2, a3], [b1, b2]])
        XCTAssertTrue(remaining.allSatisfy(\.needsReview))
    }

    func testACopyWithOtherDetailsIsListedWithEveryCopyOfItsBytes() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        finder.fingerprints = [a1: described, a2: described, a3: other]
        let rotation = StoredDetail(section: "Camera", field: "Orientation", value: Data("[6]".utf8))
        finder.rawCategoryMembers = Set(groupA.members)
        finder.storedDetails = [a1: [rotation], a2: [rotation], a3: []]
        finder.facts = ["A": [a1: facts(givenUp: [Data([6])]), a2: facts(), a3: facts()]]
        let (model, _) = makeModel(finder)
        await model.load()

        XCTAssertEqual(model.groups.map(\.members), [[a1, a2]], "the equal copies stay one duplicate group")
        XCTAssertEqual(
            model.differingGroups,
            [ExactDuplicateReviewGroup(id: "A", members: [a1, a2, a3], differences: differences)])

        XCTAssertTrue(model.mergePlan(libraryRevision: 0, item: libraryItem()).isEmpty)
        finder.facts = [:]
        model.didTrashElsewhere([a3])
        XCTAssertNil(model.checkedCards().first?.marked)
        XCTAssertFalse(model.canMerge(containing: a1), "the old losses are out of date")
        await model.reranking?.value
        XCTAssertEqual(model.groups.first?.rotated, [])
        XCTAssertTrue(model.canMerge(containing: a1))
        XCTAssertFalse(model.mergePlan(libraryRevision: 1, item: libraryItem()).isEmpty)

        await model.merge(groupID: "A")
        XCTAssertEqual(finder.merges.map(\.group), ["A"])

        let intact = FakeDuplicateFinder(scans: [.init(groups: [groupB], coverage: .complete)])
        intact.facts = ["B": [b1: facts(), b2: facts()]]
        intact.storedDetails = [b1: [rotation], b2: []]
        let (pair, _) = makeModel(intact)
        await pair.load()
        let card = try XCTUnwrap(pair.checkedCards(revision: 0, item: libraryItem()).first)
        XCTAssertTrue(card.needsReview)
        XCTAssertTrue(pair.mergePlan(libraryRevision: 0, item: libraryItem()).isEmpty)
        let suggestion = try XCTUnwrap(card.suggestion)
        XCTAssertFalse(suggestion.givesUpDetails)
        await pair.merge(confirming: suggestion)
        XCTAssertEqual(intact.requests["B"]?.details, .equal)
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

        let suggestions = model.keepSuggestions(in: .differing, item: libraryItem())
        _ = await model.confirm(suggestions, in: .differing, item: libraryItem())

        XCTAssertEqual(finder.merges, [.init(group: "A", kept: a1)])
        XCTAssertTrue(model.differingGroups.isEmpty)
    }

    func testTheViewerOfDifferingCopiesShowsEveryCopyOfItsBytesAndNoOtherGroup() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        finder.fingerprints = [a1: described, a2: described, a3: other]
        let (model, _) = makeModel(finder)
        await model.load()
        let item = { (uid: PhotoUID) in
            uid == self.a2 ? nil : PhotoItem(uid: uid, captureTime: Date(), mediaType: "image/heic")
        }

        let lookup = { (ids: Set<PhotoUID>) in ids.compactMap(item) }
        let opened = model.viewerItems(opening: a3, in: .differing, groupID: "A", lookup: lookup)

        XCTAssertEqual(opened?.items.map(\.uid), [a1, a3], "the copies that the library shows, a2 not yet")
        XCTAssertNil(opened?.group)
        XCTAssertEqual(opened?.index, 1)
        XCTAssertNil(
            model.viewerItems(opening: a2, in: .differing, groupID: "A", lookup: lookup), "the tapped copy is not ready"
        )
        XCTAssertNil(model.viewerItems(opening: a1, in: .differing, groupID: "B", lookup: lookup))
        XCTAssertEqual(
            model.viewerItems(opening: a1, groupID: "A", lookup: lookup)?.items.map(\.uid), [a1],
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
        XCTAssertEqual(finder.rankCalls, ranks, "the unchanged group keeps its ranking")
    }

    // MARK: - Possibly the same photo

    private let x1 = PhotoUID(volumeID: "v", nodeID: "x1")
    private let x2 = PhotoUID(volumeID: "v", nodeID: "x2")
    private let x3 = PhotoUID(volumeID: "v", nodeID: "x3")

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

    func testTheGroupOfTheFirstCopyFollowsWhenTheFirstCopyLeaves() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [], coverage: .complete)])
        finder.possible = threeFiles
        let (model, _) = makeModel(finder)
        await model.checkSimilar()

        model.didTrashElsewhere([x1])

        XCTAssertEqual(
            model.reviewGroups(.possible),
            [ExactDuplicateReviewGroup(id: "v/x2", members: [x2, x3], differences: [.fileType])])
    }

    func testACopyTrashedWhileTheCheckRunsIsNotListed() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [], coverage: .complete)])
        finder.possible = threeFiles
        finder.possibleGate.close()
        let (model, _) = makeModel(finder)
        let check = Task { await model.checkSimilar() }
        await assertEventually({ finder.possibleGate.hasWaiters }, "the check reads")

        model.didTrashElsewhere([x1])
        finder.possibleGate.open()
        await check.value
        // The next check of the same load can still find the photo in the stored timeline.
        finder.moments = PossibleDuplicateScan(groups: [
            PossibleDuplicateGroup(members: [x1, b1], differences: [.date])
        ])
        await model.checkSimilar()

        XCTAssertEqual(model.reviewGroups(.possible).map(\.members), [[x2, x3]])
        XCTAssertEqual(model.reviewGroups(.moments), [])
    }

    /// The comparison of pictures can wait for a cool device. The load ends without it, and a newer load replaces it.
    func testALoadNeverWaitsForThePicturesAndANewerLoadReplacesTheirCheck() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [], coverage: .complete)])
        let newer = threeFiles
        // The older check also finds a group that nothing but its replacement removes.
        let details = try XCTUnwrap(newer.fingerprints[x1])
        finder.possible = PossibleDuplicateScan(
            groups: newer.groups + [PossibleDuplicateGroup(members: [a1, a2], differences: [.fileType])],
            byteSizes: newer.byteSizes, fingerprints: newer.fingerprints.merging([a1: details, a2: details]) { $1 })
        let context = try XCTUnwrap(
            CGContext(
                data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 4, height: 8))
        let same = try XCTUnwrap(PictureSignature(try XCTUnwrap(context.makeImage())))
        let gate = BuildGate()
        gate.close()
        let model = ExactDuplicatesModel(finder: finder, checksDifferentFiles: true) { _ in
        } picture: { _ in
            await gate.pass()
            return same
        }

        await model.load(checkAllGroups: true)
        await assertEventually({ gate.hasWaiters }, "the pictures wait")
        XCTAssertEqual(model.reviewGroups(.possible), [])

        finder.possible = newer
        await model.load(checkAllGroups: true)
        gate.open()

        await assertEventually({ !model.reviewGroups(.possible).isEmpty }, "the newer check shows its groups")
        XCTAssertEqual(model.reviewGroups(.possible).map(\.members), [[x1, x2, x3]])
        let place = ExactDuplicateFingerprint.possiblePhoto(latitude: 48, longitude: 16)
        finder.moments = .init(
            groups: [.init(members: [x1, b1, b2], differences: [.date])],
            fingerprints: [x1: place, b1: place, b2: place])
        await model.checkSimilar()
        // Two pictures matching the same reference need not match each other.
        model.didTrashElsewhere([x1])
        XCTAssertEqual(model.reviewGroups(.moments).first?.members, [b1, b2])
        XCTAssertTrue(model.reviewGroups(.possible).isEmpty)
        await model.checkSimilar()
        XCTAssertTrue(model.reviewGroups(.possible).isEmpty)
    }

    func testThePossibleListHasFileTypesSizesAndViewerGroup() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [], coverage: .complete)])
        let (model, _) = makeModel(finder)
        await model.load()
        await model.checkSimilar()
        XCTAssertEqual(model.content, .failed(L10n.string("duplicates.check_failed")))
        finder.possible = threeFiles
        XCTAssertFalse(model.isListed(.possible), "no choice before the check")

        await model.checkSimilar()

        XCTAssertTrue(model.isListed(.possible))
        finder.possible = nil
        await model.checkSimilar()

        XCTAssertTrue(model.possibleCheckFailed)
        // An unreadable library keeps the last checked copies and their details.
        XCTAssertTrue(model.isListed(.possible))
        XCTAssertTrue(model.canRetryRead)
        XCTAssertNotEqual(L10n.string("duplicates.possible_title"), "duplicates.possible_title")
        let group = try XCTUnwrap(model.reviewGroups(.possible).first)
        XCTAssertEqual(
            group, ExactDuplicateReviewGroup(id: "v/x1", members: [x1, x2, x3], differences: [.fileType]))
        XCTAssertEqual(model.fileType(of: x3, in: .possible), "HEIC")
        XCTAssertEqual(model.byteSize(of: x2, in: .possible), 2)
        let item = { (uid: PhotoUID) in PhotoItem(uid: uid, captureTime: Date(), mediaType: "image/jpeg") }
        let lookup = { (ids: Set<PhotoUID>) in ids.compactMap(item) }
        let opened = model.viewerItems(opening: x2, in: .possible, groupID: "v/x1", lookup: lookup)
        XCTAssertEqual(opened?.items.map(\.uid), [x1, x2, x3])
        XCTAssertNil(opened?.group)
        XCTAssertEqual(opened?.index, 1)
    }

    func testTheReviewListsFollowATrashedCopyWithTheirSizes() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [], coverage: .complete)])
        finder.possible = threeFiles
        let (model, _) = makeModel(finder)
        await model.checkSimilar()

        model.didTrashElsewhere([x3])

        XCTAssertEqual(
            model.reviewGroups(.possible),
            [ExactDuplicateReviewGroup(id: "v/x1", members: [x1, x2], differences: [])])
        XCTAssertEqual(model.reviewGroup(.possible, id: "v/x1")?.members, [x1, x2])
        XCTAssertNil(model.byteSize(of: x3, in: .possible), "the trashed copy has no tile")

        var route = ExactDuplicatesRoute()
        route.similar = true
        model.didTrashElsewhere([x2])
        route.update(in: model)

        XCTAssertEqual(model.reviewGroups(.possible), [])
        XCTAssertFalse(model.isListed(.possible))
        await model.load()
        await model.checkSimilar()
        route.update(in: model)
        XCTAssertTrue(route.hasSimilar(in: model))
        XCTAssertFalse(route.similar, "new results do not open Similar again")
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
    }

    func testAnOpenScreenFillsBothListsAndTheMomentsRepeatNoPossiblePair() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        finder.possible = threeFiles
        finder.moments = PossibleDuplicateScan(
            groups: [PossibleDuplicateGroup(members: [x1, b1], differences: [.date])], byteSizes: [x1: 3, b1: 3])
        let model = ExactDuplicatesModel(finder: finder, checksDifferentFiles: true)

        await model.load(checkAllGroups: true)

        await assertEventually({ !model.reviewGroups(.moments).isEmpty }, "the checks run after the load")
        XCTAssertEqual(model.reviewGroups(.possible).map(\.members), [[x1, x2, x3]])
        XCTAssertEqual(
            model.reviewGroups(.moments),
            [ExactDuplicateReviewGroup(id: "v/x1", members: [x1, b1], differences: [.date])])
        XCTAssertEqual(finder.momentsKnown, [groupA.members, [x1, x2, x3]], "their later copies are no candidates")
        finder.moments = nil
        finder.possible = PossibleDuplicateScan(
            groups: [PossibleDuplicateGroup(members: [x1, b1], differences: [.fileType])])
        await model.checkSimilar()
        XCTAssertTrue(model.reviewGroups(.moments).isEmpty, "no pair is listed twice after a failed read")
    }

    func testACopyThatAMergeMovedToRecentlyDeletedLeavesThePossibleGroups() async {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        let scanned = PossibleDuplicateScan(
            groups: [PossibleDuplicateGroup(members: [a2, x1], differences: [.fileType])],
            byteSizes: [:],
            fingerprints: [a2: .possiblePhoto(type: "image/jpeg"), x1: .possiblePhoto(type: "image/heic")])
        finder.possible = scanned
        let (model, _) = makeModel(finder)
        await model.load()
        await model.checkSimilar()

        await model.merge(groupID: "A")

        XCTAssertEqual(finder.merges, [.init(group: "A", kept: a1)])
        XCTAssertEqual(model.reviewGroups(.possible), [], "the merge moved a2 to Recently Deleted")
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

    func testMergeAllCountsEachCopyOnceAndStopsBetweenTheTwoKindsOfGroups() async {
        enum Run { case complete, stop, changed }
        for run in [Run.complete, .stop, .changed] {
            let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
            let model = makeSuggestionModel(finder)
            finder.stopsBetweenRequests = true
            var starts = 0
            model.mergeAllStarted = { starts += 1 }
            await model.load(checkAllGroups: true)
            let item = libraryItem()
            let plan = model.mergePlan(libraryRevision: 1, item: item)
            XCTAssertEqual(model.knownDuplicateCount, 3)
            XCTAssertEqual(
                model.checkedCards(revision: 1, item: item).map(\.members), [[b1, b2], [a1, a2, a3]])
            XCTAssertEqual(plan.title, L10n.string("duplicates.merge_all_title \(5)"))
            XCTAssertEqual(plan.message, L10n.string("duplicates.merge_all_message \(3)"))
            finder.mergeGate.close()
            let current = run == .changed ? libraryItem(live: [a2]) : item
            let merge = Task { await model.mergeAll(plan, item: current) }
            await finder.mergeGate.waitForArrival()
            XCTAssertEqual(model.mergeAllLine?.detail, L10n.string("duplicates.merge_progress_group \("1") \("2")"))
            if run == .stop { model.stopMergeAll() }
            finder.mergeGate.open()
            await merge.value

            XCTAssertEqual(starts, 1)
            XCTAssertEqual(finder.batches, run == .changed ? [["B"]] : [["B", "A"]])
            XCTAssertEqual(finder.merges.map(\.group), run != .complete ? ["B"] : ["B", "A"])
            let title =
                run != .complete
                ? ExactDuplicateMergeNotice.summary(merged: 1, total: 2)
                : L10n.string("duplicates.merged_count \(3)")
            XCTAssertEqual(model.mergeResult?.title, title)
            XCTAssertEqual(model.mergeAllReachedItsEnd, run == .complete)
            if run == .changed {
                let card = model.checkedCards(revision: 2, item: current).first
                XCTAssertEqual(card?.suggestion?.keep, a2)
                XCTAssertEqual(card?.reason, L10n.string("duplicates.group_changed"))
                if let card { model.reviewed(card) }
                XCTAssertNil(model.checkedCards(revision: 2, item: current).first?.reason)
                model.checkSummary(1, of: 2, retry: false)
            }
            XCTAssertFalse(model.isMerging)
        }
    }

    func testConfirmMergesOnTheMergePathAndKeepsTheCopyWithEveryDetail() async throws {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA], coverage: .complete)])
        let log = TrashLog()
        let model = makeSuggestionModel(finder, log: log)
        await model.load(checkAllGroups: true)
        let suggestions = model.keepSuggestions(in: .differing, item: libraryItem(live: [a2]))
        XCTAssertEqual(suggestions, [KeepSuggestion(groupID: "A", members: [a1, a2, a3], keep: a2)])
        XCTAssertEqual(
            ExactDuplicatesModel.keepButtonAccessibilityLabel(for: suggestions[0], title: model.mergeTitle),
            L10n.string("duplicates.merge") + ", " + L10n.string("duplicates.member_label \(2) \(3)"),
            "the button names the copy of its group that stays")

        let outcome = await model.confirm(suggestions, in: .differing, item: libraryItem(live: [a2]))

        XCTAssertEqual(outcome, ReviewKeepOutcome(moved: [a1, a3]), "the suggested copy never moves")
        XCTAssertEqual(finder.merges, [.init(group: "A", kept: a2)], "the Duplicates merge reads and writes")
        let request = try XCTUnwrap(finder.requests["A"])
        XCTAssertEqual(request.details, .keptCarriesEvery)
        XCTAssertEqual(request.group.members, [a1, a2, a3])
        XCTAssertEqual(request.group.fingerprint, described, "the merge writes nothing when the kept copy changed")
        XCTAssertEqual(log.calls, [[a1, a3]], "the host removes the trashed copies once")
        XCTAssertEqual(model.reviewGroups(.differing), [], "the group leaves the list once one copy remains")
        XCTAssertNil(model.keepResult, "every copy moved, so nothing needs saying")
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
        XCTAssertTrue(model.mergePlan(libraryRevision: 1, item: libraryItem()).isEmpty)
        let card = try XCTUnwrap(model.checkedCards(revision: 1, item: libraryItem()).first)
        XCTAssertTrue(card.needsReview)
        XCTAssertEqual(card.rotated, [a1])
        XCTAssertEqual(card.reason, L10n.string("duplicates.orientation"))
        XCTAssertFalse(model.canMerge(containing: a1))
        XCTAssertEqual(model.keepConfirmationMessage(for: suggestion), L10n.string("duplicates.keep_rotated_message"))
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

        XCTAssertNil(model.checkedCards().first?.marked)
        let exact = FakeDuplicateFinder(scans: [.init(groups: [groupB], coverage: .complete)])
        let (pair, _) = makeModel(exact)
        for field in [nil, "Orientation"] as [String?] {
            let bad = StoredDetail(section: "Camera", field: field, value: Data("[9]".utf8))
            XCTAssertTrue(
                ExactDuplicateNodeFacts(isShared: false, byteSize: nil, storedDetails: [bad]).hasUnreadableDetails)
            exact.storedDetails = [b1: [bad], b2: [bad]]
            await pair.load()
            XCTAssertNil(pair.checkedCards().first?.marked)
            XCTAssertFalse(pair.canMerge(containing: b1))
        }
        exact.storedDetails = nil
        await pair.load()
        XCTAssertTrue(pair.canMerge(containing: b1))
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

    /// Another device changed copies after the lists showed them, and the saved details of an earlier launch are
    /// outdated. The merge skips the groups, and a confirmation of the fresh details merges.
    func testAChoiceThatMissedAChangeCanBeMadeAgainFromTheFreshDetails() async throws {
        let pair = ExactDuplicateGroup(contentHash: "A", hashKeyEpoch: "e", members: [a1, a2])
        let finder = FakeDuplicateFinder(scans: [.init(groups: [pair, groupB], coverage: .complete)])
        let (model, _) = makeModel(finder)
        finder.stored = [a1: other, a2: described, b1: described, b2: described]
        finder.fingerprints = finder.stored
        finder.facts = ["B": [b1: facts(givenUp: [Data([1])]), b2: facts()]]
        await model.load(checkAllGroups: true)
        let item = libraryItem()
        let choose = { () throws -> (KeepSuggestion, KeepSuggestion) in
            (
                try XCTUnwrap(model.keepSuggestions(in: .differing, item: item).first),
                try XCTUnwrap(ExactDuplicatesModel.keepToConfirm(of: try XCTUnwrap(model.group(withID: "B"))))
            )
        }
        let missed = try choose()
        let changed = ExactDuplicateFingerprint(latitude: 1, longitude: 2)
        finder.fingerprints = [a1: other, a2: changed, b1: changed, b2: changed]
        finder.outcomes = ["A": .skipped(.groupChanged), "B": .skipped(.groupChanged)]

        _ = await model.confirm([missed.0], in: .differing, item: item)
        await model.merge(confirming: missed.1)

        finder.outcomes = [:]
        let fresh = try choose()
        _ = await model.confirm([fresh.0], in: .differing, item: item)
        await model.merge(confirming: fresh.1)
        XCTAssertEqual(finder.requests["A"]?.details, .chosen(shown: [a1: other, a2: changed], givenUp: []))
        XCTAssertEqual(finder.requests["B"]?.details, .chosen(shown: [b1: changed, b2: changed], givenUp: [Data([1])]))
        XCTAssertEqual(model.groups, [])
        XCTAssertEqual(model.reviewGroups(.differing), [])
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
        // A needs a fresh read. Only B is ready when the first check ends.
        let steps = PageSteps()
        finder.beforeRankingPage = { [weak model, b2] _ in
            guard let model else { return }
            if await steps.add(model) == 2 { await model.didTrashElsewhere([b2]) }
        }

        await model.load(checkAllGroups: true)

        XCTAssertEqual(
            steps.fractions, [0, 0.5, 1], "the identical copies first, then the review list, and its page again")
        XCTAssertEqual(steps.confirmable, [false, true, false], "only B, until it loses a member")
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
        let first = model.checkedCards(revision: 1, item: counted).compactMap(\.suggestion)
        XCTAssertEqual(first.map(\.keep), [a2])
        let firstReads = reads
        let second = model.checkedCards(revision: 1, item: counted).compactMap(\.suggestion)
        XCTAssertEqual(second, first)
        XCTAssertEqual(reads, firstReads)
        let third = model.checkedCards(revision: 2, item: { _ in nil }).compactMap(\.suggestion)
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

        await model.mergeAll()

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
                .shared: "duplicates.kept_reason_shared", .unreadable: "duplicates.keep_none_unreadable",
                .relatedFileWithoutTwin: "duplicates.keep_none_related_file",
                .albumRefusesFile: "duplicates.keep_none_refused",
                .neededByLocalSource: "duplicates.kept_reason_needed_here",
                .pendingEditReplacement: "duplicates.kept_reason_pending_edit",
                .waitingForWiFi: "duplicates.kept_reason_waiting_for_wifi",
            ]
            XCTAssertEqual(
                model.keepResult,
                ExactDuplicateMergeResult(title: L10n.string("duplicates.kept_title \(2)"), message: ""),
                "\(refusal)")
            model.dismissMergeResult()
            XCTAssertNil(model.keepResult)
            if changesDetails {
                XCTAssertEqual(listedDuringRead, true, "the group stays listed while its fresh metadata arrive")
                XCTAssertEqual(
                    model.keepSuggestions(in: .differing, item: libraryItem()).map(\.keep), [a2],
                    "new metadata of a copy end the refusal, although no copy left the group")
                continue
            }
            if case .merged(_, _, let kept) = refusal, kept[a1] == .waitingForWiFi {
                XCTAssertEqual(
                    model.checkedCards().first?.reason, L10n.string("duplicates.kept_reason_waiting_for_wifi"))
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
            XCTAssertTrue(model.keepSuggestions(in: .differing, item: libraryItem()).isEmpty)
            await model.reranking?.value
            XCTAssertTrue(model.keepSuggestions(in: .differing, item: libraryItem()).isEmpty)
            finder.replaceScans([.init(groups: [groupA.keeping([a1, a2])], coverage: .complete)])
            finder.eligibleKeepRetries.insert("A")
            await model.load()
            XCTAssertEqual(model.keepSuggestions(in: .differing, item: libraryItem()).map(\.members), [[a1, a2]])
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
        for sameGroup in [true, false] {
            let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
            finder.rawCategoryMembers = Set((sameGroup ? groupA : groupB).members)
            finder.fingerprints[a3] = described
            let (model, _) = makeModel(finder)
            await model.load(checkAllGroups: true)
            XCTAssertEqual(finder.rankedGroups, [["A", "B"]])

            let held = sameGroup ? "A" : "B"
            finder.heldGroups = [held]
            finder.holdGate.close()
            let reload = Task { await model.load() }
            await finder.holdGate.waitForArrival()
            finder.heldGroups = []
            let worker = model.reranking
            model.didTrashElsewhere([a3])
            if model.reranking != worker { await model.reranking?.value }
            XCTAssertEqual(finder.rankedGroups, [["A", "B"], [held]])
            let item = libraryItem()
            let plan = model.mergePlan(libraryRevision: 1, item: item)
            XCTAssertEqual(plan.title, L10n.string("duplicates.merge_all_title \(sameGroup ? 2 : 0)"))
            await model.mergeAll(plan, item: item)
            XCTAssertEqual(finder.merges.map(\.group), sameGroup ? ["B"] : [])

            finder.holdGate.open()
            await reload.value
            XCTAssertEqual(finder.rankedGroups, [["A", "B"], [held], sameGroup ? ["A"] : ["A", "B"]])
            XCTAssertEqual(finder.maximumConcurrentRankings, 1)
            let current = model.mergePlan(libraryRevision: 2, item: item)
            XCTAssertEqual(current.title, L10n.string("duplicates.merge_all_title \(sameGroup ? 2 : 4)"))
        }

        // A rescan after B changed finds that another device removed a copy of A.
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        finder.rawCategoryMembers = Set(groupA.members)
        finder.fingerprints[b2] = described
        let (model, _) = makeModel(finder)
        await model.load(checkAllGroups: true)
        finder.heldGroups = ["A"]
        finder.holdGate.close()
        let reload = Task { await model.load() }
        await finder.holdGate.waitForArrival()
        finder.heldGroups = []
        finder.replaceScans([.init(groups: [groupA.keeping([a1, a2]), groupB], coverage: .complete)])
        finder.outcomes["B"] = .skipped(.groupChanged)
        await model.mergeAll()
        XCTAssertEqual(finder.rankedGroups, [["A", "B"], ["A"], ["B"]])
        XCTAssertFalse(model.hasMergeCandidates(libraryRevision: 1, item: libraryItem()))
        await model.mergeAll()
        XCTAssertEqual(finder.merges.map(\.group), ["B"])
        finder.holdGate.open()
        await reload.value
        XCTAssertEqual(finder.rankedGroups.last, ["A"])
        XCTAssertTrue(model.hasMergeCandidates(libraryRevision: 2, item: libraryItem()))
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
        finder.replaceScans([.init(groups: [groupA, groupB], coverage: .complete)])
        let retryGate = BuildGate()
        retryGate.close()
        finder.beforeRetry = { _ in await retryGate.pass() }
        let check = Task { await model.load(checkAllGroups: true) }
        await retryGate.waitForArrival()
        finder.mergeGate.close()
        let merge = Task { await model.mergeAll() }
        await finder.mergeGate.waitForArrival()
        retryGate.open()
        await check.value
        finder.mergeGate.open()
        await merge.value

        XCTAssertEqual(finder.batches.last, ["B"])
        XCTAssertEqual(model.keepSuggestions(in: .differing, item: libraryItem()).map(\.keep), [a1])

        let extra = manyGroups(1)[0]
        let retry = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        retry.outcomes = ["A": .skipped(.keptUnreadable), "B": .skipped(.keptUnreadable)]
        let (pair, _) = makeModel(retry)
        await pair.load(checkAllGroups: true)
        await pair.mergeAll()
        retry.replaceScans([.init(groups: [groupA, groupB, extra], coverage: .complete)])
        retry.eligibleKeepRetries = ["A", "B"]
        var attempts: [String] = []
        retry.beforeRetry = { [weak pair] id in
            attempts.append(id)
            guard attempts.count == 2, let pair else { return }
            // The first group is available again. Its next merge refuses the keeper before the next pass.
            pair.didTrashElsewhere([extra.members[0]])
            await pair.mergeAll()
        }
        await pair.load()
        let first = try XCTUnwrap(attempts.first)
        XCTAssertEqual(retry.batches.last, [first])
        XCTAssertEqual(attempts.filter { $0 == first }.count, 1)
        XCTAssertEqual(pair.refusals, [first: .refused(nil)])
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
                _ = model?.sections(libraryRevision: 1, item: item)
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
            model.keepResult,
            ExactDuplicateMergeResult(
                title: L10n.string("duplicates.kept_title \(2)"), message: ""),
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
        await model.checkSimilar()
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
        finder.mergeErrors["A"] = URLError(.timedOut)

        finder.activeAfterFailedMerge = [a3]
        let outcome = await model.confirm(suggestions, in: .differing, item: libraryItem())

        XCTAssertEqual(outcome, ReviewKeepOutcome(moved: [b1], stayed: [a3], failed: true))
        XCTAssertEqual(finder.failedMergeVisibilityRequests.map(Set.init), [Set([a1, a2, a3])])
        XCTAssertEqual(log.calls, [[b1]], "only the confirmed trash leaves the library at once")
        XCTAssertEqual(model.reviewGroups(.differing).map(\.members), [[a2, a3]], "the list shows the real state")
        XCTAssertEqual(
            model.keepResult?.title, L10n.string("duplicates.kept_title \(1)"))
    }

    /// Confirms the suggestions that `shown` picks for groups A and B, after `configure` set their outcomes. b2
    /// carries every detail of b1. Returns the model, the outcome, and whether the run showed its progress.
    private func confirmMixed(
        configure: (FakeDuplicateFinder) -> Void, shown: (ExactDuplicatesModel) -> [KeepSuggestion]
    ) async -> (ExactDuplicatesModel, ReviewKeepOutcome, Bool?) {
        let finder = FakeDuplicateFinder(scans: [.init(groups: [groupA, groupB], coverage: .complete)])
        finder.fingerprints = [b1: ExactDuplicateFingerprint(), b2: described]
        let model = makeSuggestionModel(finder)
        await model.load(checkAllGroups: true)
        configure(finder)
        var progress: Bool?
        finder.beforeMerge = { [weak model] in progress = model?.mergeProgressLine != nil }
        let outcome = await model.confirm(shown(model), in: .differing, item: libraryItem())
        return (model, outcome, progress)
    }

    func testAMixedConfirmationCountsEveryGroupByItsOutcome() async throws {
        let kept = { (count: Int) in
            ExactDuplicateMergeResult(
                title: L10n.string("duplicates.kept_title \(count)"), message: "")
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
        XCTAssertEqual(refusedAndSkipped.keepResult, kept(3))

        // (b) A merges, B is skipped: the run still says what stayed.
        let (mergedAndSkipped, outcome, showedProgress) = await confirmMixed(
            configure: { $0.outcomes["B"] = .skipped(.groupChanged) }, shown: suggested)
        XCTAssertEqual(outcome.moved, [a1, a3])
        XCTAssertEqual(mergedAndSkipped.keepResult, kept(1))
        XCTAssertEqual(
            mergedAndSkipped.mergeResult,
            ExactDuplicateMergeResult(
                title: L10n.string("duplicates.merged_count \(2)"),
                message: L10n.string("duplicates.kept_title \(1)")),
            "the result names the merged copies first")
        XCTAssertEqual(showedProgress, true)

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
            failedAndDropped.keepResult?.title,
            L10n.string("duplicates.kept_title \(3)"))
        failedAndDropped.dismissMergeResult()
        XCTAssertNil(failedAndDropped.mergeResult)

        // (d) A merges, the kept copy of B cannot be read: A merged, so the title counts the copy that stayed.
        let (mergedAndUnread, _, _) = await confirmMixed(
            configure: { $0.outcomes["B"] = .skipped(.keptUnreadable) }, shown: suggested)
        XCTAssertEqual(mergedAndUnread.keepResult, kept(1))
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
            model.keepResult?.message, L10n.string("duplicates.keep_suggested_failed_unknown"))
        XCTAssertNil(
            ExactDuplicatesModel.keepResult(for: ReviewKeepOutcome(moved: [a1, a3], stayed: [], failed: true)),
            "a failed read after a trash that moved every copy names no failure")

        finder.mergeErrors["A"] = URLError(.networkConnectionLost)
        finder.scanError = nil
        _ = await model.confirm([suggestion], in: .differing, item: libraryItem())
        XCTAssertEqual(model.keepResult?.message, L10n.string("backup.issue_network"))
    }

    func testAFailedKeepWithAnEmptyRescanReportsUnknownOnTheParentScreen() async throws {
        for active: Set<PhotoUID>? in [nil, [a3], [], [a2]] {
            let finder = FakeDuplicateFinder(
                scans: [.init(groups: [groupA], coverage: .complete), .init(groups: [], coverage: .complete)])
            let model = makeSuggestionModel(finder)
            await model.load(checkAllGroups: true)
            let suggestion = try XCTUnwrap(model.keepSuggestions(in: .differing, item: libraryItem()).first)
            finder.mergeErrors["A"] = URLError(.timedOut)
            finder.activeAfterFailedMerge = active

            let outcome = await model.confirm([suggestion], in: .differing, item: libraryItem())

            let stayed: [PhotoUID]? = active == [a3] ? [a3] : nil  // A lone keeper cannot prove the result.
            XCTAssertEqual(outcome, ReviewKeepOutcome(stayed: stayed, failed: true))
            XCTAssertTrue(model.reviewGroups(.differing).isEmpty)
            let title =
                stayed == nil
                ? L10n.string("duplicates.keep_suggested_failed_title") : L10n.string("duplicates.kept_title \(1)")
            XCTAssertEqual(model.keepResult?.title, title)
            let expected = stayed == nil ? L10n.string("duplicates.keep_suggested_failed_unknown") : ""
            XCTAssertEqual(model.keepResult?.message, expected)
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
            offline.keepResult?.title, L10n.string("duplicates.keep_suggested_failed_title"))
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
        XCTAssertNil(merging.keepResult, "the result belongs to the running merge")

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
        XCTAssertFalse(model.canConfirmKeepSuggestions || model.canMerge)
        confirmable.append(!model.mergePlan(libraryRevision: 0, item: { _ in nil }).isEmpty)
        return fractions.count
    }
}

/// Answers from memory. Without a configured outcome, a merge trashes every member except the kept one.
@MainActor @Observable private final class ContinuedMergeReports {
    var cards: [ContinuedTaskCard] = []
    var results: [Bool] = []
}

private final class FakeDuplicateFinder: ExactDuplicateMerging, @unchecked Sendable {
    func pendingMergeCount() -> Int? { 0 }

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
    /// The result of the check of possibly identical photos; nil for an unreadable library.
    var possible: PossibleDuplicateScan?
    /// The result of the check of photos taken moments apart.
    var moments: PossibleDuplicateScan? = PossibleDuplicateScan()
    private var _momentsKnown: [[PhotoUID]]?
    /// The groups that the check of photos taken moments apart received as known.
    var momentsKnown: [[PhotoUID]]? { lock.withLock { _momentsKnown } }
    /// Holds the check of possibly identical photos while it is closed.
    let possibleGate = BuildGate()

    func possibleDuplicates(
        excluding known: [[PhotoUID]], policy: PossibleDuplicatePolicy
    ) async -> PossibleDuplicateCheck {
        if policy == .moments {
            return lock.withLock {
                _momentsKnown = known
                return moments.map(PossibleDuplicateCheck.checked) ?? .failed
            }
        }
        await possibleGate.pass()
        return lock.withLock { possible.map(PossibleDuplicateCheck.checked) ?? .failed }
    }
    /// Holds the merge while it is closed.
    let mergeGate = BuildGate()
    var ranked: [String: [PhotoUID]] = [:]
    var outcomes: [String: ExactDuplicateMergeOutcome] = [:]
    var mergeErrors: [String: Error] = [:]
    var activeAfterFailedMerge: Set<PhotoUID>?
    var keepSuggestionItems: [PhotoItem]?
    var eligibleKeepRetries: Set<String> = []
    var requiredRetryKeeper: PhotoUID?
    var rawCategoryMembers: Set<PhotoUID> = []

    func currentKeepSuggestionItems() async -> [PhotoItem]? { lock.withLock { keepSuggestionItems } }

    var beforeRetry: (@MainActor @Sendable (String) async -> Void)?

    func canRetryKeepSuggestion(_ request: ExactDuplicateMergeRequest) async -> Bool {
        await beforeRetry?(request.group.id)
        return lock.withLock {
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
                    connectionLost: ConnectionLossWait.isConnectionFailure(rankError),
                    interruption: (rankError as? any FailureClassifiable)?.failureCause)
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

    var stopsBetweenRequests = false

    func merge(
        _ requests: [ExactDuplicateMergeRequest], in run: ExactDuplicateMergeRun
    ) async -> [ExactDuplicateMergeAnswer] {
        lock.withLock {
            _batches.append(requests.map(\.group.id))
            for request in requests {
                _requests[request.group.id] = request
            }
        }
        if let beforeMerge { await beforeMerge() }
        await mergeGate.pass()
        var results: [ExactDuplicateMergeAnswer] = []
        for request in requests {
            if stopsBetweenRequests, !results.isEmpty, run.copiesStopped == true { break }
            do {
                results.append((request.group.id, .success(try await merge(request.group, keeping: request.kept))))
            } catch {
                if lock.withLock({ failedBeforeWriting.contains(request.group.id) }) {
                    run.noteUnchangedFailures([request.group.id], network: .undetermined)
                }
                results.append((request.group.id, .failure(error)))
                // The finder tries no request after a lost connection.
                if ConnectionLossWait.isConnectionFailure(error) { break }
            }
        }
        return results.reversed()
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

extension ExactDuplicatesModel {
    var copyCount: Int { groups.flatMap(\.members).count }
    var visibleGroups: [Group] { isCheckingGroups ? [] : checkedCards().compactMap(\.exact) }

    func keepSuggestions(in list: ExactDuplicateReviewList, item: (PhotoUID) -> PhotoItem?) -> [KeepSuggestion] {
        list == .differing ? differingGroups.compactMap { selection(of: $0, item: item).suggestion } : []
    }

    func keepAbsence(
        of group: ExactDuplicateReviewGroup, in list: ExactDuplicateReviewList, item: (PhotoUID) -> PhotoItem?
    ) -> KeepSuggestionAbsence? {
        list == .differing ? selection(of: group, item: item).absence : nil
    }

    func keepAbsenceLine(
        of group: ExactDuplicateReviewGroup, in list: ExactDuplicateReviewList, item: (PhotoUID) -> PhotoItem?
    ) -> String? {
        keepAbsence(of: group, in: list, item: item).map(Self.sentence)
    }

    nonisolated private static func fixtureItem(_ uid: PhotoUID) -> PhotoItem? {
        PhotoItem(uid: uid, captureTime: Date(timeIntervalSince1970: 0), mediaType: "image/heic")
    }

    func mergeAll() async {
        await mergeAll(mergePlan(libraryRevision: 0, item: Self.fixtureItem), item: Self.fixtureItem)
    }

    func checkSummary(_ merged: Int, of total: Int, retry: Bool, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(counts.merged, merged, file: file, line: line)
        XCTAssertEqual(counts.total, total, file: file, line: line)
        XCTAssertEqual(
            mergeResult?.title, ExactDuplicateMergeNotice.summary(merged: merged, total: total), file: file, line: line)
        XCTAssertEqual(canRetryFailedMerges, retry, file: file, line: line)
    }

    var canRetryFailedMerges: Bool {
        canRetryFailedMerges(online: runtimeState.snapshot().network.isReachable, item: Self.fixtureItem)
    }
    func retryFailedMerges() async { await retryFailedMerges(item: Self.fixtureItem) }

    fileprivate func checkedCards(
        revision: UInt64 = 0, item: (PhotoUID) -> PhotoItem? = ExactDuplicatesModel.fixtureItem
    ) -> [Card] {
        let cards = sections(libraryRevision: revision, item: item)
        return (cards.ready + cards.review).compactMap { cards[$0] }
    }
}

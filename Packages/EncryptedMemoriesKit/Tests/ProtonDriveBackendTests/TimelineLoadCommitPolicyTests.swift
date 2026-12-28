import Foundation
import PhotosCore
import Testing

@testable import ProtonDriveBackend

@Suite struct TimelineLoadCommitPolicyTests {
    @Test func unchangedCachedTimelineUsesSDKEnumeration() {
        #expect(
            TimelineInventorySourcePolicy.decide(
                cachedEventToken: "event-4",
                currentEventToken: "event-4",
                hasPendingLocalUploads: false,
                hasUnmaterializedLocalEvidence: false
            ) == .sdkCache)
    }

    @Test func changedServerRevisionUsesAuthoritativePhotosList() {
        #expect(
            TimelineInventorySourcePolicy.decide(
                cachedEventToken: "event-4",
                currentEventToken: "event-5",
                hasPendingLocalUploads: false,
                hasUnmaterializedLocalEvidence: false
            ) == .authoritativePhotosList)
    }

    @Test func pendingLocalUploadBypassesSDKCacheBeforeEventAdvances() {
        #expect(
            TimelineInventorySourcePolicy.decide(
                cachedEventToken: "event-4",
                currentEventToken: "event-4",
                hasPendingLocalUploads: true,
                hasUnmaterializedLocalEvidence: false
            ) == .authoritativePhotosList)
    }

    @Test func persistedUploadEvidenceRepairsAPreviouslyCommittedStaleTimeline() {
        #expect(
            TimelineInventorySourcePolicy.decide(
                cachedEventToken: "event-4",
                currentEventToken: "event-4",
                hasPendingLocalUploads: false,
                hasUnmaterializedLocalEvidence: true
            ) == .authoritativePhotosList)
    }

    @Test func firstLoadWithoutCacheUsesCompleteMetadataListing() {
        #expect(
            TimelineInventorySourcePolicy.decide(
                cachedEventToken: nil,
                currentEventToken: "event-1",
                hasPendingLocalUploads: false,
                hasUnmaterializedLocalEvidence: false
            ) == .authoritativePhotosList)
    }

    @Test func inventoryTokenContractForcesOneAuthoritativeRefreshForLegacyCaches() {
        let current = TimelineInventoryValidationTokenPolicy.persistedToken(remoteEventToken: "event-4")

        #expect(
            TimelineInventorySourcePolicy.decide(
                cachedEventToken: "event-4",
                currentEventToken: current,
                hasPendingLocalUploads: false,
                hasUnmaterializedLocalEvidence: false
            ) == .authoritativePhotosList)
        #expect(TimelineInventoryValidationTokenPolicy.remoteEventToken(from: current) == "event-4")
    }

    /// A cache saved under the v2 envelope may hold capture times that the Proton Drive SDK before 0.34.0 shifted by
    /// the device's UTC offset. It keeps its event cursor, but neither the fast path nor the local rebuild accepts it,
    /// so the next load lists the library once. The saved rows stay visible while that listing runs.
    @Test func aV2CacheKeepsItsCursorAndTakesOneAuthoritativeListing() {
        let saved = "photos-inventory-v2:event-4"
        let current = TimelineInventoryValidationTokenPolicy.persistedToken(remoteEventToken: "event-4")

        #expect(TimelineInventoryValidationTokenPolicy.remoteEventToken(from: saved) == "event-4")
        #expect(saved != current)
        #expect(
            TimelineInventorySourcePolicy.decide(
                cachedEventToken: saved,
                currentEventToken: current,
                hasPendingLocalUploads: false,
                hasUnmaterializedLocalEvidence: false,
                canRebuildLocally: true
            ) == .authoritativePhotosList)
        #expect(
            TimelineInventorySourcePolicy.decide(
                cachedEventToken: current,
                currentEventToken: current,
                hasPendingLocalUploads: false,
                hasUnmaterializedLocalEvidence: false,
                canRebuildLocally: true
            ) == .localStore, "After that listing the saved token takes the fast path again")
    }

    /// A later build may save its own envelope, and a tester can go back to this build on the same account. Every
    /// envelope gives its plain cursor, so the event checks keep a valid cursor; only a well-formed envelope counts.
    @Test func everyNumberedEnvelopeGivesItsPlainCursor() {
        typealias Policy = TimelineInventoryValidationTokenPolicy
        #expect(Policy.remoteEventToken(from: "photos-inventory-v4:event-9") == "event-9")
        #expect(Policy.remoteEventToken(from: "photos-inventory-v12:event-9") == "event-9")
        let notAnEnvelope = [
            "event-9", "photos-inventory-v:event-9", "photos-inventory-vx:event-9", "photos-inventory-v4",
        ]
        for unchanged in notAnEnvelope {
            #expect(Policy.remoteEventToken(from: unchanged) == unchanged)
        }
    }

    /// The saved token is always one envelope followed by the cursor. Only that leading envelope is removed, so every
    /// cursor comes back whole, even one that looks like an envelope itself.
    @Test func everySavedCursorComesBackWhole() {
        typealias Policy = TimelineInventoryValidationTokenPolicy
        for cursor in ["event-9", "", "photos-inventory-v4:event-9", "a:b", InventoryValidationEnvelope.currentPrefix] {
            #expect(Policy.remoteEventToken(from: Policy.persistedToken(remoteEventToken: cursor)) == cursor)
        }
    }

    @Test func completeEnumerationPublishesTheTokenReadBeforeTheListing() {
        let decision = TimelineLoadCommitPolicy.decide(
            startEventToken: "event-4",
            enrichmentComplete: true
        )

        #expect(
            decision
                == TimelineLoadCommitDecision(
                    persistedValidationToken: "event-4",
                    monitorBaseline: "event-4"
                ))
    }

    @Test func incompleteOptionalEnrichmentStaysMemoryOnlyAndForcesRetry() {
        let decision = TimelineLoadCommitPolicy.decide(
            startEventToken: "event-4",
            enrichmentComplete: false
        )

        #expect(
            decision
                == TimelineLoadCommitDecision(
                    persistedValidationToken: nil,
                    monitorBaseline: ""
                ))
    }

    @Test func qualifiedContinuityRecoveryRequiresSuccessfulAtomicCacheSave() {
        #expect(
            !TimelineContinuityPersistencePolicy.permitsMonitorAdvance(
                recoveryQualified: true,
                cacheSaved: false
            ))
        #expect(
            TimelineContinuityPersistencePolicy.permitsMonitorAdvance(
                recoveryQualified: true,
                cacheSaved: true
            ))
    }

    @Test func aListingThatTheQuietWindowHasNotProvenIsNeverCommitted() {
        #expect(
            TimelineLoadCommitPolicy.decide(
                startEventToken: "event-12", enrichmentComplete: true, continuityProofPending: true)
                == TimelineLoadCommitDecision(persistedValidationToken: nil, monitorBaseline: ""))
        #expect(
            TimelineLoadCommitPolicy.decide(
                startEventToken: "event-12", enrichmentComplete: true, continuityProofPending: false)
                == TimelineLoadCommitDecision(persistedValidationToken: "event-12", monitorBaseline: "event-12"))
    }

    @Test func continuityBridgeSeamRetainsOldSQLiteInventoryAndCursorUntilRetrySaveSucceeds() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ContinuityBridgeSeam-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("library-v1.sqlite")
        let store = try #require(TimelineMetadataStore(url: databaseURL))
        let oldItems = [timelineItem(nodeID: "old", captureTime: 1)]
        let recoveredItems = [timelineItem(nodeID: "recovered", captureTime: 2)]
        let oldToken = TimelineInventoryValidationTokenPolicy.persistedToken(remoteEventToken: "event-7")
        let recoveredToken = TimelineInventoryValidationTokenPolicy.persistedToken(remoteEventToken: "event-12")
        #expect(store.save(oldItems, validationToken: oldToken).succeeded)

        let recovery = TimelineContinuityRecoveryCoordinator()
        let recovered = TimelineContinuityInventory(entries: [Self.photo("recovered")])
        // test-rule-exception: the quiet window needs a starting instant; the test only adds offsets to it
        let start = ContinuousClock.now
        var fullInventoryPasses = 0
        let inventory = try await recovery.fetchInventory(now: start) {
            fullInventoryPasses += 1
            return recoveredItems
        }
        #expect(inventory == recoveredItems)
        let firstPass = try recovery.qualify(
            startCursor: "event-12", inventory: recovered, namedFiles: [], now: start)
        #expect(!firstPass, "the first listing proves nothing yet")
        #expect(fullInventoryPasses == 1)
        #expect(try store.load() == oldItems)
        #expect(store.validationToken() == oldToken)

        await #expect(throws: TimelineContinuityRecoveryPendingError.self) {
            _ = try await recovery.fetchInventory(now: start.advanced(by: .seconds(11))) {
                Issue.record("an early retry invoked the complete Photos listing")
                fullInventoryPasses += 1
                return recoveredItems
            }
        }
        #expect(fullInventoryPasses == 1, "an early retry must not run another full Photos listing")

        /// A listing that a person asked for before its time and that ends after it.
        func earlyListing(from: Int, to: Int) async throws -> Bool {
            recovery.listAtOnce()
            _ = try await recovery.fetchInventory(now: start.advanced(by: .seconds(from))) { recoveredItems }
            return try recovery.qualify(
                startCursor: "event-12", inventory: recovered, namedFiles: [],
                now: start.advanced(by: .seconds(to)))
        }
        #expect(try await earlyListing(from: 11, to: 13) == false)
        #expect(recovery.state?.qualifiedPassCount == 1, "an early listing is no second sample")

        let secondInventory = try await recovery.fetchInventory(now: start.advanced(by: .seconds(12))) {
            fullInventoryPasses += 1
            return recoveredItems
        }
        #expect(secondInventory == recoveredItems)
        let secondPass = try recovery.qualify(
            startCursor: "event-12", inventory: recovered, namedFiles: [], now: start.advanced(by: .seconds(12)))
        #expect(!secondPass, "the second listing proves nothing yet")
        #expect(fullInventoryPasses == 2)
        #expect(try store.load() == oldItems)
        #expect(store.validationToken() == oldToken)

        await #expect(throws: TimelineContinuityRecoveryPendingError.self) {
            _ = try await recovery.fetchInventory(now: start.advanced(by: .seconds(29))) {
                Issue.record("the final full listing ran before the complete quiet window")
                fullInventoryPasses += 1
                return recoveredItems
            }
        }
        #expect(fullInventoryPasses == 2, "the final full listing must wait for the complete quiet window")

        #expect(try await earlyListing(from: 29, to: 31) == false, "an early listing completes no proof")

        let finalInventory = try await recovery.fetchInventory(now: start.advanced(by: .seconds(30))) {
            fullInventoryPasses += 1
            return recoveredItems
        }
        #expect(finalInventory == recoveredItems)
        let firstQualification = try recovery.qualify(
            startCursor: "event-12", inventory: recovered, namedFiles: [], now: start.advanced(by: .seconds(30)))
        #expect(firstQualification)
        #expect(fullInventoryPasses == 3)

        // Closing the real SQLite connection makes this production save return `succeeded == false`.
        // The coordinator must keep the proof and the monitor must retain its old cursor.
        store.close()
        var monitorCursor = oldToken
        #expect(throws: TimelineContinuityRecoveryPendingError.self) {
            let cacheSaved = try recovery.persist(recoveryQualified: firstQualification) {
                store.save(recoveredItems, validationToken: recoveredToken).succeeded
            }
            if cacheSaved { monitorCursor = recoveredToken }
        }
        #expect(monitorCursor == oldToken)
        #expect(recovery.state?.qualifiedPassCount == 2)

        let reopened = try #require(TimelineMetadataStore(url: databaseURL))
        #expect(try reopened.load() == oldItems)
        #expect(reopened.validationToken() == oldToken)

        let retryInventory = try await recovery.fetchInventory(now: start.advanced(by: .seconds(31))) {
            fullInventoryPasses += 1
            return recoveredItems
        }
        #expect(retryInventory == recoveredItems)
        let retryQualification = try recovery.qualify(
            startCursor: "event-12", inventory: recovered, namedFiles: [], now: start.advanced(by: .seconds(31)))
        let cacheSaved = try recovery.persist(recoveryQualified: retryQualification) {
            reopened.save(recoveredItems, validationToken: recoveredToken).succeeded
        }
        if cacheSaved { monitorCursor = recoveredToken }

        #expect(fullInventoryPasses == 4)
        #expect(recovery.state == nil)
        #expect(monitorCursor == recoveredToken)
        #expect(try reopened.load() == recoveredItems)
        #expect(reopened.validationToken() == recoveredToken)
        reopened.close()
    }

    @Test func continuityRecoveryRestartsOnInventoryOrCursorMovement() {
        let start = ContinuousClock.now
        let one = TimelineContinuityInventory(entries: [Self.photo("a")])
        let other = TimelineContinuityInventory(entries: [Self.photo("b")])
        let previous = TimelineContinuityRecoveryState(
            cursor: "event-12",
            inventory: one,
            firstObservedAt: start,
            qualifiedPassCount: 2
        )

        let changedInventory = TimelineContinuityRecoveryPolicy.decide(
            previous: previous,
            startCursor: "event-12",
            inventory: other,
            namedFiles: [],
            listedAt: start.advanced(by: .seconds(30)),
            now: start.advanced(by: .seconds(30))
        )
        guard case .wait(let restarted) = changedInventory else {
            Issue.record("A changed inventory must start a new proof window")
            return
        }
        #expect(restarted.qualifiedPassCount == 1)
        #expect(restarted.inventory == other)

        // A pass over another range continues no window.
        let otherRange = TimelineContinuityRecoveryPolicy.decide(
            previous: previous,
            startCursor: "event-13",
            inventory: one,
            namedFiles: [],
            listedAt: start.advanced(by: .seconds(30)),
            now: start.advanced(by: .seconds(30))
        )
        guard case .wait(let moved) = otherRange else {
            Issue.record("Another start cursor must start a new proof window")
            return
        }
        #expect(moved.qualifiedPassCount == 1)
    }

    static func photo(
        _ id: String, time: Double = 1, tags: [Int] = [3, 1], files: [String] = ["file", "video"]
    ) -> PhotosListEntry {
        PhotosListEntry(linkID: id, captureTime: time, tags: tags, relatedPhotos: files.map { .init(linkID: $0) })
    }

    struct Difference: Sendable {
        let label: String
        /// The first listing holds `a` and `b`.
        let second: [PhotosListEntry]
        let named: Set<String>
        let matches: Bool

        init(_ label: String, _ second: [PhotosListEntry], named: Set<String> = [], matches: Bool) {
            (self.label, self.second, self.named, self.matches) = (label, second, named, matches)
        }
    }

    /// Only an event of the photo itself explains that it comes, goes or has other fields. An event of an attached file
    /// explains that file in the list of the photo and nothing else.
    @Test(arguments: [
        Difference("another page and tag order", [photo("b"), photo("a", tags: [1, 3])], matches: true),
        Difference("a new photo", [photo("a"), photo("b"), photo("c")], matches: false),
        Difference("a new photo, named", [photo("a"), photo("b"), photo("c")], named: ["c"], matches: true),
        Difference(
            "a new photo, its file named", [photo("a"), photo("b"), photo("c")], named: ["file"], matches: false),
        // `h` sorts before `a` and `b`, and `c` after them.
        Difference("an earlier photo", [photo("h"), photo("a"), photo("b")], matches: false),
        Difference("an earlier photo, named", [photo("h"), photo("a"), photo("b")], named: ["h"], matches: true),
        Difference(
            "an earlier photo, its file named", [photo("h"), photo("a"), photo("b")], named: ["file"], matches: false),
        Difference("a missing photo", [photo("b")], matches: false),
        Difference("a missing photo, named", [photo("b")], named: ["a"], matches: true),
        Difference("a missing photo, its file named", [photo("b")], named: ["file", "video"], matches: false),
        Difference("another time", [photo("a", time: 2), photo("b")], matches: false),
        Difference("another time, named", [photo("a", time: 2), photo("b")], named: ["a"], matches: true),
        Difference("another time, its file named", [photo("a", time: 2), photo("b")], named: ["file"], matches: false),
        Difference("other tags", [photo("a", tags: [3]), photo("b")], matches: false),
        Difference("other tags, its file named", [photo("a", tags: [3]), photo("b")], named: ["file"], matches: false),
        Difference("a new file", [photo("a", files: ["new", "file", "video"]), photo("b")], matches: false),
        Difference(
            "a new file, named", [photo("a", files: ["new", "file", "video"]), photo("b")], named: ["new"],
            matches: true),
        Difference("a missing file", [photo("a", files: ["video"]), photo("b")], matches: false),
        Difference(
            "a missing file, named", [photo("a", files: ["video"]), photo("b")], named: ["file"], matches: true),
        Difference(
            "a missing file, the other one named", [photo("a", files: ["video"]), photo("b")], named: ["video"],
            matches: false),
        Difference("another file order", [photo("a", files: ["video", "file"]), photo("b")], matches: false),
    ])
    func anEventMustNameEveryDifferenceBetweenTwoListings(_ difference: Difference) {
        let first = TimelineContinuityInventory(entries: [Self.photo("a"), Self.photo("b")])
        let second = TimelineContinuityInventory(entries: difference.second)
        #expect(
            first.matches(second, namedFiles: difference.named) == difference.matches,
            Comment(rawValue: difference.label))
        #expect(
            second.matches(first, namedFiles: difference.named) == difference.matches, "the order of the listings")
    }

    @Test func remoteEventEvidenceTracksOnlyActiveFilesInThePhotosShare() throws {
        let data = Data(
            #"""
            {
              "Events": [
                {"EventType": 1, "ContextShareID": "photos", "Link": {"LinkID": "new-photo", "Type": 2, "State": 1}},
                {"EventType": 1, "ContextShareID": "other", "Link": {"LinkID": "other-file", "Type": 2, "State": 1}},
                {"EventType": 0, "Link": {"LinkID": "removed", "Type": 2, "State": 0}}
              ],
              "EventID": "event-5", "More": 0, "Refresh": 0
            }
            """#.utf8)
        let page = try JSONDecoder().decode(VolumeEventPage.self, from: data)
        var changes = TimelineRemoteEventChanges(active: ["removed"])

        TimelineRemoteEventVisibilityPolicy.apply(page.events, photosShareID: "photos", to: &changes)

        #expect(changes.active == Set(["new-photo"]))
        #expect(changes.removed == Set(["removed"]))
        #expect(changes.namedFiles == nil, "a range that was not read to its last page explains nothing")
        changes.isWholeRange = true
        #expect(changes.namedFiles == ["new-photo", "removed"])
    }

    @Test func aRemovalInAnotherShareDoesNotRemoveAPhotoFromTheListing() {
        let events = [
            TimelineEventDeltaTests.event(0, "deleted", share: "album"),
            TimelineEventDeltaTests.event(2, "trashed", share: "album", state: 2),
        ]
        var changes = TimelineRemoteEventChanges(active: ["deleted", "trashed"])
        TimelineRemoteEventVisibilityPolicy.apply(events, photosShareID: "photos", to: &changes)
        #expect(changes.active == ["deleted", "trashed"])
        #expect(changes.removed.isEmpty)
    }

    @Test(arguments: [false, true])
    func photoVisibilityUsesTheLastFileStateEvenForOtherEventKinds(trashLast: Bool) {
        let trash = TimelineEventDeltaTests.event(2, "photo", share: "photos", state: 2)
        let active = TimelineEventDeltaTests.event(3, "photo", share: "photos", state: 1)
        var changes = TimelineRemoteEventChanges()
        TimelineRemoteEventVisibilityPolicy.apply(
            trashLast ? [active, trash] : [trash, active], photosShareID: "photos", to: &changes)
        #expect(changes.active == (trashLast ? [] : ["photo"]))
        #expect(changes.removed == (trashLast ? ["photo"] : []))
    }

    @Test func aPhotoMovedToTheTrashCountsAsRemovedUntilItIsRestored() throws {
        let data = Data(
            #"""
            {
              "Events": [
                {"EventType": 1, "ContextShareID": "photos", "Link": {"LinkID": "edited", "Type": 2, "State": 1}},
                {"EventType": 2, "ContextShareID": "photos", "Link": {"LinkID": "earlier", "Type": 2, "State": 2}},
                {"EventType": 2, "ContextShareID": "photos", "Link": {"LinkID": "restored", "Type": 2, "State": 2}},
                {"EventType": 2, "ContextShareID": "photos", "Link": {"LinkID": "restored", "Type": 2, "State": 1}}
              ],
              "EventID": "event-6", "More": 0, "Refresh": 0
            }
            """#.utf8)
        let page = try JSONDecoder().decode(VolumeEventPage.self, from: data)
        var changes = TimelineRemoteEventChanges()

        TimelineRemoteEventVisibilityPolicy.apply(page.events, photosShareID: "photos", to: &changes)

        #expect(changes.active == Set(["edited", "restored"]))
        #expect(changes.removed == Set(["earlier"]), "the listing must not show the trashed photo again")
    }

    @Test func relatedFilesOfATrashedPhotoDoNotHoldTheListingBack() {
        // Evidence of 2026-09-30: an edit replacement trashed the main photo; its original, edit data, and Live Photo
        // video stayed active on the server and never appeared in a listing again.
        typealias Link = TimelineRemoteVisibilityRequirement.Link
        let links: [String: Link] = [
            "original": Link(isActive: true, mainPhotoLinkID: "trashed-edit"),
            "video": Link(isActive: true, mainPhotoLinkID: "trashed-edit"),
            "new-video": Link(isActive: true, mainPhotoLinkID: "new-edit"),
            "new-photo": Link(isActive: true, mainPhotoLinkID: nil),
            "trashed-photo": Link(isActive: false, mainPhotoLinkID: nil, hasExplicitState: true),
        ]
        let mainPhotos: [String: Link] = [
            "trashed-edit": Link(isActive: false, mainPhotoLinkID: nil, hasExplicitState: true),
            "new-edit": Link(isActive: true, mainPhotoLinkID: nil),
        ]
        #expect(TimelineRemoteVisibilityRequirement.mainPhotoLinkIDs(of: links) == ["trashed-edit", "new-edit"])

        let awaited = TimelineRemoteVisibilityRequirement.awaited(
            ["original", "video", "new-video", "new-photo", "trashed-photo", "deleted"], links: links,
            mainPhotos: mainPhotos)

        #expect(awaited == ["new-video", "new-photo"], "only files of active photos can still appear")

        let conflict = Link(isActive: true, mainPhotoLinkID: nil, hasExplicitState: true, trashTime: 123)
        let missing: Set<String> = ["new-photo", "new-video"]
        #expect(
            TimelineRemoteVisibilityRequirement.awaited(
                missing,
                links: ["new-photo": conflict, "new-video": Link(isActive: true, mainPhotoLinkID: "new-edit")],
                mainPhotos: ["new-edit": conflict]) == missing)
    }

    @Test func aRelatedFileWhoseMainPhotoIsGoneForGoodDoesNotHoldTheListingBack() {
        typealias Link = TimelineRemoteVisibilityRequirement.Link
        let links = ["original": Link(isActive: true, mainPhotoLinkID: "deleted-edit")]

        #expect(TimelineRemoteVisibilityRequirement.awaited(["original"], links: links, mainPhotos: [:]).isEmpty)
    }

    @Test func remoteVisibilityFailureUsesTheSharedConvergenceMarker() {
        let error: any Error = TimelineInventoryVisibilityError.remoteChangesNotVisible(1)
        #expect(error is any TimelineInventoryConvergenceError)
    }

    private func timelineItem(nodeID: String, captureTime: TimeInterval) -> PhotoItem {
        PhotoItem(
            uid: PhotoUID(volumeID: "photos-volume", nodeID: nodeID),
            captureTime: Date(timeIntervalSince1970: captureTime),
            mediaType: "image/jpeg"
        )
    }
}

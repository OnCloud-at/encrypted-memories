import Foundation
import PhotosCore
import Testing

@testable import ProtonDriveBackend

/// The rules that decide when the saved library may follow the volume events, and the parts of the check that run
/// without a network: the state, the rounds of reads, the comparison with a listing and the details of a link.
@Suite struct TimelineEventDeltaCheckTests {
    typealias Qualification = TimelineEventDeltaQualification
    typealias Model = TimelineEventDeltaTests
    static let version = "1.2.2 (7)"

    static func state(_ read: StoredMetaValue = .absent) -> Qualification {
        guard let state = Qualification(read: read, appVersion: version) else { preconditionFailure("unreadable") }
        return state
    }

    // MARK: State

    @Test func theDeltaIsAllowedOnlyAfterThreeAgreeingChecksThatSawItsKindsOfChange() {
        var state = Self.state()
        for _ in 0..<(Qualification.requiredMatches - 1) {
            state.recordMatch(kinds: [.added, .changed], hadEvents: true)
            #expect(!state.allows([.added]))
        }
        state.recordMatch(kinds: [.added], hadEvents: true)
        #expect(state.allows([.added, .changed]) && state.allows([]))
        // No agreeing check removed a photo yet.
        #expect(!state.allows([.removed]))
        // The state survives the store as text, and only for the version that wrote it.
        #expect(Self.state(.stored(state.stored ?? "")) == state)
        let other = Qualification(read: .stored(state.stored ?? ""), appVersion: "1.2.3 (8)")
        #expect(other?.allows([]) == false && other?.matches == 0)
    }

    @Test func aCheckWithoutEventsDoesNotCountTowardTheRequiredMatches() {
        var state = Self.state()
        for _ in 0..<Qualification.requiredMatches { state.recordMatch(kinds: [], hadEvents: false) }
        #expect(!state.allows([]) && state.matches == 0 && state.checks == Qualification.requiredMatches)
    }

    @Test func oneDisagreementTurnsTheDeltaOffUntilTheNextVersionAndCountsItsKinds() {
        var state = Self.state()
        for _ in 0..<Qualification.requiredMatches { state.recordMatch(kinds: [.added], hadEvents: true) }
        state.recordMismatch(kinds: [.changed, .removed])
        #expect(state.isOff && !state.allows([]) && !state.mayCheck)
        #expect(state.mismatchedKinds == ["changed": 1, "removed": 1])
        let stored = Self.state(.stored(state.stored ?? ""))
        #expect(stored.isOff && stored.mismatches == 1)
        #expect(!Self.state().isOff)
    }

    @Test func checksStopAfterTheLimitUnlessTheDeltaIsAllowed() {
        var unqualified = Self.state()
        for _ in 0..<(Qualification.maximumChecks - 1) { unqualified.recordFallback(reason: "burstInvolved") }
        #expect(unqualified.mayCheck)
        unqualified.recordFallback(reason: "burstInvolved")
        #expect(!unqualified.mayCheck)
        // An account that qualified keeps checking beyond the limit: the checks are how the delta stays honest.
        var qualified = Self.state()
        for _ in 0..<Qualification.requiredMatches { qualified.recordMatch(kinds: [.added], hadEvents: true) }
        for _ in 0..<Qualification.maximumChecks { qualified.recordFallback(reason: "burstInvolved") }
        #expect(qualified.mayCheck && qualified.allows([.added]))
    }

    @Test func aDetailsRouteWithoutTheMainPhotoFieldStopsTheChecksAtOnce() {
        var state = Self.state()
        state.recordFallback(reason: TimelineEventDelta.Fallback.roleUnknown.rawValue)
        #expect(state.roleFieldMissing && !state.mayCheck)
        // The next version starts again.
        #expect(Qualification(read: .stored(state.stored ?? ""), appVersion: "1.2.3 (8)")?.roleFieldMissing == false)
    }

    enum ReadCase: String, CaseIterable, Sendable {
        case unreadable, garbage, noVersion, missingFields, negativeChecks, negativeAttempts, negativeMatches
        case negativeMismatches
    }

    static func stateText(
        version: String = version, checks: Int = 0, attempts: Int = 0, matches: Int = 0, mismatches: Int = 0
    ) -> String {
        #"{"appVersion":"\#(version)","checks":\#(checks),"attempts":\#(attempts),"matches":\#(matches),"#
            + #""mismatches":\#(mismatches),"matchedKinds":{},"mismatchedKinds":{},"roleFieldMissing":false}"#
    }

    @Test(arguments: ReadCase.allCases) func aStateThatTheStoreCannotSayGivesNoCheck(_ item: ReadCase) {
        func text(checks: Int = 0, attempts: Int = 0, matches: Int = 0, mismatches: Int = 0) -> String {
            Self.stateText(checks: checks, attempts: attempts, matches: matches, mismatches: mismatches)
        }
        let read: StoredMetaValue =
            switch item {
            case .unreadable: .unreadable
            case .garbage: .stored("not a state")
            case .noVersion: .stored(#"{"matches":1}"#)
            case .missingFields: .stored(#"{"appVersion":"\#(Self.version)","matches":1}"#)
            case .negativeChecks: .stored(text(checks: -1))
            case .negativeAttempts: .stored(text(attempts: -1))
            case .negativeMatches: .stored(text(matches: -1))
            case .negativeMismatches: .stored(text(mismatches: -1))
            }
        #expect(Qualification(read: read, appVersion: Self.version) == nil)
        // The same texts without the fault read as a state.
        #expect(Qualification(read: .stored(text()), appVersion: Self.version) != nil)
    }

    @Test func anInterruptedComparisonDisablesChecksForItsVersion() throws {
        var state = Self.state()
        for _ in 0..<3 { state.recordMatch(kinds: [.added], hadEvents: true) }
        try #require(state.allows([.added]))
        state.beginAttempt()
        let text = try #require(state.stored)
        let reopened = Self.state(.stored(text))
        #expect(!reopened.allows([.added]))
        #expect(!reopened.mayCheck)
        #expect(Qualification(read: .stored(text), appVersion: "next")?.mayCheck == true)
    }

    @Test func aStateThatAnEarlierBuildOfTheSameVersionWroteStillReads() {
        // Every local build has the same version string; a field added later must not make the stored state unreadable.
        let early =
            #"{"appVersion":"\#(Self.version)","checks":4,"matches":3,"mismatches":0}"#
        let state = Qualification(read: .stored(early), appVersion: Self.version)
        #expect(state?.checks == 4 && state?.matches == 3 && state?.attempts == 0)
        #expect(state?.roleFieldMissing == false && state?.matchedKinds.isEmpty == true)
        #expect(state?.mismatchedKinds.isEmpty == true)
    }

    @Test func aStateOfAnotherVersionStartsAtZeroWhateverFieldsItHas() {
        // A later version may change the fields of the state, and may have stored a count that this one rejects.
        let other = #"{"appVersion":"1.2.3 (8)","somethingNew":[1,2],"matches":-5,"mismatches":4}"#
        let state = Qualification(read: .stored(other), appVersion: Self.version)
        #expect(state == Self.state())
        #expect(state?.isOff == false)
    }

    @Test func attemptsAreBoundedWhateverTheirEndUnlessTheDeltaIsAllowed() {
        var state = Self.state()
        for _ in 0..<(Qualification.maximumAttempts - 1) { state.recordAttempt() }
        #expect(state.mayCheck)
        state.recordAttempt()
        #expect(!state.mayCheck && state.attempts == Qualification.maximumAttempts && state.checks == 0)
        var qualified = Self.state()
        for _ in 0..<Qualification.requiredMatches { qualified.recordMatch(kinds: [.added], hadEvents: true) }
        for _ in 0..<Qualification.maximumAttempts { qualified.recordAttempt() }
        #expect(qualified.mayCheck)
        #expect(Self.state(.stored(state.stored ?? "")).attempts == Qualification.maximumAttempts)
    }

    @Test func theKindsOfAChangeComeFromTheSavedAndThePlannedLibrary() {
        func item(_ id: String, _ time: Double) -> PhotoItem {
            PhotoItem(
                uid: PhotoUID(volumeID: "v", nodeID: id), captureTime: Date(timeIntervalSince1970: time),
                mediaType: "image/jpeg")
        }
        let saved = [item("a", 1), item("b", 2)]
        let before = TimelineEventDelta.byUID(saved)
        func kinds(_ planned: [PhotoItem]) -> Set<Qualification.ChangeKind> {
            Qualification.kinds(from: before, to: TimelineEventDelta.byUID(planned))
        }
        #expect(kinds(saved).isEmpty)
        #expect(kinds(saved + [item("c", 3)]) == [.added])
        #expect(kinds([item("a", 1)]) == [.removed])
        #expect(kinds([item("a", 1), item("b", 5)]) == [.changed])
    }

    @Test func theStoreSaysWhatItHoldsAndWhenItCannotSay() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("library.sqlite")
        let store = try #require(TimelineMetadataStore(url: url))
        #expect(store.eventDeltaQualification() == .absent)
        #expect(store.setEventDeltaQualification("state"))
        let reopened = try #require(TimelineMetadataStore(url: url))
        #expect(reopened.eventDeltaQualification() == .stored("state"))
        reopened.close()
        #expect(reopened.eventDeltaQualification() == .unreadable)
    }

    // MARK: Reads

    @Test func aRelatedChangeResolvesInTheRoundsThatThePlannerNeeds() async throws {
        var server = Model.server(
            .init(id: "m", kind: .main, captureTime: 10, tags: [3], related: ["m-v"]),
            .init(id: "m-v", kind: .related(of: "m"), captureTime: 10, mimeType: "video/quicktime"))
        let saved = Model.listed(server, evidence: [:])
        server.links["m"]?.captureTime = 99
        let links = server.links
        let reads = Calls()
        let resolution = try await TimelineEventDelta.resolve(
            Model.inputs(saved, [Model.event(2, "m-v")]),
            readFacts: { ids in
                reads.note()
                return ids.compactMap { links[$0].map(Model.facts(of:)) }
            },
            readMotions: { asked in
                reads.note()
                return asked.mapValues { _ in .video("m-v") }
            })
        guard case .apply(let sections) = resolution else {
            Issue.record("The changed photo must produce an update")
            return
        }
        #expect(sections.flatMap(\.items) == Model.listed(server, evidence: [:]))
        #expect(reads.total == TimelineEventDelta.maximumRounds, "the changed link, its main photo, the video")
    }

    @Test func aLinkThatTheServerDoesNotReturnEndsInTheListing() async throws {
        let saved = Model.listed(Model.server(Model.plainA), evidence: [:])
        let resolution = try await TimelineEventDelta.resolve(
            Model.inputs(saved, [Model.event(2, "a")]), readFacts: { _ in [] }, readMotions: { _ in [:] })
        guard case .fallback(let reason) = resolution else {
            Issue.record("An omitted link must require a listing")
            return
        }
        #expect(reason == TimelineEventDelta.Fallback.linkFactMissing.rawValue)
    }

    @Test func theSavedVideosOfLivePhotosHoldWhileTheyAreStillRelatedFiles() {
        let live = PhotoItem(
            uid: PhotoUID(volumeID: "v", nodeID: "l"), captureTime: Date(timeIntervalSince1970: 1),
            mediaType: "image/jpeg", isLivePhoto: true, isLoopingLivePhoto: true, relatedVideoID: "l-v")
        let plain = PhotoItem(
            uid: PhotoUID(volumeID: "v", nodeID: "p"), captureTime: Date(timeIntervalSince1970: 2),
            mediaType: "image/jpeg")
        let held = TimelineEventDelta.storedMotions(
            asked: ["l": ["l-v"], "p": ["p-v"], "x": ["x-v"]], saved: [live, plain])
        #expect(held == ["l": .loopingVideo("l-v")])
        // A video that is no longer a related file, or a photo without a saved video, is read again.
        #expect(TimelineEventDelta.storedMotions(asked: ["l": ["other"]], saved: [live]).isEmpty)
    }

    @Test func theComparisonFindsEveryFieldThatALoadKeeps() {
        let uid = PhotoUID(volumeID: "v", nodeID: "a")
        let base = PhotoItem(uid: uid, captureTime: Date(timeIntervalSince1970: 10), mediaType: "image/jpeg")
        func agrees(_ items: [PhotoItem]) -> Bool {
            let normalized = TimelineEventDelta.normalizedByUID(items, mediaTypeEvidence: [:])
            return TimelineEventDelta.agrees(normalized, with: [base], mediaTypeEvidence: [:])
        }
        // Durations are not part of a listing; the saved library may carry them.
        let withDuration = PhotoItem(
            uid: uid, captureTime: base.captureTime, mediaType: "image/jpeg", durationSeconds: 3)
        #expect(agrees([withDuration]))
        let changes = [
            PhotoItem(uid: uid, captureTime: Date(timeIntervalSince1970: 11), mediaType: "image/jpeg"),
            PhotoItem(uid: uid, captureTime: base.captureTime, mediaType: "image/jpeg", tags: [.favorites]),
            PhotoItem(
                uid: uid, captureTime: base.captureTime, mediaType: "image/jpeg", isLivePhoto: true,
                relatedVideoID: "v"),
        ]
        for changed in changes {
            #expect(!agrees([changed]))
        }
        let other = PhotoItem(
            uid: PhotoUID(volumeID: "v", nodeID: "b"), captureTime: base.captureTime, mediaType: "image/jpeg")
        #expect(!agrees([base, other]))
    }

    @Test(arguments: [
        (#""Photo":{"MainPhotoLinkID":null,"CaptureTime":1,"Tags":[],"RelatedPhotosLinkIDs":[]}"#, "main"),
        (#""Photo":{"MainPhotoLinkID":"m","CaptureTime":1,"Tags":[],"RelatedPhotosLinkIDs":[]}"#, "related"),
        (#""Photo":{"CaptureTime":1,"Tags":[],"RelatedPhotosLinkIDs":[]}"#, "unknown"),
        (#""Photo":null"#, "unknown"),
    ])
    func theDetailsNameTheRoleOnlyWhenTheyCarryTheMainPhotoField(photo: String, role: String) throws {
        let json = #"{"Link":{"LinkID":"a","ParentLinkID":"root","State":1,"Type":2},"# + photo + "}"
        let facts = TimelineEventDelta.LinkFacts(
            try JSONDecoder().decode(AlbumPhotoMetadata.self, from: Data(json.utf8)))
        let expected: TimelineEventDelta.Role =
            switch role {
            case "main": .main
            case "related": .related(of: "m")
            default: .unknown
            }
        #expect(facts.role == expected && facts.parentLinkID == "root" && facts.state == 1 && facts.type == 2)
    }

    // MARK: The check

    typealias Probe = TimelineEventDeltaCursorProbe

    @Test(arguments: [
        (Probe(cursor: "c"), false), (Probe(cursor: "d"), true), (Probe(cursor: nil), true),
        (Probe(cursor: "c", scopeAccessLost: true), true),
        (Probe(cursor: "c", requiresAuthoritativeRefresh: true), true),
    ])
    func aProbeThatDoesNotEndAtTheCursorMakesTheCheckWorthless(probe: Probe, moved: Bool) {
        #expect(probe.moved(from: "c") == moved)
    }

    /// The input of a check: the library of `before` was saved, the listing gave the library of `after`, and `events`
    /// are the events between them. The check ends at `Model.cursor`.
    static func checkInput(
        before: Model.Server, after: Model.Server, events: [VolumeEventPage.Item]
    ) -> TimelineEventDeltaCheckInput {
        let saved = Model.listed(before, evidence: [:])
        let token = TimelineInventoryValidationTokenPolicy.persistedToken(remoteEventToken: "event-8")
        let input = TimelineEventDeltaCheckInput.prepare(
            listed: Model.listed(after, evidence: [:]), pages: Model.pages(events), cachedEventToken: "event-8",
            startEventToken: Model.cursor, endEventToken: Model.cursor,
            scope: .init(volumeID: Model.volume, photosShareID: Model.share, photosRootLinkID: Model.root),
            conditions: .init(), mediaTypeEvidence: [:], mayReadMotions: true, qualification: state(),
            storedValidationToken: { token }, motionRuleIsCurrent: { true }, savedItems: { saved })
        guard let input else { preconditionFailure("the check input was not prepared") }
        return input
    }

    final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func note() { lock.withLock { count += 1 } }
        var total: Int { lock.withLock { count } }
    }

    @Test func aCheckThatAgreesCountsItsKindsAndEvents() async throws {
        let before = Model.server(Model.plainA)
        var after = before
        after.links["b"] = .init(id: "b", kind: .main, captureTime: 20)
        let input = Self.checkInput(before: before, after: after, events: [Model.event(1, "b")])
        let links = after.links
        let outcome = try await input.perform(
            readFacts: { ids in ids.compactMap { links[$0].map(Model.facts(of:)) } }, readMotions: { _ in [:] },
            probeCursor: { Probe(cursor: Model.cursor) })
        #expect(outcome == .compared(agrees: true, kinds: [.added], hadEvents: true))
    }

    #if DEBUG
        @Test func aLibraryUpdateSortsItsInventoryOnce() async throws {
            let before = Model.server(Model.plainA)
            var after = before
            after.links["b"] = .init(id: "b", kind: .main, captureTime: 20)
            let input = Self.checkInput(before: before, after: after, events: [Model.event(1, "b")])
            let links = after.links
            let sorts = Calls()
            let update = try await TimelineLocalRebuild.$didSort.withValue(
                { sorts.note() },
                operation: {
                    try await input.update(
                        readFacts: { ids in ids.compactMap { links[$0].map(Model.facts(of:)) } },
                        readMotions: { _ in [:] })
                })
            guard case .items(_, let sections, let kinds) = update else {
                Issue.record("The changed photo must produce an update")
                return
            }
            #expect(sections.flatMap(\.items) == Model.listed(after, evidence: [:]))
            #expect(kinds == [.added])
            #expect(sorts.total == 1)
        }
    #endif

    @Test func aCheckThatDisagreesWithTheListingSaysSo() async throws {
        let before = Model.server(Model.plainA)
        var after = before
        after.links["b"] = .init(id: "b", kind: .main, captureTime: 20)
        // The listing shows the photo with another capture time than the details of the same link.
        var listing = after
        listing.links["b"]?.captureTime = 21
        let input = Self.checkInput(before: before, after: listing, events: [Model.event(1, "b")])
        let links = after.links
        let outcome = try await input.perform(
            readFacts: { ids in ids.compactMap { links[$0].map(Model.facts(of:)) } }, readMotions: { _ in [:] },
            probeCursor: { Probe(cursor: Model.cursor) })
        #expect(outcome == .compared(agrees: false, kinds: [.added], hadEvents: true))
    }

    @Test func aVideoThatTheUpdateReadsDifferentlyIsADisagreement() async throws {
        let before = Model.server(Model.plainA)
        var after = before
        after.links["l"] = .init(id: "l", kind: .main, captureTime: 20, tags: [3], related: ["l-v"])
        after.links["l-v"] = .init(id: "l-v", kind: .related(of: "l"), captureTime: 20, mimeType: "video/quicktime")
        let input = Self.checkInput(before: before, after: after, events: [Model.event(1, "l-v"), Model.event(1, "l")])
        let links = after.links
        // The listing found the video. A read that does not find it shows a Live Photo without a video.
        let outcome = try await input.perform(
            readFacts: { ids in ids.compactMap { links[$0].map(Model.facts(of:)) } },
            readMotions: { asked in asked.mapValues { _ in .unknown } },
            probeCursor: { Probe(cursor: Model.cursor) })
        #expect(outcome == .compared(agrees: false, kinds: [.added], hadEvents: true))
    }

    @Test func aCheckOverAnEmptyRangeSaysItHadNoEvents() async throws {
        let server = Model.server(Model.plainA)
        let input = Self.checkInput(before: server, after: server, events: [])
        let outcome = try await input.perform(
            readFacts: { _ in [] }, readMotions: { _ in [:] }, probeCursor: { Probe(cursor: Model.cursor) })
        #expect(outcome == .compared(agrees: true, kinds: [], hadEvents: false))
    }

    @Test func aMovedCursorDiscardsTheComparison() async throws {
        let before = Model.server(Model.plainA)
        var after = before
        after.links["b"] = .init(id: "b", kind: .main, captureTime: 20)
        let input = Self.checkInput(before: before, after: after, events: [Model.event(1, "b")])
        let links = after.links
        let outcome = try await input.perform(
            readFacts: { ids in ids.compactMap { links[$0].map(Model.facts(of:)) } }, readMotions: { _ in [:] },
            probeCursor: { Probe(cursor: "event-10") })
        #expect(outcome == .cursorMoved)
    }

    @Test func aReasonToListNeedsNoProbe() async throws {
        let before = Model.server(Model.plainA)
        let input = Self.checkInput(before: before, after: before, events: [Model.event(99, "a")])
        let probes = Calls()
        let outcome = try await input.perform(
            readFacts: { _ in [] }, readMotions: { _ in [:] },
            probeCursor: {
                probes.note()
                return Probe(cursor: Model.cursor)
            })
        #expect(outcome == .fallback(TimelineEventDelta.Fallback.unhandledEventKind.rawValue))
        #expect(probes.total == 0)
    }

    // MARK: Whether a load starts a check

    enum PrepareCase: String, CaseIterable, Sendable {
        case checks, off, spent, attemptsSpent, roleMissing, unreadableState, cursorMovedDuringTheLoad, localFact
        case noPage
        case otherLibrary, otherMotionRule, unreadableLibrary
    }

    @Test(arguments: PrepareCase.allCases) func theCheckRunsOnlyWithTheLibraryOfItsEvents(_ item: PrepareCase) {
        var qualification: Qualification? = Self.state()
        switch item {
        case .off: qualification?.recordMismatch(kinds: [])
        case .spent: for _ in 0..<Qualification.maximumChecks { qualification?.recordFallback(reason: "burstInvolved") }
        case .attemptsSpent: for _ in 0..<Qualification.maximumAttempts { qualification?.recordAttempt() }
        case .roleMissing: qualification?.recordFallback(reason: TimelineEventDelta.Fallback.roleUnknown.rawValue)
        case .unreadableState: qualification = Qualification(read: .unreadable, appVersion: Self.version)
        default: break
        }
        var conditions = TimelineEventDelta.Conditions()
        if item == .localFact { conditions.hasPendingLocalUploads = true }
        let saved = Model.listed(Model.server(Model.plainA), evidence: [:])
        var libraryReads = 0
        let input = TimelineEventDeltaCheckInput.prepare(
            listed: saved, pages: item == .noPage ? [] : Model.pages([Model.event(2, "a")]),
            cachedEventToken: "event-8", startEventToken: Model.cursor,
            endEventToken: item == .cursorMovedDuringTheLoad ? "event-10" : Model.cursor,
            scope: .init(volumeID: Model.volume, photosShareID: Model.share, photosRootLinkID: Model.root),
            conditions: conditions, mediaTypeEvidence: [:], mayReadMotions: true, qualification: qualification,
            storedValidationToken: {
                TimelineInventoryValidationTokenPolicy.persistedToken(
                    remoteEventToken: item == .otherLibrary ? "event-7" : "event-8")
            },
            motionRuleIsCurrent: { item != .otherMotionRule },
            savedItems: {
                libraryReads += 1
                return item == .unreadableLibrary ? nil : saved
            })
        #expect((input != nil) == (item == .checks))
        #expect(input?.plan.saved == (item == .checks ? saved : nil))
        // The saved library is read only when every other fact allows the check.
        #expect(libraryReads == ([.checks, .unreadableLibrary].contains(item) ? 1 : 0))
    }
}

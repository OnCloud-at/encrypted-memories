import Foundation
import PhotosCore
import Testing

@testable import ProtonDriveBackend

/// The planner is checked against a model of the server. The model lists its library the way a listing does, and the
/// events that its changes produce go through the planner. An accepted plan must give the items of the listing of the
/// changed library. No clock and no network are used: the model answers every read of the planner at once.
@Suite struct TimelineEventDeltaTests {
    // MARK: Server model

    struct Link: Equatable {
        enum Kind: Equatable {
            case main
            case related(of: String)
        }
        var id: String
        var kind: Kind
        var state = 1
        var share = "photos"
        var captureTime: Double
        var tags: [Int] = []
        /// The related files of a main photo, in listing order.
        var related: [String] = []
        var mimeType = "image/jpeg"
    }

    struct Server: Equatable {
        var links: [String: Link] = [:]

        var mains: [Link] {
            links.values.filter {
                if case .main = $0.kind { return $0.state == 1 && $0.share == "photos" }
                return false
            }
        }

        var mimeTypes: [String: String] { links.mapValues(\.mimeType) }
    }

    static let volume = "v"
    static let share = "photos"
    static let root = "root"

    static func motion(of related: [String], in server: Server) -> LivePhotoMotion {
        LivePhotoMotionLinks.motion(among: related, mimeTypes: server.mimeTypes, names: [:])
    }

    /// The items that a listing of `server` gives, as the app builds them.
    static func listed(_ server: Server, evidence: [String: String]) -> [PhotoItem] {
        let entries = server.mains.map { link in
            PhotosListEntry(
                linkID: link.id, captureTime: link.captureTime, tags: link.tags,
                relatedPhotos: link.related.map { PhotosListEntry.Related(linkID: $0) })
        }
        var motions: [String: LivePhotoMotion] = [:]
        for entry in entries where entry.isLivePhoto {
            motions[entry.linkID] = motion(of: entry.relatedLinkIDs, in: server)
        }
        let sections = DriveSDKBridge.group(
            entries, volumeID: volume, mediaTypeOverrides: evidence, motions: motions, sectionID: "all")
        return TimelineLocalRebuild.sections(from: sections.flatMap(\.items), mediaTypeEvidence: evidence)
            .flatMap(\.items)
    }

    static func facts(of link: Link) -> TimelineEventDelta.LinkFacts {
        switch link.kind {
        case .main:
            return .init(
                linkID: link.id, state: link.state, role: .main, parentLinkID: root, captureTime: link.captureTime,
                tags: link.tags, relatedLinkIDs: link.related)
        case .related(let main):
            return .init(linkID: link.id, state: link.state, role: .related(of: main), parentLinkID: root)
        }
    }

    static func event(
        _ type: Int, _ id: String, share: String? = share, state: Int? = 1, linkType: Int? = 2
    ) -> VolumeEventPage.Item {
        var link = "\"LinkID\":\"\(id)\""
        if let linkType { link += ",\"Type\":\(linkType)" }
        if let state { link += ",\"State\":\(state)" }
        var body = "{\"EventType\":\(type),\"Link\":{\(link)}"
        if let share { body += ",\"ContextShareID\":\"\(share)\"" }
        body += "}"
        // The fixture is a constant shape; a decoding failure is a defect of the test.
        return try! JSONDecoder().decode(VolumeEventPage.Item.self, from: Data(body.utf8))
    }

    static let cursor = "event-9"

    /// The feed of `events` over `count` pages, the last of which ends at `cursor`.
    static func pages(_ events: [VolumeEventPage.Item], count: Int = 1) -> [VolumeEventPage] {
        let size = max(1, (events.count + count - 1) / count)
        var chunks = stride(from: 0, to: events.count, by: size).map {
            Array(events[$0..<min($0 + size, events.count)])
        }
        while chunks.count < count { chunks.append([]) }
        return chunks.enumerated().map { index, chunk in
            let last = index == chunks.count - 1
            return VolumeEventPage(
                events: chunk, eventID: last ? cursor : "event-page-\(index)", hasMore: !last, requiresRefresh: false)
        }
    }

    static func inputs(_ saved: [PhotoItem], _ events: [VolumeEventPage.Item]) -> TimelineEventDelta.Inputs {
        TimelineEventDelta.Inputs(
            volumeID: volume, photosShareID: share, photosRootLinkID: root, saved: saved, pages: pages(events),
            cursor: cursor)
    }

    /// Reads the planner's needs from `server` until it settles. Returns the outcome and the number of needs rounds.
    static func settle(
        saved: [PhotoItem], events: [VolumeEventPage.Item], server: Server, evidence: [String: String] = [:],
        pageCount: Int = 1
    ) -> (TimelineEventDelta.Outcome, rounds: Int) {
        var inputs = Self.inputs(saved, events)
        inputs.pages = pages(events, count: pageCount)
        inputs.mediaTypeEvidence = evidence
        var rounds = 0
        while true {
            let outcome = TimelineEventDelta.plan(inputs)
            guard case .needs(let needs) = outcome else { return (outcome, rounds) }
            rounds += 1
            if rounds > TimelineEventDelta.maximumRounds { return (outcome, rounds) }
            for id in needs.facts {
                if let link = server.links[id] { inputs.facts[id] = facts(of: link) } else { inputs.omitted.insert(id) }
            }
            for (main, related) in needs.motions { inputs.motions[main] = motion(of: related, in: server) }
        }
    }

    // MARK: Generated change sequences

    struct Random {
        var state: UInt64
        mutating func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
    }

    /// One library with plain photos, favorites, videos, Live Photos with one video and with a video and adjustment
    /// data, and one series.
    static func initialServer(_ random: inout Random) -> Server {
        var server = Server()
        for index in 0..<(6 + random.next(6)) {
            let id = "p\(index)"
            var link = Link(id: id, kind: .main, captureTime: Double(1_000 + random.next(500)))
            switch random.next(5) {
            case 0: link.tags = [0]
            case 1: link.tags = [2]
            case 2:
                link.tags = [3]
                link.related = ["\(id)-v"]
                server.links["\(id)-v"] = Link(
                    id: "\(id)-v", kind: .related(of: id), captureTime: link.captureTime, mimeType: "video/quicktime")
            case 3:
                link.tags = [3]
                link.related = ["\(id)-d", "\(id)-v"]
                server.links["\(id)-d"] = Link(
                    id: "\(id)-d", kind: .related(of: id), captureTime: link.captureTime, mimeType: "application/plist")
                server.links["\(id)-v"] = Link(
                    id: "\(id)-v", kind: .related(of: id), captureTime: link.captureTime, mimeType: "video/quicktime")
            default: break
            }
            server.links[id] = link
        }
        let frames = ["s0", "s1"]
        for (offset, id) in frames.enumerated() {
            server.links[id] = Link(
                id: id, kind: .main, captureTime: 2_000 + Double(offset), tags: [7],
                related: frames.filter { $0 != id })
        }
        return server
    }

    enum Operation: CaseIterable {
        case addPlain, addLive, deleteMain, trashMain, restoreMain, editCapture, changeTags
        case addRelatedToPlain, deleteDiscardableRelated, duplicateLastEvent, addDraft, savedPhotoBecomesRelated
    }

    /// Applies one change to `server` and returns the events that it produces, as the server sends them.
    static func apply(
        _ operation: Operation, to server: inout Server, random: inout Random, counter: Int,
        last: [VolumeEventPage.Item]
    ) -> [VolumeEventPage.Item] {
        let plainMains = server.links.values.filter {
            if case .main = $0.kind { return !$0.id.hasPrefix("s") }
            return false
        }.map(\.id).sorted()
        func pick(_ ids: [String]) -> String? { ids.isEmpty ? nil : ids[random.next(ids.count)] }
        switch operation {
        case .addPlain:
            let id = "n\(counter)"
            server.links[id] = Link(
                id: id, kind: .main, captureTime: Double(1_000 + random.next(900)), tags: random.next(2) == 0 ? [] : [0]
            )
            return [event(1, id)]
        case .addLive:
            let id = "n\(counter)"
            server.links[id] = Link(
                id: id, kind: .main, captureTime: Double(1_000 + random.next(900)), tags: [3], related: ["\(id)-v"])
            server.links["\(id)-v"] = Link(
                id: "\(id)-v", kind: .related(of: id), captureTime: 1, mimeType: "video/quicktime")
            return [event(1, "\(id)-v"), event(1, id)]
        case .deleteMain:
            guard let id = pick(plainMains), let link = server.links[id] else { return [] }
            server.links[id] = nil
            for related in link.related { server.links[related] = nil }
            return link.related.map { event(0, $0, share: nil, state: nil, linkType: nil) }
                + [event(0, id, share: nil, state: nil, linkType: nil)]
        case .trashMain:
            guard let id = pick(plainMains) else { return [] }
            server.links[id]?.state = 2
            return [event(2, id, state: 2)]
        case .restoreMain:
            let trashed = plainMains.filter { server.links[$0]?.state == 2 }
            guard let id = pick(trashed) else { return [] }
            server.links[id]?.state = 1
            return [event(2, id)]
        case .editCapture:
            guard let id = pick(plainMains) else { return [] }
            server.links[id]?.captureTime += Double(1 + random.next(50))
            return [event(2, id, state: server.links[id]?.state)]
        case .changeTags:
            let ids = plainMains.filter { server.links[$0]?.tags.contains(3) == false }
            guard let id = pick(ids) else { return [] }
            server.links[id]?.tags = random.next(2) == 0 ? [1] : [0, 2]
            return [event(2, id, state: server.links[id]?.state)]
        case .addRelatedToPlain:
            let ids = plainMains.filter { server.links[$0]?.tags.contains(3) == false }
            guard let id = pick(ids) else { return [] }
            let related = "r\(counter)"
            server.links[related] = Link(id: related, kind: .related(of: id), captureTime: 1, mimeType: "image/heic")
            server.links[id]?.related.append(related)
            return [event(1, related)]
        case .deleteDiscardableRelated:
            let ids = plainMains.filter { server.links[$0]?.related.first?.hasSuffix("-d") == true }
            guard let id = pick(ids), let discard = server.links[id]?.related.first else { return [] }
            server.links[discard] = nil
            server.links[id]?.related.removeFirst()
            return [event(0, discard, share: nil, state: nil, linkType: nil)]
        case .duplicateLastEvent:
            return last.last.map { [$0] } ?? []
        case .addDraft:
            // An upload that has not finished is no photo of the listing.
            let id = "u\(counter)"
            server.links[id] = Link(id: id, kind: .main, state: 0, captureTime: 1)
            return [event(1, id, state: 0)]
        case .savedPhotoBecomesRelated:
            // Another client attaches a plain photo to another photo, for example as the original of an edit.
            let ids = plainMains.filter { server.links[$0]?.tags.isEmpty == true && server.links[$0]?.state == 1 }
            guard ids.count >= 2, let id = pick(ids), let main = pick(ids.filter { $0 != id }) else { return [] }
            server.links[id]?.kind = .related(of: main)
            server.links[main]?.related.append(id)
            return [event(2, id)]
        }
    }

    static func evidence(_ random: inout Random, _ server: Server) -> [String: String] {
        var result: [String: String] = [:]
        for link in server.mains where random.next(4) == 0 { result[link.id] = "video/quicktime" }
        return result
    }

    @Test func aDeltaGivesTheItemsOfTheListingOfTheChangedLibrary() {
        var applied = 0
        for seed in 1...120 {
            var random = Random(state: UInt64(seed))
            var server = Self.initialServer(&random)
            let evidence = Self.evidence(&random, server)
            let saved = Self.listed(server, evidence: evidence)
            var events: [VolumeEventPage.Item] = []
            for step in 0..<(1 + random.next(6)) {
                let operation = Operation.allCases[random.next(Operation.allCases.count)]
                events += Self.apply(operation, to: &server, random: &random, counter: step, last: events)
            }
            let (outcome, _) = Self.settle(
                saved: saved, events: events, server: server, evidence: evidence, pageCount: 1 + random.next(3))
            switch outcome {
            case .apply(let sections):
                applied += 1
                #expect(sections.flatMap(\.items) == Self.listed(server, evidence: evidence), "seed \(seed)")
            case .fallback, .needs:
                // Without a plan the caller lists, which is the listing by definition. A plan that needs more rounds
                // than the limit is a fallback, too. The model sends edits and tag changes as update events (2); that
                // is a model, not a proof of what the server sends.
                continue
            }
        }
        // The planner must accept most of these sequences, or the equality above proves nothing. A delete of a related
        // file that the saved library does not name lists, so fewer sequences apply than without that rule.
        #expect(applied >= 60)
    }

    // MARK: Single cases

    static func server(_ links: Link...) -> Server {
        var server = Server()
        for link in links { server.links[link.id] = link }
        return server
    }

    static let plainA = Link(id: "a", kind: .main, captureTime: 10)

    static func items(of outcome: TimelineEventDelta.Outcome) -> [PhotoItem]? {
        guard case .apply(let sections) = outcome else { return nil }
        return sections.flatMap(\.items)
    }

    static func reason(of outcome: TimelineEventDelta.Outcome) -> TimelineEventDelta.Fallback? {
        guard case .fallback(let reason) = outcome else { return nil }
        return reason
    }

    @Test func aDeleteOfALinkThatNoSavedPhotoNamesListsTheWholeLibrary() {
        let server = Self.server(Self.plainA)
        let saved = Self.listed(server, evidence: [:])
        let events = [Self.event(0, "gone", share: nil, state: nil, linkType: nil)]
        let outcome = Self.settle(saved: saved, events: events, server: server).0
        #expect(Self.reason(of: outcome) == .deleteOfUnknownLink)
    }

    @Test func aMainPhotoThatIsRemovedLeavesAndEveryOtherPhotoStays() {
        var server = Self.server(
            Link(id: "a", kind: .main, captureTime: 10), Link(id: "b", kind: .main, captureTime: 11),
            Link(id: "c", kind: .main, captureTime: 12))
        let saved = Self.listed(server, evidence: [:])
        server.links["b"] = nil
        let events = [Self.event(0, "b", share: nil, state: nil, linkType: nil)]
        let items = Self.items(of: Self.settle(saved: saved, events: events, server: server).0)
        #expect(items?.map(\.uid.nodeID).sorted() == ["a", "c"])
    }

    @Test func removalsNeedNoReadOfTheRemovedLinks() {
        let saved = Self.listed(
            Self.server(Self.plainA, Link(id: "b", kind: .main, captureTime: 11)), evidence: [:])
        // Without any details at hand: a delete and a move to the trash remove their photos at once.
        let outcome = TimelineEventDelta.plan(
            Self.inputs(
                saved, [Self.event(0, "a", share: nil, state: nil, linkType: nil), Self.event(2, "b", state: 2)]))
        #expect(Self.items(of: outcome)?.isEmpty == true)
    }

    @Test func aDeleteAsThePublishedSchemaGivesItRemovesASavedPhotoOnly() throws {
        let saved = Self.listed(Self.server(Self.plainA), evidence: [:])
        func delete(_ id: String) throws -> TimelineEventDelta.Outcome {
            let json = #"""
                {"Code":1000,"EventID":"event-9","More":0,"Refresh":0,"Events":[
                {"EventID":"event-9","EventType":0,"CreateTime":1,"Link":{"LinkID":"\#(id)"},"ContextShareID":null}]}
                """#
            var inputs = Self.inputs(saved, [])
            inputs.pages = [try JSONDecoder().decode(VolumeEventPage.self, from: Data(json.utf8))]
            return TimelineEventDelta.plan(inputs)
        }
        #expect(Self.items(of: try delete("a"))?.isEmpty == true)
        // The same event for a link that the library does not hold can be a folder or an album.
        guard case .fallback(.deleteOfUnknownLink) = try delete("folder-1") else {
            Issue.record("a delete of an unknown link did not list")
            return
        }
    }

    @Test func aNewPhotoDeletedInTheSameFeedStillNeedsAListing() {
        let server = Self.server(Self.plainA)
        let saved = Self.listed(server, evidence: [:])
        let events = [Self.event(1, "n"), Self.event(0, "n", share: nil, state: nil, linkType: nil)]
        #expect(Self.reason(of: Self.settle(saved: saved, events: events, server: server).0) == .deleteOfUnknownLink)
    }

    @Test func anUnknownDraftThenDeletedStillNeedsAListing() {
        let server = Self.server(Self.plainA)
        let saved = Self.listed(server, evidence: [:])
        let events = [Self.event(1, "draft", state: 0), Self.event(0, "draft", share: nil, state: nil, linkType: nil)]
        #expect(Self.reason(of: Self.settle(saved: saved, events: events, server: server).0) == .deleteOfUnknownLink)
    }

    @Test func aMotionThatMovesToAnotherPhotoDoesNotStayOnBothPhotos() {
        var server = Self.server(
            Link(id: "a", kind: .main, captureTime: 10, tags: [3], related: ["motion"]),
            Link(id: "b", kind: .main, captureTime: 11),
            Link(id: "motion", kind: .related(of: "a"), captureTime: 10, mimeType: "video/quicktime"))
        let saved = Self.listed(server, evidence: [:])
        server.links["a"]?.tags = []
        server.links["a"]?.related = []
        server.links["b"]?.tags = [3]
        server.links["b"]?.related = ["motion"]
        server.links["motion"]?.kind = .related(of: "b")
        #expect(
            Self.reason(of: Self.settle(saved: saved, events: [Self.event(2, "motion")], server: server).0)
                == .motionChangedAlone)
    }

    @Test(arguments: [false, true])
    func aMotionCannotHaveTwoOwners(alreadySaved: Bool) {
        var server = Self.server(
            Link(id: "a", kind: .main, captureTime: 10),
            Link(id: "b", kind: .main, captureTime: 11),
            Link(id: "motion", kind: .related(of: "a"), captureTime: 10, mimeType: "video/quicktime"))
        let before = Self.listed(server, evidence: [:])
        for id in ["a", "b"] {
            server.links[id]?.tags = [3]
            server.links[id]?.related = ["motion"]
        }
        let after = Self.listed(server, evidence: [:])
        #expect(after.compactMap(\.relatedVideoID) == ["motion", "motion"])
        let saved = alreadySaved ? after : before
        let events = alreadySaved ? [] : [Self.event(2, "a"), Self.event(2, "b")]
        #expect(Self.reason(of: Self.settle(saved: saved, events: events, server: server).0) == .motionChangedAlone)
    }

    @Test func aRelatedFileEventRebuildsItsMainPhotoInThreeRounds() {
        var server = Self.server(
            Link(id: "m", kind: .main, captureTime: 10, tags: [3], related: ["m-v"]),
            Link(id: "m-v", kind: .related(of: "m"), captureTime: 10, mimeType: "video/quicktime"))
        let saved = Self.listed(server, evidence: [:])
        server.links["m"]?.captureTime = 99
        let (outcome, rounds) = Self.settle(saved: saved, events: [Self.event(2, "m-v")], server: server)
        #expect(rounds == TimelineEventDelta.maximumRounds)
        #expect(Self.items(of: outcome) == Self.listed(server, evidence: [:]))
    }

    @Test func aSharelessTrashUpdateStillSuppressesTheLaggingListing() throws {
        let json = #"""
            {"Code":1000,"EventID":"event-2","More":0,"Refresh":0,"Events":[
                {"EventType":2,"Link":{"LinkID":"missing","Type":2,"State":2}},
                {"EventType":2,"ContextShareID":null,"Link":{"LinkID":"null","Type":2,"State":2}},
                {"EventType":2,"ContextShareID":"other","Link":{"LinkID":"foreign","Type":2,"State":2}}
            ]}
            """#
        let page = try JSONDecoder().decode(VolumeEventPage.self, from: Data(json.utf8))
        var changes = TimelineRemoteEventChanges()
        TimelineRemoteEventVisibilityPolicy.apply(page.events, photosShareID: "photos", to: &changes)
        #expect(changes.removed == ["missing", "null"])
    }

    @Test func aPhotoThatIsTrashedAndRestoredInOneFeedIsInTheLibrary() {
        let server = Self.server(Self.plainA)
        let saved = Self.listed(server, evidence: [:])
        let events = [Self.event(2, "a", state: 2), Self.event(2, "a")]
        #expect(Self.items(of: Self.settle(saved: saved, events: events, server: server).0) == saved)
    }

    @Test func aPhotoThatIsRestoredAndTrashedInOneFeedIsNotInTheLibrary() {
        var server = Self.server(Self.plainA)
        let saved = Self.listed(server, evidence: [:])
        server.links["a"]?.state = 2
        let events = [Self.event(2, "a"), Self.event(2, "a", state: 2)]
        #expect(Self.items(of: Self.settle(saved: saved, events: events, server: server).0)?.isEmpty == true)
    }

    @Test func aChangeThatIsReadOnlyByEventsNeedsNoFactsBeyondTheTouchedLinks() {
        let saved = Self.listed(Self.server(Self.plainA), evidence: [:])
        guard case .needs(let needs) = TimelineEventDelta.plan(Self.inputs(saved, [Self.event(2, "a")])) else {
            Issue.record("the planner did not ask for the touched link")
            return
        }
        #expect(needs.facts == ["a"] && needs.motions.isEmpty)
    }

    // MARK: Reasons to list the whole library

    /// One input for each guard. Every reason of `TimelineEventDelta.Fallback` appears at least once.
    enum GuardCase: String, CaseIterable, Sendable {
        case noSavedLibrary, savedItemsRepeated, pendingUploads, unmaterializedEvidence, trashWait, restoreHere
        case deleteOfFolder, deleteOfUnknownLink, deleteOfFolderAsPublished
        case continuityRecovery, refreshPage, noPage, earlyLastPage, lastPageHasMore, otherCursor, manyPages
        case manyEvents, metadataUpdateEvent, unknownEventKind, deleteInOtherShare, updateInOtherShare
        case updateWithoutShare, folderEvent, draftOfSavedPhoto, draftAfterActiveEvent, unknownEventState
        case touchedLinkNotReturned, detailsWithoutType, detailsNotAFile, detailsWithoutState, detailsDraftOfSaved
        case detailsUnknownState, savedPhotoBecameRelated, touchedRoleUnknown, mainNotReturned, mainIsRelated
        case mainRoleUnknown, mainWithoutFolder, mainOutsideRoot, mainWithoutCaptureTime, newSeriesFrame
        case liveWithTwoRelatedFiles, seriesFrameLeaves, motionLeavesAlone, unreadMotionKept, motionBecomesMain
        case newPhotoNamesSavedPhoto, mainUnknownState, mainWithoutTags, mainWithoutRelatedList

        var expected: TimelineEventDelta.Fallback {
            switch self {
            case .noSavedLibrary: .noSavedLibrary
            case .savedItemsRepeated: .savedItemsInconsistent
            case .pendingUploads: .pendingUploads
            case .unmaterializedEvidence: .unmaterializedEvidence
            case .trashWait, .restoreHere: .trashWaitOrRestore
            case .continuityRecovery: .continuityRecovery
            case .refreshPage: .refreshRequested
            case .noPage, .earlyLastPage, .lastPageHasMore: .feedIncomplete
            case .otherCursor: .cursorMismatch
            case .manyPages: .tooManyPages
            case .manyEvents: .tooManyEvents
            case .metadataUpdateEvent, .unknownEventKind: .unhandledEventKind
            case .deleteInOtherShare, .updateInOtherShare, .updateWithoutShare: .foreignOrMissingShare
            case .folderEvent, .detailsNotAFile, .deleteOfFolder: .notAFile
            case .deleteOfUnknownLink, .deleteOfFolderAsPublished: .deleteOfUnknownLink
            case .draftOfSavedPhoto, .draftAfterActiveEvent, .unknownEventState, .detailsDraftOfSaved,
                .detailsUnknownState, .mainUnknownState:
                .unknownLinkState
            case .touchedLinkNotReturned, .mainNotReturned: .linkFactMissing
            case .detailsWithoutType, .detailsWithoutState, .mainWithoutFolder, .mainWithoutCaptureTime,
                .mainWithoutTags, .mainWithoutRelatedList:
                .incompleteLinkFacts
            case .savedPhotoBecameRelated: .savedPhotoBecameRelated
            case .touchedRoleUnknown, .mainRoleUnknown: .roleUnknown
            case .mainIsRelated: .relatedChainUnresolved
            case .mainOutsideRoot: .outsidePhotosRoot
            case .newSeriesFrame, .seriesFrameLeaves: .burstInvolved
            case .liveWithTwoRelatedFiles: .liveRelatedNotSingle
            case .motionLeavesAlone, .motionBecomesMain: .motionChangedAlone
            case .newPhotoNamesSavedPhoto: .relatedIsSavedPhoto
            case .unreadMotionKept: .unreadMotion
            }
        }
    }

    /// A saved library of `a`, the Live Photo `l` with its video `l-v`, and the series `s0`/`s1`.
    static let guardServer = server(
        plainA, Link(id: "l", kind: .main, captureTime: 11, tags: [3], related: ["l-v"]),
        Link(id: "l-v", kind: .related(of: "l"), captureTime: 11, mimeType: "video/quicktime"),
        Link(id: "s0", kind: .main, captureTime: 12, tags: [7], related: ["s1"]),
        Link(id: "s1", kind: .main, captureTime: 13, tags: [7], related: ["s0"]))

    /// An update of `a` with its details at hand, which the planner accepts.
    static func guardBase() -> TimelineEventDelta.Inputs {
        var inputs = Self.inputs(listed(guardServer, evidence: [:]), [event(2, "a")])
        inputs.facts = ["a": facts(of: plainA)]
        return inputs
    }

    /// The base input, changed for one guard.
    static func inputs(for item: GuardCase) -> TimelineEventDelta.Inputs {
        let server = guardServer
        let saved = listed(server, evidence: [:])
        var inputs = guardBase()
        func feed(_ events: [VolumeEventPage.Item]) { inputs.pages = pages(events) }
        switch item {
        case .noSavedLibrary: inputs.saved = []
        case .savedItemsRepeated: inputs.saved = saved + [saved[0]]
        case .pendingUploads: inputs.conditions.hasPendingLocalUploads = true
        case .unmaterializedEvidence: inputs.conditions.hasUnmaterializedLocalEvidence = true
        case .trashWait: inputs.conditions.hasPhotosAwaitingLibrary = true
        case .restoreHere: inputs.conditions.hasRestoredPhotos = true
        case .continuityRecovery: inputs.conditions.continuityRecoveryRequired = true
        case .refreshPage:
            inputs.pages = [VolumeEventPage(events: [], eventID: cursor, hasMore: false, requiresRefresh: true)]
        case .noPage: inputs.pages = []
        case .earlyLastPage:
            inputs.pages = pages([event(2, "a")], count: 2)
            inputs.pages[0] = VolumeEventPage(
                events: inputs.pages[0].events, eventID: "early", hasMore: false, requiresRefresh: false)
        case .lastPageHasMore:
            inputs.pages = [
                VolumeEventPage(events: [event(2, "a")], eventID: cursor, hasMore: true, requiresRefresh: false)
            ]
        case .otherCursor: inputs.cursor = "event-10"
        case .manyPages: inputs.pages = pages([event(2, "a")], count: TimelineEventDelta.maximumPages + 1)
        case .manyEvents: feed(Array(repeating: event(2, "a"), count: TimelineEventDelta.maximumEvents + 1))
        case .metadataUpdateEvent: feed([event(3, "a")])
        case .unknownEventKind: feed([event(99, "a")])
        case .deleteInOtherShare: feed([event(0, "a", share: "album", state: nil, linkType: nil)])
        case .updateInOtherShare: feed([event(2, "a", share: "album")])
        case .updateWithoutShare: feed([event(2, "a", share: nil)])
        case .folderEvent: feed([event(2, "x", linkType: 3)])
        case .deleteOfFolder: feed([event(0, "x", share: nil, state: nil, linkType: 3)])
        case .deleteOfUnknownLink: feed([event(0, "x", share: nil, state: nil, linkType: nil)])
        case .deleteOfFolderAsPublished:
            // A delete as the published event schema gives it: the link is its ID alone and the share is null.
            let published = #"""
                {"Code":1000,"EventID":"event-9","More":0,"Refresh":0,"Events":[
                {"EventID":"event-9","EventType":0,"CreateTime":1,"Link":{"LinkID":"folder-1"},"ContextShareID":null}]}
                """#
            if let page = try? JSONDecoder().decode(VolumeEventPage.self, from: Data(published.utf8)) {
                inputs.pages = [page]
            }
        case .draftOfSavedPhoto: feed([event(2, "a", state: 0)])
        case .draftAfterActiveEvent: feed([event(1, "n"), event(2, "n", state: 0)])
        case .unknownEventState: feed([event(2, "a", state: 4)])
        case .touchedLinkNotReturned:
            inputs.facts = [:]
            inputs.omitted = ["a"]
        case .detailsWithoutType: inputs.facts["a"]?.type = nil
        case .detailsNotAFile: inputs.facts["a"]?.type = 3
        case .detailsWithoutState: inputs.facts["a"]?.state = nil
        case .detailsDraftOfSaved: inputs.facts["a"]?.state = 0
        case .detailsUnknownState: inputs.facts["a"]?.state = 4
        case .savedPhotoBecameRelated: inputs.facts["a"]?.role = .related(of: "l")
        case .touchedRoleUnknown: inputs.facts["a"]?.role = .unknown
        case .mainNotReturned:
            feed([event(2, "r")])
            inputs.facts = ["r": .init(linkID: "r", role: .related(of: "m"))]
            inputs.omitted = ["m"]
        case .mainIsRelated:
            feed([event(2, "r")])
            inputs.facts = [
                "r": .init(linkID: "r", role: .related(of: "m")), "m": .init(linkID: "m", role: .related(of: "z")),
            ]
        case .mainRoleUnknown:
            feed([event(2, "r")])
            inputs.facts = ["r": .init(linkID: "r", role: .related(of: "m")), "m": .init(linkID: "m", role: .unknown)]
        case .mainWithoutFolder: inputs.facts["a"]?.parentLinkID = nil
        case .mainOutsideRoot: inputs.facts["a"]?.parentLinkID = "album"
        case .mainWithoutCaptureTime: inputs.facts["a"]?.captureTime = nil
        case .newSeriesFrame:
            feed([event(1, "n0")])
            inputs.facts = [
                "n0": .init(linkID: "n0", parentLinkID: root, captureTime: 20, tags: [7], relatedLinkIDs: ["n1"])
            ]
        case .liveWithTwoRelatedFiles:
            feed([event(2, "l")])
            var live = facts(of: server.links["l"]!)
            live.relatedLinkIDs = ["l-d", "l-v"]
            inputs.facts = ["l": live]
        case .seriesFrameLeaves: feed([event(0, "s0", share: nil, state: nil, linkType: nil)])
        case .motionLeavesAlone: feed([event(0, "l-v", share: nil, state: nil, linkType: nil)])
        case .motionBecomesMain:
            // The saved Live Photo video becomes a photo of its own; its Live Photo has no event.
            feed([event(2, "l-v")])
            inputs.facts = [
                "l-v": .init(linkID: "l-v", parentLinkID: root, captureTime: 11, tags: [2], relatedLinkIDs: [])
            ]
        case .newPhotoNamesSavedPhoto:
            feed([event(1, "n")])
            inputs.facts = [
                "n": .init(linkID: "n", parentLinkID: root, captureTime: 20, tags: [], relatedLinkIDs: ["a"])
            ]
        case .mainUnknownState:
            feed([event(2, "r")])
            inputs.facts = [
                "r": .init(linkID: "r", role: .related(of: "a")), "a": .init(linkID: "a", state: 4, parentLinkID: root),
            ]
        case .mainWithoutTags: inputs.facts["a"]?.tags = nil
        case .mainWithoutRelatedList: inputs.facts["a"]?.relatedLinkIDs = nil
        case .unreadMotionKept:
            inputs.saved.append(
                PhotoItem(
                    uid: PhotoUID(volumeID: volume, nodeID: "u"), captureTime: Date(timeIntervalSince1970: 1),
                    mediaType: "image/jpeg", isLivePhoto: true, tags: [.livePhotos]))
        }
        return inputs
    }

    @Test(arguments: GuardCase.allCases) func everyGuardListsTheWholeLibrary(_ item: GuardCase) {
        #expect(Self.reason(of: TimelineEventDelta.plan(Self.inputs(for: item))) == item.expected)
    }

    @Test func everyReasonToListHasAGuardCase() {
        #expect(Set(GuardCase.allCases.map(\.expected)) == Set(TimelineEventDelta.Fallback.allCases))
    }

    @Test func theBaseOfTheGuardCasesIsAccepted() {
        // Each guard case fails only through its own change.
        let inputs = Self.guardBase()
        #expect(Self.items(of: TimelineEventDelta.plan(inputs)) == inputs.saved)
    }
}

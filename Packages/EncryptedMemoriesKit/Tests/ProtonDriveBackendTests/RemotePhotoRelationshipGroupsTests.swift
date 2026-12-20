import Foundation
import Testing

@testable import ProtonDriveBackend
@testable import UploadCore

/// The relationship groups of the first listing pass give the same proofs as the pages that they came from.
@Suite struct RemotePhotoRelationshipGroupsTests {
    private static let modified = Date(timeIntervalSince1970: 1_000)

    private static func identity(_ cloudID: String) -> UploadBackupExternalIdentity {
        UploadBackupExternalIdentity(identifier: cloudID, modificationDate: modified)
    }

    private static func photo(_ linkID: String, related: [String] = []) -> PhotosListEntry {
        PhotosListEntry(
            linkID: linkID, captureTime: 0, tags: [], relatedPhotos: related.map { .init(linkID: $0) })
    }

    @Test func replayingGroupsGivesTheProofsOfTheListedPagesIncludingAmbiguityAcrossPages() throws {
        let pages = [
            [
                Self.photo("a"), Self.photo("live", related: ["live-video"]),
                Self.photo("same-first"),
            ],
            [
                Self.photo("same-second"), Self.photo("repeats", related: ["repeats"]),
                Self.photo("mismatch", related: ["other"]), Self.photo("unknown"), Self.photo("last"),
            ],
        ]
        let identities: [String: UploadBackupExternalIdentity] = [
            "a": Self.identity("cloud-a"), "live": Self.identity("cloud-live"),
            "live-video": Self.identity("cloud-live"), "same-first": Self.identity("cloud-same"),
            "same-second": Self.identity("cloud-same"), "repeats": Self.identity("cloud-repeats"),
            "mismatch": Self.identity("cloud-mismatch"), "other": Self.identity("cloud-other"),
            "last": Self.identity("cloud-last"),
        ]
        var listed = RemotePhotoAssetProofBuilder.Accumulator(hashKeyEpoch: "epoch")
        var groups = RemotePhotoRelationshipGroups()
        for page in pages {
            listed.append(photos: page, externalIdentitiesByLinkID: identities)
            groups.append(photos: page)
        }
        var replayed = RemotePhotoAssetProofBuilder.Accumulator(hashKeyEpoch: "epoch")
        try replayed.append(groups: groups, externalIdentitiesByLinkID: identities)

        let expected = try listed.finish()
        #expect(try replayed.finish() == expected)
        #expect(
            expected.map(\.remoteLinkIDs) == [["a"], ["live", "live-video"], ["last"]],
            "two photos with one identity are ambiguous and get no proof; repeated or mismatching links get none")
    }

    @Test func aCancelledBuildCannotReplayGroupsOrFinishProofs() async {
        await Task {
            var groups = RemotePhotoRelationshipGroups()
            groups.append(photos: [Self.photo("one")])
            var replay = RemotePhotoAssetProofBuilder.Accumulator(hashKeyEpoch: "epoch")
            var staged = RemotePhotoAssetProofBuilder.Accumulator(hashKeyEpoch: "epoch")
            staged.append(photos: [Self.photo("one")], externalIdentitiesByLinkID: ["one": Self.identity("cloud")])

            withUnsafeCurrentTask { $0?.cancel() }

            #expect(throws: CancellationError.self) {
                try replay.append(groups: groups, externalIdentitiesByLinkID: ["one": Self.identity("cloud")])
            }
            #expect(throws: CancellationError.self) { _ = try staged.finish() }
        }.value
    }

    private static func page(
        eventID: String, more: Int = 0, refresh: Int = 0, events: String = ""
    ) throws
        -> VolumeEventPage
    {
        let json = #"{"Code":1000,"EventID":"\#(eventID)","More":\#(more),"Refresh":\#(refresh),"Events":[\#(events)]}"#
        return try JSONDecoder().decode(VolumeEventPage.self, from: Data(json.utf8))
    }

    @Test func onlyAnEmptyCompletePageAtTheEventOfTheFirstPassReplaysIt() throws {
        let event = #"{"EventType":2,"ContextShareID":"share1","Link":{"LinkID":"x","Type":2,"State":1}}"#
        func replays(_ page: VolumeEventPage, resumed: Bool = false) -> Bool {
            RemotePhotoRelationshipGroups.replaysFirstPass(resumedBuild: resumed, since: "one", page: page)
        }

        let quiet = try Self.page(eventID: "one")
        let withEvent = try Self.page(eventID: "one", events: event)
        let otherCursor = try Self.page(eventID: "two")
        let moreEvents = try Self.page(eventID: "one", more: 1)
        let refresh = try Self.page(eventID: "one", refresh: 1)

        #expect(replays(quiet))
        #expect(!replays(quiet, resumed: true), "a resumed build lists again")
        #expect(!replays(withEvent), "an event may be a changed relationship")
        #expect(!replays(otherCursor), "another cursor is a change that the page does not show")
        #expect(!replays(moreEvents))
        #expect(!replays(refresh))
    }
}

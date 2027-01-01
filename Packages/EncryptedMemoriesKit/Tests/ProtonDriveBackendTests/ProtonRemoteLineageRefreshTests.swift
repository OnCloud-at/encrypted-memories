import CryptoKit
import Foundation
import ProtonAuth
import ProtonCoreCryptoDrivePatchedGoImplementation
import ProtonCoreCryptoGoInterface
import ProtonDriveSDK
import SQLite3
import SQLiteTestSupport
import Testing
import UploadTestSupport

@testable import PhotosCore
@testable import ProtonDriveBackend
@testable import UploadCore

/// The gopenpgp implementation is process-global and injected once (the apps do the same at startup).
private let lineageCryptoReady: Void = {
    injectDefaultCryptoImplementation()
}()

extension DriveSessionStubSuite {
    @Suite struct ProtonRemoteLineageRefreshTests {
        @Test func oneCompoundReadRetainsTheFirstPhotosAttachmentWhenGenericMetadataFails() async throws {
            let (directory, store) = try IndexStores.makeContent()
            defer { IndexStores.closeContent(store, in: directory) }
            let keys = try LineageKeys()
            let service = makeService(content: store, lineage: nil, keys: keys)
            StubURLProtocol.reset()
            let route = "POST /drive/photos/volumes/vol1/links"
            let photos =
                #"{"Code":1000,"Links":[{"Link":{"LinkID":"main","State":2},"#
                + #""Photo":{"MainPhotoLinkID":null,"Tags":[],"RelatedPhotosLinkIDs":["video"]}}]}"#
            StubURLProtocol.routeSequence(
                route,
                responses: [
                    (200, photos), (200, photos.replacingOccurrences(of: #"["video"]"#, with: "[]")),
                ])
            StubURLProtocol.route("POST /drive/shares/share1/links/fetch_metadata", json: #"{"Code":1000}"#)

            let snapshot = try #require(
                try await service.compounds(of: ["main"], trashed: ["main"], strict: true)["main"])

            #expect(snapshot.compound == nil)
            #expect(snapshot.named == ["video"])
            #expect(StubURLProtocol.requests().filter { $0.path == "/drive/photos/volumes/vol1/links" }.count == 1)
        }

        @Test func trashedCompoundRequiresAnExplicitMainAndCompleteRelatedFiles() async throws {
            let (directory, store) = try IndexStores.makeContent()
            defer { IndexStores.closeContent(store, in: directory) }
            let keys = try LineageKeys()
            let service = makeService(content: store, lineage: nil, keys: keys)
            let digest = #""Common":{"Digests":{"SHA1":"0123456789abcdef0123456789abcdef01234567"}}"#
            let mainAttributes =
                #"{\#(digest),"iOS.photos":{"ICloudID":"photo-cloud-id","ModificationTime":"1970-01-01T00:01:00Z"}}"#
            var main = try keys.activePhoto("main", attributes: mainAttributes)
            main["State"] = 2
            main["Name"] = try keys.crypto.encrypt(text: "photo.heic", to: keys.root)
            main["MIMEType"] = "image/heic"
            main["FileProperties"] = ["ActiveRevision": ["Photo": ["MainPhotoLinkID": NSNull()]]]
            var video = try keys.activePhoto("video", attributes: "{\(digest)}")
            video["State"] = 2
            video["Name"] = try keys.crypto.encrypt(text: "video.mov", to: keys.root)
            video["MIMEType"] = "video/quicktime"
            video["FileProperties"] = ["ActiveRevision": ["Photo": ["MainPhotoLinkID": "main"]]]
            StubURLProtocol.reset()
            let route = "POST /drive/photos/volumes/vol1/links"
            let photos =
                #"{"Code":1000,"Links":[{"Link":{"LinkID":"main"},"Photo":{"Tags":[9999],"RelatedPhotosLinkIDs":["video"]}}]}"#
            StubURLProtocol.route(route, json: photos)
            try routeMetadata([main, video])

            let trashed = try #require(try await service.compound(ofTrashedMainLink: "main"))
            #expect(trashed.main.linkID == "main")
            #expect(trashed.related.map(\.linkID) == ["video"])
            #expect(trashed.tags == [9999])
            #expect(trashed.externalIdentifier == "photo-cloud-id")
            #expect(trashed.modificationDate == Date(timeIntervalSince1970: 60))
            #expect(try await service.compound(ofMainLink: "main") == nil)

            var ambiguous = main
            ambiguous["FileProperties"] = ["ActiveRevision": ["Photo": [:] as [String: Any]]]
            try routeMetadata([ambiguous, video])
            #expect(try await service.compound(ofTrashedMainLink: "main") == nil)
            try routeMetadata([main])
            #expect(try await service.compound(ofTrashedMainLink: "main") == nil)

            let activeLink = #""Link":{"LinkID":"main","State":1}"#
            let activeRole = #""Photo":{"MainPhotoLinkID":null,"Tags":[9999],"RelatedPhotosLinkIDs":["video"]}"#
            let activePhotos = #"{"Code":1000,"Links":[{"# + activeLink + "," + activeRole + #"}]}"#
            var active = main
            active["State"] = 1
            var activeVideo = video
            activeVideo["State"] = 1
            try routeMetadata([active, activeVideo])
            for invalid in [
                activePhotos.replacingOccurrences(of: #""State":1"#, with: #""State":2"#),
                activePhotos.replacingOccurrences(of: #""MainPhotoLinkID":null,"#, with: ""),
                activePhotos.replacingOccurrences(of: #""Tags":[9999],"#, with: ""),
                activePhotos.replacingOccurrences(of: #""Tags":[9999]"#, with: #""Partial":true,"Tags":[9999]"#),
            ] {
                StubURLProtocol.route(route, json: invalid)
                #expect(
                    (try? await service.compounds(of: ["main"], trashed: [], strict: true)["main"]?.compound) == nil)
            }
            StubURLProtocol.route(route, json: activePhotos)
            let verified = try #require(
                try await service.compounds(of: ["main"], trashed: [], strict: true)["main"]?.compound)
            #expect(verified.related.map(\.linkID) == ["video"])
            var next = active
            next["LinkID"] = "next"
            let row = "{" + activeLink + "," + activeRole + "}"
            let other = row.replacingOccurrences(of: "main", with: "next").replacingOccurrences(
                of: #"["video"]"#, with: "[]")
            let both = #"{"Code":1000,"Links":[\#(other),\#(row)]}"#
            StubURLProtocol.route(route, json: both)
            try routeMetadata([next, activeVideo, active])
            let before = StubURLProtocol.requests().count
            let pair = try await service.editCompounds(earlier: "main", replacement: "next", own: true)
            #expect(pair["main"]?.related.map(\.linkID) == ["video"])
            #expect(pair["next"]?.related.isEmpty == true)
            #expect(StubURLProtocol.requests().count == before + 2)
            // Ranking asks for both active copies and their distinct clips in two reads, in any response order.
            var clip = activeVideo
            clip["LinkID"] = "clip"
            clip["FileProperties"] = ["ActiveRevision": ["Photo": ["MainPhotoLinkID": "next"]]]
            let withClip = row.replacingOccurrences(of: "main", with: "next")
            for child in ["clip", "video"] {
                let second = withClip.replacingOccurrences(of: "video", with: child)
                StubURLProtocol.route(route, json: #"{"Code":1000,"Links":[\#(second),\#(row)]}"#)
                try routeMetadata(child == "clip" ? [clip, next, activeVideo, active] : [next, activeVideo, active])
                let start = StubURLProtocol.requests().count
                let reads = try await service.compounds(of: ["main", "next"], trashed: [], strict: false)
                #expect(StubURLProtocol.requests().count == start + 2)
                if child == "clip" {
                    #expect(reads["main"]?.compound?.related.map(\.linkID) == ["video"])
                    #expect(reads["next"]?.compound?.related.map(\.linkID) == ["clip"])
                } else {
                    #expect(reads.values.allSatisfy { $0.compound == nil })
                }
            }
            for invalid in [row, row + "," + row, row + "," + other + "," + other] {
                StubURLProtocol.route(route, json: #"{"Code":1000,"Links":[\#(invalid)]}"#)
                #expect(try await service.editCompounds(earlier: "main", replacement: "next", own: true).isEmpty)
            }
            StubURLProtocol.route(route, json: both)
            var extraFile = activeVideo
            extraFile["LinkID"] = "stranger"
            var reparented = activeVideo
            reparented["FileProperties"] = ["ActiveRevision": ["Photo": ["MainPhotoLinkID": "next"]]]
            var conflictingVideo = activeVideo
            conflictingVideo["Trashed"] = 123
            for invalid in [
                [active, conflictingVideo], [active, reparented], [active, video, activeVideo],
                [main, video], [active], [active, activeVideo, extraFile],
            ] {
                try routeMetadata(invalid + [next])
                #expect(try await service.editCompounds(earlier: "main", replacement: "next", own: true).isEmpty)
            }
            for children in [[], ["video", "video"]] {
                var changed = active
                let role: [String: Any] = ["MainPhotoLinkID": NSNull(), "RelatedPhotosLinkIDs": children]
                changed["FileProperties"] = ["ActiveRevision": ["Photo": role]]
                try routeMetadata([changed, activeVideo, next])
                #expect(try await service.editCompounds(earlier: "main", replacement: "next", own: true).isEmpty)
            }
            // Only a proven own upload can omit an already trashed file.
            try routeMetadata([active, video, next])
            #expect(try await service.editCompounds(earlier: "main", replacement: "next", own: false).isEmpty)
            let mains = ["main", "next"]
            #expect(try await service.compounds(of: mains, trashed: [], strict: true)["main"]?.compound == nil)
            #expect(try await service.libraryCompounds(of: mains)["main"]?.compound?.main.linkID == "main")
            let library = try await service.editCompounds(earlier: "main", replacement: "next", own: true)
            #expect(library["main"]?.related.isEmpty == true)
            #expect(library["main"]?.allRelatedLinkIDs == ["video"])
            StubURLProtocol.route(route, json: activePhotos)
            do {
                // One answer can contain both a keeper and a trashed source. Preserve each one's own children.
                var other = main
                other["LinkID"] = "other"
                let pair = activePhotos.replacingOccurrences(
                    of: #""Links":["#,
                    with:
                        #""Links":[{"Link":{"LinkID":"other","State":2},"Photo":{"MainPhotoLinkID":null,"Tags":[],"RelatedPhotosLinkIDs":[]}},"#
                )
                StubURLProtocol.route(route, json: pair)
                try routeMetadata([other, activeVideo, active])
                let before = StubURLProtocol.requests().count
                let batch = try await service.compounds(of: ["main", "other"], trashed: ["other"], strict: true)
                #expect(batch["main"]?.compound?.related.map(\.linkID) == ["video"])
                #expect(batch["other"]?.compound?.main.linkID == "other")
                #expect(batch["other"]?.named == [])
                #expect(
                    StubURLProtocol.requests().dropFirst(before).map(\.path) == [
                        "/drive/photos/volumes/vol1/links", "/drive/shares/share1/links/fetch_metadata",
                    ])
                try routeMetadata([other, active, activeVideo, activeVideo])
                let duplicate = try await service.compounds(of: ["main", "other"], trashed: ["other"], strict: true)
                #expect(duplicate["main"]?.compound == nil)
                #expect(duplicate["main"]?.named == ["video"])
                #expect(duplicate["other"]?.compound?.main.linkID == "other")
                StubURLProtocol.route(route, json: activePhotos)
            }
            try routeMetadata([active, video])
            #expect(try await service.compound(ofMainLink: "main") == nil)
            // A photo with 150 attachments needs its main in both resource answers.
            do {
                let children = (0..<UploadDedupePipeline.protonDuplicateBatchSize).map { "video-\($0)" }.sorted()
                let names = String(decoding: try JSONEncoder().encode(children), as: UTF8.self)
                StubURLProtocol.route(route, json: activePhotos.replacingOccurrences(of: #"["video"]"#, with: names))
                var parent = active
                parent["FileProperties"] = [
                    "ActiveRevision": [
                        "Photo": ["MainPhotoLinkID": NSNull(), "RelatedPhotosLinkIDs": children] as [String: Any]
                    ]
                ]
                func response(_ photos: [[String: Any]], _ ids: ArraySlice<String>) throws -> String {
                    let links = photos + ids.map { id in activeVideo.merging(["LinkID": id]) { _, new in new } }
                    return String(
                        decoding: try JSONSerialization.data(withJSONObject: ["Code": 1000, "Links": links]),
                        as: UTF8.self)
                }
                let first = try response([parent], children.dropLast())
                for change in ["none", "state", "parent", "missing"] {
                    var last = parent
                    if change == "state" { last["State"] = 2 }
                    if change == "parent" { last["ParentLinkID"] = "changed" }
                    StubURLProtocol.routeSequence(
                        "POST /drive/shares/share1/links/fetch_metadata",
                        responses: [
                            (200, first), (200, try response(change == "missing" ? [] : [last], children.suffix(1))),
                        ])
                    let before = try metadataRequestLinkIDs().count
                    let read = try await service.compounds(of: ["main"], trashed: [], strict: true)
                    let ids = try metadataRequestLinkIDs().dropFirst(before)
                    #expect(ids.filter { $0 == "main" }.count == 2)
                    #expect(read["main"]?.named == Set(children))
                    #expect(read["main"]?.compound?.related.count == (change == "none" ? children.count : nil))
                }
                StubURLProtocol.route(route, json: activePhotos)
                try routeMetadata([active, activeVideo])
            }
            let datedPhotos = activePhotos.replacingOccurrences(
                of: #""Tags":[9999]"#, with: #""Tags":[9999],"CaptureTime":1"#)
            StubURLProtocol.route(route, json: datedPhotos)
            for extra: [String: Any] in [
                ["CaptureTime": 2],
                ["RelatedPhotosLinkIDs": ["video", "other"]],
                ["PhotoProperties": ["Tags": [3]]],
            ] {
                var conflicting = active
                var genericRole = extra
                conflicting["PhotoProperties"] = genericRole.removeValue(forKey: "PhotoProperties")
                genericRole["MainPhotoLinkID"] = NSNull()
                conflicting["FileProperties"] = ["ActiveRevision": ["Photo": genericRole]]
                try routeMetadata([conflicting, activeVideo])
                let snapshot = try #require(
                    try await service.compounds(of: ["main"], trashed: [], strict: true)["main"])
                #expect(snapshot.compound == nil)
                let expectedNames = extra["RelatedPhotosLinkIDs"] as? [String] ?? ["video"]
                #expect(snapshot.named == Set(expectedNames))
            }
            try routeMetadata([active, activeVideo])
            var malformedChild = activeVideo
            malformedChild["FileProperties"] = [
                "ActiveRevision": [
                    "Photo": [
                        "MainPhotoLinkID": "main", "CaptureTime": "bad",
                    ]
                ]
            ]
            try routeMetadata([active, malformedChild])
            #expect(try await service.compounds(of: ["main"], trashed: [], strict: true)["main"]?.compound == nil)
            var planningMain = active
            planningMain["FileProperties"] = [
                "ActiveRevision": [
                    "Photo": [
                        "MainPhotoLinkID": NSNull(), "RelatedPhotosLinkIDs": ["video", "late"],
                    ]
                ]
            ]
            try routeMetadata([planningMain, activeVideo])
            #expect(try await service.compound(ofMainLink: "main") == nil)
            try routeMetadata([active, activeVideo])
            StubURLProtocol.route(
                route, json: datedPhotos.replacingOccurrences(of: #""CaptureTime":1"#, with: #""CaptureTime":"bad""#))
            #expect((try? await service.compounds(of: ["main"], trashed: [], strict: true)["main"]?.compound) == nil)

            StubURLProtocol.route(
                route, json: photos.replacingOccurrences(of: #""Code":1000"#, with: #""Code":1000,"More":1"#))
            #expect((try? await service.compound(ofMainLink: "main")) == nil)

            let empty = #"{"Link":{"LinkID":"main"},"Photo":{"Tags":[],"RelatedPhotosLinkIDs":[]}},"#
            try routeMetadata([active])
            StubURLProtocol.route(
                route, json: photos.replacingOccurrences(of: #""Links":["#, with: #""Links":["# + empty))
            #expect((try? await service.compound(ofMainLink: "main")) == nil)

            StubURLProtocol.route(route, json: photos)
            ambiguous["State"] = 1
            try routeMetadata([ambiguous, activeVideo])
            #expect((try? await service.compound(ofMainLink: "main")) == nil)

            try routeMetadata([active, activeVideo])
            for invalid in [
                photos.replacingOccurrences(of: #""Code":1000"#, with: #""Code":2000"#),
                photos.replacingOccurrences(of: #"["video"]"#, with: #"["video","video"]"#),
                photos.replacingOccurrences(of: #""Tags":[9999]"#, with: #""Tags":[9999],"MainPhotoLinkID":"other""#),
            ] {
                StubURLProtocol.route(route, json: invalid)
                #expect((try? await service.compound(ofMainLink: "main")) == nil)
            }
            StubURLProtocol.route(route, json: photos)
            activeVideo["FileProperties"] = ["ActiveRevision": ["Photo": ["MainPhotoLinkID": "other"]]]
            try routeMetadata([active, activeVideo])
            #expect((try? await service.compound(ofMainLink: "main")) == nil)
        }

        @Test func diagnosticsCountSuccessfulCryptoBeforeLaterFailures() async throws {
            let (directory, content) = try IndexStores.makeContent()
            defer { IndexStores.closeContent(content, in: directory) }
            let keys = try LineageKeys()
            var badKey = try keys.activePhoto("bad-key", attributes: "{}")
            badKey.removeValue(forKey: "NodePassphrase")
            var badPassphrase = try keys.activePhoto("bad-passphrase", attributes: "{}")
            badPassphrase["NodePassphrase"] = "not-an-encrypted-passphrase"
            var badDecrypt = try keys.activePhoto("bad-decrypt", attributes: "{}")
            badDecrypt["XAttr"] = "not-an-encrypted-message"
            let badJSON = try keys.activePhoto("bad-json", attributes: "not-json")
            let good = try keys.activePhoto("good", attributes: #"{"Common":{"Digests":{"SHA1":"abcd"}}}"#)
            StubURLProtocol.reset()
            StubURLProtocol.route("GET /drive/volumes/vol1/events/latest", json: #"{"Code":1000,"EventID":"one"}"#)
            let listed = ["good", "bad-key", "bad-passphrase", "bad-decrypt", "bad-json"].map {
                ["LinkID": $0, "CaptureTime": 1, "Tags": [], "RelatedPhotos": []] as [String: Any]
            }
            let listing = try JSONSerialization.data(withJSONObject: ["Code": 1000, "Photos": listed])
            StubURLProtocol.route(
                "GET /drive/volumes/vol1/photos", json: String(decoding: listing, as: UTF8.self))
            try routeMetadata([good, badKey, badPassphrase, badDecrypt, badJSON])
            let measurements = SupportWorkMeasurements()
            try await ProtonUploadDedupeService.refreshRemoteContentIndex(
                material: Self.material(rootKey: keys.root), session: makeSession(), crypto: keys.crypto,
                store: content, lineageStore: nil, progress: { _ in }, workMeasurements: measurements)
            let state = measurements.workMeasurementSupportSnapshot().passes[
                SupportMeasurementKind.indexRebuild.rawValue]
            #expect(state.started == 1 && state.completed == 1)
            #expect(state.counters[SupportMeasurementCounter.unlockSucceeded.rawValue] == 3)
            #expect(state.counters[SupportMeasurementCounter.decryptSucceeded.rawValue] == 2)
            #expect(content.remoteContentIndexCheckpoint(hashKeyEpoch: "epoch")?.eventID == "one")
            let exported = String(
                decoding: try JSONEncoder().encode(measurements.workMeasurementSupportSnapshot()), as: UTF8.self)
            #expect(!exported.contains("bad-decrypt") && !exported.contains("good"))
        }

        enum EventFeed: CaseIterable, Sendable {
            case quiet, resumedBuildOnQuietFeed, oneEvent, moreEvents, refresh, otherCursor, failingRequest
        }

        /// The proof pass of a rebuild reads the relationships of the first listing pass only when no event followed
        /// the event of that pass. Every other answer lists the library again. Both ways store the same proofs.
        @Test(arguments: EventFeed.allCases)
        func theProofPassListsAgainUnlessTheEventFeedIsQuiet(feed: EventFeed) async throws {
            let (directory, content) = try IndexStores.makeContent()
            defer { IndexStores.closeContent(content, in: directory) }
            let keys = try LineageKeys()
            let stamp = "2026-07-10T07:00:00.123Z"
            func attributes(_ cloudID: String) -> String {
                #"{"Common":{"Digests":{"SHA1":"abcd"}},"iOS.photos":{"ICloudID":"\#(cloudID)","ModificationTime":"\#(stamp)"}}"#
            }
            StubURLProtocol.reset()
            StubURLProtocol.route("GET /drive/volumes/vol1/events/latest", json: #"{"Code":1000,"EventID":"one"}"#)
            let listed: [[String: Any]] = [
                ["LinkID": "live", "CaptureTime": 2, "Tags": [3], "RelatedPhotos": [["LinkID": "live-video"]]],
                ["LinkID": "simple", "CaptureTime": 1, "Tags": [], "RelatedPhotos": []],
                ["LinkID": "split", "CaptureTime": 1, "Tags": [], "RelatedPhotos": []],
                ["LinkID": "twin", "CaptureTime": 1, "Tags": [], "RelatedPhotos": []],
            ]
            let listing = try JSONSerialization.data(withJSONObject: ["Code": 1000, "Photos": listed])
            StubURLProtocol.route(
                "GET /drive/volumes/vol1/photos", json: String(decoding: listing, as: UTF8.self))
            let cloudID =
                switch feed {
                case .refresh: #"\u0000bad"#
                case .otherCursor: #"cloud-simple\u0000bad"#
                default: "cloud-simple"
                }
            let single = try keys.activePhoto("simple", attributes: attributes(cloudID))
            let split = try keys.activePhoto("split", attributes: attributes("shared"))
            let valid = [
                try keys.activePhoto("twin", attributes: attributes("shared")),
                try keys.activePhoto("live", attributes: attributes("cloud-live")),
                try keys.activePhoto("live-video", attributes: attributes("cloud-live")),
            ]
            if feed == .oneEvent {
                // The retry requests only simple, but also brings the readable twin of another photo.
                try routeMetadata(valid + [["LinkID": "split", "State": 1]], retry: [single, split])
            } else {
                try routeMetadata(valid + [single, split])
            }
            let event =
                #"{"EventType":2,"ContextShareID":"share1","Link":{"LinkID":"live-video","Type":2,"State":1}}"#
            switch feed {
            case .quiet, .resumedBuildOnQuietFeed:
                routeEventPage(from: "one", json: #"{"Code":1000,"EventID":"one","More":0,"Refresh":0,"Events":[]}"#)
            case .oneEvent:
                routeEventPage(
                    from: "one", json: #"{"Code":1000,"EventID":"two","More":0,"Refresh":0,"Events":[\#(event)]}"#)
            case .moreEvents:
                routeEventPage(from: "one", json: #"{"Code":1000,"EventID":"one","More":1,"Refresh":0,"Events":[]}"#)
            case .refresh:
                routeEventPage(from: "one", json: #"{"Code":1000,"EventID":"one","More":0,"Refresh":1,"Events":[]}"#)
            case .otherCursor:
                routeEventPage(from: "one", json: #"{"Code":1000,"EventID":"two","More":0,"Refresh":0,"Events":[]}"#)
            case .failingRequest:
                StubURLProtocol.route("GET /drive/volumes/vol1/events/one", status: 404, json: #"{"Code":2501}"#)
            }

            let modified = try #require(InternetDateParser().date(from: stamp))
            let live = UploadBackupExternalIdentity(identifier: "cloud-live", modificationDate: modified)
            let simple = UploadBackupExternalIdentity(identifier: "cloud-simple", modificationDate: modified)
            if feed == .resumedBuildOnQuietFeed {
                // An earlier run staged the window of the first link and stopped.
                let fingerprint = SHA256.hash(data: Data("live\0live-video\0simple\0split\0twin\0".utf8))
                    .lowercaseHexString
                let build = try #require(
                    content.beginRemoteContentIndexBuild(
                        hashKeyEpoch: "epoch", eventID: "one", sourceFingerprint: fingerprint, total: 5,
                        updatedAt: Date()))
                #expect(
                    content.appendRemoteContentIndexBuild(
                        records: [], unresolvedIssues: [],
                        externalIdentities: [
                            UploadRemoteExternalIdentityRecord(remoteLinkID: "live", externalIdentity: live)
                        ],
                        hashKeyEpoch: "epoch", buildID: build.buildID, nextCursor: 1, updatedAt: Date()))
            }

            let service = makeService(content: content, lineage: nil, keys: keys)
            try await service.prepareRemoteIndex { _ in }
            let hash = ProtonPhotoHMAC.hex(message: "abcd", key: material.hashKey)
            let matches = try await service.findDuplicates(contentHash: hash, limit: 10)
            var expected: Set<String> = ["live-video", "simple", "split", "twin"]
            if feed != .resumedBuildOnQuietFeed { expected.insert("live") }
            #expect(Set(matches.compactMap(\.linkID)) == expected)
            #expect(try await service.findDuplicate(contentHash: "new") == nil)
            let requested = try metadataRequestLinkIDs()
            #expect(requested.filter { $0 == "simple" }.count == (feed == .oneEvent ? 2 : 1))
            #expect(requested.filter { $0 == "split" }.count == 1)
            let listRequests = StubURLProtocol.requests().filter { $0.path.hasPrefix("/drive/volumes/vol1/photos") }
            #expect(listRequests.count == (feed == .quiet ? 1 : 2))
            if feed == .resumedBuildOnQuietFeed {
                #expect(!StubURLProtocol.requests().contains { $0.path == "/drive/volumes/vol1/events/one" })
            }
            #expect(content.remoteContentIndexCheckpoint(hashKeyEpoch: "epoch")?.eventID == "one")
            let shared = UploadBackupExternalIdentity(identifier: "shared", modificationDate: modified)
            let proofs = content.remoteAssetRecords(for: [live, simple, shared], hashKeyEpoch: "epoch")
            #expect(proofs[shared] == nil)
            #expect(proofs[live]?.remoteLinkIDs == ["live", "live-video"] && proofs[live]?.resourceCount == 2)
            if cloudID != simple.identifier {
                #expect(proofs[simple] == nil)
            } else {
                #expect(proofs[simple]?.remoteLinkIDs == ["simple"] && proofs[simple]?.resourceCount == 1)
            }
        }

        @Test func aCachedAssetProofRequiresEveryLinkToStillBelongToAnActiveMain() async throws {
            let (directory, content) = try IndexStores.makeContent()
            defer { IndexStores.closeContent(content, in: directory) }
            let modified = Date(timeIntervalSince1970: 0)
            let compound = UploadBackupExternalIdentity(identifier: "compound", modificationDate: modified)
            let single = UploadBackupExternalIdentity(identifier: "single", modificationDate: modified)
            let proofs = [
                UploadRemoteAssetIndexRecord(
                    externalIdentity: compound, resourceCount: 2, remoteLinkIDs: ["main", "related"],
                    hashKeyEpoch: "epoch"),
                UploadRemoteAssetIndexRecord(
                    externalIdentity: single, resourceCount: 1, remoteLinkIDs: ["other"], hashKeyEpoch: "epoch"),
            ]
            try #require(
                content.seedRemoteContentIndex(
                    [], remoteAssetRecords: proofs, unresolvedIssues: [], hashKeyEpoch: "epoch",
                    checkpoint: checkpoint("one")))
            StubURLProtocol.reset()
            routeEmptyEvents(from: "one", to: "one")
            let service = makeService(content: content, lineage: nil)
            let main: [String: Any] = [
                "LinkID": "main", "State": 1,
                "FileProperties": ["ActiveRevision": ["Photo": [:] as [String: Any]]],
            ]
            let other: [String: Any] = [
                "LinkID": "other", "State": 1,
                "FileProperties": ["ActiveRevision": ["Photo": [:] as [String: Any]]],
            ]
            let related: [String: Any] = [
                "LinkID": "related", "State": 1,
                "FileProperties": ["ActiveRevision": ["Photo": ["MainPhotoLinkID": "main"]]],
            ]
            try routeMetadata([main, related, other])
            let first = try await service.findRemoteAssetProofs(for: [compound, single])
            #expect(first[compound] == proofs[0] && first[single] == proofs[1])

            try routeMetadata([main, other])
            let missing = try await service.findRemoteAssetProofs(for: [compound, single])
            #expect(missing[compound] == nil && missing[single] == proofs[1])

            try routeMetadata([related, other])
            let missingMain = try await service.findRemoteAssetProofs(for: [compound, single])
            #expect(missingMain[compound] == nil && missingMain[single] == proofs[1])

            var extra = main
            extra["LinkID"] = "unrequested"
            try routeMetadata([main, related, other, extra])
            await #expect(throws: UploadError.internalFailure(.linkVisibilityIncomplete)) {
                try await service.findRemoteAssetProofs(for: [compound, single])
            }

            var inactive = related
            inactive["State"] = 0
            try routeMetadata([main, inactive, other])
            let draft = try await service.findRemoteAssetProofs(for: [compound, single])
            #expect(draft[compound] == nil && draft[single] == proofs[1])

            var markedTrashed = related
            markedTrashed["Trashed"] = 1_000
            try routeMetadata([main, markedTrashed, other])
            let activeWithTrashTime = try await service.findRemoteAssetProofs(for: [compound, single])
            #expect(activeWithTrashTime[compound] == nil && activeWithTrashTime[single] == proofs[1])

            var reassigned = related
            reassigned["FileProperties"] = ["ActiveRevision": ["Photo": ["MainPhotoLinkID": "other"]]]
            try routeMetadata([main, reassigned, other])
            let moved = try await service.findRemoteAssetProofs(for: [compound, single])
            #expect(moved[compound] == nil && moved[single] == proofs[1])

            var trashed = related
            trashed["State"] = 2
            let queue = try #require(
                UploadBackupSyncQueueManifestStore(url: directory.appendingPathComponent("queue.sqlite")))
            defer { queue.close() }
            let state = try #require(
                UploadBackupStateManifestStore(url: directory.appendingPathComponent("state.sqlite")))
            defer { state.close() }
            let pending = try #require(
                PendingBackupManifestStore(url: directory.appendingPathComponent("pending.sqlite")))
            defer { pending.close() }
            let recorder = PendingBackupEventRecorder(store: pending)
            defer { recorder.finish() }
            let engine = UploadBackupSyncEngine(
                preflight: UploadBackupPreflightIndex(store: state), queue: queue,
                remoteProofResolver: UploadDedupePipeline(store: content, checker: service), events: recorder)
            let source = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "local-live")
            let revision = UploadBackupRevision(rawValue: 1)
            let candidate = UploadBackupAssetCandidate(
                snapshot: UploadBackupAssetSnapshot(
                    source: source, revision: revision, editRevision: .unavailable, resourceCount: 2,
                    externalIdentity: compound),
                originalFilename: "live.heic", byteCount: 10)
            for rows in [[trashed, related], [related, trashed], [reassigned, related], [related, reassigned]] {
                try routeMetadata([main, other] + rows)
                await #expect(throws: (any Error).self) {
                    try await service.findRemoteAssetProofs(for: [compound, single])
                }
                let scan = try await engine.enqueueBatch([candidate])
                #expect(scan.alreadyBackedUp == 0)
                let lookup = try queue.decisionEntry(for: source, revision: revision)
                guard case .found(let row) = lookup else {
                    Issue.record("Expected a runnable queue row")
                    continue
                }
                #expect(row.state == .discovered)
                #expect(pending.handoffRead(for: PendingSourceKey(source), revision: revision) == .readable(nil))
            }

            let body = try JSONSerialization.data(withJSONObject: ["Code": 2000, "Links": [main, related, other]])
            StubURLProtocol.route(
                "POST /drive/shares/share1/links/fetch_metadata", json: String(decoding: body, as: UTF8.self))
            await #expect(throws: (any Error).self) {
                try await service.findRemoteAssetProofs(for: [compound, single])
            }

            let partialBody = try JSONSerialization.data(
                withJSONObject: ["Code": 1000, "Links": [main, related, other], "More": true])
            StubURLProtocol.route(
                "POST /drive/shares/share1/links/fetch_metadata", json: String(decoding: partialBody, as: UTF8.self))
            await #expect(throws: (any Error).self) {
                try await service.findRemoteAssetProofs(for: [compound, single])
            }

            var hiddenMain = main
            hiddenMain.removeValue(forKey: "State")
            try routeMetadata([hiddenMain, related, other])
            let uncertain = try await service.findRemoteAssetProofs(for: [compound, single])
            #expect(uncertain[compound] == nil && uncertain[single] == proofs[1])

            var unknownRole = main
            unknownRole.removeValue(forKey: "FileProperties")
            try routeMetadata([unknownRole, related, other])
            let withoutRole = try await service.findRemoteAssetProofs(for: [compound, single])
            #expect(withoutRole[compound] == nil && withoutRole[single] == proofs[1])

            StubURLProtocol.fail(
                "POST /drive/shares/share1/links/fetch_metadata", code: NSURLErrorNotConnectedToInternet)
            await #expect(throws: (any Error).self) {
                try await service.findRemoteAssetProofs(for: [compound, single])
            }
        }

        enum AssetProofInvalidation: CaseIterable, Sendable {
            case remoteMainChanged, indexInvalidated, shutdown
        }

        @Test(arguments: AssetProofInvalidation.allCases)
        func aLinkReadCannotSettleAfterItsBackupStateChanges(_ invalidation: AssetProofInvalidation) async throws {
            let (directory, content) = try IndexStores.makeContent()
            defer { IndexStores.closeContent(content, in: directory) }
            let identity = UploadBackupExternalIdentity(identifier: "single", modificationDate: .distantPast)
            let proof = UploadRemoteAssetIndexRecord(
                externalIdentity: identity, resourceCount: 1, remoteLinkIDs: ["main"], hashKeyEpoch: "epoch")
            try #require(
                content.seedRemoteContentIndex(
                    [], remoteAssetRecords: [proof], unresolvedIssues: [], hashKeyEpoch: "epoch",
                    checkpoint: checkpoint("one")))
            StubURLProtocol.reset()
            HeldRequestGate.reset()
            defer { HeldRequestGate.reset() }
            routeEmptyEvents(from: "one", to: "one")
            HeldRequestGate.hold { $0.url?.path == "/drive/shares/share1/links/fetch_metadata" }
            let service = makeService(content: content, lineage: nil, session: Self.makeSession(holdRequests: true))
            let lookup = Task { try await service.findRemoteAssetProofs(for: [identity]) }
            defer { lookup.cancel() }
            try #require(await HeldRequestGate.waitForHold())

            switch invalidation {
            case .remoteMainChanged: await service.remoteMainsChangedHere()
            case .indexInvalidated: await service.invalidateCachedRemoteState()
            case .shutdown: await service.shutdown()
            }
            HeldRequestGate.release(
                body:
                    #"{"Code":1000,"Links":[{"LinkID":"main","State":1,"FileProperties":{"ActiveRevision":{"Photo":{}}}}]}"#
            )

            switch invalidation {
            case .remoteMainChanged: #expect(try await lookup.value.isEmpty)
            case .indexInvalidated, .shutdown:
                await #expect(throws: CancellationError.self) { _ = try await lookup.value }
            }
        }

        /// An event page with several photos unlocks the parent key once for the whole page, not once per photo.
        @Test func anEventPageUnlocksTheRootKeyOncePerPageNotOncePerPhoto() async throws {
            let fixture = try RepairFixture(unresolved: [])
            defer { fixture.close() }
            let ids = (0..<8).map { "page-photo-\($0)" }
            let events = ids.map {
                #"{"EventType":2,"ContextShareID":"share1","Link":{"LinkID":"\#($0)","Type":2,"State":1}}"#
            }.joined(separator: ",")
            routeEventPage(
                from: "one",
                json: #"{"Code":1000,"EventID":"two","More":0,"Refresh":0,"Events":[\#(events)]}"#)
            try routeMetadata(
                ids.map {
                    try fixture.keys.activePhoto($0, attributes: #"{"Common":{"Digests":{"SHA1":"abcd"}}}"#)
                })

            try await ProtonUploadDedupeService.refreshRemoteContentIndex(
                material: Self.material(rootKey: fixture.keys.root), session: makeSession(),
                crypto: fixture.keys.crypto, store: fixture.content, lineageStore: fixture.lineage,
                progress: { _ in })

            #expect(fixture.content.remoteContentIndexCheckpoint(hashKeyEpoch: "epoch")?.eventID == "two")
            #expect(fixture.keys.probe.builds == 1, "eight photos, one unlock of the root key")
        }

        @Test func diagnosticsSeparateEventCryptoFromLineageRepairCrypto() async throws {
            let fixture = try RepairFixture(unresolved: ["repair-photo"])
            defer { fixture.close() }
            StubURLProtocol.route(
                "GET /drive/volumes/vol1/events/one",
                json:
                    #"{"Code":1000,"EventID":"two","More":0,"Refresh":0,"Events":[{"EventType":2,"ContextShareID":"share1","Link":{"LinkID":"event-photo","Type":2,"State":1}}]}"#
            )
            try routeMetadata([
                try fixture.keys.activePhoto(
                    "event-photo", attributes: #"{"iOS.photos":{"ICloudID":"private-cloud"}}"#),
                try fixture.keys.activePhoto(
                    "repair-photo", attributes: #"{"iOS.photos":{"ICloudID":"private-cloud"}}"#),
            ])
            let measurements = SupportWorkMeasurements()
            try await ProtonUploadDedupeService.refreshRemoteContentIndex(
                material: Self.material(rootKey: fixture.keys.root), session: makeSession(),
                crypto: fixture.keys.crypto,
                store: fixture.content, lineageStore: fixture.lineage, progress: { _ in },
                workMeasurements: measurements)
            let snapshot = measurements.workMeasurementSupportSnapshot()
            let events = snapshot.passes[SupportMeasurementKind.eventUpdate.rawValue]
            let repairs = snapshot.passes[SupportMeasurementKind.lineageRepair.rawValue]
            #expect(events.completed == 1 && repairs.completed == 1)
            #expect(events.counters[0] == 1 && events.counters[1] == 1)
            #expect(repairs.counters[0] == 1 && repairs.counters[1] == 1)
            #expect(snapshot.passes[SupportMeasurementKind.indexRebuild.rawValue].started == 0)
        }

        private func contentConnection(_ content: UploadIdentityManifestStore) throws -> SQLiteStoreConnection {
            try #require(Mirror(reflecting: content).descendant("connection") as? SQLiteStoreConnection)
        }

        /// Each photo of a backup runs this lookup, so it reads the rows of one content and never counts the index.
        /// A read that fails proves no miss: a miss uploads the photo.
        @Test func aContentLookupNeverCountsTheIndexAndRefusesAFailedRead() async throws {
            StubURLProtocol.reset()
            let (directory, content) = try IndexStores.makeContent()
            defer { IndexStores.closeContent(content, in: directory) }
            #expect(seedMain(in: content))
            routeEmptyEvents(from: "one", to: "two")
            let service = makeService(content: content, lineage: nil)
            try await service.prepareRemoteIndex { _ in }

            let connection = try contentConnection(content)
            let counts = SQLiteStatementFaults(on: connection, fails: false) {
                $0.contains("COUNT(*) FROM remote_content_index")
            }
            let match = try #require(await service.findDuplicate(contentHash: "hash"))
            #expect(match.linkID == "main")
            #expect(match.linkState == .active)
            #expect(try await service.findDuplicate(contentHash: "other") == nil)
            counts.stop()
            #expect(counts.matchedCount == 0)

            let failure = SQLiteStatementFaults(on: connection) {
                $0.contains("SELECT remote_link FROM remote_content_index")
            }
            defer { failure.stop() }
            await #expect(throws: UploadError.internalFailure(.duplicateIndexUnavailable)) {
                _ = try await service.findDuplicate(contentHash: "other")
            }
        }

        @Test func missingBehindOrFailedLineageUsesTheContentEventPath() async throws {
            let (directory, content) = try IndexStores.makeContent()
            defer { IndexStores.closeContent(content, in: directory) }
            for mode in ["absent", "missing", "behind", "failed"] {
                StubURLProtocol.reset()
                let lineage: UploadRemoteLineageIndexStore?
                if mode == "absent" {
                    lineage = nil
                } else {
                    lineage = try #require(
                        UploadRemoteLineageIndexStore(url: directory.appendingPathComponent("\(mode).sqlite")))
                }
                defer { lineage?.close() }
                if mode == "behind" || mode == "failed" {
                    #expect(
                        lineage?.replaceRows(
                            identities: [], lineage: [], hashKeyEpoch: "epoch", eventID: "older",
                            unresolvedRemoteLinkIDs: []) == true)
                }
                if mode == "failed" {
                    #expect(
                        lineage?.replaceRows(
                            identities: [
                                .init(
                                    hashKeyEpoch: "wrong", remoteLinkID: "bad", externalIdentifier: "cloud",
                                    isMain: true)
                            ],
                            lineage: [], hashKeyEpoch: "epoch", eventID: "one", unresolvedRemoteLinkIDs: []) == false)
                }
                #expect(seedMain(in: content))
                routeEmptyEvents(from: "one", to: "two")
                try await refresh(content: content, lineage: lineage)
                #expect(content.remoteContentIndexCheckpoint(hashKeyEpoch: "epoch")?.eventID == "two")
                #expect(
                    content.remoteContentRecords(contentHash: "hash", hashKeyEpoch: "epoch", limit: 1)?.first?
                        .remoteLinkID == "main")
                #expect(StubURLProtocol.requests().map(\.path) == ["/drive/volumes/vol1/events/one"])
                if let lineage {
                    #expect(lineage.health(hashKeyEpoch: "epoch", contentCheckpoint: checkpoint("two")) == .incomplete)
                }
            }
        }

        /// An account indexed before the lineage index existed has a content checkpoint and no lineage checkpoint.
        /// The index preparation then asks for one full build, which fills both indexes at the same event.
        @Test func aLineageReadRebuildsAMissingOrBehindLineageIndexUnlessItCannotWrite() async throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            for mode in ["missing", "behind", "current", "failed"] {
                let content = try #require(
                    UploadIdentityManifestStore(url: directory.appendingPathComponent("content-\(mode).sqlite")))
                defer { content.close() }
                let lineage = try #require(
                    UploadRemoteLineageIndexStore(url: directory.appendingPathComponent("\(mode).sqlite")))
                defer { lineage.close() }
                if mode != "missing" {
                    #expect(
                        lineage.replaceRows(
                            identities: [], lineage: [], hashKeyEpoch: "epoch",
                            eventID: mode == "current" ? "one" : "older", unresolvedRemoteLinkIDs: []))
                }
                if mode == "failed" {
                    #expect(
                        !lineage.replaceRows(
                            identities: [
                                .init(
                                    hashKeyEpoch: "wrong", remoteLinkID: "bad", externalIdentifier: "cloud",
                                    isMain: true)
                            ],
                            lineage: [], hashKeyEpoch: "epoch", eventID: "one", unresolvedRemoteLinkIDs: []))
                    #expect(!lineage.acceptsWrites)
                }
                #expect(seedMain(in: content))
                StubURLProtocol.reset()
                routeEmptyEvents(from: "one", to: "two")
                StubURLProtocol.route("GET /drive/volumes/vol1/events/latest", json: #"{"Code":1000,"EventID":"two"}"#)
                StubURLProtocol.route("GET /drive/volumes/vol1/photos", json: #"{"Code":1000,"Photos":[]}"#)

                try await refresh(content: content, lineage: lineage, rebuildsMissingLineage: true)

                let paths = StubURLProtocol.requests().map(\.path)
                let contentCheckpoint = content.remoteContentIndexCheckpoint(hashKeyEpoch: "epoch")
                #expect(contentCheckpoint?.eventID == "two", "\(mode)")
                if mode == "missing" || mode == "behind" {
                    #expect(!paths.contains("/drive/volumes/vol1/events/one"), "\(mode): \(paths)")
                    #expect(paths.contains { $0.hasPrefix("/drive/volumes/vol1/photos") }, "\(mode): \(paths)")
                    #expect(
                        lineage.health(hashKeyEpoch: "epoch", contentCheckpoint: contentCheckpoint) == .complete,
                        "\(mode)")
                } else {
                    #expect(paths == ["/drive/volumes/vol1/events/one"], "\(mode): \(paths)")
                }
            }
        }

        /// After an upgrade, the first resolve of an edited photo reads the missing lineage index as incomplete and
        /// starts no full build, which would hold every duplicate lookup without progress. The index preparation of
        /// the backup and of Duplicates builds it once and reports the progress of that build.
        @Test func aResolveStartsNoLineageRebuildAndTheIndexPreparationRunsItWithProgress() async throws {
            let stores = try IndexStores()
            defer { stores.close() }
            let (content, lineage) = (stores.content, stores.lineage)
            #expect(seedMain(in: content))
            StubURLProtocol.reset()
            routeEmptyEvents(from: "one", to: "two")
            StubURLProtocol.route("GET /drive/volumes/vol1/events/latest", json: #"{"Code":1000,"EventID":"two"}"#)
            StubURLProtocol.route("GET /drive/volumes/vol1/photos", json: #"{"Code":1000,"Photos":[]}"#)
            let service = makeService(content: content, lineage: lineage)

            let read = try await service.activeMainLinkIDs(forExternalIdentifier: "cloud")

            #expect(!read.complete, "an incomplete lineage index proves nothing")
            let resolvePaths = StubURLProtocol.requests().map(\.path)
            #expect(resolvePaths == ["/drive/volumes/vol1/events/one"], "\(resolvePaths)")

            let progress = PreparationLog()
            try await service.prepareRemoteIndex { await progress.append($0) }

            let paths = StubURLProtocol.requests().map(\.path).dropFirst(resolvePaths.count)
            #expect(paths.contains { $0.hasPrefix("/drive/volumes/vol1/photos") }, "\(paths)")
            let phases = await progress.steps.map(\.phase)
            #expect(phases.contains(.indexing), "\(phases)")
            #expect(phases.last == .ready)
            let contentCheckpoint = content.remoteContentIndexCheckpoint(hashKeyEpoch: "epoch")
            #expect(lineage.health(hashKeyEpoch: "epoch", contentCheckpoint: contentCheckpoint) == .complete)

            let before = StubURLProtocol.requests().count
            try await service.prepareRemoteIndex { _ in }
            let later = StubURLProtocol.requests().dropFirst(before).map(\.path)
            #expect(!later.contains { $0.hasPrefix("/drive/volumes/vol1/photos") }, "the rebuild runs once")
        }

        /// A background window that expires while its pass waits for the index build must end at once. The build
        /// itself keeps running: a later preparation joins it instead of starting a second one, and the timeline
        /// metadata pass stays held until the build ends.
        @Test func aCancelledIndexPreparationStopsWaitingAndTheBuildKeepsRunning() async throws {
            let stores = try IndexStores()
            defer { stores.close() }
            let (content, lineage) = (stores.content, stores.lineage)
            #expect(seedMain(in: content))
            StubURLProtocol.reset()
            routeEmptyEvents(from: "one", to: "two")
            StubURLProtocol.route("GET /drive/volumes/vol1/events/latest", json: #"{"Code":1000,"EventID":"two"}"#)
            StubURLProtocol.hang("GET /drive/volumes/vol1/photos")
            let gate = TimelineMetadataStartGate(startLimit: .seconds(60), limit: .seconds(60), sleep: Self.neverFires)
            let service = makeService(content: content, lineage: lineage, firstBuildGate: gate)
            func listings() -> Int {
                StubURLProtocol.requests().filter { $0.path.hasPrefix("/drive/volumes/vol1/photos") }.count
            }
            let laterProgress = LockedOutcome()
            func preparation(reporting reported: LockedOutcome? = nil) -> (Task<Void, Never>, LockedOutcome) {
                let cancelled = LockedOutcome()
                let task = Task {
                    do {
                        try await service.prepareRemoteIndex { _ in reported?.set(true) }
                        cancelled.set(false)
                    } catch {
                        cancelled.set(error is CancellationError)
                    }
                }
                return (task, cancelled)
            }

            let (window, windowCancelled) = preparation()
            try await waitUntil { listings() > 0 }
            #expect(listings() == 1, "the build reached its library listing")
            window.cancel()
            // The listing hangs until the build is invalidated, so the build cannot end before the window does: the
            // window stopped waiting for it instead of waiting until the build ended.
            await windowCancelled.wait()
            #expect(windowCancelled.value == true, "the expired window ended with a cancellation")
            #expect(await service.hasUnfinishedRemoteContentIndexBuild, "the build keeps running after the window")

            let released = LockedOutcome()
            let pass = Task {
                await gate.wait()
                released.set(true)
            }
            let (later, laterCancelled) = preparation(reporting: laterProgress)
            // The later preparation reports loading just before it joins the running build.
            await laterProgress.wait()
            try await Task.sleep(for: .milliseconds(300))
            #expect(listings() == 1, "a later preparation joins the running build")
            #expect(released.value == nil, "the metadata pass stays held while the build runs")
            later.cancel()
            await laterCancelled.wait()
            #expect(laterCancelled.value == true, "the joined preparation ended with a cancellation")
            #expect(await service.hasUnfinishedRemoteContentIndexBuild, "the build keeps running after the joiner")
            #expect(released.value == nil, "the joined preparation stopped waiting before the build ended")

            // The end of the build, here through an invalidation, releases the metadata pass.
            await service.invalidateCachedRemoteState()
            await released.wait()
            #expect(released.value == true, "the end of the build releases the metadata pass")
            pass.cancel()
        }

        /// Polls a state that only the stub URL protocol or the gate reports. No time limit decides the result: the
        /// safety net only ends a wait that nothing else ended, and the next expectation of the caller then fails.
        private func waitUntil(_ condition: () async -> Bool) async throws {
            let clock = ContinuousClock()
            let begin = clock.now
            while await !condition(), clock.now - begin < testSafetyNet {
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        /// Sign-out closes the account's stores after the shutdown of its work. A build that a cancelled waiter left
        /// running must end first, and no build starts after the shutdown.
        @Test func theShutdownEndsTheRunningBuildAndStartsNoOther() async throws {
            let stores = try IndexStores()
            defer { stores.close() }
            let (content, lineage) = (stores.content, stores.lineage)
            #expect(seedMain(in: content))
            StubURLProtocol.reset()
            routeEmptyEvents(from: "one", to: "two")
            StubURLProtocol.route("GET /drive/volumes/vol1/events/latest", json: #"{"Code":1000,"EventID":"two"}"#)
            StubURLProtocol.hang("GET /drive/volumes/vol1/photos")
            let gate = TimelineMetadataStartGate(startLimit: .seconds(60), limit: .seconds(60), sleep: Self.neverFires)
            let service = makeService(content: content, lineage: lineage, firstBuildGate: gate)
            func listings() -> Int {
                StubURLProtocol.requests().filter { $0.path.hasPrefix("/drive/volumes/vol1/photos") }.count
            }
            let window = Task { try await service.prepareRemoteIndex { _ in } }
            try await waitUntil { listings() > 0 }
            #expect(listings() == 1, "the build reached its library listing")
            window.cancel()
            _ = await window.result

            // The hanging listing ends only when the shutdown cancels the build.
            let ended = LockedOutcome()
            let shutdown = Task {
                await service.shutdown()
                // The shutdown returns only after the build ended, so no build can touch the stores after it.
                ended.set(!(await service.hasUnfinishedRemoteContentIndexBuild))
            }
            await ended.wait()
            #expect(ended.value == true, "the shutdown ended the running build")
            shutdown.cancel()
            // The cancelled build ended, so the metadata pass that the cancelled preparation left held is released.
            let released = LockedOutcome()
            let pass = Task {
                await gate.wait()
                released.set(true)
            }
            defer { pass.cancel() }
            await released.wait()
            #expect(released.value == true, "the shutdown cancelled the build")

            let requestsBefore = StubURLProtocol.requests().count
            let afterShutdown = LockedOutcome()
            let late = Task {
                do {
                    try await service.prepareRemoteIndex { _ in }
                    afterShutdown.set(false)
                } catch {
                    afterShutdown.set(error is CancellationError)
                }
            }
            await afterShutdown.wait()
            late.cancel()
            #expect(afterShutdown.value == true, "a preparation after the shutdown ends with a cancellation")
            #expect(StubURLProtocol.requests().count == requestsBefore, "no build starts after the shutdown")
        }

        /// An invalidation cancels a build without waiting for it. The shutdown still waits for that build, so it cannot
        /// touch the stores after the shutdown.
        @Test func theShutdownWaitsForABuildThatAnInvalidationCancelled() async throws {
            let stores = try IndexStores()
            defer { stores.close() }
            let (content, lineage) = (stores.content, stores.lineage)
            #expect(seedMain(in: content))
            StubURLProtocol.reset()
            routeEmptyEvents(from: "one", to: "two")
            StubURLProtocol.route("GET /drive/volumes/vol1/events/latest", json: #"{"Code":1000,"EventID":"two"}"#)
            StubURLProtocol.hang("GET /drive/volumes/vol1/photos")
            let service = makeService(content: content, lineage: lineage)
            func listings() -> Int {
                StubURLProtocol.requests().filter { $0.path.hasPrefix("/drive/volumes/vol1/photos") }.count
            }
            let pass = Task { try await service.prepareRemoteIndex { _ in } }
            try await waitUntil { listings() > 0 }
            #expect(listings() == 1, "the build reached its library listing")

            await service.invalidateCachedRemoteState()
            await service.shutdown()

            #expect(
                !(await service.hasUnfinishedRemoteContentIndexBuild),
                "the cancelled build ended before the shutdown returned")
            _ = await pass.result
        }

        /// A preparation that needs the first full build can stop while a shorter refresh runs. The end of that refresh
        /// is not the end of the first full build, so the timeline metadata pass stays held.
        @Test func theEndOfAShorterRefreshKeepsThePassHeldForTheFirstFullBuild() async throws {
            let stores = try IndexStores()
            defer { stores.close() }
            let (content, lineage) = (stores.content, stores.lineage)
            #expect(seedMain(in: content))
            StubURLProtocol.reset()
            StubURLProtocol.hang("GET /drive/volumes/vol1/events/one")
            let gate = TimelineMetadataStartGate(startLimit: .seconds(60), limit: .seconds(60), sleep: Self.neverFires)
            let service = makeService(content: content, lineage: lineage, firstBuildGate: gate)
            func eventReads() -> Int {
                StubURLProtocol.requests().filter { $0.path.hasPrefix("/drive/volumes/vol1/events/one") }.count
            }
            // An asset proof starts the shorter refresh of the events, which hangs.
            let proof = Task {
                try await service.findRemoteAssetProofs(for: [
                    UploadBackupExternalIdentity(identifier: "asset", modificationDate: Date(timeIntervalSince1970: 0))
                ])
            }
            try await waitUntil { eventReads() > 0 }
            #expect(eventReads() == 1, "the shorter refresh reads the events")
            // The preparation needs the lineage rebuild, waits for the running refresh and then stops.
            let loading = LockedOutcome()
            let preparation = Task { try await service.prepareRemoteIndex { _ in loading.set(true) } }
            await loading.wait()
            try await Task.sleep(for: .milliseconds(300))
            preparation.cancel()
            _ = await preparation.result
            let released = LockedOutcome()
            let pass = Task {
                await gate.wait()
                released.set(true)
            }
            defer { pass.cancel() }

            // The refresh ends without the lineage rebuild.
            await service.invalidateCachedRemoteState()
            _ = await proof.result
            try await Task.sleep(for: .milliseconds(300))

            #expect(released.value == nil, "the pass stays held for the first full build")
        }

        /// Series dissolution and the edit replacement hold the service directly, so they can reach it after the shutdown.
        /// The identity stores may be closed by then, so neither method writes any more.
        @Test func aServiceThatIsShutDownInvalidatesNothingAndRecordsNothing() async throws {
            let (directory, content) = try IndexStores.makeContent()
            defer { IndexStores.closeContent(content, in: directory) }
            let fingerprint = SHA256.hash(data: Data("a\0".utf8)).lowercaseHexString
            let service = makeService(content: content, lineage: nil)
            await service.recordUploaded(contentHash: "early", remoteLinkID: "link-early")
            #expect(
                content.remoteContentRecords(contentHash: "early", hashKeyEpoch: "epoch", limit: 1)?.first != nil,
                "before the shutdown")
            // A new record ends a staged build, so the build starts after it.
            #expect(
                content.beginRemoteContentIndexBuild(
                    hashKeyEpoch: "epoch", eventID: "e1", sourceFingerprint: fingerprint, total: 1, updatedAt: Date())
                    != nil)
            #expect(content.remoteContentIndexBuildCheckpoint(hashKeyEpoch: "epoch") != nil, "the staged build exists")

            await service.shutdown()
            await service.invalidateCachedRemoteState()
            await service.recordUploaded(contentHash: "late", remoteLinkID: "link-late")

            #expect(
                content.remoteContentIndexBuildCheckpoint(hashKeyEpoch: "epoch") != nil,
                "the invalidation after the shutdown leaves the staged build alone")
            #expect(
                content.remoteContentRecords(contentHash: "late", hashKeyEpoch: "epoch", limit: 1)?.first == nil,
                "no write after the shutdown")
        }

        /// Sequence B: a lineage rebuild L, whose preparation was cancelled, is cancelled by an invalidation, and another
        /// caller starts a build N before L ends. L's end must neither release the metadata pass nor clear N.
        private func sequenceB(
            _ body: (_ service: ProtonUploadDedupeService, _ gate: TimelineMetadataStartGate, _ released: LockedOutcome)
                async throws -> Void
        ) async throws {
            try await invalidatedLineageRebuild { service, gate, released, holdsTheBuild in
                let requestsBeforeN = StubURLProtocol.requests().count
                let newer = Task {
                    try await service.findRemoteAssetProofs(for: [
                        UploadBackupExternalIdentity(
                            identifier: "asset", modificationDate: Date(timeIntervalSince1970: 0))
                    ])
                }
                try await waitUntil { StubURLProtocol.requests().count != requestsBeforeN }
                #expect(await service.unfinishedRemoteContentIndexBuildCount == 2, "L and N run")

                await holdsTheBuild.open()
                try await waitUntil { await service.unfinishedRemoteContentIndexBuildCount <= 1 }
                #expect(await service.unfinishedRemoteContentIndexBuildCount == 1, "L ended and N still runs")
                try await body(service, gate, released)
                await service.shutdown()
                newer.cancel()
                _ = await newer.result
            }
        }

        /// A lineage rebuild L, whose preparation was cancelled, is cancelled by an invalidation. L still waits in the
        /// handler of that preparation, so it has not ended; `holdsTheBuild` lets it end.
        private func invalidatedLineageRebuild(
            _ body: (
                _ service: ProtonUploadDedupeService, _ gate: TimelineMetadataStartGate, _ released: LockedOutcome,
                _ holdsTheBuild: HandlerGate
            ) async throws -> Void
        ) async throws {
            let stores = try IndexStores()
            defer { stores.close() }
            let (content, lineage) = (stores.content, stores.lineage)
            #expect(seedMain(in: content))
            StubURLProtocol.reset()
            StubURLProtocol.route("GET /drive/volumes/vol1/events/latest", json: #"{"Code":1000,"EventID":"one"}"#)
            StubURLProtocol.hang("GET /drive/volumes/vol1/photos")
            StubURLProtocol.hang("GET /drive/volumes/vol1/events/one")
            let gate = TimelineMetadataStartGate(startLimit: .seconds(60), limit: .seconds(60), sleep: Self.neverFires)
            let service = makeService(content: content, lineage: lineage, firstBuildGate: gate)
            let released = LockedOutcome()
            let pass = Task {
                await gate.wait()
                released.set(true)
            }
            defer { pass.cancel() }
            let holdsTheBuild = HandlerGate()
            let reachedTheBuild = LockedOutcome()

            // The preparation's handler holds the lineage rebuild L at its first progress, before L asks for anything.
            let calls = LockedCount()
            let preparation = Task {
                try await service.prepareRemoteIndex { _ in
                    if calls.next() == 2 {
                        reachedTheBuild.set(true)
                        await holdsTheBuild.wait()
                    }
                }
            }
            await reachedTheBuild.wait()
            #expect(reachedTheBuild.value == true, "L runs and waits in the handler")
            preparation.cancel()
            _ = await preparation.result
            await service.invalidateCachedRemoteState()
            try await body(service, gate, released, holdsTheBuild)
            await holdsTheBuild.open()
            await service.shutdown()
        }

        @Test func theEndOfAnOlderBuildDoesNotClearTheNewerBuild() async throws {
            try await sequenceB { service, _, _ in
                let requests = StubURLProtocol.requests().count
                // A later caller finds N still running and joins it, instead of starting a build of its own.
                let later = Task {
                    try await service.findRemoteAssetProofs(for: [
                        UploadBackupExternalIdentity(
                            identifier: "other", modificationDate: Date(timeIntervalSince1970: 0))
                    ])
                }
                try await Task.sleep(for: .milliseconds(300))
                #expect(StubURLProtocol.requests().count == requests, "no second build started beside N")
                later.cancel()
                _ = await later.result
            }
        }

        /// A build that ended no longer counts as running: once its result is no longer current, the next preparation
        /// refreshes the index again instead of reusing the ended build.
        @Test func anEndedBuildLetsTheNextPreparationRefreshAgain() async throws {
            let stores = try IndexStores()
            defer { stores.close() }
            let (content, lineage) = (stores.content, stores.lineage)
            #expect(seedMain(in: content))
            StubURLProtocol.reset()
            routeEmptyEvents(from: "one", to: "two")
            routeEmptyEvents(from: "two", to: "two")
            StubURLProtocol.route("GET /drive/volumes/vol1/events/latest", json: #"{"Code":1000,"EventID":"two"}"#)
            StubURLProtocol.route("GET /drive/volumes/vol1/photos", json: #"{"Code":1000,"Photos":[]}"#)
            let service = makeService(content: content, lineage: lineage)
            func eventReads() -> Int {
                StubURLProtocol.requests().filter { $0.path.hasPrefix("/drive/volumes/vol1/events") }.count
            }

            try await service.prepareRemoteIndex { _ in }
            let afterFirst = eventReads()
            #expect(afterFirst > 0, "the first preparation reads the events")
            // A trash of main photos on this device makes the refreshed index no longer current.
            await service.remoteMainsChangedHere()
            try await service.prepareRemoteIndex { _ in }

            #expect(eventReads() > afterFirst, "the next preparation refreshes again")
        }

        /// A merge trashes main photos while the library check runs. The trash is a later event than the build, so the
        /// staged build stays and resumes where it stopped; a full invalidation still discards it.
        @Test func aTrashOfMainPhotosKeepsTheStagedBuildAndTheBuildResumes() async throws {
            let (directory, content) = try IndexStores.makeContent()
            defer { IndexStores.closeContent(content, in: directory) }
            let fingerprint = SHA256.hash(data: Data("a\0b\0".utf8)).lowercaseHexString
            let build = try #require(
                content.beginRemoteContentIndexBuild(
                    hashKeyEpoch: "epoch", eventID: "e1", sourceFingerprint: fingerprint, total: 2, updatedAt: Date()))
            #expect(
                content.appendRemoteContentIndexBuild(
                    records: ["a", "b"].map { .init(contentHash: "same", hashKeyEpoch: "epoch", remoteLinkID: $0) },
                    unresolvedIssues: [], externalIdentities: [], hashKeyEpoch: "epoch", buildID: build.buildID,
                    nextCursor: 2, updatedAt: Date()))
            let service = makeService(content: content, lineage: nil)

            await service.remoteMainsChangedHere()

            #expect(content.remoteContentIndexBuildCheckpoint(hashKeyEpoch: "epoch")?.cursor == 2)
            StubURLProtocol.reset()
            StubURLProtocol.route("GET /drive/volumes/vol1/events/latest", json: #"{"Code":1000,"EventID":"e1"}"#)
            StubURLProtocol.route(
                "GET /drive/volumes/vol1/photos",
                json: #"{"Code":1000,"Photos":[{"LinkID":"a","CaptureTime":1,"Tags":[],"RelatedPhotos":[]},"#
                    + #"{"LinkID":"b","CaptureTime":2,"Tags":[],"RelatedPhotos":[]}]}"#)
            let connection = try contentConnection(content)
            for table in ["external", "unresolved"] {
                let fault = SQLiteStatementFaults(on: connection) {
                    $0.hasPrefix("SELECT") && $0.contains("FROM remote_content_build_\(table) WHERE")
                }
                defer { fault.stop() }
                await #expect(throws: UploadError.internalFailure(.duplicateIndexNotSaved)) {
                    try await service.prepareRemoteIndex { _ in }
                }
                #expect(fault.firedCount == 1)
                #expect(content.remoteContentIndexBuildCheckpoint(hashKeyEpoch: "epoch")?.buildID == build.buildID)
            }
            try await service.prepareRemoteIndex { _ in }
            let paths = StubURLProtocol.requests().map(\.path)
            #expect(!paths.contains { $0.contains("fetch_metadata") }, "the build resumes after its rows: \(paths)")
            #expect(content.remoteContentIndexCheckpoint(hashKeyEpoch: "epoch")?.eventID == "e1")
            #expect(content.remoteContentDuplicateGroups(hashKeyEpoch: "epoch") == ["same": ["a", "b"]])

            let second = try #require(
                content.beginRemoteContentIndexBuild(
                    hashKeyEpoch: "epoch", eventID: "e2", sourceFingerprint: fingerprint, total: 2, updatedAt: Date()))
            #expect(second.cursor == 0)
            await service.invalidateCachedRemoteState()
            #expect(content.remoteContentIndexBuildCheckpoint(hashKeyEpoch: "epoch") == nil)
            routeEventPage(from: "e1", json: #"{"Code":1000,"EventID":"e2","More":0,"Refresh":1,"Events":[]}"#)
            StubURLProtocol.route("GET /drive/volumes/vol1/events/latest", json: #"{"Code":1000,"EventID":"e2"}"#)
            try routeMetadata([["LinkID": "a", "State": 2], ["LinkID": "b", "State": 2]])
            for row in [
                "unresolved VALUES('epoch','a','unknown',0,0,NULL,'e2')",
                "external VALUES('epoch','a','photo','bad')",
                "external VALUES('epoch','a','',0)",
                "unresolved VALUES('epoch',x'61','endpointFailure',0,0,NULL,'e2')",
                "external VALUES('epoch',x'61','photo',0)",
                "external VALUES('epoch',char(233),'one',0),('epoch','e'||char(769),'two',0)",
                "external VALUES('epoch','a','photo'||char(0)||'b',0)",
                "external VALUES('epoch','a',CAST(x'ff' AS TEXT),0)",
                "unresolved VALUES('epoch','','endpointFailure',0,0,NULL,'e2')",
                "unresolved VALUES('epoch','a','endpointFailure',0,0,NULL,'')",
            ] {
                let staged = try #require(
                    content.beginRemoteContentIndexBuild(
                        hashKeyEpoch: "epoch", eventID: "e2", sourceFingerprint: fingerprint, total: 2,
                        updatedAt: Date()))
                #expect(
                    content.appendRemoteContentIndexBuild(
                        records: [], unresolvedIssues: [], externalIdentities: [],
                        hashKeyEpoch: "epoch", buildID: staged.buildID, nextCursor: 2, updatedAt: Date()))
                let insert = "INSERT INTO remote_content_build_\(row)"
                #expect(connection.withLock { sqlite3_exec(connection.database, insert, nil, nil, nil) } == SQLITE_OK)
                await #expect(throws: UploadError.internalFailure(.duplicateIndexNotSaved)) {
                    try await refresh(content: content, lineage: nil)
                }
                #expect(content.remoteContentIndexBuildCheckpoint(hashKeyEpoch: "epoch") == nil)
                #expect(content.remoteContentDuplicateGroups(hashKeyEpoch: "epoch") == ["same": ["a", "b"]])
            }
            try await refresh(content: content, lineage: nil)
            #expect(content.remoteContentIndexCheckpoint(hashKeyEpoch: "epoch")?.eventID == "e2")
            #expect(Set(try metadataRequestLinkIDs()) == ["a", "b"])
        }

        @Test func lineageWriteFailureDisablesFurtherWritesWhileContentKeepsRefreshing() async throws {
            let stores = try failingLineageSaveFixture()
            defer { stores.close() }
            let (content, lineage) = (stores.content, stores.lineage)
            var db: OpaquePointer?
            #expect(sqlite3_open(stores.directory.appendingPathComponent("lineage.sqlite").path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            routeEmptyEvents(from: "one", to: "two")
            try await refresh(content: content, lineage: lineage)
            #expect(content.remoteContentIndexCheckpoint(hashKeyEpoch: "epoch")?.eventID == "two")
            #expect(lineage.health(hashKeyEpoch: "epoch", contentCheckpoint: checkpoint("one")) == .incomplete)
            #expect(sqlite3_exec(db, "DROP TRIGGER reject_checkpoint;", nil, nil, nil) == SQLITE_OK)
            #expect(
                !lineage.replaceRows(
                    identities: [], lineage: [], hashKeyEpoch: "epoch", eventID: "two", unresolvedRemoteLinkIDs: []))
            routeEmptyEvents(from: "two", to: "three")
            try await refresh(content: content, lineage: lineage)
            #expect(content.remoteContentIndexCheckpoint(hashKeyEpoch: "epoch")?.eventID == "three")
            #expect(
                content.remoteContentRecords(contentHash: "hash", hashKeyEpoch: "epoch", limit: 1)?.first?.remoteLinkID
                    == "main")
            #expect(lineage.health(hashKeyEpoch: "epoch", contentCheckpoint: checkpoint("three")) == .incomplete)
            #expect(
                StubURLProtocol.requests().map(\.path) == [
                    "/drive/volumes/vol1/events/one", "/drive/volumes/vol1/events/two",
                ])
        }

        @Test func lineageSaveFailureMarksTheEventUpdatePassAsPartial() async throws {
            let stores = try failingLineageSaveFixture()
            defer { stores.close() }
            let (content, lineage) = (stores.content, stores.lineage)
            routeEmptyEvents(from: "one", to: "two")
            let collector = SupportWorkMeasurements()
            try await refresh(content: content, lineage: lineage, workMeasurements: collector)
            #expect(content.remoteContentIndexCheckpoint(hashKeyEpoch: "epoch")?.eventID == "two")
            let state = collector.workMeasurementSupportSnapshot().passes[
                SupportMeasurementKind.eventUpdate.rawValue]
            #expect(state.started == 1 && state.completed == 1 && state.inProgress == 0)
            #expect(state.samples.last?.outcome == 1)
        }

        /// The store, the lineage store and the failing-checkpoint trigger that an early lineage save failure needs.
        private func failingLineageSaveFixture() throws -> IndexStores {
            let stores = try IndexStores()
            let (content, lineage, directory) = (stores.content, stores.lineage, stores.directory)
            #expect(seedMain(in: content))
            #expect(
                lineage.replaceRows(
                    identities: [], lineage: [], hashKeyEpoch: "epoch", eventID: "one", unresolvedRemoteLinkIDs: []))
            var db: OpaquePointer?
            #expect(
                sqlite3_open(directory.appendingPathComponent("lineage.sqlite").path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            #expect(
                sqlite3_exec(
                    db,
                    """
                    CREATE TRIGGER reject_checkpoint BEFORE INSERT ON lineage_checkpoint
                    BEGIN SELECT RAISE(ABORT, 'test write failure'); END;
                    """, nil, nil, nil) == SQLITE_OK)
            // Clear requests from earlier passes, including a control pass in the same test.
            StubURLProtocol.reset()
            return stores
        }

        /// The events of a first page whose lineage save fails, with one more page after it.
        private func routeFirstPageWithFailedLineageSave() {
            StubURLProtocol.route(
                "GET /drive/volumes/vol1/events/one",
                json: #"{"Code":1000,"EventID":"two","More":1,"Refresh":0,"Events":[]}"#)
        }

        @Test func laterPagesStillCountAfterAnEarlyLineageSaveFailure() async throws {
            let fixture = try failingLineageSaveFixture()
            defer { fixture.close() }
            let keys = try LineageKeys()
            routeFirstPageWithFailedLineageSave()
            StubURLProtocol.route(
                "GET /drive/volumes/vol1/events/two",
                json:
                    #"{"Code":1000,"EventID":"three","More":0,"Refresh":0,"Events":[{"EventType":2,"ContextShareID":"share1","Link":{"LinkID":"event-photo","Type":2,"State":1}}]}"#
            )
            try routeMetadata([
                try keys.activePhoto("event-photo", attributes: #"{"Common":{"Digests":{"SHA1":"abcd"}}}"#)
            ])
            let collector = SupportWorkMeasurements()
            try await refresh(
                content: fixture.content, lineage: fixture.lineage, rootKey: keys.root,
                workMeasurements: collector)
            #expect(
                fixture.content.remoteContentIndexCheckpoint(hashKeyEpoch: "epoch")?.eventID == "three")
            let state = collector.workMeasurementSupportSnapshot().passes[
                SupportMeasurementKind.eventUpdate.rawValue]
            #expect(state.started == 1 && state.completed == 1 && state.inProgress == 0)
            #expect(state.counters[SupportMeasurementCounter.unlockSucceeded.rawValue] == 1)
            #expect(state.counters[SupportMeasurementCounter.decryptSucceeded.rawValue] == 1)
            #expect(state.samples.last?.outcome == 1)
        }

        @Test func earlyLineageSaveFailureAndALaterPageFailureMarkThePassFailed() async throws {
            let fixture = try failingLineageSaveFixture()
            defer { fixture.close() }
            routeFirstPageWithFailedLineageSave()
            // The second events page stays unrouted: its fetch fails after the lineage save failed.
            let collector = SupportWorkMeasurements()
            await #expect(throws: (any Error).self) {
                try await refresh(
                    content: fixture.content, lineage: fixture.lineage, workMeasurements: collector)
            }
            #expect(
                fixture.content.remoteContentIndexCheckpoint(hashKeyEpoch: "epoch")?.eventID == "two")
            // The trigger aborted the lineage save of the first page and disabled the store. The pass
            // saw this failure before the second page's fetch failed: only that failed write sets
            // writesDisabled while the store stays open.
            #expect(!fixture.lineage.acceptsWrites)
            let state = collector.workMeasurementSupportSnapshot().passes[
                SupportMeasurementKind.eventUpdate.rawValue]
            #expect(state.started == 1 && state.completed == 1 && state.inProgress == 0)
            #expect(state.samples.last?.outcome == 2)
        }

        /// The duration class of an event update includes the time of its later pages: the injected clock
        /// only crosses the highest bound while the second page hangs after the first page's lineage
        /// save failed. A control pass through the same early-failure code, with both pages answered,
        /// stays in class 0 when the clock never moves. No wall-clock time passes in either pass.
        /// A cancellation that URLSession reports for a request of a later page classifies the pass as
        /// cancelled. This is the transport-level counterpart of the caller-side task cancellation
        /// above: it needs no hanging request, only the stubbed transport error.
        @Test func laterPageURLErrorCancelledClassifiesThePassAsCancelled() async throws {
            let fixture = try failingLineageSaveFixture()
            defer { fixture.close() }
            routeFirstPageWithFailedLineageSave()
            StubURLProtocol.fail("GET /drive/volumes/vol1/events/two")
            let collector = SupportWorkMeasurements()
            await #expect(throws: (any Error).self) {
                try await refresh(
                    content: fixture.content, lineage: fixture.lineage, workMeasurements: collector)
            }
            // The first page completed, and its lineage save failed before the transport cancelled.
            #expect(
                fixture.content.remoteContentIndexCheckpoint(hashKeyEpoch: "epoch")?.eventID == "two")
            #expect(!fixture.lineage.acceptsWrites)
            let state = collector.workMeasurementSupportSnapshot().passes[
                SupportMeasurementKind.eventUpdate.rawValue]
            #expect(state.started == 1 && state.completed == 1 && state.inProgress == 0)
            #expect(state.samples.last?.outcome == 3)
        }

        @Test func refreshRequiredEventEndsTheEventUpdatePassBeforeTheNestedRebuild() async throws {
            let stores = try IndexStores()
            defer { stores.close() }
            let (content, lineage) = (stores.content, stores.lineage)
            #expect(seedMain(in: content))
            #expect(
                lineage.replaceRows(
                    identities: [], lineage: [], hashKeyEpoch: "epoch", eventID: "one", unresolvedRemoteLinkIDs: []))
            StubURLProtocol.reset()
            // Refresh:1 starts a nested rebuild; its events/latest fetch stays unrouted and fails.
            StubURLProtocol.route(
                "GET /drive/volumes/vol1/events/one",
                json: #"{"Code":1000,"EventID":"two","More":0,"Refresh":1,"Events":[]}"#)
            let collector = SupportWorkMeasurements()
            await #expect(throws: (any Error).self) {
                try await refresh(content: content, lineage: lineage, workMeasurements: collector)
            }
            let snapshot = collector.workMeasurementSupportSnapshot()
            let events = snapshot.passes[SupportMeasurementKind.eventUpdate.rawValue]
            let rebuild = snapshot.passes[SupportMeasurementKind.indexRebuild.rawValue]
            #expect(events.started == 1 && events.completed == 1 && events.inProgress == 0)
            #expect(events.samples.last?.outcome == 1)
            #expect(rebuild.started == 1 && rebuild.completed == 1 && rebuild.inProgress == 0)
            #expect(rebuild.samples.last?.outcome == 2)
        }

        @Test func missingLineageStagingDoesNotRestartAResumedContentBuild() async throws {
            let stores = try IndexStores()
            defer { stores.close() }
            let (content, lineage) = (stores.content, stores.lineage)
            let fingerprint = SHA256.hash(data: Data("main\0".utf8)).map { String(format: "%02x", $0) }.joined()
            let build = try #require(
                content.beginRemoteContentIndexBuild(
                    hashKeyEpoch: "epoch", eventID: "one", sourceFingerprint: fingerprint, total: 1, updatedAt: Date()))
            #expect(
                content.appendRemoteContentIndexBuild(
                    records: [.init(contentHash: "hash", hashKeyEpoch: "epoch", remoteLinkID: "main")],
                    unresolvedIssues: [], externalIdentities: [], hashKeyEpoch: "epoch", buildID: build.buildID,
                    nextCursor: 1, updatedAt: Date()))
            StubURLProtocol.reset()
            StubURLProtocol.route("GET /drive/volumes/vol1/events/latest", json: #"{"Code":1000,"EventID":"one"}"#)
            StubURLProtocol.route(
                "GET /drive/volumes/vol1/photos",
                json: #"{"Code":1000,"Photos":[{"LinkID":"main","CaptureTime":1,"Tags":[],"RelatedPhotos":[]}]}"#)
            try await refresh(content: content, lineage: lineage)
            #expect(
                content.remoteContentRecords(contentHash: "hash", hashKeyEpoch: "epoch", limit: 1)?.first?.remoteLinkID
                    == "main")
            #expect(lineage.health(hashKeyEpoch: "epoch", contentCheckpoint: checkpoint("one")) == .incomplete)
            #expect(StubURLProtocol.requests().map(\.path).filter { $0.contains("fetch_metadata") }.isEmpty)
            #expect(StubURLProtocol.requests().filter { $0.path.hasPrefix("/drive/volumes/vol1/photos") }.count == 2)
        }

        @Test func unresolvedMetadataSurvivesEmptyEventsUntilTheLinksAreRemoved() async throws {
            let stores = try IndexStores()
            defer { stores.close() }
            let (content, lineage) = (stores.content, stores.lineage)
            #expect(
                content.seedRemoteContentIndex(
                    [], unresolvedIssues: [], hashKeyEpoch: "epoch", checkpoint: checkpoint("one")))
            #expect(
                lineage.replaceRows(
                    identities: [], lineage: [], hashKeyEpoch: "epoch", eventID: "one", unresolvedRemoteLinkIDs: []))
            StubURLProtocol.reset()
            StubURLProtocol.route(
                "GET /drive/volumes/vol1/events/one",
                json: #"""
                    {"Code":1000,"EventID":"two","More":0,"Refresh":0,"Events":[
                        {"EventType":2,"ContextShareID":"share1","Link":{"LinkID":"missing","Type":2,"State":1}},
                        {"EventType":2,"ContextShareID":"share1","Link":{"LinkID":"state","Type":2,"State":1}},
                        {"EventType":2,"ContextShareID":"share1","Link":{"LinkID":"photo","Type":2,"State":1}},
                        {"EventType":2,"ContextShareID":"share1","Link":{"LinkID":"unknown","Type":2,"State":99}}
                    ]}
                    """#)
            StubURLProtocol.route(
                "POST /drive/shares/share1/links/fetch_metadata",
                json: #"""
                    {"Code":1000,"Links":[
                        {"LinkID":"state","Type":2,"FileProperties":{"ActiveRevision":{"Photo":{}}}},
                        {"LinkID":"photo","Type":2,"State":1}
                    ]}
                    """#)
            try await refresh(content: content, lineage: lineage)
            #expect(lineage.hasCheckpoint(hashKeyEpoch: "epoch", eventID: "two"))
            #expect(lineage.health(hashKeyEpoch: "epoch", contentCheckpoint: checkpoint("two")) == .incomplete)
            #expect(lineage.activeMainLinkIDs(forExternalIdentifier: "cloud", hashKeyEpoch: "epoch").isEmpty)
            routeEmptyEvents(from: "two", to: "three")
            try await refresh(content: content, lineage: lineage)
            #expect(lineage.health(hashKeyEpoch: "epoch", contentCheckpoint: checkpoint("three")) == .incomplete)
            StubURLProtocol.route(
                "GET /drive/volumes/vol1/events/three",
                json: #"""
                    {"Code":1000,"EventID":"four","More":0,"Refresh":0,"Events":[
                        {"EventType":0,"Link":{"LinkID":"missing"}},
                        {"EventType":0,"Link":{"LinkID":"state"}},
                        {"EventType":0,"Link":{"LinkID":"photo"}},
                        {"EventType":0,"Link":{"LinkID":"unknown"}}
                    ]}
                    """#)
            try await refresh(content: content, lineage: lineage)
            #expect(lineage.health(hashKeyEpoch: "epoch", contentCheckpoint: checkpoint("four")) == .complete)
            #expect(!StubURLProtocol.requests().contains { $0.path.contains("/photos") })
        }

        /// One failed metadata read during a build left a link unresolved. The next event apply reads it again, so the
        /// index becomes complete without a full build.
        @Test func aRepairCompletesTheIndexAfterOneFailedRead() async throws {
            let stores = try IndexStores()
            defer { stores.close() }
            let (content, lineage) = (stores.content, stores.lineage)
            let keys = try LineageKeys()
            #expect(
                content.seedRemoteContentIndex(
                    [], unresolvedIssues: [], hashKeyEpoch: "epoch", checkpoint: checkpoint("one")))
            #expect(
                lineage.replaceRows(
                    identities: [], lineage: [], hashKeyEpoch: "epoch", eventID: "one",
                    unresolvedRemoteLinkIDs: ["photo", "trashed"]))
            StubURLProtocol.reset()
            routeEmptyEvents(from: "one", to: "two")
            try routeMetadata([
                try keys.activePhoto(
                    "photo",
                    attributes: #"{"iOS.photos":{"ICloudID":"cloud"},"#
                        + #""EncryptedMemories.lineage":{"V":1,"Reason":"edit","Replaces":["old"]}}"#),
                ["LinkID": "trashed", "Type": 2, "State": 2],
            ])

            try await refresh(content: content, lineage: lineage, rootKey: keys.root)

            #expect(lineage.health(hashKeyEpoch: "epoch", contentCheckpoint: checkpoint("two")) == .complete)
            #expect(lineage.activeMainLinkIDs(forExternalIdentifier: "cloud", hashKeyEpoch: "epoch") == ["photo"])
            #expect(lineage.replacingMainLinkIDs(ofReplacedLink: "old", hashKeyEpoch: "epoch") == ["photo"])
            #expect(try metadataRequestLinkIDs().sorted() == ["photo", "trashed"])
        }

        /// A content row whose request failed is read again by a later refresh: a bounded batch, the oldest attempt
        /// first, at most once per interval, and never on a hot device or at memory pressure.
        @Test func aRefreshReadsFailedContentRowsAgain() async throws {
            let stores = try IndexStores()
            defer { stores.close() }
            let (content, keys) = (stores.content, try LineageKeys())
            let now = Date().timeIntervalSince1970.rounded(.down)
            func issue(
                _ link: String, attempted: TimeInterval?,
                _ reason: UploadRemoteContentIndexIssue.Reason = .endpointFailure
            ) -> UploadRemoteContentIndexIssue {
                let date = Date(timeIntervalSince1970: attempted ?? 0)
                return .init(
                    remoteLinkID: link, reason: reason, firstObservedAt: date, lastObservedAt: date,
                    lastRepairAttemptAt: attempted.map { _ in date }, indexGeneration: "zero")
            }
            let week = now - 7 * 86_400
            let failing = (0..<148).map { "failing\($0)" }
            let identity = UploadBackupExternalIdentity(identifier: "cloud", revision: .init(rawValue: 1))
            let proof = UploadRemoteAssetIndexRecord(
                externalIdentity: identity, resourceCount: 1, remoteLinkIDs: ["photo"], hashKeyEpoch: "epoch")
            let checked = UploadRemoteContentIndexRecord(
                contentHash: "checked", hashKeyEpoch: "epoch", remoteLinkID: "checked")
            #expect(
                content.seedRemoteContentIndex(
                    [checked, .init(contentHash: "trashed", hashKeyEpoch: "epoch", remoteLinkID: "trashed")],
                    remoteAssetRecords: [proof],
                    unresolvedIssues: (["photo"] + failing).map { issue($0, attempted: week) } + [
                        issue("trashed", attempted: nil),
                        issue("a-newer", attempted: week + 1), issue("recent", attempted: now - 1_800),
                        issue("unreadable", attempted: week, .decryptFailure),
                    ],
                    hashKeyEpoch: "epoch", checkpoint: checkpoint("one")))
            #expect(
                content.seedRemoteContentIndex(
                    [], unresolvedIssues: [issue("photo", attempted: week)], hashKeyEpoch: "other",
                    checkpoint: checkpoint("one")))
            let before = try unresolvedRows(in: stores.directory)
            StubURLProtocol.reset()
            routeEmptyEvents(from: "one", to: "one")
            try routeMetadata([
                try keys.activePhoto("photo", attributes: #"{"Common":{"Digests":{"SHA1":"ABCD"}}}"#),
                ["LinkID": "trashed", "Type": 2, "State": 2],
            ])
            func refresh(_ runtime: LibraryRuntimeSnapshot = .init()) async throws {
                try await ProtonUploadDedupeService.refreshRemoteContentIndex(
                    material: Self.material(rootKey: keys.root), session: makeSession(), crypto: keys.crypto,
                    store: content, lineageStore: nil, progress: { _ in }, runtime: runtime)
            }

            try await refresh(.init(thermalLevel: .serious))
            try await refresh(.init(memoryPressure: .warning))
            #expect(try metadataRequestLinkIDs().isEmpty)
            #expect(try unresolvedRows(in: stores.directory) == before)

            try await refresh()
            #expect(Set(try metadataRequestLinkIDs()) == Set(failing + ["photo", "trashed"]))
            let hash = ProtonPhotoHMAC.hex(message: "abcd", key: Self.material(rootKey: keys.root).hashKey)
            #expect(
                content.remoteContentRecords(contentHash: hash, hashKeyEpoch: "epoch", limit: 2)?.map(\.remoteLinkID)
                    == ["photo"])
            #expect(
                content.remoteContentRecords(contentHash: "checked", hashKeyEpoch: "epoch", limit: 2) == [checked])
            #expect(content.remoteContentRecords(contentHash: "trashed", hashKeyEpoch: "epoch", limit: 2) == [])
            #expect(content.remoteAssetRecords(for: [identity], hashKeyEpoch: "epoch") == [identity: proof])
            // A failed attempt changes only its time. Every row that was not read stays as it was.
            let after = try unresolvedRows(in: stores.directory)
            #expect(Set(before.keys).subtracting(after.keys) == ["epoch/photo", "epoch/trashed"])
            for (key, row) in after {
                #expect(row.content == before[key]?.content)
                let wasRead = failing.contains { key == "epoch/\($0)" }
                #expect(wasRead ? row.attempted >= now : row.attempted == before[key]?.attempted, "\(key)")
            }

            StubURLProtocol.reset()
            routeEmptyEvents(from: "one", to: "one")
            StubURLProtocol.route(
                "POST /drive/shares/share1/links/fetch_metadata", status: 422, json: #"{"Code":2000,"Error":"failed"}"#)
            try await refresh()
            #expect(Set(try metadataRequestLinkIDs()) == ["a-newer"])
            #expect(
                try unresolvedRows(in: stores.directory)["epoch/a-newer"]?.content == before["epoch/a-newer"]?.content)
        }

        /// The rows of the unresolved content table by key epoch and link.
        private func unresolvedRows(in directory: URL) throws -> [String: UnresolvedRow] {
            let rows = try contentRows(
                in: directory,
                "SELECT key_epoch||'/'||remote_link, reason||first_observed||last_observed||generation, "
                    + "COALESCE(last_repair,0) FROM remote_content_unresolved;")
            return Dictionary(
                uniqueKeysWithValues: rows.map { ($0[0], .init(content: $0[1], attempted: Double($0[2]) ?? -1)) })
        }

        private struct UnresolvedRow: Equatable {
            let content: String
            let attempted: TimeInterval
        }

        /// The four lineage reads answer from the lineage store, and each reports whether the index is complete.
        @Test func theLineageReadsAnswerFromTheStoreAndReportItsCompleteness() async throws {
            let stores = try IndexStores()
            defer { stores.close() }
            let (content, lineage) = (stores.content, stores.lineage)
            #expect(
                content.seedRemoteContentIndex(
                    [], unresolvedIssues: [], hashKeyEpoch: "epoch", checkpoint: checkpoint("one")))
            #expect(
                lineage.replaceRows(
                    identities: [
                        .init(hashKeyEpoch: "epoch", remoteLinkID: "photo", externalIdentifier: "cloud", isMain: true)
                    ],
                    lineage: [.init(hashKeyEpoch: "epoch", replacedLinkID: "old", replacingLinkID: "photo")],
                    hashKeyEpoch: "epoch", eventID: "one", unresolvedRemoteLinkIDs: []))
            StubURLProtocol.reset()
            routeEmptyEvents(from: "one", to: "two")
            let service = makeService(content: content, lineage: lineage)

            let active = try await service.activeMainLinkIDs(forExternalIdentifier: "cloud")
            let replacing = try await service.replacingMainLinkIDs(ofReplacedLink: "old")
            let identifier = try await service.externalIdentifier(ofMainLink: "photo")
            let replaced = try await service.replacedLinkIDs(ofReplacingMain: "photo")

            #expect(active.links == ["photo"] && active.complete)
            #expect(replacing.links == ["photo"] && replacing.complete)
            #expect(identifier.identifier == "cloud" && identifier.complete)
            #expect(replaced.links == ["old"] && replaced.complete)
        }

        /// Without a lineage store the lineage reads prove nothing: they answer empty and incomplete.
        @Test func withoutALineageStoreEveryLineageReadIsEmptyAndIncomplete() async throws {
            let (directory, content) = try IndexStores.makeContent()
            defer { IndexStores.closeContent(content, in: directory) }
            #expect(
                content.seedRemoteContentIndex(
                    [], unresolvedIssues: [], hashKeyEpoch: "epoch", checkpoint: checkpoint("one")))
            StubURLProtocol.reset()
            routeEmptyEvents(from: "one", to: "two")
            let service = makeService(content: content, lineage: nil)

            let active = try await service.activeMainLinkIDs(forExternalIdentifier: "cloud")
            let replacing = try await service.replacingMainLinkIDs(ofReplacedLink: "old")
            let identifier = try await service.externalIdentifier(ofMainLink: "photo")
            let replaced = try await service.replacedLinkIDs(ofReplacingMain: "photo")

            #expect(active.links.isEmpty && !active.complete)
            #expect(replacing.links.isEmpty && !replacing.complete)
            #expect(identifier.identifier == nil && !identifier.complete)
            #expect(replaced.links.isEmpty && !replaced.complete)
        }

        /// A lineage store that is behind the content index proves nothing: every lineage read reports its answer
        /// from the store, and none reports the index as complete.
        @Test func aLineageStoreBehindTheContentIndexMakesEveryLineageReadIncomplete() async throws {
            let stores = try IndexStores()
            defer { stores.close() }
            let (content, lineage) = (stores.content, stores.lineage)
            #expect(
                content.seedRemoteContentIndex(
                    [], unresolvedIssues: [], hashKeyEpoch: "epoch", checkpoint: checkpoint("one")))
            #expect(
                lineage.replaceRows(
                    identities: [
                        .init(hashKeyEpoch: "epoch", remoteLinkID: "photo", externalIdentifier: "cloud", isMain: true)
                    ],
                    lineage: [.init(hashKeyEpoch: "epoch", replacedLinkID: "old", replacingLinkID: "photo")],
                    hashKeyEpoch: "epoch", eventID: "zero", unresolvedRemoteLinkIDs: []))
            StubURLProtocol.reset()
            routeEmptyEvents(from: "one", to: "two")
            let service = makeService(content: content, lineage: lineage)

            let active = try await service.activeMainLinkIDs(forExternalIdentifier: "cloud")
            let replacing = try await service.replacingMainLinkIDs(ofReplacedLink: "old")
            let identifier = try await service.externalIdentifier(ofMainLink: "photo")
            let replaced = try await service.replacedLinkIDs(ofReplacingMain: "photo")

            #expect(active.links == ["photo"] && !active.complete)
            #expect(replacing.links == ["photo"] && !replacing.complete)
            #expect(identifier.identifier == "cloud" && !identifier.complete)
            #expect(replaced.links == ["old"] && !replaced.complete)
        }

        /// The guard in production: the service lists every link of an event as removed, an updated link included, so an
        /// update event on a link that a proof row names deletes the proof row of the whole compound, and the asset
        /// checkpoint moves to the event.
        @Test func anUpdateEventOnALinkOfACompoundDeletesItsProofRowAndMovesTheAssetCheckpoint() async throws {
            let stores = try IndexStores()
            defer { stores.close() }
            let (content, lineage) = (stores.content, stores.lineage)
            let keys = try LineageKeys()
            let identity = UploadBackupExternalIdentity(
                identifier: "cloud", modificationDate: Date(timeIntervalSince1970: 1_700_000_000))
            let proof = UploadRemoteAssetIndexRecord(
                externalIdentity: identity, resourceCount: 2, remoteLinkIDs: ["primary", "paired"],
                hashKeyEpoch: "epoch")
            #expect(
                content.seedRemoteContentIndex(
                    [], remoteAssetRecords: [proof], unresolvedIssues: [], hashKeyEpoch: "epoch",
                    checkpoint: checkpoint("one")))
            #expect(
                lineage.replaceRows(
                    identities: [], lineage: [], hashKeyEpoch: "epoch", eventID: "one", unresolvedRemoteLinkIDs: []))
            #expect(content.remoteAssetRecords(for: [identity], hashKeyEpoch: "epoch")[identity] == proof)
            #expect(try assetCheckpointEventID(in: stores.directory) == "one")
            StubURLProtocol.reset()
            routeEventPage(
                from: "one",
                json:
                    #"{"Code":1000,"EventID":"two","More":0,"Refresh":0,"Events":[{"EventType":2,"ContextShareID":"share1","Link":{"LinkID":"paired","Type":2,"State":1}}]}"#
            )
            try routeMetadata([try keys.activePhoto("paired", attributes: #"{"iOS.photos":{"ICloudID":"cloud"}}"#)])

            try await refresh(content: content, lineage: lineage, rootKey: keys.root)

            #expect(
                content.remoteAssetRecords(for: [identity], hashKeyEpoch: "epoch")[identity] == nil,
                "an update event on a link of the compound deletes the proof row of the whole compound")
            #expect(content.remoteContentIndexCheckpoint(hashKeyEpoch: "epoch")?.eventID == "two")
            #expect(
                try assetCheckpointEventID(in: stores.directory) == "two", "the asset checkpoint moves with the event")
        }

        private func assetCheckpointEventID(in directory: URL) throws -> String? {
            try contentRows(
                in: directory, "SELECT event_id FROM remote_asset_index_checkpoint WHERE key_epoch='epoch';"
            ).first?.first
        }

        /// The text columns of every row that `sql` reads from the content store with a second connection.
        private func contentRows(in directory: URL, _ sql: String) throws -> [[String]] {
            var database: OpaquePointer?
            let path = directory.appendingPathComponent("content.sqlite").path
            try #require(sqlite3_open_v2(path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
            defer { sqlite3_close(database) }
            var statement: OpaquePointer?
            try #require(sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK)
            defer { sqlite3_finalize(statement) }
            var rows: [[String]] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                rows.append(
                    (0..<sqlite3_column_count(statement)).map { String(cString: sqlite3_column_text(statement, $0)) })
            }
            return rows
        }

        /// A link that fails again stays unresolved, and a later sweep reads it again.
        @Test func aLinkThatFailsAgainStaysAndALaterSweepRetriesIt() async throws {
            let (directory, content) = try IndexStores.makeContent()
            defer { IndexStores.closeContent(content, in: directory) }
            let url = directory.appendingPathComponent("lineage.sqlite")
            let keys = try LineageKeys()
            #expect(
                content.seedRemoteContentIndex(
                    [], unresolvedIssues: [], hashKeyEpoch: "epoch", checkpoint: checkpoint("one")))
            do {
                let lineage = try #require(UploadRemoteLineageIndexStore(url: url))
                defer { lineage.close() }
                #expect(
                    lineage.replaceRows(
                        identities: [], lineage: [], hashKeyEpoch: "epoch", eventID: "one",
                        unresolvedRemoteLinkIDs: ["photo", "unreadable"]))
                StubURLProtocol.reset()
                routeEmptyEvents(from: "one", to: "two")
                StubURLProtocol.route(
                    "POST /drive/shares/share1/links/fetch_metadata", status: 422,
                    json: #"{"Code":2000,"Error":"failed"}"#)
                try await refresh(content: content, lineage: lineage, rootKey: keys.root)
                #expect(lineage.hasCheckpoint(hashKeyEpoch: "epoch", eventID: "two"))
                #expect(lineage.health(hashKeyEpoch: "epoch", contentCheckpoint: checkpoint("two")) == .incomplete)
                #expect(Set(try metadataRequestLinkIDs()) == ["photo", "unreadable"])
            }
            // The next launch starts a new sweep. The readable link resolves; the unreadable one stays.
            let lineage = try #require(UploadRemoteLineageIndexStore(url: url))
            defer { lineage.close() }
            StubURLProtocol.reset()
            routeEmptyEvents(from: "two", to: "three")
            try routeMetadata([
                try keys.activePhoto("photo", attributes: #"{"iOS.photos":{"ICloudID":"cloud"}}"#),
                [
                    "LinkID": "unreadable", "Type": 2, "State": 1, "NodeKey": "broken", "NodePassphrase": "broken",
                    "XAttr": "broken", "FileProperties": ["ActiveRevision": ["Photo": [:] as [String: Any]]],
                ],
            ])
            try await refresh(content: content, lineage: lineage, rootKey: keys.root)
            #expect(Set(try metadataRequestLinkIDs()) == ["photo", "unreadable"])
            #expect(lineage.activeMainLinkIDs(forExternalIdentifier: "cloud", hashKeyEpoch: "epoch") == ["photo"])
            #expect(lineage.health(hashKeyEpoch: "epoch", contentCheckpoint: checkpoint("three")) == .incomplete)
            let reopened = try #require(UploadRemoteLineageIndexStore(url: url))
            defer { reopened.close() }
            #expect(
                reopened.unresolvedLinkIDsForRepair(hashKeyEpoch: "epoch", limit: 10, sweepInterval: 0)
                    == ["unreadable"])
        }

        /// Proton sends state 3 for a link that is deleted for good. Such a link leaves the index, from an event and
        /// from a repair read. State 4 (restoring) and unknown states stay unresolved.
        @Test func aDeletedLinkStateDoesNotBlockTheIndex() async throws {
            let stores = try IndexStores()
            defer { stores.close() }
            let (content, lineage) = (stores.content, stores.lineage)
            #expect(
                content.seedRemoteContentIndex(
                    [], unresolvedIssues: [], hashKeyEpoch: "epoch", checkpoint: checkpoint("one")))
            #expect(
                lineage.replaceRows(
                    identities: [
                        .init(hashKeyEpoch: "epoch", remoteLinkID: "event", externalIdentifier: "cloud", isMain: true)
                    ],
                    lineage: [], hashKeyEpoch: "epoch", eventID: "one", unresolvedRemoteLinkIDs: ["read"]))
            StubURLProtocol.reset()
            StubURLProtocol.route(
                "GET /drive/volumes/vol1/events/one",
                json: #"""
                    {"Code":1000,"EventID":"two","More":0,"Refresh":0,"Events":[
                        {"EventType":2,"ContextShareID":"share1","Link":{"LinkID":"event","Type":2,"State":3}}
                    ]}
                    """#)
            try routeMetadata([["LinkID": "read", "Type": 2, "State": 3]])
            try await refresh(content: content, lineage: lineage)
            #expect(lineage.health(hashKeyEpoch: "epoch", contentCheckpoint: checkpoint("two")) == .complete)
            #expect(lineage.activeMainLinkIDs(forExternalIdentifier: "cloud", hashKeyEpoch: "epoch").isEmpty)

            StubURLProtocol.route(
                "GET /drive/volumes/vol1/events/two",
                json: #"""
                    {"Code":1000,"EventID":"three","More":0,"Refresh":0,"Events":[
                        {"EventType":2,"ContextShareID":"share1","Link":{"LinkID":"restoring","Type":2,"State":4}}
                    ]}
                    """#)
            try await refresh(content: content, lineage: lineage)
            #expect(lineage.health(hashKeyEpoch: "epoch", contentCheckpoint: checkpoint("three")) == .incomplete)
        }

        /// A large backlog never stalls a pass: one repair reads one metadata window, the next pass continues the
        /// sweep, and a finished sweep waits for its interval.
        @Test func oneRepairReadsABoundedShareOfTheBacklog() async throws {
            let stores = try IndexStores()
            defer { stores.close() }
            let (content, lineage) = (stores.content, stores.lineage)
            let backlog = (0..<601).map { String(format: "link%04d", $0) }
            #expect(
                content.seedRemoteContentIndex(
                    [], unresolvedIssues: [], hashKeyEpoch: "epoch", checkpoint: checkpoint("one")))
            #expect(
                lineage.replaceRows(
                    identities: [], lineage: [], hashKeyEpoch: "epoch", eventID: "one",
                    unresolvedRemoteLinkIDs: Set(backlog)))
            StubURLProtocol.reset()
            try routeMetadata([])
            routeEmptyEvents(from: "one", to: "two")

            try await refresh(content: content, lineage: lineage)
            #expect(Set(try metadataRequestLinkIDs()) == Set(backlog.prefix(600)))
            #expect(StubURLProtocol.requests().filter { $0.path.contains("fetch_metadata") }.count <= 8)

            StubURLProtocol.reset()
            try routeMetadata([])
            routeEmptyEvents(from: "two", to: "three")
            try await refresh(content: content, lineage: lineage)
            #expect(try metadataRequestLinkIDs() == ["link0600", "link0600"])

            StubURLProtocol.reset()
            routeEmptyEvents(from: "three", to: "four")
            try await refresh(content: content, lineage: lineage)
            #expect(try metadataRequestLinkIDs().isEmpty)
            #expect(lineage.health(hashKeyEpoch: "epoch", contentCheckpoint: checkpoint("four")) == .incomplete)
        }

        /// Proton leaves a link that is deleted for good out of the metadata response. Two repair reads one sweep
        /// interval apart that both leave it out settle it, and the index can become complete.
        @Test func aLinkLeftOutOfTwoRepairReadsLeavesTheIndex() async throws {
            let fixture = try RepairFixture(unresolved: ["gone", "edited"])
            defer { fixture.close() }
            try routeMetadata([])
            try await fixture.refresh(to: "two")
            #expect(fixture.lineage.health(hashKeyEpoch: "epoch", contentCheckpoint: checkpoint("two")) == .incomplete)

            let event = #"{"EventType":2,"ContextShareID":"share1","Link":{"LinkID":"edited","Type":2,"State":1}}"#
            routeEventPage(
                from: "two", json: #"{"Code":1000,"EventID":"edit","More":0,"Refresh":0,"Events":[\#(event)]}"#)
            try routeMetadata([["LinkID": "edited", "State": 1]])
            try await fixture.refresh(to: "edit", routesEvents: false)
            try routeMetadata([])
            for next in ["three", "four"] {
                fixture.clock.advance(ProtonUploadDedupeService.lineageRepairSweepInterval)
                try await fixture.refresh(to: next)
                let health = fixture.lineage.health(hashKeyEpoch: "epoch", contentCheckpoint: checkpoint(next))
                #expect(health == (next == "three" ? .incomplete : .complete))
            }
            #expect(try metadataRequestLinkIDs().filter { $0 == "gone" }.count == 4, "two reads with one retry each")

            for body in [#"{"Code":2000,"Links":[]}"#, #"{"Code":1000}"#, #"{"Code":1000,"Links":[{}]}"#] {
                let pending = try RepairFixture(unresolved: ["gone"])
                defer { pending.close() }
                StubURLProtocol.route("POST /drive/shares/share1/links/fetch_metadata", json: body)
                for next in ["two", "three"] {
                    try await pending.refresh(to: next)
                    #expect(
                        pending.lineage.health(hashKeyEpoch: "epoch", contentCheckpoint: checkpoint(next))
                            == .incomplete, "\(body)")
                    pending.clock.advance(ProtonUploadDedupeService.lineageRepairSweepInterval)
                }
            }
        }

        @Test func aLinkLeftOutOnceAndThenReturnedGetsItsRows() async throws {
            let fixture = try RepairFixture(unresolved: ["photo"])
            defer { fixture.close() }
            try routeMetadata([])
            try await fixture.refresh(to: "two")
            fixture.clock.advance(ProtonUploadDedupeService.lineageRepairSweepInterval)
            try routeMetadata([
                try fixture.keys.activePhoto("photo", attributes: #"{"iOS.photos":{"ICloudID":"cloud"}}"#)
            ])
            try await fixture.refresh(to: "three")
            #expect(
                fixture.lineage.activeMainLinkIDs(forExternalIdentifier: "cloud", hashKeyEpoch: "epoch") == ["photo"])
            #expect(fixture.lineage.health(hashKeyEpoch: "epoch", contentCheckpoint: checkpoint("three")) == .complete)
        }

        /// A failed request proves nothing about a link: it neither counts as an omission nor settles one.
        @Test func aFailedRequestNeverSettlesALink() async throws {
            let fixture = try RepairFixture(unresolved: ["photo", "healthy"])
            defer { fixture.close() }
            try routeMetadata([])
            try await fixture.refresh(to: "two")
            for next in ["three", "four"] {
                fixture.clock.advance(ProtonUploadDedupeService.lineageRepairSweepInterval)
                StubURLProtocol.route(
                    "POST /drive/shares/share1/links/fetch_metadata", status: 422,
                    json: #"{"Code":2000,"Error":"failed"}"#)
                try await fixture.refresh(to: next)
                #expect(
                    fixture.lineage.health(hashKeyEpoch: "epoch", contentCheckpoint: checkpoint(next)) == .incomplete)
            }
            #expect(try metadataRequestLinkIDs().filter { $0 == "photo" }.count == 6)
            // Even a keyless row on the retry resets the first omission.
            let healthy = try fixture.keys.activePhoto("healthy", attributes: #"{"iOS.photos":{"ICloudID":"cloud"}}"#)
            try routeMetadata([healthy, [:]], retry: [["LinkID": "photo", "State": 1]])
            for next in ["five", "six", "seven"] {
                fixture.clock.advance(ProtonUploadDedupeService.lineageRepairSweepInterval)
                try await fixture.refresh(to: next)
                let health = fixture.lineage.health(hashKeyEpoch: "epoch", contentCheckpoint: checkpoint(next))
                #expect(health == (next == "seven" ? .complete : .incomplete))
                #expect(
                    fixture.lineage.activeMainLinkIDs(forExternalIdentifier: "cloud", hashKeyEpoch: "epoch") == [
                        "healthy"
                    ])
                if next == "five" {
                    #expect(try metadataRequestLinkIDs().filter { $0 == "photo" }.count == 8)
                } else {
                    #expect(Set(try metadataRequestLinkIDs()) == ["photo"])
                }
                StubURLProtocol.reset()
                try routeMetadata([])
            }
        }

        /// The repair runs after the events, so a hanging or failing repair read never holds them back.
        @Test func eventsApplyWhileTheRepairReadHangs() async throws {
            let fixture = try RepairFixture(unresolved: ["photo"])
            defer { fixture.close() }
            StubURLProtocol.hang("POST /drive/shares/share1/links/fetch_metadata")
            StubURLProtocol.route(
                "GET /drive/volumes/vol1/events/one",
                json: #"""
                    {"Code":1000,"EventID":"two","More":0,"Refresh":0,"Events":[
                        {"EventType":0,"Link":{"LinkID":"removed"}}
                    ]}
                    """#)
            let refresh = Task { try await fixture.refresh(to: "two", routesEvents: false) }
            for _ in 0..<500 {
                if StubURLProtocol.requests().contains(where: { $0.path.contains("fetch_metadata") }) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(StubURLProtocol.requests().contains { $0.path.contains("fetch_metadata") })
            #expect(fixture.content.remoteContentIndexCheckpoint(hashKeyEpoch: "epoch")?.eventID == "two")
            #expect(fixture.lineage.hasCheckpoint(hashKeyEpoch: "epoch", eventID: "two"))
            refresh.cancel()
            _ = await refresh.result
            #expect(fixture.lineage.health(hashKeyEpoch: "epoch", contentCheckpoint: checkpoint("two")) == .incomplete)
        }

        @Test func contentPageFailureKeepsBothCheckpointsAndRows() async throws {
            let stores = try IndexStores()
            defer { stores.close() }
            let (content, lineage) = (stores.content, stores.lineage)
            let contentURL = stores.directory.appendingPathComponent("content.sqlite")
            #expect(seedMain(in: content))
            #expect(
                lineage.replaceRows(
                    identities: [
                        .init(hashKeyEpoch: "epoch", remoteLinkID: "main", externalIdentifier: "cloud", isMain: true)
                    ],
                    lineage: [], hashKeyEpoch: "epoch", eventID: "one", unresolvedRemoteLinkIDs: []))
            var db: OpaquePointer?
            #expect(sqlite3_open(contentURL.path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            #expect(
                sqlite3_exec(
                    db,
                    """
                    CREATE TRIGGER reject_content_checkpoint BEFORE INSERT ON remote_content_index_checkpoint
                    BEGIN SELECT RAISE(ABORT, 'test page failure'); END;
                    """, nil, nil, nil) == SQLITE_OK)
            StubURLProtocol.reset()
            StubURLProtocol.route(
                "GET /drive/volumes/vol1/events/one",
                json:
                    #"{"Code":1000,"EventID":"two","More":0,"Refresh":0,"Events":[{"EventType":0,"Link":{"LinkID":"main"}}]}"#
            )
            await #expect(throws: UploadError.self) {
                try await refresh(content: content, lineage: lineage)
            }
            #expect(content.remoteContentIndexCheckpoint(hashKeyEpoch: "epoch")?.eventID == "one")
            #expect(
                content.remoteContentRecords(contentHash: "hash", hashKeyEpoch: "epoch", limit: 1)?.first?.remoteLinkID
                    == "main")
            #expect(lineage.hasCheckpoint(hashKeyEpoch: "epoch", eventID: "one"))
            #expect(lineage.activeMainLinkIDs(forExternalIdentifier: "cloud", hashKeyEpoch: "epoch") == ["main"])
            #expect(lineage.health(hashKeyEpoch: "epoch", contentCheckpoint: checkpoint("one")) == .complete)
        }

        @Test func relatedPhotosOfAMainPhotoNeedTheirList() async throws {
            let stores = try IndexStores()
            defer { stores.close() }
            let service = makeService(content: stores.content, lineage: stores.lineage)
            let route = "POST /drive/photos/volumes/vol1/links"
            let empty = #"{"Link":{"LinkID":"main"},"Photo":{"RelatedPhotosLinkIDs":[]}}"#
            let frame = empty.replacingOccurrences(of: "[]", with: #"["frame"]"#)
            StubURLProtocol.reset()
            StubURLProtocol.route(route, json: #"{"Code":1000,"Links":[\#(frame)]}"#)
            #expect(try await service.relatedPhotoLinkIDs(ofMainLinkID: "main") == ["frame"])
            StubURLProtocol.route(route, json: #"{"Code":1000,"Links":[\#(empty)]}"#)
            #expect(try await service.relatedPhotoLinkIDs(ofMainLinkID: "main").isEmpty)

            for response in [
                #"{"Code":1000,"Links":[]}"#,
                #"{"Code":1000,"Links":[{"Link":{"LinkID":"main"},"Photo":{"CaptureTime":1}}]}"#,
                #"{"Code":1000,"Partial":true,"Links":[\#(empty)]}"#,
                #"{"Code":1000,"Links":[\#(empty),\#(frame)]}"#,
                #"{"Code":1000,"Links":[\#(frame),\#(empty)]}"#,
                #"{"Code":1000,"Links":[\#(empty.replacingOccurrences(of: "[]", with: #"["frame","frame"]"#))]}"#,
                #"{"Code":1000,"Links":[\#(empty.replacingOccurrences(of: "[]", with: #"["main"]"#))]}"#,
                #"{"Code":1000,"Links":[\#(empty.replacingOccurrences(of: "[]", with: #"[""]"#))]}"#,
                #"{"Code":1000,"Links":[{"Link":{"LinkID":"main"},"Photo":{"MainPhotoLinkID":"other","RelatedPhotosLinkIDs":[]}}]}"#,
                #"{"Code":1000,"Links":[\#(empty.replacingOccurrences(of: "main", with: "other"))]}"#,
            ] {
                StubURLProtocol.route(route, json: response)
                await #expect(throws: UploadError.internalFailure(.relatedPhotosUnavailable)) {
                    try await service.relatedPhotoLinkIDs(ofMainLinkID: "main")
                }
            }
        }

        /// At the first launch after the update the lineage index has no checkpoint, so the index preparation runs the
        /// first full build. The timeline metadata pass reads the whole library too; it starts after the build ends.
        @Test func theFirstFullBuildHoldsTheTimelineMetadataPassUntilItEnds() async throws {
            let stores = try IndexStores()
            defer { stores.close() }
            let (content, lineage) = (stores.content, stores.lineage)
            #expect(seedMain(in: content))
            StubURLProtocol.reset()
            routeEmptyEvents(from: "one", to: "two")
            StubURLProtocol.route("GET /drive/volumes/vol1/events/latest", json: #"{"Code":1000,"EventID":"two"}"#)
            StubURLProtocol.route("GET /drive/volumes/vol1/photos", json: #"{"Code":1000,"Photos":[]}"#)
            // The build outlasts the start limit, which applies only until a build starts. The test ends the start-limit
            // wait of the gate while the build runs; the limit that follows never ends on its own.
            let startLimit = StartLimitHold(then: Self.neverFires)
            let gate = TimelineMetadataStartGate(startLimit: .seconds(1), limit: .seconds(60), sleep: startLimit.sleep)
            let service = makeService(content: content, lineage: lineage, firstBuildGate: gate)
            let reconciliation = isolatedReconciliation(gate)
            let events = BuildOrderLog()
            reconciliation.schedule(timelineInventory) { _ in await events.append("metadata pass") }

            try await service.prepareRemoteIndex { step in
                // The last progress comes a moment after the build ends; the pass still starts only after it.
                if step.phase == .ready { try? await Task.sleep(for: .milliseconds(500)) }
                await events.append("build \(step.phase)")
                if step.phase == .indexing {
                    startLimit.end()
                    try? await Task.sleep(for: .milliseconds(1_500))
                }
            }
            #expect(await passStart(events, reconciliation))

            let log = await events.entries
            #expect(log.contains("build indexing"), "\(log)")
            #expect(Array(log.suffix(2)) == ["build ready", "metadata pass"], "\(log)")
        }

        /// A refresh for an asset proof is no first full build. It ends while no preparation waits, and the pass stays held
        /// for the preparation that builds the index.
        @Test func aRefreshForAnAssetProofKeepsTheTimelineMetadataPassHeld() async throws {
            let stores = try IndexStores()
            defer { stores.close() }
            let (content, lineage) = (stores.content, stores.lineage)
            #expect(seedMain(in: content))
            StubURLProtocol.reset()
            routeEmptyEvents(from: "one", to: "two")
            StubURLProtocol.route("GET /drive/volumes/vol1/events/latest", json: #"{"Code":1000,"EventID":"two"}"#)
            let gate = TimelineMetadataStartGate(startLimit: .seconds(60), limit: .seconds(60), sleep: Self.neverFires)
            let service = makeService(content: content, lineage: lineage, firstBuildGate: gate)
            let released = LockedOutcome()
            let pass = Task {
                await gate.wait()
                released.set(true)
            }
            defer { pass.cancel() }

            _ = try await service.findRemoteAssetProofs(for: [
                UploadBackupExternalIdentity(identifier: "asset", modificationDate: Date(timeIntervalSince1970: 0))
            ])
            #expect(
                StubURLProtocol.requests().contains { $0.path.hasPrefix("/drive/volumes/vol1/events") },
                "the proof lookup refreshed the index")
            try await Task.sleep(for: .milliseconds(300))
            #expect(released.value == nil, "the pass stays held for the first full build")

            // A pass that is already cancelled starts no refresh, also when the index is no longer current.
            await service.remoteMainsChangedHere()
            let requestsBefore = StubURLProtocol.requests().count
            let cancelledPass = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try await service.prepareRemoteIndex { _ in }
            }
            await #expect(throws: CancellationError.self) { try await cancelledPass.value }
            try await Task.sleep(for: .milliseconds(300))
            #expect(StubURLProtocol.requests().count == requestsBefore, "the cancelled pass started no refresh")
        }

        @Test func aFailedFirstBuildReleasesTheTimelineMetadataPass() async throws {
            let stores = try IndexStores()
            defer { stores.close() }
            let (content, lineage) = (stores.content, stores.lineage)
            StubURLProtocol.reset()
            let gate = TimelineMetadataStartGate(
                startLimit: .seconds(20), limit: .seconds(20), sleep: Self.neverFires)
            let service = makeService(content: content, lineage: lineage, firstBuildGate: gate)
            let reconciliation = isolatedReconciliation(gate)
            let events = BuildOrderLog()
            reconciliation.schedule(timelineInventory) { _ in await events.append("metadata pass") }

            await #expect(throws: (any Error).self) {
                try await service.prepareRemoteIndex { step in
                    await events.append("build \(step.phase)")
                    try? await Task.sleep(for: .milliseconds(300))
                }
            }

            #expect(await passStart(events, reconciliation), "the failed build must release the pass")
            let log = await events.entries
            #expect(log.first == "build loading", "\(log)")
            #expect(log.last == "metadata pass", "the pass waits for the failure: \(log)")
        }

        /// Only the launch that created the lineage index holds the pass. A later launch, also one whose earlier build
        /// never ran, and a launch without a writable lineage index start the pass as before.
        @Test func aLaterLaunchStartsTheTimelineMetadataPassAtOnce() async throws {
            let (directory, content) = try IndexStores.makeContent()
            defer { IndexStores.closeContent(content, in: directory) }
            for mode in ["absent", "without checkpoint", "with checkpoint", "closed"] {
                let url = directory.appendingPathComponent("\(mode).sqlite")
                var lineage: UploadRemoteLineageIndexStore?
                if mode != "absent" {
                    let earlier = try #require(UploadRemoteLineageIndexStore(url: url))
                    #expect(earlier.createdFile, "\(mode)")
                    if mode == "with checkpoint" {
                        #expect(
                            earlier.replaceRows(
                                identities: [], lineage: [], hashKeyEpoch: "epoch", eventID: "one",
                                unresolvedRemoteLinkIDs: []))
                    }
                    if mode == "closed" {
                        earlier.close()
                        lineage = earlier
                    } else {
                        earlier.close()
                        lineage = try #require(UploadRemoteLineageIndexStore(url: url))
                        #expect(lineage?.createdFile == false, "\(mode)")
                    }
                }
                defer { lineage?.close() }
                let events = BuildOrderLog()
                // A later launch opens the gate at once. A pass that reaches the gate wait anyway is held, and the wait
                // starts the sleeper of the gate, so the sleeper ends the wait for the start instead of any time limit.
                let gate = TimelineMetadataStartGate(
                    startLimit: .seconds(20), limit: .seconds(20),
                    sleep: { duration in
                        await events.giveUp()
                        try await Self.neverFires(duration)
                    })
                _ = makeService(content: content, lineage: lineage, firstBuildGate: gate)
                let reconciliation = isolatedReconciliation(gate)

                reconciliation.schedule(timelineInventory) { _ in await events.append("metadata pass") }

                #expect(await passStart(events, reconciliation), "\(mode): a later launch must not hold the pass")
                gate.open()
            }
        }

        /// The pass of production runs at background priority and reads the process state. Under load a background task can
        /// get no turn within the safety net, so the tests give the scheduler its own state and a higher priority.
        private func isolatedReconciliation(_ gate: TimelineMetadataStartGate) -> TimelineMetadataReconciliation {
            TimelineMetadataReconciliation(
                startGate: gate, runtimeState: LibraryRuntimeState(), taskPriority: .userInitiated)
        }

        /// Waits until the pass logs its start, then retires the scheduler so a held pass cannot outlive the test.
        /// No time limit decides the result: the wait ends when the pass starts, or when the log gives up. The safety
        /// net gives up only after a wait that nothing else ended, so a hung pass fails the test and cannot hang it.
        private func passStart(
            _ events: BuildOrderLog, _ reconciliation: TimelineMetadataReconciliation
        ) async -> Bool {
            let safetyNet = Task {
                do { try await Task.sleep(for: testSafetyNet) } catch { return }
                await events.giveUp()
            }
            let started = await events.waitFor("metadata pass")
            safetyNet.cancel()
            reconciliation.retire()
            await reconciliation.waitForCurrentPass()
            return started
        }

        /// A gate sleeper that ends only when its task is cancelled, which `open()` does to the timer of the gate. A
        /// gate with this sleeper releases a waiting pass only through `open()`, never through its time limits. With a
        /// real limit, a pass that production code wrongly holds would start when the limit ends and pass the test.
        private static func neverFires(_ duration: Duration) async throws {
            try await Task.sleep(for: .seconds(24 * 60 * 60))
        }

        private var timelineInventory: TimelineMetadataReconciliation.Inventory {
            .init(
                items: [
                    PhotoItem(
                        uid: PhotoUID(volumeID: "vol1", nodeID: "photo"), captureTime: Date(timeIntervalSince1970: 1),
                        mediaType: "image/jpeg")
                ], classifiedNodeIDs: [], libraryID: "vol1")
        }

        @Test(arguments: ["initial", "retry", "repair", "lineage"])
        func requestCancellationNeverSettlesADegradedIndex(route: String) async throws {
            let fixture = try RepairFixture(unresolved: route == "lineage" ? ["photo"] : [])
            defer { fixture.close() }
            let metadataPath = "POST /drive/shares/share1/links/fetch_metadata"
            if route == "lineage" {
                StubURLProtocol.fail(metadataPath)
                await #expect(throws: (any Error).self) { try await fixture.refresh(to: "two") }
                #expect(try metadataRequestLinkIDs() == ["photo"], "no retry after cancellation")
                fixture.clock.advance(10_000)
                #expect(
                    fixture.lineage.unresolvedLinkIDsForRepair(
                        hashKeyEpoch: "epoch", limit: 10, sweepInterval: 0
                    ).contains("photo"))
            } else {
                StubURLProtocol.route("GET /drive/volumes/vol1/events/latest", json: #"{"Code":1000,"EventID":"two"}"#)
                StubURLProtocol.route(
                    "GET /drive/volumes/vol1/photos",
                    json: #"{"Code":1000,"Photos":[{"LinkID":"photo","CaptureTime":1,"Tags":[],"RelatedPhotos":[]}]}"#)
                if route == "repair" {
                    var photo = try fixture.keys.activePhoto("photo", attributes: "{}")
                    photo["Name"] = try fixture.keys.crypto.encrypt(text: "photo.heic", to: fixture.keys.root)
                    try routeMetadata([photo])
                    StubURLProtocol.fail("POST /drive/volumes/vol1/photos/duplicates")
                } else {
                    try routeMetadata([])
                    StubURLProtocol.fail(metadataPath, afterResponses: route == "retry" ? 1 : 0)
                }
                let fresh = try #require(
                    UploadIdentityManifestStore(
                        url: fixture.directory.appendingPathComponent("fresh.sqlite")))
                defer { fresh.close() }
                do {
                    try await ProtonUploadDedupeService.refreshRemoteContentIndex(
                        material: Self.material(rootKey: fixture.keys.root), session: makeSession(),
                        crypto: fixture.keys.crypto, store: fresh, lineageStore: nil,
                        rebuildsMissingLineage: false, progress: { _ in })
                    Issue.record("request cancellation must propagate from \(route)")
                } catch { #expect(UploadError.isCancellation(error)) }
                #expect(fresh.remoteContentIndexCheckpoint(hashKeyEpoch: "epoch") == nil)
                if route != "repair" {
                    #expect(try metadataRequestLinkIDs().count == (route == "retry" ? 2 : 1))
                } else {
                    #expect(StubURLProtocol.requests().contains { $0.path.contains("/photos/duplicates") })
                }
            }
            #expect(!Task.isCancelled)
        }

        @Test func unknownAndDraftStatesWithATrashDateDoNotProveDeletion() async throws {
            StubURLProtocol.reset()
            let links: [[String: Any]] = [0, 2, 99].map { state in
                [
                    "LinkID": "state-\(state)", "Type": 2, "State": state, "Trashed": 1,
                    "FileProperties": ["ActiveRevision": ["Photo": [:] as [String: Any]]],
                ]
            }
            try routeMetadata(links)
            let visibility = try await makeSession().fetchLinkVisibility(
                shareID: "share1", linkIDs: ["state-0", "state-2", "state-99"], requiresCompleteResponse: true)
            #expect(visibility["state-0"]?.rootCopyAnswer == .notFinal)
            #expect(visibility["state-99"]?.rootCopyAnswer == .notFinal)
            #expect(visibility["state-2"]?.rootCopyAnswer == .trashed)
        }

        #if DEBUG
            @Test(arguments: [false, true])
            func backupProofMetadataRunsAfterQueuedForegroundAndBackgroundReads(deletionSnapshot: Bool) async throws {
                let (directory, content) = try IndexStores.makeContent()
                defer { IndexStores.closeContent(content, in: directory) }
                StubURLProtocol.reset()
                try routeMetadata([])

                let scope = ProtonRequestGovernor.Configuration.Scope(initialConcurrency: 1, maximumConcurrency: 1)
                let governor = ProtonRequestGovernor(
                    configuration: .init(
                        api: scope, storageDownload: scope, storageUpload: scope, successWindowForIncrease: 32,
                        starvationPromotionInterval: 10), now: { Date(timeIntervalSince1970: 1) })
                let session = DriveSession(
                    session: ProtonSession(uid: "test-uid", accessToken: "at", refreshToken: "rt", keyPassword: "kp"),
                    store: SessionKeychainStore(service: "at.oncloud.encryptedmemories.tests.never-used"),
                    accountCacheDirectory: directory, requestGovernor: governor,
                    urlProtocolClasses: [StubURLProtocol.self])
                let service = makeService(content: content, lineage: nil, session: session)
                let scopePromotion = await governor.beginPriorityScope(.foregroundPrefetch, promoting: [.api])
                let held = try await governor.acquire(scope: .api, priority: .immediate)
                let backup = Task {
                    if deletionSnapshot {
                        _ = try await service.backupProofLinkStateSnapshot(of: ["proof"])
                    } else {
                        _ = try await service.backupProofLinkVisibility(of: ["proof"])
                    }
                }
                await governor.waitUntilQueued(1, in: .api)
                let background = Task {
                    try await ProtonRequestContext.$priority.withValue(.background) {
                        try await service.linkVisibility(of: ["background"])
                    }
                }
                await governor.waitUntilQueued(2, in: .api)
                let manual = Task { try await service.linkVisibility(of: ["foreground"]) }
                await governor.waitUntilQueued(3, in: .api)
                await governor.finish(held, statusCode: 200)
                _ = try await (backup.value, background.value, manual.value)
                await governor.endPriorityScope(scopePromotion)

                #expect(try metadataRequestLinkIDs() == ["foreground", "background", "proof"])
            }
        #endif

        /// The content and lineage index stores in one temporary directory. `close()` closes the lineage store, then
        /// the content store, then removes the directory.
        private struct IndexStores {
            let directory: URL
            let content: UploadIdentityManifestStore
            let lineage: UploadRemoteLineageIndexStore

            static func makeContent() throws -> (URL, UploadIdentityManifestStore) {
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let content = try #require(
                    UploadIdentityManifestStore(url: directory.appendingPathComponent("content.sqlite")))
                return (directory, content)
            }

            static func closeContent(_ content: UploadIdentityManifestStore, in directory: URL) {
                content.close()
                try? FileManager.default.removeItem(at: directory)
            }

            init() throws {
                (directory, content) = try Self.makeContent()
                lineage = try #require(
                    UploadRemoteLineageIndexStore(url: directory.appendingPathComponent("lineage.sqlite")))
            }

            func close() {
                lineage.close()
                Self.closeContent(content, in: directory)
            }
        }

        private func makeService(
            content: UploadIdentityManifestStore, lineage: UploadRemoteLineageIndexStore?,
            firstBuildGate: TimelineMetadataStartGate? = nil, session: DriveSession? = nil, keys: LineageKeys? = nil
        ) -> ProtonUploadDedupeService {
            ProtonUploadDedupeService(
                session: session ?? makeSession(), crypto: keys?.crypto ?? DriveCrypto(addressKeys: [], signers: []),
                photosClient: ScriptedPhotoDuplicatesClient(), contentIndexStore: content, lineageIndexStore: lineage,
                material: keys.map { Self.material(rootKey: $0.root) } ?? material, firstBuildGate: firstBuildGate
            ) { throw UploadError.backend("The test material is resolved") }
        }

        private var material: ProtonUploadDedupeService.Material {
            Self.material(rootKey: .init(armored: "", passphrase: ""))
        }

        private static func material(
            rootKey: UnlockableKey, hashKeyEpoch: String = "epoch"
        ) -> ProtonUploadDedupeService.Material {
            .init(
                context: .init(volumeID: "vol1", shareID: "share1", rootLinkID: "root1"),
                rootKey: rootKey, hashKey: Data(), epoch: hashKeyEpoch)
        }

        private func makeSession() -> DriveSession { Self.makeSession() }

        private static func makeSession(holdRequests: Bool = false) -> DriveSession {
            DriveSession(
                session: ProtonSession(uid: "test-uid", accessToken: "at", refreshToken: "rt", keyPassword: "kp"),
                store: SessionKeychainStore(service: "at.oncloud.encryptedmemories.tests.never-used"),
                accountCacheDirectory: FileManager.default.temporaryDirectory,
                urlProtocolClasses: holdRequests
                    ? [HeldRequestGate.self, StubURLProtocol.self] : [StubURLProtocol.self])
        }

        private func seedMain(in content: UploadIdentityManifestStore) -> Bool {
            content.seedRemoteContentIndex(
                [.init(contentHash: "hash", hashKeyEpoch: "epoch", remoteLinkID: "main")],
                unresolvedIssues: [], hashKeyEpoch: "epoch", checkpoint: checkpoint("one"))
        }

        private func checkpoint(_ eventID: String) -> UploadRemoteContentIndexCheckpoint {
            .init(eventID: eventID, refreshedAt: Date())
        }

        /// A changed link never keeps its old fingerprint, because a duplicate merge reads these fingerprints to rank.
        /// This run keeps the fingerprint of a link that the event page did not name.
        @Test func anEventInvalidatesOnlyTheFingerprintOfTheLinkItNamed() async throws {
            let fixture = try RepairFixture(unresolved: [])
            defer { fixture.close() }
            let cache = try seededFingerprintCache(fixture)
            routeEventPage(
                from: "one",
                json:
                    #"{"Code":1000,"EventID":"two","More":0,"Refresh":0,"Events":[{"EventType":0,"Link":{"LinkID":"photo-a"}}]}"#
            )
            try await refresh(
                content: fixture.content, lineage: fixture.lineage, rootKey: fixture.keys.root,
                fingerprintCache: cache)
            let snapshot = try #require(cache.currentSnapshot())
            #expect(snapshot.eventID == "two")
            #expect(savedDetails("photo-a", in: cache, at: snapshot).isEmpty)
            #expect(savedDetails("photo-b", in: cache, at: snapshot) == [photo("photo-b"): fingerprint("camera-b")])
        }

        /// An edited file loses its old fingerprint: an edit names the link as active, so the fingerprint of the
        /// earlier revision must not serve the new revision.
        @Test func anEditEventDropsTheFingerprintOfTheEditedLink() async throws {
            let fixture = try RepairFixture(unresolved: [])
            defer { fixture.close() }
            let cache = try seededFingerprintCache(fixture)
            routeEventPage(
                from: "one",
                json:
                    #"{"Code":1000,"EventID":"two","More":0,"Refresh":0,"Events":[{"EventType":2,"ContextShareID":"share1","Link":{"LinkID":"photo-a","Type":2,"State":1}}]}"#
            )
            try routeMetadata([
                fixture.keys.activePhoto("photo-a", attributes: #"{"Common":{"Digests":{"SHA1":"abcd"}}}"#)
            ])
            try await refresh(
                content: fixture.content, lineage: fixture.lineage, rootKey: fixture.keys.root,
                fingerprintCache: cache)
            let snapshot = try #require(cache.currentSnapshot())
            #expect(snapshot.eventID == "two")
            #expect(savedDetails("photo-a", in: cache, at: snapshot).isEmpty)
            #expect(savedDetails("photo-b", in: cache, at: snapshot) == [photo("photo-b"): fingerprint("camera-b")])
        }

        /// A changed hash key starts a fresh index, so no fingerprint of the old key epoch survives it.
        @Test func aKeyEpochChangeEmptiesEveryFingerprint() async throws {
            let fixture = try RepairFixture(unresolved: [])
            defer { fixture.close() }
            let cache = try seededFingerprintCache(fixture)
            #expect(fingerprintRowCount(fixture.directory) == 2)
            // The new key epoch has no checkpoint, so the refresh rebuilds the index from scratch.
            StubURLProtocol.route(
                "GET /drive/volumes/vol1/events/latest", json: #"{"Code":1000,"EventID":"two"}"#)
            StubURLProtocol.route("GET /drive/volumes/vol1/photos", json: #"{"Code":1000,"Photos":[]}"#)
            try await refresh(
                content: fixture.content, lineage: fixture.lineage, rootKey: fixture.keys.root,
                fingerprintCache: cache, hashKeyEpoch: "epoch-two")
            let snapshot = try #require(cache.currentSnapshot())
            #expect(snapshot.scope.hashKeyEpoch == "epoch-two")
            #expect(snapshot.eventID == "two")
            // The rebuild discards every saved detail of the old key epoch.
            #expect(fingerprintRowCount(fixture.directory) == 0)
        }

        /// A failed surgical advance falls back to the safe full reset. The store moved its cursor past the cache
        /// (a lost write or another component advanced it), so the cache must not keep serving at the stale cursor.
        @Test func aDesynchronizedStoreFallsBackToTheFullReset() async throws {
            let fixture = try RepairFixture(unresolved: [])
            defer { fixture.close() }
            let cache = try seededFingerprintCache(fixture)
            // Move the persisted context ahead without the cache, which a lost in-memory state can do.
            _ = cache.store.prepare(
                scope: .init(
                    accountID: fixture.directory.lastPathComponent, volumeID: "vol1", hashKeyEpoch: "epoch"),
                eventID: "later")
            routeEventPage(
                from: "one",
                json:
                    #"{"Code":1000,"EventID":"two","More":0,"Refresh":0,"Events":[{"EventType":0,"Link":{"LinkID":"photo-a"}}]}"#
            )
            try await refresh(
                content: fixture.content, lineage: fixture.lineage, rootKey: fixture.keys.root,
                fingerprintCache: cache)
            let snapshot = try #require(cache.currentSnapshot())
            #expect(snapshot.eventID == "two")
            #expect(fingerprintRowCount(fixture.directory) == 0)
            #expect(savedDetails("photo-a", in: cache, at: snapshot).isEmpty)
            #expect(savedDetails("photo-b", in: cache, at: snapshot).isEmpty)
        }

        enum RejectedUploadIndexPage: CaseIterable, Sendable {
            case incomplete, unsuccessful, emptyCursor, invalidMore, invalidRefresh
            case repeatedCursor, cycle, unchangedWithChanges, emptyRemovalShare, blankRemovalShare

            var page: String {
                switch self {
                case .incomplete:
                    #"{"EventID":"two"}"#
                case .unsuccessful:
                    #"{"Code":2000,"EventID":"two","More":0,"Refresh":0,"Events":[]}"#
                case .emptyCursor:
                    #"{"Code":1000,"EventID":"","More":0,"Refresh":0,"Events":[]}"#
                case .invalidMore:
                    #"{"Code":1000,"EventID":"two","More":2,"Refresh":0,"Events":[]}"#
                case .invalidRefresh:
                    #"{"Code":1000,"EventID":"two","More":0,"Refresh":2,"Events":[]}"#
                case .repeatedCursor:
                    #"{"Code":1000,"EventID":"one","More":1,"Refresh":0,"Events":[]}"#
                case .cycle:
                    #"{"Code":1000,"EventID":"one","More":0,"Refresh":0,"Events":[]}"#
                case .unchangedWithChanges:
                    #"{"Code":1000,"EventID":"one","More":0,"Refresh":0,"Events":[{"EventType":0,"Link":{"LinkID":"photo-a"}}]}"#
                case .emptyRemovalShare:
                    #"{"Code":1000,"EventID":"two","More":0,"Refresh":0,"Events":[{"EventType":0,"ContextShareID":"","Link":{"LinkID":"photo-a"}}]}"#
                case .blankRemovalShare:
                    #"{"Code":1000,"EventID":"two","More":0,"Refresh":0,"Events":[{"EventType":0,"ContextShareID":"  ","Link":{"LinkID":"photo-a"}}]}"#
                }
            }
        }

        @Test(arguments: RejectedUploadIndexPage.allCases)
        func anInvalidEventPageCannotAdvanceTheUploadIndexes(_ input: RejectedUploadIndexPage) async throws {
            let fixture = try RepairFixture(unresolved: [])
            defer { fixture.close() }
            let cache = try seededFingerprintCache(fixture)
            defer { cache.close() }
            let checkpointBeforeBadPage = input == .cycle ? "two" : "one"
            if input == .cycle {
                routeEventPage(from: "one", json: #"{"Code":1000,"EventID":"two","More":1,"Refresh":0,"Events":[]}"#)
            }
            // Supply a final response so a regression that rereads a cursor ends without a clock timeout.
            StubURLProtocol.routeSequence(
                "GET /drive/volumes/vol1/events/\(checkpointBeforeBadPage)",
                responses: [
                    (200, input.page),
                    (200, #"{"Code":1000,"EventID":"three","More":0,"Refresh":0,"Events":[]}"#),
                ])

            await #expect(throws: (any Error).self) {
                try await refresh(
                    content: fixture.content, lineage: fixture.lineage, rootKey: fixture.keys.root,
                    fingerprintCache: cache)
            }

            #expect(
                fixture.content.remoteContentIndexCheckpoint(hashKeyEpoch: "epoch")?.eventID == checkpointBeforeBadPage)
            #expect(fixture.lineage.hasCheckpoint(hashKeyEpoch: "epoch", eventID: checkpointBeforeBadPage))
            let snapshot = try #require(cache.currentSnapshot())
            #expect(snapshot.eventID == checkpointBeforeBadPage)
            #expect(savedDetails("photo-a", in: cache, at: snapshot) == [photo("photo-a"): fingerprint("camera-a")])
            #expect(StubURLProtocol.requests().filter { $0.path.hasSuffix("/\(checkpointBeforeBadPage)") }.count == 1)
        }

        @Test func aForeignRemovalCannotDeleteLocalShareIndexEvidence() async throws {
            let fixture = try RepairFixture(unresolved: ["photo-a"])
            defer { fixture.close() }
            let record = UploadRemoteContentIndexRecord(
                contentHash: "hash", hashKeyEpoch: "epoch", remoteLinkID: "photo-a")
            try #require(
                fixture.content.seedRemoteContentIndex(
                    [record], unresolvedIssues: [], hashKeyEpoch: "epoch", checkpoint: checkpoint("one")))
            let cache = try seededFingerprintCache(fixture)
            defer { cache.close() }
            routeEventPage(
                from: "one",
                json:
                    #"{"Code":1000,"EventID":"two","More":0,"Refresh":0,"Events":[{"EventType":0,"ContextShareID":"other-share","Link":{"LinkID":"photo-a"}}]}"#
            )
            try await refresh(
                content: fixture.content, lineage: fixture.lineage, rootKey: fixture.keys.root,
                fingerprintCache: cache)

            let snapshot = try #require(cache.currentSnapshot())
            #expect(snapshot.eventID == "two")
            #expect(fixture.content.remoteContentIndexCheckpoint(hashKeyEpoch: "epoch")?.eventID == "two")
            #expect(fixture.lineage.hasCheckpoint(hashKeyEpoch: "epoch", eventID: "two"))
            #expect(savedDetails("photo-a", in: cache, at: snapshot) == [photo("photo-a"): fingerprint("camera-a")])
            #expect(
                fixture.lineage.health(hashKeyEpoch: "epoch", contentCheckpoint: checkpoint("two"))
                    == .incomplete)
            #expect(
                fixture.content.remoteContentRecords(contentHash: "hash", hashKeyEpoch: "epoch", limit: 1) == [record])
        }

        /// A launch without a fingerprint store (unreadable or absent) keeps the refresh working unchanged.
        @Test func anEventRefreshWithoutAFingerprintCacheAdvancesTheIndex() async throws {
            let fixture = try RepairFixture(unresolved: [])
            defer { fixture.close() }
            routeEventPage(
                from: "one",
                json:
                    #"{"Code":1000,"EventID":"two","More":0,"Refresh":0,"Events":[{"EventType":0,"Link":{"LinkID":"photo-a"}}]}"#
            )
            try await refresh(content: fixture.content, lineage: fixture.lineage, rootKey: fixture.keys.root)
            #expect(fixture.content.remoteContentIndexCheckpoint(hashKeyEpoch: "epoch")?.eventID == "two")
        }

        /// A new launch has no in-memory cursor, so the invalidation recovers the persisted snapshot at the cursor
        /// the index left. The unnamed link keeps its detail; the named link loses it.
        @Test func aRelaunchedCacheRecoversThePersistedCursorAndKeepsUnnamedLinks() async throws {
            let fixture = try RepairFixture(unresolved: [])
            defer { fixture.close() }
            let seeding = try seededFingerprintCache(fixture)
            seeding.close()
            // A relaunch opens the store without the earlier in-memory cursor.
            let cache = try #require(ExactDuplicateFingerprintCache.open(accountDirectory: fixture.directory))
            routeEventPage(
                from: "one",
                json:
                    #"{"Code":1000,"EventID":"two","More":0,"Refresh":0,"Events":[{"EventType":0,"Link":{"LinkID":"photo-a"}}]}"#
            )
            try await refresh(
                content: fixture.content, lineage: fixture.lineage, rootKey: fixture.keys.root,
                fingerprintCache: cache)
            let snapshot = try #require(cache.currentSnapshot())
            #expect(snapshot.eventID == "two")
            #expect(savedDetails("photo-a", in: cache, at: snapshot).isEmpty)
            #expect(savedDetails("photo-b", in: cache, at: snapshot) == [photo("photo-b"): fingerprint("camera-b")])
        }

        /// Counts the saved detail rows without touching the store, so an assertion cannot destroy its own evidence.
        private func fingerprintRowCount(_ directory: URL) -> Int64 {
            var db: OpaquePointer?
            guard
                sqlite3_open_v2(
                    directory.appendingPathComponent(ExactDuplicateFingerprintStore.databaseFileName).path,
                    &db, SQLITE_OPEN_READONLY, nil
                ) == SQLITE_OK
            else { return -1 }
            defer { sqlite3_close(db) }
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM fingerprint;", -1, &statement, nil) == SQLITE_OK
            else { return -1 }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW else { return -1 }
            return sqlite3_column_int64(statement, 0)
        }

        /// One event page between two cursors, so a test names the link that the page changed. The page JSON names
        /// the cursor it produces.
        private func routeEventPage(from: String, json: String) {
            StubURLProtocol.route("GET /drive/volumes/vol1/events/\(from)", json: json)
        }

        private func photo(_ linkID: String) -> PhotoUID { PhotoUID(volumeID: "vol1", nodeID: linkID) }

        /// The saved details of one link through the group read of the Duplicates screen. Empty when it has none.
        private func savedDetails(
            _ linkID: String, in cache: ExactDuplicateFingerprintCache,
            at snapshot: ExactDuplicateFingerprintStore.Snapshot
        ) -> [PhotoUID: ExactDuplicateFingerprint] {
            let group = ExactDuplicateGroup(
                contentHash: linkID, hashKeyEpoch: snapshot.scope.hashKeyEpoch, members: [photo(linkID)])
            return cache.store.fingerprints(ofGroups: [group], in: snapshot)
        }

        private func fingerprint(_ device: String) -> ExactDuplicateFingerprint {
            ExactDuplicateFingerprint(
                captureTime: Date(timeIntervalSince1970: 1_700_000_000.125), latitude: 12.25, longitude: -34.5,
                device: device, pixelWidth: 1920, pixelHeight: 1080, durationSeconds: 1.125, mimeType: "image/heic")
        }

        /// A cache with the details of two links at the checkpoint "one" that the fixture seeds.
        private func seededFingerprintCache(_ fixture: RepairFixture) throws -> ExactDuplicateFingerprintCache {
            let cache = try #require(ExactDuplicateFingerprintCache.open(accountDirectory: fixture.directory))
            cache.begin(volumeID: "vol1", hashKeyEpoch: "epoch", eventID: "one")
            let snapshot = try #require(cache.currentSnapshot())
            #expect(
                cache.store.store(
                    [
                        photo("photo-a"): fingerprint("camera-a"),
                        photo("photo-b"): fingerprint("camera-b"),
                    ], for: snapshot))
            return cache
        }

        private func routeEmptyEvents(from: String, to: String) {
            StubURLProtocol.route(
                "GET /drive/volumes/vol1/events/\(from)",
                json: #"{"Code":1000,"EventID":"\#(to)","More":0,"Refresh":0,"Events":[]}"#)
        }

        private final class ManualClock: @unchecked Sendable {
            private let lock = NSLock()
            private var value = Date(timeIntervalSince1970: 1_000_000)
            var now: Date { lock.withLock { value } }
            func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
        }

        /// A content and a lineage index at event "one" with unresolved lineage links, and a clock for the sweeps.
        private struct RepairFixture: Sendable {
            let directory: URL
            let clock = ManualClock()
            let keys: LineageKeys
            let content: UploadIdentityManifestStore
            let lineage: UploadRemoteLineageIndexStore

            init(unresolved: Set<String>) throws {
                (directory, content) = try IndexStores.makeContent()
                keys = try LineageKeys()
                let clock = clock
                lineage = try #require(
                    UploadRemoteLineageIndexStore(
                        url: directory.appendingPathComponent("lineage.sqlite"), clock: { clock.now }))
                #expect(
                    content.seedRemoteContentIndex(
                        [], unresolvedIssues: [], hashKeyEpoch: "epoch",
                        checkpoint: .init(eventID: "one", refreshedAt: Date())))
                #expect(
                    lineage.replaceRows(
                        identities: [], lineage: [], hashKeyEpoch: "epoch", eventID: "one",
                        unresolvedRemoteLinkIDs: unresolved))
                StubURLProtocol.reset()
            }

            /// Applies empty events from the current checkpoint to `next`, with the repair after them.
            func refresh(to next: String, routesEvents: Bool = true) async throws {
                let current = content.remoteContentIndexCheckpoint(hashKeyEpoch: "epoch")?.eventID ?? ""
                if routesEvents {
                    StubURLProtocol.route(
                        "GET /drive/volumes/vol1/events/\(current)",
                        json: #"{"Code":1000,"EventID":"\#(next)","More":0,"Refresh":0,"Events":[]}"#)
                }
                try await ProtonRemoteLineageRefreshTests.refresh(
                    content: content, lineage: lineage, rootKey: keys.root)
            }

            func close() {
                lineage.close()
                IndexStores.closeContent(content, in: directory)
            }
        }

        private func routeMetadata(_ links: [[String: Any]], retry: [[String: Any]]? = nil) throws {
            let responses = try [links, retry].compactMap { $0 }.map { rows in
                let body = try JSONSerialization.data(withJSONObject: ["Code": 1000, "Links": rows])
                return (200, String(decoding: body, as: UTF8.self))
            }
            StubURLProtocol.routeSequence("POST /drive/shares/share1/links/fetch_metadata", responses: responses)
        }

        /// Every link ID in the metadata requests, in request order, including retries.
        private func metadataRequestLinkIDs() throws -> [String] {
            try StubURLProtocol.requests().filter { $0.path.contains("fetch_metadata") }.flatMap { request in
                let body = try #require(request.body)
                let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
                return try #require(json["LinkIDs"] as? [String])
            }
        }

        /// A photos root key and one photo node key, so a repair can decrypt the attributes of an active photo.
        private struct LineageKeys: Sendable {
            let probe: ParentRingProbe
            let crypto: DriveCrypto
            let root: UnlockableKey
            private let node: UnlockableKey

            init() throws {
                _ = lineageCryptoReady
                let probe = ParentRingProbe()
                self.probe = probe
                crypto = DriveCrypto(
                    addressKeys: [], signers: [], buildParentRing: probe.build, clearParentRing: probe.clear)
                root = UnlockableKey(
                    armored: try crypto.generateLockedNodeKey(passphrase: "root-pass"), passphrase: "root-pass")
                node = UnlockableKey(
                    armored: try crypto.generateLockedNodeKey(passphrase: "node-pass"), passphrase: "node-pass")
            }

            func activePhoto(_ linkID: String, attributes: String) throws -> [String: Any] {
                [
                    "LinkID": linkID, "Type": 2, "State": 1, "NodeKey": node.armored,
                    "NodePassphrase": try crypto.encrypt(text: node.passphrase, to: root),
                    "XAttr": try crypto.encrypt(text: attributes, to: node),
                    "FileProperties": ["ActiveRevision": ["Photo": [:] as [String: Any]]],
                ]
            }
        }

        private func refresh(
            content: UploadIdentityManifestStore, lineage: UploadRemoteLineageIndexStore?,
            rebuildsMissingLineage: Bool = false, rootKey: UnlockableKey = .init(armored: "", passphrase: ""),
            workMeasurements: SupportWorkMeasurements? = nil,
            fingerprintCache: ExactDuplicateFingerprintCache? = nil, hashKeyEpoch: String = "epoch"
        ) async throws {
            try await Self.refresh(
                content: content, lineage: lineage, rebuildsMissingLineage: rebuildsMissingLineage, rootKey: rootKey,
                workMeasurements: workMeasurements, fingerprintCache: fingerprintCache, hashKeyEpoch: hashKeyEpoch)
        }

        fileprivate static func refresh(
            content: UploadIdentityManifestStore, lineage: UploadRemoteLineageIndexStore?,
            rebuildsMissingLineage: Bool = false, rootKey: UnlockableKey = .init(armored: "", passphrase: ""),
            workMeasurements: SupportWorkMeasurements? = nil,
            fingerprintCache: ExactDuplicateFingerprintCache? = nil, hashKeyEpoch: String = "epoch"
        ) async throws {
            try await ProtonUploadDedupeService.refreshRemoteContentIndex(
                material: material(rootKey: rootKey, hashKeyEpoch: hashKeyEpoch), session: makeSession(),
                crypto: DriveCrypto(addressKeys: [], signers: []),
                store: content, lineageStore: lineage, fingerprintCache: fingerprintCache,
                rebuildsMissingLineage: rebuildsMissingLineage,
                progress: { _ in }, workMeasurements: workMeasurements)
        }
    }
}

/// One outcome that a test reads while the code under test still runs: nil until it is set.
private final class LockedOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Bool?
    private var gaveUp = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    var value: Bool? { lock.withLock { stored } }

    func set(_ value: Bool) {
        let resumed = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            stored = value
            defer { waiters = [] }
            return waiters
        }
        resumed.forEach { $0.resume() }
    }

    /// Returns when the outcome is set, without polling. The safety net only ends a wait that nothing else ended; the
    /// outcome then stays nil and the next expectation of the test fails.
    func wait() async {
        let safetyNet = Task {
            do { try await Task.sleep(for: testSafetyNet) } catch { return }
            giveUp()
        }
        defer { safetyNet.cancel() }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready = lock.withLock { () -> Bool in
                if stored != nil || gaveUp { return true }
                waiters.append(continuation)
                return false
            }
            if ready { continuation.resume() }
        }
    }

    private func giveUp() {
        let resumed = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            gaveUp = true
            defer { waiters = [] }
            return waiters
        }
        resumed.forEach { $0.resume() }
    }
}

/// The time that only ends a wait that nothing else ended. A mutation run shortens it with
/// `EM_TEST_SAFETY_NET_SECONDS`, so a broken production behavior fails in seconds instead of minutes.
private let testSafetyNet: Duration = .seconds(
    ProcessInfo.processInfo.environment["EM_TEST_SAFETY_NET_SECONDS"].flatMap { Int($0) } ?? 180)

private final class LockedCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}

/// Holds a caller until the test opens it.
private actor HandlerGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters = []
        pending.forEach { $0.resume() }
    }
}

private actor BuildOrderLog {
    private(set) var entries: [String] = []
    private var gaveUp = false
    private var waiters: [(entry: String, continuation: CheckedContinuation<Bool, Never>)] = []

    func append(_ entry: String) {
        entries.append(entry)
        let (ready, rest) = (waiters.filter { $0.entry == entry }, waiters.filter { $0.entry != entry })
        waiters = rest
        ready.forEach { $0.continuation.resume(returning: true) }
    }

    /// Returns true when `entry` is in the log, without polling; false once `giveUp()` ended the wait first.
    func waitFor(_ entry: String) async -> Bool {
        if entries.contains(entry) { return true }
        if gaveUp { return false }
        return await withCheckedContinuation { waiters.append((entry, $0)) }
    }

    /// Ends every wait for an entry that did not come, and every later one.
    func giveUp() {
        gaveUp = true
        let ended = waiters
        waiters = []
        ended.forEach { $0.continuation.resume(returning: false) }
    }
}

/// The sleeper of a gate whose first wait, the start limit, ends when the test calls `end()` and whose later waits
/// run `then`. The test can end the start limit while a build runs, whatever the speed of the machine.
private final class StartLimitHold: @unchecked Sendable {
    private let lock = NSLock()
    private let then: @Sendable (Duration) async throws -> Void
    private var firstWaitTaken = false
    private var ended = false
    private var waiting: CheckedContinuation<Void, Never>?

    init(then: @escaping @Sendable (Duration) async throws -> Void) {
        self.then = then
    }

    func sleep(_ duration: Duration) async throws {
        let isFirst = lock.withLock { () -> Bool in
            defer { firstWaitTaken = true }
            return !firstWaitTaken
        }
        guard isFirst else { return try await then(duration) }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let endedAlready = lock.withLock { () -> Bool in
                    if !ended { waiting = continuation }
                    return ended
                }
                if endedAlready { continuation.resume() }
            }
        } onCancel: {
            end()
        }
    }

    func end() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            ended = true
            defer { waiting = nil }
            return waiting
        }
        continuation?.resume()
    }
}

private actor PreparationLog {
    private(set) var steps: [UploadRemoteIndexPreparationProgress] = []
    func append(_ step: UploadRemoteIndexPreparationProgress) { steps.append(step) }
}

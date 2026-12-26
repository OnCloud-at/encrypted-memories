import Foundation
import PhotosCore
import ProtonAuth
import Testing
import UploadCore

@testable import EncryptedMemoriesMobile

/// The library after a merge of exact duplicates on iPhone and iPad.
@MainActor @Suite struct MobileDuplicatesMergeTests {
    @Test func theRescanFixtureDropsTheLastGroupOnTheFirstScreenRefresh() async {
        let members = (0..<4).map { PhotoUID(volumeID: "fixture", nodeID: "copy-\($0)") }
        let finder = MobileFixtureDuplicates(
            groups: [Array(members.prefix(2)), Array(members.suffix(2))], rescanDropsLastGroup: true)
        let model = ExactDuplicatesModel(finder: finder)
        await model.load()
        #expect(model.groups.count == 2)

        await model.load()

        #expect(model.groups.map(\.members) == [Array(members.prefix(2))])
    }

    /// A library whose first two photos are one group of copies, with the first one as the favorite on the server.
    private func makeLibrary() async throws -> (MobileSignedInFixture, MobileLibraryModel, [PhotoUID]) {
        let fixture = try await MobileSignedInFixture(itemsPerSection: 2)
        let members = fixture.sections[0].items.map(\.uid)
        let favorite = members[0]
        let backend = MobileFixtureBackend(
            sections: fixture.sections, thumbnails: [:], favoriteLoader: { [favorite] })
        let model = MobileLibraryModel()
        fixture.install(
            into: model, backend: backend, sections: fixture.sections, thumbnailFeed: fixture.feed,
            thumbnailCache: fixture.cache)
        model.installIsolatedDuplicatesForTesting(MobileFixtureDuplicates(groups: [members]))
        return (fixture, model, members)
    }

    private func shows(_ uid: PhotoUID, in model: MobileLibraryModel) -> Bool {
        model.snapshot.items.contains { $0.uid == uid }
    }

    @Test(arguments: [false, true], [false, true])
    func accountTeardownStopsTheOldMerge(paused: Bool, switchingAccount: Bool) async throws {
        let fixture = try await MobileSignedInFixture(itemsPerSection: 20)
        defer { fixture.removeCache() }
        let library = MobileLibraryModel()
        fixture.install(into: library)
        let items = fixture.items
        let members = stride(from: 0, to: items.count, by: 2).map { [items[$0].uid, items[$0 + 1].uid] }
        let gate = MergeGate()
        library.installIsolatedDuplicatesForTesting(
            MobileFixtureDuplicates(groups: members, beforeMerge: { await gate.enter() }))
        var duplicates: ExactDuplicatesModel? = try #require(library.duplicates)
        weak var released: ExactDuplicatesModel? = duplicates
        await duplicates?.load(checkAllGroups: true)
        var finished = false
        let merge = Task { [duplicates] in
            if let duplicates {
                let item = { (uid: PhotoUID) in items.first { $0.uid == uid } }
                await duplicates.mergeAll(duplicates.mergePlan(libraryRevision: 0, item: item), item: item)
            }
            finished = true
        }
        #expect(await eventually { await gate.isHeld })
        if paused {
            duplicates?.pauseMerging()
            await gate.release()
            await duplicates?.runningMergeWorkEnded()
        }

        let store = SessionKeychainStore()
        if switchingAccount {
            library.configure(
                session: ProtonSession(
                    uid: "second-account", accessToken: "access-b", refreshToken: "refresh-b", keyPassword: "key-b"),
                store: store)
            #expect(duplicates?.isStoppingMergeAll == true, "Account replacement itself must stop the old run")
        }
        // Cancel the replacement composition before it can open a network backend.
        library.configure(session: nil, store: store)
        if !paused {
            #expect(!finished, "Account teardown must let the running batch finish")
            await gate.release()
        }
        // Replace the local reference before checking the old account's ownership.
        // The merge task and library are the only possible owners now.
        duplicates = nil
        #expect(await eventually { finished })
        #expect(await gate.batches == 1, "No batch starts after account teardown")
        #expect(await eventually { released == nil }, "The old account must release its model")

        // The negative control must also finish a paused run.
        released?.stopMergeAll()
        await gate.release()
        await merge.value
    }

    @Test func aRetiredBatchCannotPublishIntoTheReplacementAccount() async throws {
        let fixture = try await MobileSignedInFixture(itemsPerSection: 2)
        let replacement = try await MobileSignedInFixture(itemsPerSection: 2)
        defer {
            fixture.removeCache()
            replacement.removeCache()
        }
        let library = MobileLibraryModel()
        fixture.install(into: library)
        let members = fixture.sections[0].items.map(\.uid)
        let gate = MergeGate()
        library.installIsolatedDuplicatesForTesting(
            MobileFixtureDuplicates(groups: [members], beforeMerge: { await gate.enter() }))
        let duplicates = try #require(library.duplicates)
        await duplicates.load()
        let item = { (uid: PhotoUID) in fixture.items.first { $0.uid == uid } }
        let plan = duplicates.mergePlan(libraryRevision: 0, item: item)
        let merge = Task { await duplicates.mergeAll(plan, item: item) }
        #expect(await eventually { await gate.isHeld })

        let store = SessionKeychainStore()
        library.configure(session: nil, store: store)
        library.installIsolatedLibrary(
            session: ProtonSession(
                uid: "replacement-account", accessToken: "access-b", refreshToken: "refresh-b", keyPassword: "key-b"),
            store: store, backend: replacement.backend, sections: replacement.sections,
            thumbnailFeed: replacement.feed, thumbnailCache: replacement.cache)
        await gate.release()
        await merge.value

        #expect(library.snapshot.count == replacement.items.count)
        #expect(shows(members[1], in: library), "The retired batch cannot remove a replacement account's photo")
        library.configure(session: nil, store: store)
    }

    private func eventually(_ condition: () async -> Bool) async -> Bool {
        (try? await pollUntil(condition)) ?? false
    }

    @Test func aMergeShowsTheFavoriteThatTheKeptPhotoCarriesNow() async throws {
        let (fixture, model, members) = try await makeLibrary()
        defer { fixture.removeCache() }
        let duplicates = try #require(model.duplicates)
        await duplicates.load()

        await duplicates.merge(groupID: "fixture-copies-0")

        #expect(model.favoriteUIDs == [members[0]])
        #expect(!shows(members[1], in: model))
    }

    @Test func aMergeDuringTheInitialLoadWaitsForThatLoad() async throws {
        let (fixture, model, members) = try await makeLibrary()
        defer { fixture.removeCache() }
        let duplicates = try #require(model.duplicates)
        await duplicates.load()
        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        model.installIsolatedInitialLoadForTesting {
            for await _ in gate { break }
        }

        let merge = Task { await duplicates.merge(groupID: "fixture-copies-0") }
        try await Task.sleep(for: .milliseconds(300))
        // A removal advances the shared publication fence and would supersede the first listing in flight.
        #expect(shows(members[1], in: model), "the library keeps the photo until the initial load settles")

        open.yield()
        open.finish()
        await merge.value
        #expect(!shows(members[1], in: model))
    }
}

/// Holds each merge batch of a `MobileFixtureDuplicates` until the test releases it.
private actor MergeGate {
    private var waiter: CheckedContinuation<Void, Never>?
    private var open = false
    private(set) var batches = 0
    var isHeld: Bool { waiter != nil }

    func enter() async {
        batches += 1
        if !open { await withCheckedContinuation { waiter = $0 } }
    }

    func release() {
        open = true
        let pending = waiter
        waiter = nil
        pending?.resume()
    }
}

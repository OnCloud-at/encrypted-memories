import CryptoKit
import Foundation
import PhotosCore
import Testing

@testable import MediaLocationCore

private func uid(_ n: String) -> PhotoUID { PhotoUID(volumeID: "v", nodeID: n) }
private func coord(_ n: String, _ lat: Double, _ lon: Double) -> PhotoCoordinate {
    PhotoCoordinate(uid: uid(n), latitude: lat, longitude: lon, date: Date(timeIntervalSince1970: 0))
}
private func tempDir() -> URL {
    let d = FileManager.default.temporaryDirectory.appendingPathComponent("loctest-" + UUID().uuidString)
    try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}

private final class LocationWriteBarrier: @unchecked Sendable {
    private let condition = NSCondition()
    private var entered = false
    private var released = false
    private var entryCount = 0

    func block() {
        condition.lock()
        entered = true
        condition.broadcast()
        while !released { condition.wait() }
        condition.unlock()
    }

    func blockFirst() {
        condition.lock()
        entryCount += 1
        entered = true
        condition.broadcast()
        guard entryCount == 1 else {
            condition.unlock()
            return
        }
        while !released { condition.wait() }
        condition.unlock()
    }

    func waitUntilEntered() {
        condition.lock()
        while !entered { condition.wait() }
        condition.unlock()
    }

    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }
}

@Suite struct PhotoLocationStoreTests {
    @Test func roundTripsEncryptedCoordinates() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = SymmetricKey(size: .bits256)
        let store = PhotoLocationStore(directory: dir)
        store.configure(accountUID: "acct", key: key)
        let coords = [coord("a", 47.8, 13.0), coord("b", 47.4, 12.5)]
        store.save(coords)

        let reopened = PhotoLocationStore(directory: dir)
        reopened.configure(accountUID: "acct", key: key)
        #expect(reopened.load() == coords)
    }

    @Test func onDiskBlobIsNeverPlaintext() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PhotoLocationStore(directory: dir)
        store.configure(accountUID: "acct", key: SymmetricKey(size: .bits256))
        store.save([coord("secret", 47.812345, 13.044444)])

        let file = try #require(
            try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).first)
        let bytes = try Data(contentsOf: file)
        #expect(!bytes.isEmpty)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("47.812345"))  // coordinate not in cleartext
    }

    @Test func wrongKeyOrAccountReadsEmpty() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PhotoLocationStore(directory: dir)
        store.configure(accountUID: "acct", key: SymmetricKey(size: .bits256))
        store.save([coord("a", 47.8, 13.0)])

        let wrongKey = PhotoLocationStore(directory: dir)
        wrongKey.configure(accountUID: "acct", key: SymmetricKey(size: .bits256))
        #expect(wrongKey.load().isEmpty)

        let wrongAccount = PhotoLocationStore(directory: dir)
        wrongAccount.configure(accountUID: "other", key: SymmetricKey(size: .bits256))
        #expect(wrongAccount.load().isEmpty)
    }

    @Test func discardsLegacyDerivedStoreWithoutMigratingIt() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = SymmetricKey(size: .bits256)
        let coordinates = [coord("legacy", 47.8, 13.0)]
        let plain = try JSONEncoder().encode(coordinates)
        let aad = Data("encryptedmemories.locations.v1|acct=acct".utf8)
        let sealed = try #require(try AES.GCM.seal(plain, using: key, authenticating: aad).combined)
        try sealed.write(to: dir.appendingPathComponent("locations.v1.enc"))

        let store = PhotoLocationStore(directory: dir)
        store.configure(accountUID: "acct", key: key)
        #expect(store.load().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("locations.v1.enc").path))
    }

    @Test func clearErasesTheBlob() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = SymmetricKey(size: .bits256)
        let store = PhotoLocationStore(directory: dir)
        store.configure(accountUID: "acct", key: key)
        store.save([coord("a", 47.8, 13.0)])
        store.clear()

        let reopened = PhotoLocationStore(directory: dir)
        reopened.configure(accountUID: "acct", key: key)
        #expect(reopened.load().isEmpty)
    }

    @Test func staleSessionLeaseCannotWriteAfterAccountReplacement() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PhotoLocationStore(directory: dir)
        let oldLease = store.configure(accountUID: "old", key: SymmetricKey(size: .bits256))
        store.configure(accountUID: "new", key: SymmetricKey(size: .bits256))

        store.save([coord("old", 47.8, 13.0)], ifCurrent: oldLease)

        #expect(store.load().isEmpty)
    }
}

@Suite @MainActor struct PhotoLocationIndexTests {
    @Test func coordinateSupersedesNegativeCacheEntry() {
        let index = PhotoLocationIndex()
        let missing = uid("missing")
        #expect(!index.hasKnownLocation(missing))
        #expect(index.markNoLocation([missing]) == [missing])
        #expect(!index.hasKnownLocation(missing))

        #expect(index.merge([coord("missing", 47.8, 13.0)]).map(\.uid) == [missing])
        #expect(index.coordinates.map(\.uid) == [missing])
        #expect(index.snapshot().noLocationUIDs.isEmpty)
        #expect(index.hasKnownLocation(missing))
    }

    @Test func failedJournalAppendRecoversWithACompleteSnapshot() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = SymmetricKey(size: .bits256)
        let store = PhotoLocationStore(directory: dir, journalCompactionThresholdBytes: Int.max)
        store.configure(accountUID: "acct", key: key)
        let index = PhotoLocationIndex()
        let first = index.merge([coord("first", 47.8, 13.0)])
        #expect(await index.persistDelta(coordinates: first, noLocationUIDs: [], to: store))

        let journal = try #require(
            try FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil
            ).first(where: { $0.lastPathComponent.hasSuffix(".journal.log") }))
        try FileManager.default.removeItem(at: journal)
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: false)

        let second = index.merge([coord("second", 48.0, 14.0)])
        #expect(await index.persistDelta(coordinates: second, noLocationUIDs: [], to: store))

        let reopened = PhotoLocationStore(directory: dir)
        reopened.configure(accountUID: "acct", key: key)
        #expect(Set(reopened.load().map(\.uid)) == Set([uid("first"), uid("second")]))
    }

    @Test func libraryReconcileRemovesAndPersistsDeletedPinsWithoutLateResurrection() async {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = SymmetricKey(size: .bits256)
        let store = PhotoLocationStore(directory: dir)
        store.configure(accountUID: "acct", key: key)
        let index = PhotoLocationIndex()
        index.merge([coord("keep", 1, 1), coord("delete", 2, 2)])

        await index.retainOnly([uid("keep")], persistTo: store)
        index.merge([coord("delete", 2, 2)])

        #expect(index.coordinates.map(\.uid) == [uid("keep")])
        #expect(store.load().map(\.uid) == [uid("keep")])

        await index.retainOnly([uid("keep"), uid("delete")])
        index.merge([coord("delete", 2, 2)])
        #expect(Set(index.coordinates.map(\.uid)) == [uid("keep"), uid("delete")])
    }

    @Test func theScannedLibraryIsAcceptedOnTopOfTheCleanUpLibraryAndReplacedByTheNextScan() async {
        func inventory(_ names: [String]) -> LocationCrawlInventory {
            LocationCrawlInventory(
                uids: names.map(uid), captureDates: Dictionary(uniqueKeysWithValues: names.map { (uid($0), Date()) }))
        }
        let index = PhotoLocationIndex()
        // Before a clean-up the index accepts every photo, and accepting a library changes nothing.
        index.accept(inventory(["early"]), revision: 1)
        #expect(index.merge([coord("anything", 1, 1)]).map(\.uid) == [uid("anything")])

        await index.retainOnly([uid("kept")], afterInventoryRevision: 1)
        index.accept(inventory(["added", "restored", "later", "pending"]), revision: 2)
        #expect(
            index.merge([coord("added", 1, 1), coord("restored", 2, 2), coord("unknown", 3, 3)]).map(\.uid)
                == [uid("added"), uid("restored")],
            "The scan stores results for its library, not for a photo that no library has")
        #expect(
            index.markNoLocation([uid("later"), uid("unknown")]) == [uid("later")],
            "A result without a location is admitted exactly like a coordinate")

        // A newer scan replaces the library of the older one. The clean-up library stays accepted.
        index.accept(inventory(["added"]), revision: 3)
        #expect(index.merge([coord("pending", 4, 4)]).isEmpty, "A photo that the newer library lacks is not accepted")
        #expect(index.markNoLocation([uid("pending")]).isEmpty)
        #expect(index.merge([coord("kept", 5, 5)]).map(\.uid) == [uid("kept")])

        // A list that was read before the accepted one is ignored.
        index.accept(inventory(["pending"]), revision: 2)
        #expect(index.merge([coord("pending", 4, 4)]).isEmpty, "A late older list must not replace a newer one")

        // A list that is not newer than the last clean-up never undoes it; a newer list does.
        await index.retainOnly([uid("kept")], afterInventoryRevision: 3)
        index.accept(inventory(["stale"]), revision: 3)
        #expect(index.merge([coord("stale", 6, 6)]).isEmpty, "A list read before the clean-up must not undo it")
        index.accept(inventory(["fresh"]), revision: 4)
        #expect(index.merge([coord("fresh", 7, 7)]).map(\.uid) == [uid("fresh")])

        // A later clean-up starts from its own library: the library of the earlier scan does not survive it.
        await index.retainOnly([uid("kept")], afterInventoryRevision: 4)
        #expect(index.markNoLocation([uid("fresh")]).isEmpty)
        #expect(index.merge([coord("added", 1, 1)]).isEmpty)
    }

    @Test func staleReconcileCannotPersistIntoReplacementAccount() async {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PhotoLocationStore(directory: dir)
        let staleLease = store.configure(accountUID: "old", key: SymmetricKey(size: .bits256))
        let index = PhotoLocationIndex()
        index.merge([coord("new", 2, 2)])
        store.configure(accountUID: "new", key: SymmetricKey(size: .bits256))

        await index.retainOnly([uid("old")], persistTo: store, sessionLease: staleLease)

        #expect(index.coordinates.map(\.uid) == [uid("new")])
        #expect(store.load().isEmpty)
    }

    #if DEBUG
        @Test func accountReplacementDuringBlockedReconcileRejectsLateWrite() async {
            let dir = tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PhotoLocationStore(directory: dir)
            let staleLease = store.configure(accountUID: "old", key: SymmetricKey(size: .bits256))
            let index = PhotoLocationIndex()
            index.merge([coord("old", 1, 1)])
            let barrier = LocationWriteBarrier()
            store.setBeforeWriteHook { barrier.block() }

            let reconcile = Task {
                await index.retainOnly([uid("old")], persistTo: store, sessionLease: staleLease)
            }
            await Task.detached { barrier.waitUntilEntered() }.value
            store.configure(accountUID: "new", key: SymmetricKey(size: .bits256))
            barrier.release()
            await reconcile.value
            store.setBeforeWriteHook(nil)

            #expect(store.load().isEmpty)
        }

        @Test func olderSameAccountSnapshotCannotOverwriteNewerReconcile() async {
            let dir = tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PhotoLocationStore(directory: dir)
            let lease = store.configure(accountUID: "acct", key: SymmetricKey(size: .bits256))
            let index = PhotoLocationIndex()
            index.merge([coord("keep", 1, 1), coord("delete", 2, 2)])
            let barrier = LocationWriteBarrier()
            store.setBeforeWriteHook { barrier.blockFirst() }

            let older = Task {
                await index.retainOnly(
                    [uid("keep"), uid("delete")],
                    persistTo: store,
                    sessionLease: lease
                )
            }
            await Task.detached { barrier.waitUntilEntered() }.value
            await index.retainOnly([uid("keep")], persistTo: store, sessionLease: lease)
            barrier.release()
            await older.value
            store.setBeforeWriteHook(nil)

            #expect(store.load().map(\.uid) == [uid("keep")])
        }
    #endif

    @Test func bucketedQueryHandlesWrappedLongitudeWithoutWholeIndexScan() {
        let index = PhotoLocationIndex()
        index.merge([
            coord("west", 0, -179.5),
            coord("east", 0, 179.5),
            coord("middle", 0, 0),
        ])
        let box = GeoBoundingBox(minLatitude: -1, maxLatitude: 1, minLongitude: 179, maxLongitude: -179)
        let hits = index.querySnapshot().coordinates(in: box)

        #expect(Set(hits.map(\.uid)) == Set([uid("west"), uid("east")]))
    }

    @Test func adaptiveCellBudgetConservesEveryUID() {
        let coordinates = (0..<5_000).map { index in
            coord(
                "p\(index)",
                -70 + Double(index % 100) * 1.4,
                -170 + Double(index / 100) * 6.8
            )
        }
        let viewport = PhotoLocationViewport(
            centerLatitude: 0,
            centerLongitude: 0,
            latitudeDelta: 180,
            longitudeDelta: 360
        )
        let cells = PhotoLocationAggregation.aggregate(
            coordinates,
            in: viewport,
            cellDivisor: 100,
            maxCells: 40
        )

        let members = cells.flatMap(\.memberUIDs)
        #expect(cells.count <= 40)
        #expect(members.count == coordinates.count)
        #expect(Set(members).count == coordinates.count)
    }
}

@Suite("MediaLocationCore platform purity")
struct MediaLocationCorePlatformPurityTests {
    private var packageRoot: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { url.deleteLastPathComponent() }
        return url
    }

    private var sources: URL {
        packageRoot.appendingPathComponent("Sources/MediaLocationCore")
    }

    private static let forbiddenFrameworkImports: [String] = [
        "AppKit",
        "UIKit",
        "SwiftUI",
        "AVKit",
        "MetalKit",
    ]

    private static let forbiddenTokens: [String] = [
        "NSImage",
        "UIImage",
        "NSView",
        "UIView",
        "NSWorkspace",
        "NSOpenPanel",
        "UIApplication",
        "NSApplication",
        "ProcessInfo.processInfo.physicalMemory",
        "ProcessInfo.processInfo.activeProcessorCount",
    ]

    private static let allowedFrameworkImports: Set<String> = [
        "CryptoKit",
        "Foundation",
        "Observation",
        "PhotosCore",
    ]

    @Test func hasNoPlatformFrameworkImports() throws {
        let files = try swiftFiles(in: sources)
        #expect(!files.isEmpty)

        var violations: [String] = []
        var seen: Set<String> = []
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            for line in source.split(whereSeparator: { $0.isNewline }) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("import ") else { continue }
                let remainder = trimmed.dropFirst("import ".count)
                let moduleName = remainder.split(separator: " ").first.map(String.init) ?? String(remainder)
                seen.insert(moduleName)
                if Self.forbiddenFrameworkImports.contains(moduleName) {
                    violations.append("\(file.lastPathComponent): \(trimmed)")
                }
            }
        }

        #expect(
            violations.isEmpty,
            "MediaLocationCore must not import platform UI frameworks:\n\(violations.joined(separator: "\n"))")
        #expect(
            seen.subtracting(Self.allowedFrameworkImports).isEmpty,
            "Unexpected MediaLocationCore imports: \(seen.subtracting(Self.allowedFrameworkImports).sorted())")
    }

    @Test func hasNoPlatformImageOrHardwarePolicyTokens() throws {
        let files = try swiftFiles(in: sources)
        #expect(!files.isEmpty)

        var violations: [String] = []
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            for token in Self.forbiddenTokens where source.contains(token) {
                violations.append("\(file.lastPathComponent): \(token)")
            }
        }

        #expect(
            violations.isEmpty,
            "MediaLocationCore must not reference platform UI types or hardware policy:\n\(violations.joined(separator: "\n"))"
        )
    }

    private func swiftFiles(in directory: URL) throws -> [URL] {
        guard
            let enumerator = FileManager.default.enumerator(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
        else { return [] }
        var results: [URL] = []
        for case let url as URL in enumerator {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                !isDirectory.boolValue,
                url.pathExtension == "swift"
            else { continue }
            results.append(url)
        }
        return results.sorted { $0.path < $1.path }
    }
}

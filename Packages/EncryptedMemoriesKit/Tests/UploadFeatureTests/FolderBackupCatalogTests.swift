import Foundation
import PhotosCore
import XCTest

@testable import UploadCore

final class FolderBackupCatalogTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("folder-backup-catalog-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func collect(_ catalog: FolderBackupCatalog) async throws -> [UploadBackupAssetCandidate] {
        var out: [UploadBackupAssetCandidate] = []
        for try await candidate in catalog.candidates() { out.append(candidate) }
        return out
    }

    func testStreamsSupportedMediaInDeterministicOrderWithOriginalNames() async throws {
        let sub = tempDir.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("b".utf8).write(to: tempDir.appendingPathComponent("b.jpg"))
        try Data("aaaa".utf8).write(to: tempDir.appendingPathComponent("A.PNG"))
        try Data("v".utf8).write(to: sub.appendingPathComponent("clip.mov"))
        try Data("no".utf8).write(to: tempDir.appendingPathComponent("notes.txt"))
        try Data("h".utf8).write(to: tempDir.appendingPathComponent(".hidden.jpg"))

        let candidates = try await collect(FolderBackupCatalog(folder: tempDir))

        XCTAssertEqual(
            candidates.map(\.originalFilename), ["A.PNG", "b.jpg", "clip.mov"],
            "order must be the enumerator's deterministic path sort; unsupported and hidden files are excluded")
        XCTAssertEqual(candidates.map(\.byteCount), [4, 1, 1])
        for candidate in candidates {
            XCTAssertEqual(candidate.snapshot.source.kind, .fileURL)
            XCTAssertEqual(candidate.snapshot.source.resource, .primary)
            XCTAssertEqual(candidate.snapshot.resourceCount, 1)
            XCTAssertEqual(
                candidate.snapshot.editRevision, .unavailable,
                "mutable file sources must never claim trusted edit evidence")
        }
    }

    /// A file with a type that the app does not back up is skipped and counted; a hidden file is not counted, and the
    /// candidates stay the same.
    func testSkippedFileTypesAreCountedButHiddenFilesAreNot() async throws {
        let sub = tempDir.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("b".utf8).write(to: tempDir.appendingPathComponent("b.jpg"))
        try Data("no".utf8).write(to: tempDir.appendingPathComponent("notes.txt"))
        try Data("r".utf8).write(to: sub.appendingPathComponent("raw.cr2"))
        try Data("h".utf8).write(to: tempDir.appendingPathComponent(".hidden.txt"))
        let skipped = FolderBackupSkippedFiles()

        let candidates = try await collect(FolderBackupCatalog(folder: tempDir, skippedFiles: skipped))

        XCTAssertEqual(candidates.map(\.originalFilename), ["b.jpg"])
        XCTAssertEqual(skipped.count, 2, "notes.txt and raw.cr2 are skipped; the hidden file is not counted")
    }

    func testAScanThatIncludesHiddenFilesCountsNone() async throws {
        try Data("r".utf8).write(to: tempDir.appendingPathComponent("raw.cr2"))
        try Data("h".utf8).write(to: tempDir.appendingPathComponent(".hidden.txt"))
        let skipped = FolderBackupSkippedFiles()

        _ = try await collect(FolderBackupCatalog(folder: tempDir, includeHidden: true, skippedFiles: skipped))

        XCTAssertEqual(skipped.count, 0, "the hidden filter is what keeps hidden files out of the count")
    }

    func testOnlyACompleteScanReplacesTheShownCount() async throws {
        try Data("r".utf8).write(to: tempDir.appendingPathComponent("raw.cr2"))
        var shown = FolderBackupSkippedCount()

        let first = FolderBackupSkippedFiles()
        _ = try await collect(FolderBackupCatalog(folder: tempDir, skippedFiles: first))
        shown.finish(first, stopped: false)
        XCTAssertEqual(shown.shown, 1, "a complete scan shows its own count")

        try Data("m".utf8).write(to: tempDir.appendingPathComponent("clip.mkv"))
        let stopped = FolderBackupSkippedFiles()
        _ = try await collect(FolderBackupCatalog(folder: tempDir, skippedFiles: stopped))
        shown.finish(stopped, stopped: true)
        XCTAssertEqual(shown.shown, 1, "a stopped scan keeps the count of the last complete scan")

        let failed = FolderBackupSkippedFiles()
        _ = try await collect(FolderBackupCatalog(folder: tempDir, skippedFiles: failed))
        do {
            let gone = tempDir.appendingPathComponent("gone", isDirectory: true)
            _ = try await collect(FolderBackupCatalog(folder: gone, skippedFiles: failed))
            XCTFail("a folder that does not exist ends its scan")
        } catch {}
        shown.finish(failed, stopped: false)
        XCTAssertEqual(shown.shown, 1, "a scan with a folder that failed keeps the count of the last complete scan")

        let complete = FolderBackupSkippedFiles()
        _ = try await collect(FolderBackupCatalog(folder: tempDir, skippedFiles: complete))
        shown.finish(complete, stopped: false)
        XCTAssertEqual(shown.shown, 2, "the next complete scan replaces it")

        var status = BackupStatus()
        status.skippedUnsupportedFiles = 9
        XCTAssertEqual(shown.applied(to: status).skippedUnsupportedFiles, 2, "the status shows the kept count")

        try FileManager.default.removeItem(at: tempDir.appendingPathComponent("raw.cr2"))
        try FileManager.default.removeItem(at: tempDir.appendingPathComponent("clip.mkv"))
        let none = FolderBackupSkippedFiles()
        _ = try await collect(FolderBackupCatalog(folder: tempDir, skippedFiles: none))
        shown.finish(none, stopped: false)
        XCTAssertEqual(shown.shown, 0, "a complete scan without skipped files clears the line")
    }

    func testAFileInTwoNestedFoldersCountsOnce() async throws {
        let sub = tempDir.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("r".utf8).write(to: sub.appendingPathComponent("raw.cr2"))
        let skipped = FolderBackupSkippedFiles()

        _ = try await collect(FolderBackupCatalog(folder: tempDir, skippedFiles: skipped))
        _ = try await collect(FolderBackupCatalog(folder: sub, skippedFiles: skipped))

        XCTAssertEqual(skipped.count, 1, "the parent and the child folder both contain raw.cr2")
    }

    func testAFolderNamedThroughALinkInItsPathCountsItsFilesOnce() async throws {
        let real = tempDir.appendingPathComponent("real", isDirectory: true)
        let sub = real.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("r".utf8).write(to: sub.appendingPathComponent("raw.cr2"))
        let link = tempDir.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        // One folder, two spellings: real/sub and link/sub.
        let throughLink = link.appendingPathComponent("sub", isDirectory: true)
        let skipped = FolderBackupSkippedFiles()

        _ = try await collect(FolderBackupCatalog(folder: sub, skippedFiles: skipped))
        _ = try await collect(FolderBackupCatalog(folder: throughLink, skippedFiles: skipped))

        XCTAssertEqual(skipped.count, 1, "real/sub and link/sub are one folder")
    }

    func testPackagesAndSymbolicLinksDoNotCount() async throws {
        try Data("r".utf8).write(to: tempDir.appendingPathComponent("raw.cr2"))
        let package = tempDir.appendingPathComponent("Archive.app", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data("p".utf8).write(to: package.appendingPathComponent("inside.cr2"))
        try FileManager.default.createSymbolicLink(
            at: tempDir.appendingPathComponent("link.cr2"),
            withDestinationURL: tempDir.appendingPathComponent("raw.cr2"))
        let skipped = FolderBackupSkippedFiles()

        _ = try await collect(FolderBackupCatalog(folder: tempDir, skippedFiles: skipped))

        XCTAssertEqual(skipped.count, 1, "only raw.cr2 counts; the package content and the link do not")
    }

    func testRevisionTracksModificationTime() async throws {
        let file = tempDir.appendingPathComponent("shot.heic")
        try Data("x".utf8).write(to: file)
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)

        let candidates = try await collect(FolderBackupCatalog(folder: tempDir))

        XCTAssertEqual(candidates.count, 1)
        XCTAssertEqual(candidates[0].snapshot.revision, UploadBackupRevision(date: modified))
    }

    func testEmptyFolderYieldsNothingAndMissingFolderThrows() async throws {
        let empty = try await collect(FolderBackupCatalog(folder: tempDir))
        XCTAssertTrue(empty.isEmpty)

        let missingURL = tempDir.appendingPathComponent("nope")
        do {
            _ = try await collect(FolderBackupCatalog(folder: missingURL))
            XCTFail("a missing folder must not look like an empty successful scan")
        } catch let error as FolderEnumerationError {
            XCTAssertEqual(error.operation, .readDirectory)
            XCTAssertEqual(error.failureClass, .missing)
            XCTAssertEqual(error.url, missingURL)
        }
    }

    func testDoesNotReadAheadPastTheRequestedCandidate() async throws {
        let later = tempDir.appendingPathComponent("z-later", isDirectory: true)
        try FileManager.default.createDirectory(at: later, withIntermediateDirectories: true)
        try Data("first".utf8).write(to: tempDir.appendingPathComponent("a-first.jpg"))
        try Data("later".utf8).write(to: later.appendingPathComponent("later.jpg"))

        var iterator = FolderBackupCatalog(folder: tempDir).candidates().makeAsyncIterator()
        let first = try await iterator.next()
        XCTAssertEqual(first?.originalFilename, "a-first.jpg")

        try FileManager.default.removeItem(at: later)
        do {
            _ = try await iterator.next()
            XCTFail("the next directory must be read only when the consumer requests another candidate")
        } catch let error as FolderEnumerationError {
            XCTAssertEqual(error.operation, .readDirectory)
            XCTAssertEqual(error.failureClass, .missing)
            XCTAssertEqual(error.url.lastPathComponent, "z-later")
        }
    }

    private static let skipCounterKeys = [
        "folderScan.unreadableEntrySkips.missing",
        "folderScan.unreadableEntrySkips.permissionDenied",
        "folderScan.unreadableEntrySkips.transient",
    ]

    private func skipCounters() -> [Int] {
        Self.skipCounterKeys.map { PhotoDiagnostics.shared.counter($0) }
    }

    private func writeFiles(_ names: [String]) throws {
        for name in names {
            try Data("x".utf8).write(to: tempDir.appendingPathComponent(name))
        }
    }

    private func restoreAccess() {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tempDir.path)
    }

    func testCandidatesSkipAnEntryWhoseAttributesCannotBeReadAndContinue() async throws {
        try writeFiles(["a.jpg", "b.jpg", "z.jpg"])
        // The listing reads every resource value, so only the attribute read of b.jpg fails.
        let failedReads = ReadCounter()
        var result = FolderBackupSkippedCount()
        let skipped = result.beginScan()
        let catalog = FolderBackupCatalog(folder: tempDir, includeHidden: false, skippedFiles: skipped) { path in
            guard (path as NSString).lastPathComponent == "b.jpg" else {
                return try FileManager.default.attributesOfItem(atPath: path)
            }
            failedReads.increment()
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
        }

        let skippedPermission = PhotoDiagnostics.shared.counter("folderScan.unreadableEntrySkips.permissionDenied")
        let candidates = try await collect(catalog)

        let first = WatchedFolder(bookmark: Data(), path: tempDir.path, needsRenewal: false)
        let second = WatchedFolder(bookmark: Data(), path: "/second", needsRenewal: false)
        result.record(first.id, in: skipped, failed: false)
        result.record(second.id, in: skipped, failed: false)
        XCTAssertTrue(result.showsIncompleteNotice(for: first))
        XCTAssertFalse(result.showsIncompleteNotice(for: second))
        let incomplete = result.applied(to: BackupStatus())
        XCTAssertEqual(incomplete.phase, .needsAttention)
        XCTAssertEqual(BackupStatusPresentation(folder: incomplete).headlineKey, "backup.phase_attention")
        let replacement = WatchedFolder(bookmark: Data([1]), path: first.path, needsRenewal: false)
        result.reconcile([replacement, second])
        XCTAssertEqual(result.applied(to: BackupStatus()).phase, .idle)
        result.record(second.id, in: skipped, failed: true)
        XCTAssertTrue(result.showsIncompleteNotice(for: second))
        let stopped = result.beginScan()
        result.finish(stopped, stopped: true)
        XCTAssertTrue(result.showsIncompleteNotice(for: second))
        XCTAssertEqual(result.applied(to: BackupStatus()).phase, .needsAttention)
        let retry = result.beginScan()
        result.record(second.id, in: retry, failed: false)
        XCTAssertFalse(result.showsIncompleteNotice(for: second))
        XCTAssertEqual(result.applied(to: BackupStatus()).phase, .idle)
        XCTAssertEqual(result.applied(to: BackupStatus(), needsAttention: true).phase, .needsAttention)
        XCTAssertEqual(skipped.unreadableCount, 1)
        XCTAssertEqual(skipped.count(replacing: 3), 3, "a partial scan keeps the previous complete count")
        XCTAssertEqual(failedReads.value, 1, "the skip must happen at the attribute read")
        XCTAssertEqual(
            candidates.map(\.originalFilename), ["a.jpg", "z.jpg"],
            "one unreadable entry must be skipped and never end the scan")
        XCTAssertEqual(
            PhotoDiagnostics.shared.counter("folderScan.unreadableEntrySkips.permissionDenied"),
            skippedPermission + 1,
            "a skip must leave a class-only hint on the internal diagnostics surface, without names or paths")
        let exported = PhotoDiagnostics.shared.supportSnapshot()
            .counters["folderScan.unreadableEntrySkips.permissionDenied"]
        XCTAssertEqual(
            exported, skippedPermission + 1,
            "the skip hint must be part of the existing support diagnostics export")
    }

    func testFolderThatCannotBeSearchedFailsInsteadOfAnEmptyScan() async throws {
        try writeFiles(["a.jpg", "b.jpg"])
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: tempDir.path)
        defer { restoreAccess() }

        let before = skipCounters()
        do {
            _ = try await collect(FolderBackupCatalog(folder: tempDir))
            XCTFail("a folder without search permission must not look like an empty successful scan")
        } catch let error as FolderEnumerationError {
            XCTAssertEqual(error.operation, .readDirectory)
            XCTAssertEqual(error.failureClass, .permissionDenied)
            XCTAssertTrue(error.requiresRootAccessRenewal(for: tempDir))
        }
        XCTAssertEqual(skipCounters(), before, "a folder failure must not count as skipped entries")
    }

    func testFolderThatLosesSearchPermissionDuringTheScanFailsInsteadOfSkippingEveryEntry() async throws {
        try writeFiles(["a.jpg", "b.jpg", "z.jpg"])
        defer { restoreAccess() }

        let before = skipCounters()
        var iterator = FolderBackupCatalog(folder: tempDir).candidates().makeAsyncIterator()
        let first = try await iterator.next()
        XCTAssertEqual(first?.originalFilename, "a.jpg")

        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: tempDir.path)
        do {
            while try await iterator.next() != nil {}
            XCTFail("a folder that lost access must not end as a successful scan")
        } catch let error as FolderEnumerationError {
            XCTAssertEqual(error.operation, .readDirectory)
            XCTAssertEqual(error.failureClass, .permissionDenied)
            XCTAssertEqual(error.url, tempDir)
            XCTAssertTrue(error.requiresRootAccessRenewal(for: tempDir))
        }
        XCTAssertEqual(skipCounters(), before, "a folder failure must not count as skipped entries")
    }

    #if os(macOS)
        func testCandidatesSkipAFileWhosePermissionsDenyReadingItsDetails() async throws {
            try writeFiles(["a.jpg", "b.jpg", "z.jpg"])
            let denied = tempDir.appendingPathComponent("b.jpg")
            try runChmod(["+a", "everyone deny readattr,readextattr,readsecurity", denied.path])
            defer { try? runChmod(["-N", denied.path]) }

            let skippedPermission = PhotoDiagnostics.shared.counter(
                "folderScan.unreadableEntrySkips.permissionDenied")
            let candidates = try await collect(FolderBackupCatalog(folder: tempDir))

            XCTAssertEqual(
                candidates.map(\.originalFilename), ["a.jpg", "z.jpg"],
                "a file whose own permissions deny reading its details must not stop the scan")
            XCTAssertEqual(
                PhotoDiagnostics.shared.counter("folderScan.unreadableEntrySkips.permissionDenied"),
                skippedPermission + 1)
        }

        private func runChmod(_ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/chmod")
            process.arguments = arguments
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, "chmod \(arguments.first ?? "")")
        }
    #endif
}

/// Counts reads across the scan's detached tasks.
private final class ReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }

    func increment() { lock.withLock { count += 1 } }
}

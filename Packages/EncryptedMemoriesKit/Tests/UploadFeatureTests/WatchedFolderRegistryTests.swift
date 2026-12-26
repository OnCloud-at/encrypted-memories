import Foundation
import XCTest

@testable import UploadCore

/// The folder list that the Mac app derives from its bookmark resolutions (#1583).
final class WatchedFolderRegistryTests: XCTestCase {
    private let drive = "/Volumes/Drive-1583/Photos"
    private let disk = "/Users/Shared/Photos-1583"
    private let driveBookmark = Data("drive".utf8)
    private let diskBookmark = Data("disk".utf8)

    private func file(in folder: String) -> String { folder + "/IMG_0001.jpg" }

    /// The scope as the app sees it: it holds access to every folder that it may read.
    private func scope(_ registry: WatchedFolderRegistry) -> WatchedFolderScope {
        registry.scope(
            readable: Dictionary(
                uniqueKeysWithValues: registry.readableFolders.compactMap { folder in
                    folder.path.map { (folder.id, URL(fileURLWithPath: $0)) }
                }))
    }

    /// A claim admits a file only while its folder exists, so the tests treat every folder as present.
    private func admits(_ registry: WatchedFolderRegistry, _ path: String) -> Bool {
        scope(registry).claimFilter(rootExists: { _ in true }).admits(path: path)
    }

    func testADriveThatWasAwayAtLaunchIsReadableOnceItsBookmarkResolvesAgain() throws {
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark, diskBookmark]) {
            $0 == self.driveBookmark ? .unresolved : .resolved(path: self.disk, isStale: false)
        }
        let id = try XCTUnwrap(registry.folders.first { $0.bookmark == driveBookmark }?.id)
        XCTAssertEqual(registry.folders.map(\.displayPath).sorted(), [disk, "?"].sorted())
        XCTAssertEqual(registry.readableFolders.map(\.path), [disk])
        XCTAssertFalse(admits(registry, file(in: drive)), "a file of the drive waits")
        XCTAssertFalse(admits(registry, "/elsewhere/IMG.jpg"), "a \"?\" folder proves no file outside")
        XCTAssertTrue(admits(registry, file(in: disk)))

        XCTAssertTrue(
            registry.refresh { .resolved(path: $0 == self.driveBookmark ? self.drive : self.disk, isStale: false) })

        let mounted = registry.folders.first { $0.id == id }
        XCTAssertEqual(mounted?.path, drive)
        XCTAssertEqual(mounted?.needsRenewal, false)
        XCTAssertTrue(admits(registry, file(in: drive)))
        XCTAssertTrue(admits(registry, "/elsewhere/IMG.jpg"), "every folder is known again")
    }

    func testAFolderStaysUnreadableWhileItsBookmarkStillFails() {
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark]) { _ in .unresolved }
        let before = registry

        XCTAssertFalse(registry.refresh { _ in .unresolved })

        XCTAssertEqual(registry, before)
        XCTAssertFalse(admits(registry, file(in: drive)))
    }

    /// The scan of a pass finds the drive gone: the folder keeps its path, so its rows stay where they are, and becomes
    /// readable again once its bookmark resolves.
    func testADriveThatGoesAwayDuringAPassKeepsItsPathAndIsReadableAgainOnceItIsBack() throws {
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark]) { _ in
            .resolved(path: self.drive, isStale: false)
        }
        let id = try XCTUnwrap(registry.folders.first?.id)

        XCTAssertTrue(registry.apply(.unresolved, to: id))
        XCTAssertEqual(registry.folders.first?.path, drive)
        XCTAssertEqual(registry.folders.first?.needsRenewal, true)
        XCTAssertFalse(admits(registry, file(in: drive)))
        XCTAssertTrue(admits(registry, "/elsewhere/IMG.jpg"), "the folder still has a known path")

        XCTAssertTrue(registry.apply(.resolved(path: drive, isStale: false), to: id))
        XCTAssertTrue(admits(registry, file(in: drive)))
    }

    func testAStaleBookmarkKeepsItsPathButIsNotRead() {
        let registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark]) { _ in
            .resolved(path: self.drive, isStale: true)
        }

        XCTAssertEqual(registry.folders.map(\.displayPath), [drive])
        XCTAssertEqual(registry.folders.map(\.needsRenewal), [true])
        XCTAssertFalse(admits(registry, file(in: drive)))
    }

    func testRenewalKeepsTheFolderAndItsQueueOnTheRecordedDrive() throws {
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark]) { _ in
            .resolved(path: self.disk, isStale: false)
        }
        let id = try XCTUnwrap(registry.folders.first?.id)
        XCTAssertTrue(registry.admit(volume: "A", of: id))
        registry.apply(.resolved(path: drive, isStale: true), to: id)
        let before = registry
        for (path, volume) in [(drive, "B"), (disk, "A"), (drive, nil)] {
            XCTAssertFalse(registry.renew(id, bookmark: diskBookmark, path: path, volume: volume))
            XCTAssertEqual(registry, before)
        }
        XCTAssertTrue(registry.renew(id, bookmark: diskBookmark, path: drive, volume: "A"))
        XCTAssertEqual(registry.folders.first?.id, id)
        XCTAssertEqual(registry.folders.first?.formerPaths, [disk])
        XCTAssertEqual(registry.folders.first?.bookmark, diskBookmark)
        let restored = WatchedFolderRegistry(
            savedBookmarks: [diskBookmark], savedPaths: registry.pathsToSave, savedVolumes: registry.volumesToSave,
            resolve: { _ in .resolved(path: self.drive, isStale: false) })
        XCTAssertEqual(restored.folders.first?.volume, "A")
        XCTAssertEqual(restored.folders.first?.formerPaths, [disk])
        let pending = file(in: drive)
        XCTAssertEqual(
            scope(restored).location(ofPath: pending, rootExists: { _ in true }, volumeAt: { _ in "B" }), .unavailable)
        XCTAssertEqual(
            scope(restored).location(ofPath: pending, rootExists: { _ in true }, volumeAt: { _ in "A" }),
            .readable(URL(fileURLWithPath: pending)))
    }

    /// The person adds a folder again whose bookmark does not resolve: the new entry replaces the "?" entry with the same
    /// recorded path, so no entry is left that hides every other folder's rows. A "?" entry of another folder stays.
    func testAddingAFolderAgainReplacesItsQuestionMarkEntry() {
        let otherBookmark = Data("other".utf8)
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark, otherBookmark]) { _ in .unresolved }
        let recorded = [driveBookmark: drive, otherBookmark: "/Volumes/Other-1583/Photos"]
        let newBookmark = Data("drive again".utf8)

        registry.add(bookmark: newBookmark, path: drive, lastKnownPath: { recorded[$0] })

        XCTAssertEqual(registry.folders.map(\.bookmark).sorted { $0.count < $1.count }, [otherBookmark, newBookmark])
        XCTAssertEqual(registry.folders.filter { $0.path == drive }.map(\.needsRenewal), [false])
        XCTAssertEqual(registry.folders.filter { $0.path == nil }.map(\.bookmark), [otherBookmark])
        XCTAssertEqual(registry.bookmarks.count, 2)
    }

    func testAddingAFolderWithAKnownPathReplacesItsEntry() {
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark]) { _ in
            .resolved(path: self.drive, isStale: true)
        }
        let newBookmark = Data("drive again".utf8)

        registry.add(bookmark: newBookmark, path: drive, lastKnownPath: { _ in nil })

        XCTAssertEqual(registry.folders.map(\.bookmark), [newBookmark])
        XCTAssertEqual(registry.folders.map(\.needsRenewal), [false])
    }

    /// The drive is mounted under another name ("Drive 1"): the folder reads its files at the new path, and the path
    /// that its bookmark recorded stays registered, so the rows of the old path are neither outside nor read (#1583).
    func testADriveMountedUnderAnotherNameKeepsItsEarlierPathRegistered() throws {
        let renamed = "/Volumes/Drive-1583 1/Photos"
        let atLaunch = WatchedFolderRegistry(
            savedBookmarks: [driveBookmark], resolve: { _ in .resolved(path: renamed, isStale: false) },
            lastKnownPath: { _ in self.drive })
        var whileRunning = WatchedFolderRegistry(savedBookmarks: [driveBookmark]) { _ in
            .resolved(path: self.drive, isStale: false)
        }
        let id = try XCTUnwrap(whileRunning.folders.first?.id)
        XCTAssertTrue(whileRunning.apply(.resolved(path: renamed, isStale: false), to: id))

        for registry in [atLaunch, whileRunning] {
            XCTAssertEqual(registry.folders.map(\.path), [renamed])
            XCTAssertEqual(registry.folders.map(\.formerPaths), [[drive]])
            XCTAssertTrue(admits(registry, file(in: renamed)))
            XCTAssertFalse(admits(registry, file(in: drive)), "a row of the old path is not read")
            XCTAssertEqual(scope(registry).location(ofPath: file(in: drive)), .unavailable, "and not outside")
        }
        var addedAgain = whileRunning
        addedAgain.add(bookmark: Data("renamed".utf8), path: renamed, lastKnownPath: { _ in nil })
        XCTAssertEqual(addedAgain.folders.map(\.formerPaths), [[drive]], "adding it again keeps the old path")
        var removed = whileRunning
        removed.remove(id)
        XCTAssertEqual(scope(removed).location(ofPath: file(in: drive)), .outside, "until the person removes it")
    }

    /// A "?" entry whose bookmark resolves again to the path of another entry becomes one entry with that path: the one
    /// that the app may read.
    func testTwoFoldersThatResolveToOnePathBecomeOne() throws {
        let newBookmark = Data("drive again".utf8)
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark, newBookmark]) {
            $0 == self.driveBookmark ? .unresolved : .resolved(path: self.drive, isStale: false)
        }
        XCTAssertEqual(registry.folders.count, 2)

        XCTAssertTrue(registry.refresh { _ in .resolved(path: self.drive, isStale: false) })

        XCTAssertEqual(registry.folders.map(\.path), [drive])
        XCTAssertEqual(registry.folders.map(\.needsRenewal), [false])
        XCTAssertEqual(registry.bookmarks.count, 1)

        let stale = WatchedFolderRegistry(savedBookmarks: [driveBookmark, newBookmark]) {
            .resolved(path: self.drive, isStale: $0 == self.driveBookmark)
        }
        XCTAssertEqual(stale.bookmarks, [newBookmark], "the entry that the app may read stays")
    }

    /// Two drives with the same name swap their mount names between passes ("Photos" and "Photos 1"): each folder keeps
    /// its own bookmark and its own earlier path, although its new path is the other folder's path from before.
    func testTwoFoldersThatSwapTheirPathsStayTwoFolders() throws {
        let first = "/Volumes/Photos-1583/DCIM"
        let second = "/Volumes/Photos-1583 1/DCIM"
        let paths = [driveBookmark: first, diskBookmark: second]
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark, diskBookmark]) {
            .resolved(path: paths[$0]!, isStale: false)
        }

        XCTAssertTrue(registry.refresh { .resolved(path: $0 == self.driveBookmark ? second : first, isStale: false) })

        let drive = try XCTUnwrap(registry.folders.first { $0.bookmark == driveBookmark })
        let disk = try XCTUnwrap(registry.folders.first { $0.bookmark == diskBookmark })
        XCTAssertEqual([drive.path, disk.path], [second, first])
        XCTAssertEqual([drive.formerPaths, disk.formerPaths], [[first], [second]])
        XCTAssertEqual(registry.readableFolders.count, 2)
        XCTAssertEqual(Set(registry.bookmarks), [driveBookmark, diskBookmark])

        // The scan of a pass applies one folder after the other: the first one takes the other's path while that one
        // still holds it, and the two stay two.
        var scanned = WatchedFolderRegistry(savedBookmarks: [driveBookmark, diskBookmark]) {
            .resolved(path: paths[$0]!, isStale: false)
        }
        let diskID = try XCTUnwrap(scanned.folders.first { $0.bookmark == diskBookmark }?.id)
        let driveID = try XCTUnwrap(scanned.folders.first { $0.bookmark == driveBookmark }?.id)
        XCTAssertTrue(scanned.apply(.resolved(path: first, isStale: false), to: diskID))
        XCTAssertEqual(scanned.folders.count, 2)
        XCTAssertTrue(scanned.apply(.resolved(path: second, isStale: false), to: driveID))
        let entries = { (registry: WatchedFolderRegistry) in
            registry.folders.map { "\($0.bookmark) \($0.displayPath) \($0.formerPaths) \($0.needsRenewal)" }.sorted()
        }
        XCTAssertEqual(entries(scanned), entries(registry))
    }

    /// A rename on one disk moves one folder to the path that another folder leaves in the same refresh (Old to New,
    /// Other to Old): both stay, each with its earlier path.
    func testAChainOfRenamesKeepsEveryFolder() throws {
        let otherBookmark = Data("other".utf8)
        let before = [driveBookmark: "/Users/Shared/Old-1583", otherBookmark: "/Users/Shared/Other-1583"]
        let after = [driveBookmark: "/Users/Shared/New-1583", otherBookmark: "/Users/Shared/Old-1583"]
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark, otherBookmark]) {
            .resolved(path: before[$0]!, isStale: false)
        }

        XCTAssertTrue(registry.refresh { .resolved(path: after[$0]!, isStale: false) })

        XCTAssertEqual(registry.folders.count, 2)
        for bookmark in [driveBookmark, otherBookmark] {
            let folder = try XCTUnwrap(registry.folders.first { $0.bookmark == bookmark })
            XCTAssertEqual(folder.path, after[bookmark])
            XCTAssertEqual(folder.formerPaths, [before[bookmark]!])
        }
    }

    /// A folder whose drive is away keeps the path from before; another folder that resolves to that path does not
    /// take its place, so the bookmark of the drive stays registered. Both orders of the two entries in the list.
    func testAFolderThatDoesNotResolveIsNeverJoinedWithAnotherOne() throws {
        let first = "/Volumes/A-1583/DCIM"
        let second = "/Volumes/B-1583/DCIM"
        for (path, otherPath) in [(first, second), (second, first)] {
            var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark]) { _ in
                .resolved(path: path, isStale: false)
            }
            registry.add(bookmark: diskBookmark, path: otherPath, lastKnownPath: { _ in nil })

            XCTAssertTrue(
                registry.refresh { $0 == self.driveBookmark ? .unresolved : .resolved(path: path, isStale: false) })

            XCTAssertEqual(Set(registry.bookmarks), [driveBookmark, diskBookmark], path)
            XCTAssertEqual(registry.folders.map(\.path), [path, path], path)
            XCTAssertEqual(registry.readableFolders.map(\.bookmark), [diskBookmark], path)
        }
    }

    /// A folder that the person added while the bookmarks resolved has no resolution in that refresh: it stays as it is
    /// and readable.
    func testAFolderWithoutAResolutionStaysAsItIs() throws {
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark]) { _ in
            .resolved(path: self.drive, isStale: false)
        }
        registry.add(bookmark: diskBookmark, path: disk, lastKnownPath: { _ in nil })
        let added = try XCTUnwrap(registry.folders.first { $0.bookmark == diskBookmark })

        XCTAssertFalse(
            registry.refresh { $0 == self.driveBookmark ? .resolved(path: self.drive, isStale: false) : nil })

        XCTAssertEqual(registry.folders.first { $0.bookmark == diskBookmark }, added)
        XCTAssertTrue(admits(registry, file(in: disk)))
    }

    /// The paths of a folder outlive a relaunch: a drive that this launch found under another name ("Photos 1") and
    /// that the next launch finds under its first name again keeps both paths registered. An old saved list without
    /// paths still loads, and a damaged value knows no folder.
    func testThePathsOfAFolderOutliveARelaunch() throws {
        let renamed = "/Volumes/Drive-1583 1/Photos"
        let first = WatchedFolderRegistry(
            savedBookmarks: [driveBookmark], resolve: { _ in .resolved(path: renamed, isStale: false) },
            lastKnownPath: { _ in self.drive })
        XCTAssertTrue(first.pathsNeedSaving(comparedTo: nil), "the launch saves the path it found")
        let saved: Any = first.pathsToSave
        XCTAssertFalse(first.pathsNeedSaving(comparedTo: saved))

        for resolution in [WatchedFolderBookmarkResolution.resolved(path: drive, isStale: false), .unresolved] {
            let next = WatchedFolderRegistry(
                savedBookmarks: [driveBookmark], savedPaths: saved, resolve: { _ in resolution },
                lastKnownPath: { _ in self.drive })
            XCTAssertTrue(next.isKnown)
            XCTAssertTrue(next.folders.first?.formerPaths.contains(renamed) == true, "\(resolution)")
            XCTAssertNotEqual(scope(next).location(ofPath: file(in: renamed)), .outside, "\(resolution)")
        }

        let old = WatchedFolderRegistry(savedBookmarks: [driveBookmark], savedPaths: nil) { _ in
            .resolved(path: self.drive, isStale: false)
        }
        XCTAssertTrue(old.isKnown)
        XCTAssertEqual(old.folders.map(\.formerPaths), [[]])

        let damaged = WatchedFolderRegistry(savedBookmarks: [driveBookmark], savedPaths: "damaged") { _ in
            .resolved(path: self.drive, isStale: false)
        }
        XCTAssertFalse(damaged.isKnown)
        XCTAssertFalse(damaged.pathsNeedSaving(comparedTo: "damaged"))
        XCTAssertFalse(admits(damaged, "/elsewhere/IMG.jpg"), "no file counts as outside")
    }

    /// Adding a folder again keeps its saved paths; removing it drops them from the value to save.
    func testRemovingAFolderDropsItsSavedPaths() throws {
        let renamed = "/Volumes/Drive-1583 1/Photos"
        let saved = [driveBookmark.base64EncodedString(): [renamed]]
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark], savedPaths: saved) { _ in
            .resolved(path: self.drive, isStale: true)
        }
        let newBookmark = Data("drive again".utf8)

        registry.add(bookmark: newBookmark, path: drive, lastKnownPath: { _ in nil })

        XCTAssertEqual(registry.pathsToSave, [newBookmark.base64EncodedString(): [renamed, drive]])
        registry.remove(try XCTUnwrap(registry.folders.first?.id))
        XCTAssertEqual(registry.pathsToSave, [:])
    }

    /// The path that the bookmark recorded always stays, beside the newest eight others.
    func testAFolderKeepsTheNewestEarlierPathsOnce() throws {
        let recorded = "/Volumes/Recorded/Photos"
        var registry = WatchedFolderRegistry(
            savedBookmarks: [driveBookmark], resolve: { _ in .resolved(path: "/Volumes/D0/Photos", isStale: false) },
            lastKnownPath: { _ in recorded })
        let renames = (1...12).map { "/Volumes/D\($0)/Photos" } + ["/Volumes/D3/Photos", "/Volumes/D13/Photos"]
        for path in renames {
            registry.refresh(resolve: { _ in .resolved(path: path, isStale: false) }, lastKnownPath: { _ in recorded })
        }

        let others = (6...12).map { "/Volumes/D\($0)/Photos" } + ["/Volumes/D3/Photos"]
        XCTAssertEqual(WatchedFolderRegistry.formerPathLimit, others.count)
        XCTAssertEqual(registry.folders.map(\.formerPaths), [[recorded] + others])
        XCTAssertEqual(registry.folders.map(\.path), ["/Volumes/D13/Photos"])

        // Two relaunches that find the folder at its path again, and one that finds the drive away, keep every path.
        var saved = registry.pathsToSave
        for _ in 0..<2 {
            let relaunched = WatchedFolderRegistry(
                savedBookmarks: registry.bookmarks, savedPaths: saved,
                resolve: { _ in .resolved(path: "/Volumes/D13/Photos", isStale: false) },
                lastKnownPath: { _ in recorded })
            XCTAssertEqual(relaunched.folders.map(\.formerPaths), [[recorded] + others])
            XCTAssertFalse(relaunched.pathsNeedSaving(comparedTo: saved))
            saved = relaunched.pathsToSave
        }
        let away = WatchedFolderRegistry(
            savedBookmarks: registry.bookmarks, savedPaths: saved, resolve: { _ in .unresolved },
            lastKnownPath: { _ in recorded })
        XCTAssertEqual(away.folders.map(\.formerPaths), [[recorded] + others + ["/Volumes/D13/Photos"]])
    }

    /// Two entries that become one keep the paths that both bookmarks recorded, also above the limit of the others.
    func testJoinedFoldersKeepBothRecordedPaths() throws {
        let shared = "/Volumes/Photos-1583/DCIM"
        let others = (1...8).map { "/Volumes/P\($0)/DCIM" }
        let recorded = [driveBookmark: "/Volumes/DriveRecorded/DCIM", diskBookmark: "/Volumes/DiskRecorded/DCIM"]
        let saved = [
            driveBookmark.base64EncodedString(): [recorded[driveBookmark]!] + others + [shared],
            diskBookmark.base64EncodedString(): [recorded[diskBookmark]!, shared],
        ]

        let registry = WatchedFolderRegistry(
            savedBookmarks: [driveBookmark, diskBookmark], savedPaths: saved,
            resolve: { _ in .resolved(path: shared, isStale: false) }, lastKnownPath: { recorded[$0] })

        XCTAssertEqual(registry.folders.count, 1)
        let kept = try XCTUnwrap(registry.folders.first?.formerPaths)
        XCTAssertEqual(Set(kept), Set(others + recorded.values))
    }

    /// A folder that the person adds again keeps the path that the replaced bookmark recorded, also above the limit of
    /// the others.
    func testAFolderAddedAgainKeepsTheRecordedPathOfTheOneItReplaces() throws {
        let path = "/Volumes/Photos-1583/DCIM"
        let recorded = "/Volumes/Recorded-1583/DCIM"
        let others = (1...8).map { "/Volumes/P\($0)/DCIM" }
        var registry = WatchedFolderRegistry(
            savedBookmarks: [driveBookmark],
            savedPaths: [driveBookmark.base64EncodedString(): [recorded] + others + [path]],
            resolve: { _ in .resolved(path: path, isStale: true) }, lastKnownPath: { _ in recorded })
        XCTAssertEqual(registry.folders.map(\.formerPaths), [[recorded] + others])
        let newBookmark = Data("drive again".utf8)

        registry.add(
            bookmark: newBookmark, path: path, lastKnownPath: { $0 == self.driveBookmark ? recorded : nil })

        XCTAssertEqual(registry.folders.map(\.bookmark), [newBookmark])
        XCTAssertEqual(registry.folders.map(\.formerPaths), [[recorded] + others])
    }

    /// Three folders rotate their paths in one refresh: each keeps its bookmark and its own earlier path.
    func testThreeFoldersThatRotateTheirPathsStayThree() throws {
        let thirdBookmark = Data("third".utf8)
        let bookmarks = [driveBookmark, diskBookmark, thirdBookmark]
        let paths = ["/Volumes/A-1583/DCIM", "/Volumes/B-1583/DCIM", "/Volumes/C-1583/DCIM"]
        func path(of bookmark: Data, shift: Int) -> String {
            paths[(bookmarks.firstIndex(of: bookmark)! + shift) % paths.count]
        }
        var registry = WatchedFolderRegistry(savedBookmarks: bookmarks) {
            .resolved(path: path(of: $0, shift: 0), isStale: false)
        }

        XCTAssertTrue(registry.refresh { .resolved(path: path(of: $0, shift: 1), isStale: false) })

        XCTAssertEqual(registry.folders.count, 3)
        for bookmark in bookmarks {
            let folder = try XCTUnwrap(registry.folders.first { $0.bookmark == bookmark })
            XCTAssertEqual(folder.path, path(of: bookmark, shift: 1))
            XCTAssertEqual(folder.formerPaths, [path(of: bookmark, shift: 0)])
        }
    }

    /// The access that the app holds follows the readable folders: a folder that a refresh gives another path, also one
    /// whose drive came back under another name before the next pass, gets a new access at that path, so its files at
    /// the new path are read and its rows at the old path wait. With a chain of renames (Old to New, Other to Old) the
    /// old path becomes readable for the folder that lies there now.
    func testTheHeldAccessFollowsTheCurrentPathOfEachFolder() throws {
        let otherBookmark = Data("other".utf8)
        let before = [driveBookmark: "/Users/Shared/Old-1583", otherBookmark: "/Users/Shared/Other-1583"]
        let after = [driveBookmark: "/Users/Shared/New-1583", otherBookmark: "/Users/Shared/Old-1583"]
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark, otherBookmark]) {
            .resolved(path: before[$0]!, isStale: false)
        }
        let drive = try XCTUnwrap(registry.folders.first { $0.bookmark == driveBookmark }?.id)
        let other = try XCTUnwrap(registry.folders.first { $0.bookmark == otherBookmark }?.id)
        // The app's access loop: stop, then start at the folder's path.
        var held: [WatchedFolder.ID: String] = [:]
        func hold() {
            let changes = registry.accessChanges(holding: held)
            for id in changes.stop { held[id] = nil }
            for folder in changes.start { held[folder.id] = folder.path }
        }
        hold()
        XCTAssertEqual(held, [drive: before[driveBookmark]!, other: before[otherBookmark]!])
        XCTAssertTrue(registry.accessChanges(holding: held).stop.isEmpty, "an unchanged folder keeps its access")
        XCTAssertTrue(registry.accessChanges(holding: held).start.isEmpty)

        XCTAssertTrue(registry.refresh { .resolved(path: after[$0]!, isStale: false) })
        XCTAssertEqual(registry.accessChanges(holding: held).stop, [drive, other])
        hold()

        XCTAssertEqual(held, [drive: after[driveBookmark]!, other: after[otherBookmark]!])
        let scope = registry.scope(readable: held.mapValues(URL.init(fileURLWithPath:)))
        let filter = scope.claimFilter(rootExists: { _ in true })
        XCTAssertTrue(filter.admits(path: file(in: after[driveBookmark]!)), "the files at the new path are read")
        XCTAssertTrue(filter.admits(path: file(in: after[otherBookmark]!)), "the old path is read for its new folder")
        XCTAssertFalse(filter.admits(path: file(in: before[otherBookmark]!)), "the rows of a path that was left wait")

        XCTAssertTrue(registry.apply(.unresolved, to: drive))
        XCTAssertEqual(registry.accessChanges(holding: held).stop, [drive], "a marked folder is not read")
        XCTAssertTrue(registry.accessChanges(holding: held).start.isEmpty)
    }

    /// The app saves the list after a change of its bookmarks or of the paths of a folder, and not after a change that
    /// alters neither.
    func testTheListNeedsSavingOnlyWhenItsSavedValuesChange() throws {
        let registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark]) { _ in
            .resolved(path: self.drive, isStale: false)
        }
        let id = try XCTUnwrap(registry.folders.first?.id)

        var marked = registry
        XCTAssertTrue(marked.apply(.unresolved, to: id))
        XCTAssertFalse(marked.needsSaving(since: registry), "a marked folder keeps its saved values")

        var renamed = registry
        XCTAssertTrue(renamed.apply(.resolved(path: "/Volumes/Drive-1583 1/Photos", isStale: false), to: id))
        XCTAssertEqual(renamed.bookmarks, registry.bookmarks)
        XCTAssertTrue(renamed.needsSaving(since: registry), "a new path is saved")

        var added = registry
        added.add(bookmark: diskBookmark, path: disk, lastKnownPath: { _ in nil })
        XCTAssertTrue(added.needsSaving(since: registry))
    }

    /// Saved paths that a launch found damaged keep the list unknown while the folders change, until
    /// `pathsWereSaved()`: before, no row counts as outside. The app saves the list, and so calls it, right after each
    /// change that it saves.
    func testDamagedSavedPathsKeepTheListUnknownUntilTheyAreSavedAgain() throws {
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark, diskBookmark], savedPaths: 7) {
            .resolved(path: $0 == self.driveBookmark ? self.drive : self.disk, isStale: false)
        }
        registry.remove(try XCTUnwrap(registry.folders.first { $0.bookmark == diskBookmark }?.id))
        XCTAssertFalse(registry.isKnown)
        XCTAssertEqual(scope(registry).location(ofPath: file(in: disk)), .unavailable)

        registry.pathsWereSaved()
        XCTAssertTrue(registry.isKnown)
        XCTAssertEqual(scope(registry).location(ofPath: file(in: disk)), .outside)
    }

    /// A folder whose bookmark does not resolve shows its last known path and "Drive not connected"; without any known
    /// path it shows "?". A folder whose bookmark resolves but must be renewed keeps asking to be added again, and a
    /// readable folder shows no line.
    func testTheFolderListShowsTheLastKnownPathAndWhyAFolderIsNotRead() throws {
        let renamed = "/Volumes/Drive-1583 1/Photos"
        let recordedOnly = WatchedFolderRegistry(
            savedBookmarks: [driveBookmark], resolve: { _ in .unresolved }, lastKnownPath: { _ in self.drive })
        XCTAssertEqual(recordedOnly.folders.map(\.shownPath), [drive])
        XCTAssertEqual(recordedOnly.folders.map(\.displayPath), ["?"], "the scope still treats its place as unknown")
        XCTAssertEqual(recordedOnly.folders.map(\.notice), [.driveNotConnected])

        let saved = WatchedFolderRegistry(
            savedBookmarks: [driveBookmark], savedPaths: [driveBookmark.base64EncodedString(): [drive, renamed]],
            resolve: { _ in .unresolved }, lastKnownPath: { _ in self.drive })
        XCTAssertEqual(saved.folders.map(\.shownPath), [renamed], "the newest saved path comes first")

        let unknown = WatchedFolderRegistry(savedBookmarks: [driveBookmark]) { _ in .unresolved }
        XCTAssertEqual(unknown.folders.map(\.shownPath), ["?"])
        XCTAssertEqual(unknown.folders.map(\.notice), [.driveNotConnected])

        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark]) { _ in
            .resolved(path: self.drive, isStale: false)
        }
        let id = try XCTUnwrap(registry.folders.first?.id)
        XCTAssertEqual(registry.folders.map(\.notice), [nil])
        XCTAssertEqual(registry.folders.map(\.shownPath), [drive])

        registry.apply(.unresolved, to: id)
        XCTAssertEqual(registry.folders.map(\.shownPath), [drive], "a drive that goes away keeps its path")
        XCTAssertEqual(registry.folders.map(\.notice), [.driveNotConnected])

        registry.apply(.resolved(path: drive, isStale: true), to: id)
        XCTAssertEqual(registry.folders.map(\.notice), [.mustBeAddedAgain])

        registry.apply(.resolved(path: drive, isStale: false), to: id)
        XCTAssertEqual(registry.folders.map(\.notice), [nil], "the line goes once the folder is read again")
    }

    /// The list sorts its folders by the path that it shows, also a folder whose drive was away at launch.
    func testTheListSortsByTheShownPath() throws {
        let readable = "/Volumes/M-1583/DCIM"
        for recorded in ["/Volumes/A-1583/DCIM", "/Volumes/Z-1583/DCIM"] {
            let registry = WatchedFolderRegistry(
                savedBookmarks: [driveBookmark, diskBookmark],
                resolve: { $0 == self.driveBookmark ? .unresolved : .resolved(path: readable, isStale: false) },
                lastKnownPath: { $0 == self.driveBookmark ? recorded : nil })
            XCTAssertEqual(registry.folders.map(\.shownPath), [recorded, readable].sorted(), recorded)
        }
    }

    /// A resolution without a recorded path keeps the one that the folder knows, so the list still shows it.
    func testAResolutionWithoutARecordedPathKeepsTheKnownOne() throws {
        var registry = WatchedFolderRegistry(
            savedBookmarks: [driveBookmark], resolve: { _ in .unresolved }, lastKnownPath: { _ in self.drive })
        let id = try XCTUnwrap(registry.folders.first?.id)

        registry.apply(.unresolved, to: id)

        XCTAssertEqual(registry.folders.map(\.path), [nil])
        XCTAssertEqual(registry.folders.map(\.shownPath), [drive])
    }

    /// The scan maps a failed use of a bookmark to a resolution: no resolution means the drive went away, a stale
    /// bookmark or a refused access needs a new one, and so does a folder that the app may not read; a missing folder
    /// is one whose drive went away.
    func testAFailedScanOfAFolderTellsADriveThatWentAwayFromAnAccessToRenew() {
        XCTAssertEqual(WatchedFolderBookmarkResolution.afterFailedAccess(resolvedPath: nil), .unresolved)
        XCTAssertEqual(
            WatchedFolderBookmarkResolution.afterFailedAccess(resolvedPath: drive),
            .resolved(path: drive, isStale: true))
        XCTAssertEqual(
            WatchedFolderBookmarkResolution.afterRootReadFailure(.missing, rootPath: drive), .unresolved)
        XCTAssertEqual(
            WatchedFolderBookmarkResolution.afterRootReadFailure(.permissionDenied, rootPath: drive),
            .resolved(path: drive, isStale: true))
    }

    /// A folder records the volume of its first access and is read only on it from then on: another drive at its path,
    /// and a volume that cannot be read, count as not connected. The recorded volume never changes; a folder that the
    /// person adds again records the volume of its new access (#1628).
    func testAFolderIsReadOnlyOnTheVolumeOfItsFirstAccess() throws {
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark]) { _ in
            .resolved(path: self.drive, isStale: false)
        }
        let id = try XCTUnwrap(registry.folders.first?.id)
        func admits(on volume: String?) -> Bool {
            scope(registry).claimFilter(rootExists: { _ in true }, volumeAt: { _ in volume })
                .admits(path: file(in: drive))
        }
        let before = registry

        XCTAssertTrue(registry.admit(volume: "VOLUME-A", of: id))

        XCTAssertEqual(registry.folders.first?.volume, "VOLUME-A")
        XCTAssertTrue(registry.onlyVolumesNeedSaving(since: before), "the volume is saved")
        XCTAssertFalse(registry.needsSaving(since: before), "alone, without the list")
        XCTAssertEqual(registry.volumesToSave, [driveBookmark.base64EncodedString(): "VOLUME-A"])
        XCTAssertTrue(admits(on: "VOLUME-A"))
        XCTAssertFalse(admits(on: "VOLUME-B"), "another drive at the path is not read")
        XCTAssertFalse(admits(on: nil), "a volume that cannot be read is not the folder's")
        XCTAssertFalse(
            scope(registry).claimFilter(rootExists: { _ in false }, volumeAt: { _ in "VOLUME-A" })
                .admits(path: file(in: drive)), "the folder must still be there")
        XCTAssertEqual(
            scope(registry).location(ofPath: file(in: drive), volumeAt: { _ in "VOLUME-A" }),
            .readable(URL(fileURLWithPath: file(in: drive))))
        XCTAssertEqual(scope(registry).location(ofPath: file(in: drive), volumeAt: { _ in "VOLUME-B" }), .unavailable)

        XCTAssertFalse(registry.admit(volume: "VOLUME-B", of: id), "the app does not read another drive at the path")
        XCTAssertFalse(registry.admit(volume: nil, of: id))
        XCTAssertEqual(registry.folders.first?.volume, "VOLUME-A", "the recorded volume never changes")
        XCTAssertTrue(registry.admit(volume: "VOLUME-A", of: id))
        XCTAssertFalse(registry.folders[0].admits(volume: "VOLUME-B"))
        XCTAssertFalse(registry.folders[0].admits(volume: nil))
        XCTAssertTrue(registry.folders[0].admits(volume: "VOLUME-A"))

        let newBookmark = Data("drive again".utf8)
        registry.add(bookmark: newBookmark, path: drive, lastKnownPath: { _ in nil })
        let added = try XCTUnwrap(registry.folders.first)
        XCTAssertNil(added.volume, "a folder that the person adds again records its volume anew")
        XCTAssertTrue(registry.admit(volume: "VOLUME-B", of: added.id))
        XCTAssertTrue(admits(on: "VOLUME-B"))
        XCTAssertFalse(admits(on: "VOLUME-A"))
    }

    /// Recording a volume saves only the volumes: saved paths that the launch found damaged keep the list unknown, so
    /// no row of a lost earlier path counts as outside. A change of the list itself still saves the list (#1628).
    func testRecordingAVolumeKeepsDamagedSavedPathsUnknown() throws {
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark, diskBookmark], savedPaths: 7) {
            .resolved(path: $0 == self.driveBookmark ? self.drive : self.disk, isStale: false)
        }
        XCTAssertFalse(registry.isKnown)
        let before = registry

        XCTAssertTrue(registry.admit(volume: "VOLUME-A", of: try XCTUnwrap(registry.folders.first?.id)))

        XCTAssertFalse(registry.needsSaving(since: before), "the list and its damaged paths are not saved again")
        XCTAssertTrue(registry.onlyVolumesNeedSaving(since: before))
        XCTAssertFalse(registry.isKnown)
        XCTAssertEqual(scope(registry).location(ofPath: "/elsewhere/IMG.jpg"), .unavailable)

        var removed = registry
        removed.remove(try XCTUnwrap(registry.folders.last?.id))
        XCTAssertTrue(removed.needsSaving(since: registry))
        XCTAssertFalse(removed.onlyVolumesNeedSaving(since: registry))
    }

    /// Two entries that become one keep a recorded volume: an entry without one takes the other's, and of two
    /// different volumes the kept entry keeps its own, the same on every run (#1628).
    func testJoinedFoldersKeepARecordedVolume() throws {
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark, diskBookmark]) {
            .resolved(path: $0 == self.driveBookmark ? self.drive : self.disk, isStale: false)
        }
        let driveID = try XCTUnwrap(registry.folders.first { $0.bookmark == driveBookmark }?.id)
        let diskID = try XCTUnwrap(registry.folders.first { $0.bookmark == diskBookmark }?.id)
        XCTAssertEqual(registry.folders.first?.id, diskID, "the list sorts the disk first")
        XCTAssertTrue(registry.admit(volume: "VOLUME-A", of: driveID))

        var joined = registry
        XCTAssertTrue(joined.refresh { _ in .resolved(path: self.drive, isStale: false) })
        XCTAssertEqual(joined.folders.map(\.id), [diskID], "the first entry is kept")
        XCTAssertEqual(joined.folders.first?.volume, "VOLUME-A", "the other entry's volume is not dropped")

        XCTAssertTrue(registry.admit(volume: "VOLUME-B", of: diskID))
        for _ in 0..<3 {
            var both = registry
            XCTAssertTrue(both.refresh { _ in .resolved(path: self.drive, isStale: false) })
            XCTAssertEqual(both.folders.map(\.id), [diskID])
            XCTAssertEqual(both.folders.first?.volume, "VOLUME-B", "the kept entry keeps its own volume")
        }
    }

    /// Two watched cards with the same name (#1641). Card A's folder was added at the drive path and card B's folder
    /// at "Drive-1583 1". Both mounted: each folder is read on its own card. Card B alone mounts at the drive path, and
    /// its folder moves there: the path still holds card A's folder, whose card is not there, so no entry point reads
    /// a file there: the claim filter, `readableURL`, `location` and the scan. Card A alone then waits for card B's
    /// folder in turn. Without card B's folder, card A is read again. A folder without a recorded volume blocks nothing.
    func testAnotherRegisteredFolderAtThePathKeepsItsFilesOffTheWrongCard() throws {
        let renamed = "/Volumes/Drive-1583 1/Photos"
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark, diskBookmark]) {
            .resolved(path: $0 == self.driveBookmark ? self.drive : renamed, isStale: false)
        }
        let cardA = try XCTUnwrap(registry.folders.first { $0.bookmark == driveBookmark }?.id)
        let cardB = try XCTUnwrap(registry.folders.first { $0.bookmark == diskBookmark }?.id)
        XCTAssertTrue(registry.admit(volume: "CARD-A", of: cardA))
        XCTAssertTrue(registry.admit(volume: "CARD-B", of: cardB))
        var mounted: [String: String] = [drive: "CARD-A", renamed: "CARD-B"]
        let volumeAt: (String) -> String? = { root in mounted.first { root.hasPrefix($0.key + "/") }?.value }
        let exists: (String) -> Bool = { root in mounted.keys.contains { root.hasPrefix($0 + "/") } }
        func reads(_ path: String) -> [Bool] {
            let current = scope(registry)
            let file = file(in: path)
            return [
                current.claimFilter(rootExists: exists, volumeAt: volumeAt).admits(path: file),
                current.readableURL(forPath: file, rootExists: exists, volumeAt: volumeAt) != nil,
                current.location(ofPath: file, rootExists: exists, volumeAt: volumeAt) != .unavailable,
                current.admitsScan(ofFolderAt: path, rootExists: exists, volumeAt: volumeAt),
            ]
        }

        XCTAssertEqual(reads(drive), [true, true, true, true], "both cards mounted: card A")
        XCTAssertEqual(reads(renamed), [true, true, true, true], "both cards mounted: card B")

        mounted = [drive: "CARD-B"]
        XCTAssertTrue(registry.apply(.unresolved, to: cardA))
        XCTAssertTrue(registry.apply(.resolved(path: drive, isStale: false), to: cardB))
        XCTAssertEqual(registry.readableFolders.map(\.id), [cardB])
        XCTAssertEqual(reads(drive), [false, false, false, false], "card B alone at card A's path")

        mounted = [drive: "CARD-A"]
        XCTAssertTrue(registry.apply(.resolved(path: drive, isStale: false), to: cardA))
        XCTAssertTrue(registry.apply(.unresolved, to: cardB))
        XCTAssertEqual(reads(drive), [false, false, false, false], "card A alone waits for card B's folder")

        registry.remove(cardB)
        XCTAssertEqual(reads(drive), [true, true, true, true], "without card B's folder, card A is read")

        var older = WatchedFolderRegistry(savedBookmarks: [driveBookmark, diskBookmark]) {
            .resolved(path: $0 == self.driveBookmark ? self.drive : renamed, isStale: false)
        }
        XCTAssertTrue(older.admit(volume: "CARD-B", of: cardOf(diskBookmark, in: older)))
        XCTAssertTrue(older.apply(.unresolved, to: cardOf(driveBookmark, in: older)))
        XCTAssertTrue(older.apply(.resolved(path: drive, isStale: false), to: cardOf(diskBookmark, in: older)))
        mounted = [drive: "CARD-B"]
        registry = older
        XCTAssertEqual(reads(drive), [true, true, true, true], "a folder without a recorded volume blocks nothing")
    }

    /// Another drive than the folder's own one is at the folder's path (#1643), for example after a move to a new Mac,
    /// a restore or a format. The folder says so and offers that drive. Using it records the drive as the folder's
    /// volume, saves only the volumes, and the folder's files are read there from then on. An offer goes when the
    /// folder's own drive is back, when no drive is there, and when the volume cannot be read.
    func testAFolderOnAnotherDriveOffersToUseThatDrive() throws {
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark]) { _ in
            .resolved(path: self.drive, isStale: false)
        }
        let id = try XCTUnwrap(registry.folders.first?.id)
        func folder() -> WatchedFolder? { registry.folders.first { $0.id == id } }
        func reads(on volume: String) -> Bool {
            scope(registry).claimFilter(rootExists: { _ in true }, volumeAt: { _ in volume }).admits(
                path: file(in: drive))
        }
        XCTAssertFalse(
            registry.useConnectedDrive(for: id, expected: "NEW-DRIVE", current: "NEW-DRIVE"), "nothing to use")
        XCTAssertTrue(registry.admit(volume: "OLD-DRIVE", of: id))
        XCTAssertNil(folder()?.notice)

        XCTAssertFalse(registry.admit(volume: "NEW-DRIVE", of: id))
        XCTAssertEqual(folder()?.connectedVolume, "NEW-DRIVE")
        XCTAssertEqual(folder()?.notice, .otherDriveConnected)
        XCTAssertFalse(reads(on: "NEW-DRIVE"))

        XCTAssertTrue(registry.admit(volume: "OLD-DRIVE", of: id), "the folder's own drive is back")
        XCTAssertNil(folder()?.connectedVolume)
        XCTAssertNil(folder()?.notice)
        XCTAssertFalse(registry.admit(volume: nil, of: id))
        XCTAssertNil(folder()?.connectedVolume, "a volume that cannot be read is no drive to use")
        XCTAssertFalse(registry.admit(volume: "NEW-DRIVE", of: id))
        XCTAssertTrue(registry.apply(.unresolved, to: id))
        XCTAssertEqual(folder()?.notice, .driveNotConnected, "no drive is there any more")
        XCTAssertNil(folder()?.connectedVolume)

        XCTAssertTrue(registry.apply(.resolved(path: drive, isStale: false), to: id))
        XCTAssertFalse(registry.admit(volume: "NEW-DRIVE", of: id))
        let before = registry
        XCTAssertTrue(registry.useConnectedDrive(for: id, expected: "NEW-DRIVE", current: "NEW-DRIVE"))

        XCTAssertEqual(folder()?.volume, "NEW-DRIVE")
        XCTAssertNil(folder()?.connectedVolume)
        XCTAssertNil(folder()?.notice)
        XCTAssertTrue(registry.onlyVolumesNeedSaving(since: before), "only the volumes are saved")
        XCTAssertTrue(reads(on: "NEW-DRIVE"), "the folder's files are read on the drive in use")
        XCTAssertFalse(reads(on: "OLD-DRIVE"))
        XCTAssertTrue(registry.admit(volume: "NEW-DRIVE", of: id))
        XCTAssertFalse(
            registry.useConnectedDrive(for: id, expected: "NEW-DRIVE", current: "NEW-DRIVE"), "nothing left to use")
    }

    /// The person confirms a drive (#1643), and the app reads the drive at the folder's path again. Only the drive that
    /// the person was asked about, still connected, is used. The folder's own drive back ends the offer; another
    /// drive becomes the new offer; a volume that cannot be read ends it. Nothing is used in these cases.
    func testUsingTheConnectedDriveReadsTheDriveAgain() throws {
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark]) { _ in
            .resolved(path: self.drive, isStale: false)
        }
        let id = try XCTUnwrap(registry.folders.first?.id)
        func folder() -> WatchedFolder? { registry.folders.first { $0.id == id } }
        XCTAssertTrue(registry.admit(volume: "CARD-A", of: id))
        XCTAssertFalse(registry.admit(volume: "CARD-B", of: id))

        XCTAssertFalse(registry.useConnectedDrive(for: id, expected: "CARD-B", current: "CARD-A"))
        XCTAssertEqual(folder()?.volume, "CARD-A", "the folder's own drive is back")
        XCTAssertNil(folder()?.notice)

        XCTAssertFalse(registry.admit(volume: "CARD-B", of: id))
        XCTAssertFalse(registry.useConnectedDrive(for: id, expected: "CARD-B", current: "CARD-C"))
        XCTAssertEqual(folder()?.volume, "CARD-A")
        XCTAssertEqual(folder()?.connectedVolume, "CARD-C", "the drive that is there now is offered")

        XCTAssertFalse(registry.useConnectedDrive(for: id, expected: "CARD-C", current: nil))
        XCTAssertEqual(folder()?.volume, "CARD-A")
        XCTAssertNil(folder()?.connectedVolume)
        XCTAssertEqual(folder()?.notice, .driveNotConnected, "no readable drive is there")
        XCTAssertTrue(registry.apply(.resolved(path: drive, isStale: false), to: id))

        XCTAssertFalse(registry.admit(volume: "CARD-C", of: id))
        XCTAssertTrue(registry.useConnectedDrive(for: id, expected: "CARD-C", current: "CARD-C"))
        XCTAssertEqual(folder()?.volume, "CARD-C")
    }

    /// The scan of a pass decides the offer (#1643): another drive is offered and not scanned; the folder's own drive
    /// is scanned and ends an earlier offer; a volume that cannot be read means that the drive is not connected. A
    /// bookmark that resolves to another path ends an offer too.
    func testTheScanOfAPassDecidesTheOffer() throws {
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark]) { _ in
            .resolved(path: self.drive, isStale: false)
        }
        let id = try XCTUnwrap(registry.folders.first?.id)
        func folder() -> WatchedFolder? { registry.folders.first { $0.id == id } }
        XCTAssertTrue(registry.noteVolumeForScan("CARD-A", of: id), "the first scan records the drive")

        XCTAssertFalse(registry.noteVolumeForScan("CARD-B", of: id))
        XCTAssertEqual(folder()?.notice, .otherDriveConnected)
        XCTAssertTrue(registry.needsAttention)

        XCTAssertTrue(registry.noteVolumeForScan("CARD-A", of: id), "the folder's own drive is scanned")
        XCTAssertNil(folder()?.connectedVolume)
        XCTAssertNil(folder()?.notice)
        XCTAssertFalse(registry.needsAttention)

        XCTAssertFalse(registry.noteVolumeForScan(nil, of: id))
        XCTAssertEqual(folder()?.notice, .driveNotConnected)
        XCTAssertNil(folder()?.connectedVolume)

        XCTAssertTrue(registry.apply(.resolved(path: drive, isStale: false), to: id))
        XCTAssertFalse(registry.noteVolumeForScan("CARD-B", of: id))
        XCTAssertTrue(registry.apply(.resolved(path: "/Volumes/Drive-1583 1/Photos", isStale: false), to: id))
        XCTAssertNil(folder()?.connectedVolume, "a drive found at another path is no offer")
    }

    /// A drive that another registered folder recorded at the same location is that folder's own drive (#1643): it is
    /// never offered, a scan finds this folder's drive not connected, and it cannot be used for this folder, also when
    /// the offer came before the other folder recorded the drive.
    func testAnotherFoldersDriveAtTheSameLocationIsNeverOffered() throws {
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark, diskBookmark]) {
            .resolved(path: $0 == self.driveBookmark ? self.drive : self.disk, isStale: false)
        }
        let cardA = cardOf(driveBookmark, in: registry)
        let cardB = cardOf(diskBookmark, in: registry)
        XCTAssertTrue(registry.admit(volume: "CARD-A", of: cardA))
        XCTAssertTrue(registry.apply(.resolved(path: drive, isStale: false), to: cardB))
        func folder() -> WatchedFolder? { registry.folders.first { $0.id == cardA } }

        XCTAssertFalse(registry.admit(volume: "CARD-B", of: cardA), "card B's folder has no volume yet")
        XCTAssertEqual(folder()?.connectedVolume, "CARD-B")
        XCTAssertTrue(registry.admit(volume: "CARD-B", of: cardB), "card B's folder records card B at the same path")
        XCTAssertFalse(registry.useConnectedDrive(for: cardA, expected: "CARD-B", current: "CARD-B"))
        XCTAssertEqual(folder()?.volume, "CARD-A")
        XCTAssertNil(folder()?.connectedVolume)

        XCTAssertFalse(registry.admit(volume: "CARD-B", of: cardA))
        XCTAssertNil(folder()?.connectedVolume)
        XCTAssertFalse(registry.noteVolumeForScan("CARD-B", of: cardA))
        XCTAssertEqual(folder()?.notice, .driveNotConnected)
    }

    /// Two folders at two paths of one drive get a new UUID together, for example after a move to a new Mac (#1643).
    /// Each folder offers the new drive, and the person can use it for one folder and then for the other: another
    /// folder at another path does not own the drive.
    func testTwoFoldersOfOneDriveCanBothUseItsNewIdentity() throws {
        let scans = "/Volumes/Drive-1583/Scans"
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark, diskBookmark]) {
            .resolved(path: $0 == self.driveBookmark ? self.drive : scans, isStale: false)
        }
        let camera = cardOf(driveBookmark, in: registry)
        let scanned = cardOf(diskBookmark, in: registry)
        XCTAssertTrue(registry.admit(volume: "OLD-DISK", of: camera))
        XCTAssertTrue(registry.admit(volume: "OLD-DISK", of: scanned))

        XCTAssertFalse(registry.admit(volume: "NEW-DISK", of: camera))
        XCTAssertFalse(registry.admit(volume: "NEW-DISK", of: scanned))
        XCTAssertTrue(registry.useConnectedDrive(for: camera, expected: "NEW-DISK", current: "NEW-DISK"))

        XCTAssertFalse(registry.admit(volume: "NEW-DISK", of: scanned), "an access start after the first use")
        XCTAssertEqual(registry.folders.first { $0.id == scanned }?.notice, .otherDriveConnected)
        XCTAssertTrue(registry.useConnectedDrive(for: scanned, expected: "NEW-DISK", current: "NEW-DISK"))
        XCTAssertEqual(registry.folders.map(\.volume), ["NEW-DISK", "NEW-DISK"])
    }

    /// A held folder whose own drive was swapped for another one before a pass never waits for another folder (#1643),
    /// also while another folder holds its location: its own drive is not there, so removing the other folder would
    /// not let it back up. The pass decides what its row says (the offer, or "Drive not connected").
    func testAFolderOnAnotherDriveNeverWaitsForItself() throws {
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark]) { _ in
            .resolved(path: self.drive, isStale: false)
        }
        let id = try XCTUnwrap(registry.folders.first?.id)
        XCTAssertTrue(registry.admit(volume: "CARD-A", of: id))
        let held = [id: URL(fileURLWithPath: drive)]
        let exists: (String) -> Bool = { $0.hasPrefix(self.drive) }

        registry.noteWaitingFolders(held: held, rootExists: exists, volumeAt: { _ in "CARD-B" })

        XCTAssertFalse(registry.folders[0].waitsForOtherFolder)
        XCTAssertNil(registry.folders[0].notice)

        let cardA = Data("card A".utf8)
        let cardB = Data("card B".utf8)
        var shared = WatchedFolderRegistry(
            savedBookmarks: [cardA, cardB],
            savedPaths: [cardA.base64EncodedString(): [drive], cardB.base64EncodedString(): [drive]],
            savedVolumes: [cardA.base64EncodedString(): "CARD-A", cardB.base64EncodedString(): "CARD-B"]
        ) { $0 == cardA ? .unresolved : .resolved(path: self.drive, isStale: false) }
        let b = cardOf(cardB, in: shared)
        let heldB = [b: URL(fileURLWithPath: drive)]

        shared.noteWaitingFolders(held: heldB, rootExists: { _ in true }, volumeAt: { _ in "CARD-C" })

        let folderB = try XCTUnwrap(shared.folders.first { $0.id == b })
        XCTAssertFalse(folderB.waitsForOtherFolder, "card A's folder holds the path, but card B's drive is not there")
        XCTAssertNil(folderB.notice)
        shared.noteWaitingFolders(held: heldB, rootExists: { _ in true }, volumeAt: { _ in "CARD-B" })
        XCTAssertEqual(shared.folders.first { $0.id == b }?.notice, .waitsForOtherFolder, "card B's own drive is back")
    }

    /// Using a new drive never releases a location that another registered folder holds (#1641, #1643): the folder
    /// then waits. While a folder offers a drive, the offer wins over a wait; a bookmark that needs renewal wins over
    /// both.
    func testUsingANewDriveKeepsABlockedLocationBlocked() throws {
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark, diskBookmark]) {
            .resolved(path: $0 == self.driveBookmark ? self.drive : self.disk, isStale: false)
        }
        let cardA = cardOf(driveBookmark, in: registry)
        let cardB = cardOf(diskBookmark, in: registry)
        XCTAssertTrue(registry.admit(volume: "CARD-A", of: cardA))
        XCTAssertTrue(registry.admit(volume: "CARD-B", of: cardB))
        XCTAssertTrue(registry.apply(.resolved(path: drive, isStale: false), to: cardB))
        XCTAssertTrue(registry.apply(.unresolved, to: cardB))
        XCTAssertFalse(registry.admit(volume: "CARD-C", of: cardA))
        XCTAssertTrue(registry.useConnectedDrive(for: cardA, expected: "CARD-C", current: "CARD-C"))

        let held = [cardA: URL(fileURLWithPath: drive)]
        let exists: (String) -> Bool = { $0.hasPrefix(self.drive + "/") }
        XCTAssertFalse(
            scope(registry).claimFilter(rootExists: exists, volumeAt: { _ in "CARD-C" }).admits(path: file(in: drive)),
            "card B's folder still holds the location")
        XCTAssertTrue(registry.noteWaitingFolders(held: held, rootExists: exists, volumeAt: { _ in "CARD-C" }))
        XCTAssertEqual(registry.folders.first { $0.id == cardA }?.notice, .waitsForOtherFolder)

        let both = WatchedFolder(
            bookmark: driveBookmark, path: drive, needsRenewal: false, connectedVolume: "CARD-D",
            waitsForOtherFolder: true)
        XCTAssertEqual(both.notice, .otherDriveConnected)
        var stale = both
        stale.needsRenewal = true
        XCTAssertEqual(stale.notice, .mustBeAddedAgain)
    }

    /// Card A's folder moved to "Drive-1583 1" and keeps the drive path as an earlier path; card B's folder is healthy
    /// at the drive path (#1641, #1643). Card B's folder waits, and its line says that another folder used the location
    /// before: connecting a drive does not free it. The same holds while card A's drive is away but the location is
    /// only its earlier path.
    func testAFolderThatWaitsForAFolderThatUsedItsLocationBeforeSaysSo() throws {
        let renamed = "/Volumes/Drive-1583 1/Photos"
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark, diskBookmark]) {
            $0 == self.driveBookmark ? .resolved(path: self.drive, isStale: false) : .unresolved
        }
        let cardA = cardOf(driveBookmark, in: registry)
        let cardB = cardOf(diskBookmark, in: registry)
        XCTAssertTrue(registry.admit(volume: "CARD-A", of: cardA))
        XCTAssertTrue(registry.apply(.resolved(path: renamed, isStale: false), to: cardA))
        XCTAssertTrue(registry.apply(.resolved(path: drive, isStale: false), to: cardB))
        XCTAssertTrue(registry.admit(volume: "CARD-B", of: cardB))
        let held = [cardB: URL(fileURLWithPath: drive)]
        let volumeAt: (String) -> String? = { $0.hasPrefix(self.drive) ? "CARD-B" : "CARD-A" }
        func notice(_ id: WatchedFolder.ID) -> WatchedFolderNotice? { registry.folders.first { $0.id == id }?.notice }

        registry.noteWaitingFolders(held: held, rootExists: { _ in true }, volumeAt: volumeAt)
        XCTAssertNil(notice(cardA), "card A's folder is healthy at its new path")
        XCTAssertEqual(notice(cardB), .waitsForOtherFolderHoldingLocation)
        XCTAssertTrue(registry.needsAttention)

        XCTAssertTrue(registry.apply(.unresolved, to: cardA))
        registry.noteWaitingFolders(held: held, rootExists: { _ in true }, volumeAt: volumeAt)
        XCTAssertEqual(notice(cardA), .driveNotConnected)
        XCTAssertEqual(
            notice(cardB), .waitsForOtherFolderHoldingLocation,
            "its drive would come back at its new path, which does not free this location")
    }

    /// The offer line (line 2) only when the other folder's "Use This Drive…" is on screen and would end the wait
    /// (#1643): its row shows the offer, the location is its current path, and the drive there is the offered one.
    /// (a) An offer at its new path while the location is only its earlier path, and (b) an offer kept after its
    /// bookmark needs renewal ("must be added again", no button) give the neutral line 3.
    func testTheOfferLineOnlyWhenTheOtherFoldersButtonEndsTheWait() throws {
        let renamed = "/Volumes/Drive-1583 1/Photos"
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark, diskBookmark]) {
            $0 == self.driveBookmark ? .resolved(path: self.drive, isStale: false) : .unresolved
        }
        let cardA = cardOf(driveBookmark, in: registry)
        let cardB = cardOf(diskBookmark, in: registry)
        XCTAssertTrue(registry.admit(volume: "CARD-A", of: cardA))
        XCTAssertTrue(registry.apply(.resolved(path: renamed, isStale: false), to: cardA))
        XCTAssertFalse(registry.admit(volume: "CARD-C", of: cardA), "card A's folder offers card C at its new path")
        XCTAssertTrue(registry.apply(.resolved(path: drive, isStale: false), to: cardB))
        XCTAssertTrue(registry.admit(volume: "CARD-B", of: cardB))
        let held = [cardB: URL(fileURLWithPath: drive)]
        let volumeAt: (String) -> String? = { $0.hasPrefix(self.drive) ? "CARD-B" : "CARD-C" }
        func notice(_ id: WatchedFolder.ID) -> WatchedFolderNotice? { registry.folders.first { $0.id == id }?.notice }

        registry.noteWaitingFolders(held: held, rootExists: { _ in true }, volumeAt: volumeAt)
        XCTAssertEqual(notice(cardA), .otherDriveConnected)
        XCTAssertEqual(notice(cardB), .waitsForOtherFolderHoldingLocation, "(a) the offer is at another path")
    }

    /// (b), (c) and (d) of the offer line (#1643), with a watched folder inside another one on a disk with a new UUID.
    /// Line 2 while the inner folder offers, at its path, the drive that is there. Line 3 while (b) its bookmark needs
    /// renewal ("must be added again", no button) or (c) the drive at its path is not the offered one. (d) An offer of
    /// a drive that another folder at the same path owns gives line 3 too: the confirmation refuses it.
    func testTheOfferLineNeedsTheButtonTheOfferedDriveAndNoOwner() throws {
        let inner = disk + "/Scans"
        var registry = WatchedFolderRegistry(savedBookmarks: [diskBookmark, driveBookmark]) {
            .resolved(path: $0 == self.diskBookmark ? self.disk : inner, isStale: false)
        }
        let outerID = cardOf(diskBookmark, in: registry)
        let innerID = cardOf(driveBookmark, in: registry)
        XCTAssertTrue(registry.admit(volume: "OLD-DISK", of: outerID))
        XCTAssertTrue(registry.admit(volume: "OLD-DISK", of: innerID))
        XCTAssertFalse(registry.admit(volume: "NEW-DISK", of: outerID))
        XCTAssertTrue(registry.useConnectedDrive(for: outerID, expected: "NEW-DISK", current: "NEW-DISK"))
        let held = [outerID: URL(fileURLWithPath: disk)]
        func notice(_ id: WatchedFolder.ID) -> WatchedFolderNotice? { registry.folders.first { $0.id == id }?.notice }
        func note() {
            registry.noteWaitingFolders(held: held, rootExists: { _ in true }, volumeAt: { _ in "NEW-DISK" })
        }

        XCTAssertFalse(registry.admit(volume: "NEW-DISK", of: innerID))
        note()
        XCTAssertEqual(notice(outerID), .waitsForOtherFolderToUseDrive)

        XCTAssertFalse(registry.admit(volume: "OTHER-DISK", of: innerID))
        note()
        XCTAssertEqual(notice(outerID), .waitsForOtherFolderHoldingLocation, "(c) another drive is offered")

        XCTAssertFalse(registry.admit(volume: "NEW-DISK", of: innerID))
        XCTAssertTrue(registry.apply(.resolved(path: inner, isStale: true), to: innerID))
        note()
        XCTAssertEqual(notice(innerID), .mustBeAddedAgain)
        XCTAssertEqual(notice(outerID), .waitsForOtherFolderHoldingLocation, "(b) no button on the other row")
    }

    /// (d): card A's folder offered card B before card B's folder recorded card B at the same path. The confirmation
    /// refuses that offer, so card B's folder, waiting there, gets line 3, not the offer line (#1643).
    func testTheOfferLineNeverPointsAtARefusedOffer() throws {
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark, diskBookmark]) {
            $0 == self.driveBookmark ? .resolved(path: self.drive, isStale: false) : .unresolved
        }
        let cardA = cardOf(driveBookmark, in: registry)
        let cardB = cardOf(diskBookmark, in: registry)
        XCTAssertTrue(registry.admit(volume: "CARD-A", of: cardA))
        XCTAssertFalse(registry.admit(volume: "CARD-B", of: cardA))
        XCTAssertTrue(registry.apply(.resolved(path: drive, isStale: false), to: cardB))
        XCTAssertTrue(registry.admit(volume: "CARD-B", of: cardB))
        XCTAssertEqual(registry.folders.first { $0.id == cardA }?.notice, .otherDriveConnected)

        registry.noteWaitingFolders(
            held: [cardB: URL(fileURLWithPath: drive)], rootExists: { _ in true }, volumeAt: { _ in "CARD-B" })

        XCTAssertEqual(registry.folders.first { $0.id == cardB }?.notice, .waitsForOtherFolderHoldingLocation)
    }

    /// After a relaunch with card A's drive away, card A's folder has no current path, and its row shows its last
    /// known path (#1643). Card B's folder, waiting at that path, shows line 1, as before the relaunch.
    func testTheAwayLineUsesThePathThatTheOtherRowShows() throws {
        let cardA = Data("card A".utf8)
        let cardB = Data("card B".utf8)
        var registry = WatchedFolderRegistry(
            savedBookmarks: [cardA, cardB],
            savedPaths: [cardA.base64EncodedString(): [drive], cardB.base64EncodedString(): [drive]],
            savedVolumes: [cardA.base64EncodedString(): "CARD-A", cardB.base64EncodedString(): "CARD-B"]
        ) { $0 == cardA ? .unresolved : .resolved(path: self.drive, isStale: false) }
        let a = cardOf(cardA, in: registry)
        let b = cardOf(cardB, in: registry)
        XCTAssertNil(registry.folders.first { $0.id == a }?.path)
        XCTAssertEqual(registry.folders.first { $0.id == a }?.shownPath, drive)

        registry.noteWaitingFolders(
            held: [b: URL(fileURLWithPath: drive)], rootExists: { _ in true }, volumeAt: { _ in "CARD-B" })

        XCTAssertEqual(registry.folders.first { $0.id == a }?.notice, .driveNotConnected)
        XCTAssertEqual(registry.folders.first { $0.id == b }?.notice, .waitsForOtherFolder)
    }

    /// A location that no other folder holds gives no waiting line (#1643): no line could name the other folder. Here
    /// the folder's own earlier path inside its current one is on another volume. The scan still skips the folder.
    func testNoWaitingLineWithoutAnotherFolder() throws {
        let inner = disk + "/Sub"
        var registry = WatchedFolderRegistry(savedBookmarks: [diskBookmark]) { _ in
            .resolved(path: inner, isStale: false)
        }
        let id = cardOf(diskBookmark, in: registry)
        XCTAssertTrue(registry.admit(volume: "DISK", of: id))
        XCTAssertTrue(registry.apply(.resolved(path: disk, isStale: false), to: id))
        let held = [id: URL(fileURLWithPath: disk)]
        let volumeAt: (String) -> String? = { $0.hasPrefix(inner) ? "CARD" : "DISK" }

        registry.noteWaitingFolders(held: held, rootExists: { _ in true }, volumeAt: volumeAt)

        XCTAssertFalse(registry.folders[0].waitsForOtherFolder)
        XCTAssertFalse(
            registry.scope(readable: held).admitsScan(ofFolderAt: disk, rootExists: { _ in true }, volumeAt: volumeAt),
            "the scan still skips the folder")
    }

    /// A watched folder inside another one on the same disk, and the disk gets a new UUID (#1643). Both folders offer
    /// the new drive. After the outer folder uses it, the outer folder waits for the inner one, and its line points at
    /// the inner folder's "Use This Drive…", because the inner folder offers the drive that is there. After the inner
    /// folder uses it too, neither waits.
    func testAFolderThatWaitsForAnotherFolderOfferingTheDriveSaysSo() throws {
        let inner = disk + "/Scans"
        var registry = WatchedFolderRegistry(savedBookmarks: [diskBookmark, driveBookmark]) {
            .resolved(path: $0 == self.diskBookmark ? self.disk : inner, isStale: false)
        }
        let outerID = cardOf(diskBookmark, in: registry)
        let innerID = cardOf(driveBookmark, in: registry)
        XCTAssertTrue(registry.admit(volume: "OLD-DISK", of: outerID))
        XCTAssertTrue(registry.admit(volume: "OLD-DISK", of: innerID))
        XCTAssertFalse(registry.admit(volume: "NEW-DISK", of: outerID))
        XCTAssertFalse(registry.admit(volume: "NEW-DISK", of: innerID))
        XCTAssertTrue(registry.useConnectedDrive(for: outerID, expected: "NEW-DISK", current: "NEW-DISK"))
        func notice(_ id: WatchedFolder.ID) -> WatchedFolderNotice? { registry.folders.first { $0.id == id }?.notice }

        registry.noteWaitingFolders(
            held: [outerID: URL(fileURLWithPath: disk)], rootExists: { _ in true }, volumeAt: { _ in "NEW-DISK" })

        XCTAssertEqual(notice(outerID), .waitsForOtherFolderToUseDrive)
        XCTAssertEqual(notice(innerID), .otherDriveConnected)
        XCTAssertTrue(registry.needsAttention)

        XCTAssertTrue(registry.useConnectedDrive(for: innerID, expected: "NEW-DISK", current: "NEW-DISK"))
        registry.noteWaitingFolders(
            held: [outerID: URL(fileURLWithPath: disk), innerID: URL(fileURLWithPath: inner)],
            rootExists: { _ in true }, volumeAt: { _ in "NEW-DISK" })
        XCTAssertNil(notice(outerID))
        XCTAssertNil(notice(innerID))
        XCTAssertFalse(registry.needsAttention)
    }

    /// The folder of card B waits while card A's folder holds the shared path (#1641), and says so (#1643). Card A's
    /// folder says that its drive is not connected. Without card A's folder, card B's folder no longer waits.
    func testAFolderThatWaitsForAnotherFolderSaysSo() throws {
        let renamed = "/Volumes/Drive-1583 1/Photos"
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark, diskBookmark]) {
            .resolved(path: $0 == self.driveBookmark ? self.drive : renamed, isStale: false)
        }
        let cardA = cardOf(driveBookmark, in: registry)
        let cardB = cardOf(diskBookmark, in: registry)
        XCTAssertTrue(registry.admit(volume: "CARD-A", of: cardA))
        XCTAssertTrue(registry.admit(volume: "CARD-B", of: cardB))
        XCTAssertTrue(registry.apply(.unresolved, to: cardA))
        XCTAssertTrue(registry.apply(.resolved(path: drive, isStale: false), to: cardB))
        let held = [cardB: URL(fileURLWithPath: drive)]
        let exists: (String) -> Bool = { $0.hasPrefix(self.drive + "/") }

        XCTAssertTrue(registry.noteWaitingFolders(held: held, rootExists: exists, volumeAt: { _ in "CARD-B" }))

        XCTAssertEqual(registry.folders.first { $0.id == cardB }?.notice, .waitsForOtherFolder)
        XCTAssertEqual(registry.folders.first { $0.id == cardA }?.notice, .driveNotConnected)
        XCTAssertFalse(registry.noteWaitingFolders(held: held, rootExists: exists, volumeAt: { _ in "CARD-B" }))

        registry.remove(cardA)
        XCTAssertTrue(registry.noteWaitingFolders(held: held, rootExists: exists, volumeAt: { _ in "CARD-B" }))
        XCTAssertNil(registry.folders.first { $0.id == cardB }?.notice)
    }

    /// An earlier path counts too (#1641). Card A's folder was read at the drive path, then card A was mounted as
    /// "Drive-1583 1", so its rows at the drive path wait under its earlier path. Card B's folder holds the drive path
    /// now: the rows at the earlier path are not read on card B. Card A's files at its current path are read.
    func testAnEarlierPathOfAFolderIsNotReadOnAnotherCard() throws {
        let renamed = "/Volumes/Drive-1583 1/Photos"
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark, diskBookmark]) {
            $0 == self.driveBookmark ? .resolved(path: self.drive, isStale: false) : .unresolved
        }
        let cardA = cardOf(driveBookmark, in: registry)
        let cardB = cardOf(diskBookmark, in: registry)
        XCTAssertTrue(registry.admit(volume: "CARD-A", of: cardA))
        XCTAssertTrue(registry.apply(.resolved(path: renamed, isStale: false), to: cardA))
        XCTAssertTrue(registry.apply(.resolved(path: drive, isStale: false), to: cardB))
        XCTAssertTrue(registry.admit(volume: "CARD-B", of: cardB))
        XCTAssertEqual(registry.folders.first { $0.id == cardA }?.formerPaths, [drive])
        let mounted = [drive: "CARD-B", renamed: "CARD-A"]
        let volumeAt: (String) -> String? = { root in mounted.first { root.hasPrefix($0.key + "/") }?.value }
        let filter = scope(registry).claimFilter(rootExists: { _ in true }, volumeAt: volumeAt)

        XCTAssertFalse(filter.admits(path: file(in: drive)), "card A's rows at its earlier path are not read on card B")
        XCTAssertTrue(filter.admits(path: file(in: renamed)))
    }

    /// A watched folder inside another watched folder (#1641). While the inner folder is there on another volume, its
    /// files are not read and the outer folder is not scanned; the outer folder's other files are read. An inner folder
    /// that is gone blocks nothing.
    func testAnInnerFolderOnAnotherVolumeBlocksOnlyWhileItIsThere() throws {
        let inner = disk + "/Card"
        var registry = WatchedFolderRegistry(savedBookmarks: [diskBookmark, driveBookmark]) {
            .resolved(path: $0 == self.diskBookmark ? self.disk : inner, isStale: false)
        }
        XCTAssertTrue(registry.admit(volume: "DISK", of: cardOf(diskBookmark, in: registry)))
        XCTAssertTrue(registry.admit(volume: "CARD", of: cardOf(driveBookmark, in: registry)))
        XCTAssertTrue(registry.apply(.unresolved, to: cardOf(driveBookmark, in: registry)))
        var innerThere = true
        let volumeAt: (String) -> String? = { _ in "DISK" }
        let exists: (String) -> Bool = { $0.hasPrefix(inner + "/") ? innerThere : true }
        let current = scope(registry)

        XCTAssertFalse(current.claimFilter(rootExists: exists, volumeAt: volumeAt).admits(path: file(in: inner)))
        XCTAssertTrue(current.claimFilter(rootExists: exists, volumeAt: volumeAt).admits(path: file(in: disk)))
        XCTAssertFalse(current.admitsScan(ofFolderAt: disk, rootExists: exists, volumeAt: volumeAt))

        innerThere = false
        XCTAssertTrue(current.claimFilter(rootExists: exists, volumeAt: volumeAt).admits(path: file(in: disk)))
        XCTAssertTrue(current.admitsScan(ofFolderAt: disk, rootExists: exists, volumeAt: volumeAt))
    }

    /// A readable folder inside a blocked outer folder is refused too (#1641), also on its own recorded volume: the
    /// outer folder's rows may lie under the inner path, and another drive holds the outer path now (fail closed).
    func testAReadableFolderInsideABlockedOuterFolderIsRefused() throws {
        let inner = drive + "/Inner"
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark, diskBookmark]) {
            $0 == self.driveBookmark ? .unresolved : .resolved(path: inner, isStale: false)
        }
        let outer = cardOf(driveBookmark, in: registry)
        XCTAssertTrue(registry.apply(.resolved(path: drive, isStale: false), to: outer))
        XCTAssertTrue(registry.admit(volume: "OUTER", of: outer))
        XCTAssertTrue(registry.apply(.unresolved, to: outer))
        XCTAssertTrue(registry.admit(volume: "INNER", of: cardOf(diskBookmark, in: registry)))
        let volumeAt: (String) -> String? = { $0.hasPrefix(inner + "/") ? "INNER" : "OTHER" }
        let current = scope(registry)

        XCTAssertEqual(registry.readableFolders.map(\.path), [inner])
        XCTAssertFalse(current.claimFilter(rootExists: { _ in true }, volumeAt: volumeAt).admits(path: file(in: inner)))
        XCTAssertNil(current.readableURL(forPath: file(in: inner), rootExists: { _ in true }, volumeAt: volumeAt))
        XCTAssertFalse(current.admitsScan(ofFolderAt: inner, rootExists: { _ in true }, volumeAt: volumeAt))
    }

    private func cardOf(_ bookmark: Data, in registry: WatchedFolderRegistry) -> WatchedFolder.ID {
        registry.folders.first { $0.bookmark == bookmark }!.id
    }

    /// Two folders that the app holds at one path keep every recorded volume: a folder without one does not make the
    /// path readable on any drive, and two folders that recorded different volumes make it readable on none (#1628).
    func testTwoFoldersHeldAtOnePathKeepEveryRecordedVolume() throws {
        var registry = WatchedFolderRegistry(savedBookmarks: [driveBookmark, diskBookmark]) {
            .resolved(path: $0 == self.driveBookmark ? self.drive : self.disk, isStale: false)
        }
        let first = try XCTUnwrap(registry.folders.first { $0.bookmark == driveBookmark }?.id)
        let second = try XCTUnwrap(registry.folders.first { $0.bookmark == diskBookmark }?.id)
        XCTAssertTrue(registry.admit(volume: "VOLUME-A", of: first))
        XCTAssertTrue(registry.apply(.resolved(path: drive, isStale: false), to: second))
        XCTAssertEqual(registry.folders.filter { $0.path == drive }.count, 2, "one apply never joins two folders")
        let url = URL(fileURLWithPath: drive)
        func readable(on volume: String?) -> [Bool] {
            let scope = registry.scope(readable: [first: url, second: url])
            return [
                scope.claimFilter(rootExists: { _ in true }, volumeAt: { _ in volume }).admits(path: file(in: drive)),
                scope.readableURL(forPath: file(in: drive), volumeAt: { _ in volume }) != nil,
            ]
        }

        XCTAssertEqual(readable(on: "VOLUME-A"), [true, true])
        XCTAssertEqual(readable(on: "VOLUME-B"), [false, false], "the recorded volume is kept")
        XCTAssertEqual(readable(on: nil), [false, false])

        XCTAssertTrue(registry.admit(volume: "VOLUME-B", of: second))
        for volume in ["VOLUME-A", "VOLUME-B", nil] {
            XCTAssertEqual(readable(on: volume), [false, false], "\(String(describing: volume))")
        }
    }

    /// A list that an older version saved has no volumes: each folder is read wherever its path is, as before, until
    /// its next access records its volume. A folder on a volume without a persistent UUID records none and stays so.
    /// The recorded volume outlives a relaunch; a damaged saved value counts as none (#1628).
    func testAFolderFromAnOlderListIsReadAsBeforeUntilItsVolumeIsRecorded() throws {
        let resolve: (Data) -> WatchedFolderBookmarkResolution = {
            .resolved(path: $0 == self.driveBookmark ? self.drive : self.disk, isStale: false)
        }
        for savedVolumes in [nil, "damaged" as Any] {
            var registry = WatchedFolderRegistry(
                savedBookmarks: [driveBookmark, diskBookmark], savedVolumes: savedVolumes, resolve: resolve)
            XCTAssertEqual(registry.folders.map(\.volume), [nil, nil])
            for volume in ["VOLUME-A", "VOLUME-B", nil] {
                let filter = scope(registry).claimFilter(rootExists: { _ in true }, volumeAt: { _ in volume })
                XCTAssertTrue(filter.admits(path: file(in: drive)), "\(String(describing: volume))")
                XCTAssertTrue(filter.admits(path: file(in: disk)), "\(String(describing: volume))")
            }
            XCTAssertTrue(
                scope(registry).claimFilter(rootExists: { _ in true }).admits(path: file(in: drive)),
                "a reader that never answers keeps an older list as before")

            let drive = try XCTUnwrap(registry.folders.first { $0.bookmark == driveBookmark }?.id)
            let disk = try XCTUnwrap(registry.folders.first { $0.bookmark == diskBookmark }?.id)
            let before = registry
            XCTAssertTrue(registry.admit(volume: nil, of: disk), "a volume without a persistent UUID is read as before")
            XCTAssertFalse(registry.needsSaving(since: before))
            XCTAssertTrue(registry.admit(volume: "VOLUME-A", of: drive))
            XCTAssertEqual(registry.volumesToSave, [driveBookmark.base64EncodedString(): "VOLUME-A"])

            let relaunched = WatchedFolderRegistry(
                savedBookmarks: registry.bookmarks, savedVolumes: registry.volumesToSave, resolve: resolve)
            XCTAssertEqual(relaunched.folders.map(\.bookmark), registry.folders.map(\.bookmark))
            XCTAssertEqual(relaunched.folders.map(\.volume), registry.folders.map(\.volume))
            let filter = scope(relaunched).claimFilter(rootExists: { _ in true }, volumeAt: { _ in "VOLUME-B" })
            XCTAssertFalse(filter.admits(path: file(in: self.drive)), "after a relaunch too")
            XCTAssertTrue(filter.admits(path: file(in: self.disk)))
        }
    }

    /// A missing saved list knows no folder, so no file counts as outside; adding or removing a folder saves a list.
    func testAMissingListIsUnknownUntilTheAppSavesOne() throws {
        var registry = WatchedFolderRegistry(savedBookmarks: nil) { _ in .unresolved }
        XCTAssertFalse(registry.isKnown)
        XCTAssertFalse(admits(registry, "/elsewhere/IMG.jpg"))

        registry.add(bookmark: diskBookmark, path: disk, lastKnownPath: { _ in nil })
        XCTAssertTrue(registry.isKnown)
        XCTAssertTrue(admits(registry, "/elsewhere/IMG.jpg"))

        registry.remove(try XCTUnwrap(registry.folders.first?.id))
        XCTAssertEqual(registry.bookmarks, [])
        XCTAssertTrue(registry.isKnown)
        XCTAssertTrue(admits(registry, "/elsewhere/IMG.jpg"))
    }
}

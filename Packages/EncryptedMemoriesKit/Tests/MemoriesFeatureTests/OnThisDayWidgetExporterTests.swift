import AppleSecurityCore
import CoreGraphics
import Foundation
import KeychainTestSupport
import OnThisDayWidgetCore
import OnThisDayWidgetWriter
import Testing
import TimelineCore

@testable import MemoriesFeature
@testable import PhotosCore

#if DEBUG
    @MainActor
    @Suite struct OnThisDayWidgetExporterTests {
        /// While the switch is off, nothing is written and not even a thumbnail is read, also when the day has
        /// memories.
        @Test func nothingIsWrittenWithoutConsent() async throws {
            let world = try World()
            await world.show([world.item("a", 2025)])
            #expect(!FileManager.default.fileExists(atPath: world.folder.path))
            #expect(world.keychain.storedItems.isEmpty)
            #expect(world.reloads == 0, "a start with the switch off and nothing stored asks for no reload")
            #expect(world.thumbnails.reads == 0)
        }

        @Test func turningItOnWritesTodaysPhotosNewestYearFirst() async throws {
            let world = try World(enabled: true)
            await world.show([world.item("old", 2019), world.item("new", 2025), world.item("mid", 2022)])
            #expect(world.storedYears() == [1, 4, 7])
            #expect(world.reloads == 2, "the preparing state, then the photos")
        }

        /// The widget gets the first card of each year stack.
        @Test func eachYearGivesItsFirstCard() async throws {
            let world = try World(enabled: true)
            await world.show([world.item("a", 2025, hour: 9), world.item("b", 2025, hour: 15)])
            #expect(world.thumbnails.readUIDs.count == 1)
            #expect(world.storedYears() == [1])
        }

        @Test func aConfirmedDayWithoutMemoriesIsWrittenAsSuch() async throws {
            let world = try World(enabled: true)
            await world.show([world.item("other-day", 2025, day: 3)])
            #expect(world.content() == .noMemories)
        }

        /// An empty library has no photo from an earlier year: the export writes `.noEarlierPhotos`.
        @Test func anEmptyLibraryWritesNoEarlierPhotos() async throws {
            let world = try World(enabled: true)
            await world.show([])
            #expect(world.content() == .noEarlierPhotos)
        }

        /// A library without a photo from an earlier year, with the On This Day area's answer, writes
        /// `.noEarlierPhotos`; the first photo from an earlier year, on another day, turns it into "No memories on this
        /// day".
        @Test func aLibraryWithoutAnEarlierYearWritesNoEarlierPhotos() async throws {
            let world = try World(enabled: true)
            let thisYear = world.item("this-year", 2026, day: 3)
            await world.show([thisYear])
            #expect(world.content() == .noEarlierPhotos)
            await world.show([world.item("last-year", 2025, day: 3), thisYear])
            #expect(world.content() == .noMemories)
        }

        @Test func aLoadingInventoryWritesNoDay() async throws {
            let world = try World(enabled: true)
            await world.show([world.item("a", 2025)], authority: .hydrating)
            #expect(world.content() == .preparing)
        }

        /// Offline on a new day the saved library of an earlier launch exports today's photos, and a day without
        /// memories is written as such, instead of keeping yesterday's photos.
        @Test func theSavedLibraryExportsOffline() async throws {
            let world = try World(enabled: true)
            await world.show([world.item("old", 2019), world.item("new", 2025)], authority: .cached)
            #expect(world.storedYears() == [1, 7])

            await world.show([world.item("other-day", 2025, day: 3)], authority: .cached)
            #expect(world.content() == .noMemories)
        }

        /// A hidden memory never reaches the widget from the saved library: not when it was hidden before, and not
        /// after it is hidden while offline.
        @Test func aHiddenMemoryIsNeverExportedFromTheSavedLibrary() async throws {
            let world = try World(enabled: true)
            let hiddenBefore = world.item("a", 2025)
            let hiddenOffline = world.item("c", 2023)
            let kept = world.item("b", 2022)
            world.hide(hiddenBefore)
            await world.show([hiddenBefore, hiddenOffline, kept], authority: .cached)
            #expect(world.storedYears() == [3, 4])

            world.hide(hiddenOffline)
            await world.settleHiddenChange()
            #expect(world.storedYears() == [4])
            #expect(!world.thumbnails.readUIDs.contains(hiddenBefore.uid))
        }

        /// A listing that succeeds after an offline start exports again: a photo deleted elsewhere leaves the widget
        /// and a photo added elsewhere joins it.
        @Test func aListingAfterAnOfflineStartExportsAgain() async throws {
            let world = try World(enabled: true)
            let deletedElsewhere = world.item("a", 2025)
            let addedElsewhere = world.item("b", 2022)
            await world.show([deletedElsewhere], authority: .cached)
            #expect(world.storedYears() == [1])

            await world.show([addedElsewhere], authority: .authoritative)
            #expect(world.storedYears() == [4])
        }

        /// Many library signals with the same day and cards export once and reload the widget once for it.
        @Test func repeatedSignalsWithTheSameCardsExportOnce() async throws {
            let world = try World(enabled: true)
            let memory = world.item("a", 2025)
            await world.show([memory])
            var others: [PhotoItem] = []
            for index in 0..<500 {
                others.append(world.item("other-\(index)", 2025, day: 3))
                await world.show([memory] + others)
                world.exporter.follow(timeline: nil, account: .signedIn(id: "account"))
            }
            await world.exporter.settle()
            #expect(world.thumbnails.reads == 1)
            #expect(world.reloads == 2)
        }

        /// A card whose thumbnail is not cached is tried again a bounded number of times, then waits for the next
        /// change or return to the foreground; the widget shows "Open the app to see today's memories." meanwhile.
        @Test func anUncachedThumbnailIsRetriedBoundedThenAtTheNextForeground() async throws {
            let world = try World(enabled: true)
            let item = world.item("a", 2025)
            world.thumbnails.uncached = [item.uid]
            await world.show([item])
            #expect(world.content() == .openApp)
            #expect(world.thumbnails.reads == 1 + OnThisDayWidgetExporter.retryLimit)
            #expect(world.reloads == 2)

            world.exporter.follow(timeline: nil, account: .signedIn(id: "account"))
            await world.exporter.settle()
            #expect(world.thumbnails.reads == 1 + OnThisDayWidgetExporter.retryLimit, "a signal does not retry")

            world.thumbnails.uncached = []
            world.exporter.sceneDidBecomeActive()
            await world.exporter.settle()
            #expect(world.storedYears() == [1])
            #expect(world.reloads == 3)
        }

        /// A thumbnail that changed in the cache is written again when the same photos are exported again.
        @Test func aChangedThumbnailOfTheSamePhotoIsWrittenAgain() async throws {
            let world = try World(enabled: true)
            let first = world.item("a", 2025)
            let second = world.item("b", 2024)
            world.thumbnails.uncached = [second.uid]
            await world.show([first, second])
            let before = try #require(world.storedJPEGs().first)

            world.thumbnails.replace(first.uid, with: try #require(Thumbnails.jpeg(red: 0.1)))
            world.exporter.sceneDidBecomeActive()
            await world.exporter.settle()
            #expect(try #require(world.storedJPEGs().first) != before)
        }

        /// An export that a newer one replaced writes nothing, so a photo deleted meanwhile never comes back.
        @Test func aReplacedExportWritesNothing() async throws {
            let world = try World(enabled: true)
            let deleted = world.item("b", 2024)
            let kept = world.item("c", 2023)
            await world.exporter.settle()
            let writesBefore = world.writes.count
            // The replaced export has read every card when the newer one arrives; only the check before its write
            // stops it.
            world.thumbnails.blocked = [kept.uid]
            await world.show([deleted, kept], waits: false)
            await world.waitUntilRead(kept.uid)

            await world.show([kept], waits: false)
            world.thumbnails.blocked = []
            await world.exporter.settle()
            #expect(world.storedYears() == [3])
            #expect(world.writes.count - writesBefore == 2, "only the newer export writes: one photo and the manifest")
        }

        /// An export that a newer one replaced reads no further thumbnail.
        @Test func aReplacedExportReadsNoFurtherThumbnail() async throws {
            let world = try World(enabled: true)
            let deleted = world.item("b", 2024)
            let kept = world.item("c", 2023)
            await world.exporter.settle()
            world.thumbnails.blocked = [deleted.uid]
            await world.show([deleted, kept], waits: false)
            await world.waitUntilRead(deleted.uid)
            await world.show([kept], waits: false)
            world.thumbnails.blocked = []
            await world.exporter.settle()
            #expect(world.thumbnails.reads(of: kept.uid) == 1, "only the newer export reads the kept photo")
        }

        /// The same content again after a replaced export: the folder holds what the last export asked for.
        @Test func contentThatReturnsAfterAReplacedExportStaysInTheFolder() async throws {
            let world = try World(enabled: true)
            let x = world.item("x", 2025)
            let y = world.item("y", 2022)
            await world.show([x])
            world.thumbnails.blocked = [y.uid]
            world.exporter.update(
                library: OnThisDayLibrary(snapshot: TimelineSnapshot(orderedItems: [x, y]), authority: .authoritative))
            await world.waitUntilRead(y.uid)
            await world.show([x], waits: false)
            world.thumbnails.blocked = []
            await world.exporter.settle()
            #expect(world.storedYears() == [1])
        }

        /// A new day with the same (empty) stacks still writes the new day: "No memories on this day", not "Open the
        /// app".
        @Test func aNewDayWithEqualStacksWritesTheNewDay() async throws {
            let world = try World(enabled: true)
            await world.show([world.item("other-day", 2025, day: 3)])
            #expect(world.content() == .noMemories)
            world.clock.now = world.clock.now.addingTimeInterval(86_400)
            world.exporter.referenceContextChanged()
            for _ in 0..<50 { await Task.yield() }
            await world.exporter.settle()
            #expect(world.content() == .noMemories)
        }

        @Test(arguments: [false, true])
        func aBackgroundWindowExportsTheNewDayAndRetriesMissingThumbnails(missingThumbnail: Bool) async throws {
            let world = try World(enabled: true)
            let scheduler = BackgroundWorkScheduler(
                runtimeState: LibraryRuntimeState(), readiness: BackgroundAccountReadiness(),
                launch: BackgroundLaunchAccountStart(), log: BackgroundWorkLog { _, _ in })
            let widget = world.exporter.backgroundWorkUnit
            let (events, event) = AsyncStream<Bool>.makeStream()
            scheduler.accountStarted([
                BackgroundWorkUnit(
                    .widget, state: widget.state,
                    run: { kind in
                        event.yield(true)
                        return await widget.run(kind)
                    })
            ])
            let tomorrow = world.item("b", 2024, day: 29)
            await world.show([world.item("a", 2025), tomorrow])
            #expect(await scheduler.run(.libraryRefresh) == .notNeeded, "the folder holds today")

            world.clock.now = world.clock.now.addingTimeInterval(86_400)
            if missingThumbnail {
                world.thumbnails.uncached = [tomorrow.uid]
                let incomplete = await scheduler.run(.libraryRefresh)
                #expect(incomplete == .ran, "the incomplete export still ran")
                world.thumbnails.uncached = []
                #expect(await scheduler.run(.libraryRefresh) == .ran)
            } else {
                world.thumbnails.blocked = [tomorrow.uid]
                world.exporter.referenceContextChanged()
                await world.waitUntilRead(tomorrow.uid)
                let window = Task {
                    let outcome = await scheduler.run(.libraryRefresh)
                    event.yield(false)
                    return outcome
                }
                var visits = events.makeAsyncIterator()
                #expect(await visits.next() == true, "the window joins the observer's export")
                world.thumbnails.blocked = []
                #expect(await window.value == .ran)
                #expect(world.thumbnails.reads(of: tomorrow.uid) == 1)
            }
            #expect(world.storedYears() == [2])
            #expect(await scheduler.run(.libraryRefresh) == .notNeeded, "one export for each day")
        }

        /// Turning the switch off deletes the key and the folder at once and reloads the widget.
        @Test func turningItOffDeletesTheKeyAndTheFolder() async throws {
            let world = try World(enabled: true)
            await world.show([world.item("a", 2025)])
            #expect(FileManager.default.fileExists(atPath: world.folder.path))

            world.defaults.set(false, forKey: AppSettingsKey.widgetsEnabled)
            await world.settle { !FileManager.default.fileExists(atPath: world.folder.path) }
            await world.exporter.settle()
            #expect(!FileManager.default.fileExists(atPath: world.folder.path))
            #expect(world.keychain.storedItems.isEmpty)
            #expect(world.reloads == 3)
        }

        /// A switch turned off while the app could not follow it (killed between the preference write and its
        /// notification) still deletes the folder at the next start.
        @Test func aStartWithTheSwitchOffDeletesTheFolder() async throws {
            let world = try World(enabled: true)
            await world.show([world.item("a", 2025)])
            world.end()
            world.defaults.set(false, forKey: AppSettingsKey.widgetsEnabled)

            let relaunched = world.relaunch(account: "account")
            await relaunched.settle()
            #expect(!FileManager.default.fileExists(atPath: world.folder.path))
            #expect(world.keychain.storedItems.isEmpty)
        }

        /// A delete that fails keeps the owner, reloads the widget once, and is tried again at the next update.
        /// Without an owner mark the app wrote no folder, so a delete deletes the key and leaves the group container
        /// alone; with the mark it deletes the folder too and then removes the mark.
        @Test func aDeleteReachesIntoTheGroupContainerOnlyWithAnOwnerMark() async throws {
            let world = try World(enabled: false)
            await world.exporter.settle()
            try FileManager.default.createDirectory(at: world.folder, withIntermediateDirectories: true)
            try world.keychain.setData(Data(repeating: 1, count: 32), for: OnThisDayWidgetFolder.keyItem)
            world.exporter.follow(timeline: nil, account: .signedOut)
            await world.exporter.settle()
            #expect(world.keychain.storedItems.isEmpty, "the key goes")
            #expect(FileManager.default.fileExists(atPath: world.folder.path), "the group container is not touched")

            world.defaults.set("owner", forKey: OnThisDayWidgetExporter.ownerKey)
            _ = world.relaunch(account: nil)
            world.exporter.follow(timeline: nil, account: .signedOut)
            await world.exporter.settle()
            #expect(!FileManager.default.fileExists(atPath: world.folder.path), "a marked folder goes")
            #expect(world.defaults.string(forKey: OnThisDayWidgetExporter.ownerKey) == nil)
        }

        /// While the switch is off and nothing was written, the app never looks up the group container, also not for
        /// the delete at a signed-out start.
        @Test func withoutAnOwnerMarkTheGroupContainerIsNeverLookedUp() async throws {
            let world = try World(enabled: false)
            world.exporter.follow(timeline: nil, account: .signedOut)
            await world.exporter.settle()
            world.exporter.follow(timeline: nil, account: .sessionUnreadable)
            await world.exporter.settle()
            #expect(world.folderLookups.count == 0)
        }

        /// The explicit sign-out wipes the preferences but keeps the owner mark, so its purge deletes the folder, and
        /// the delete of the signed-out exporter removes the mark: the widget then shows its off state. "They are
        /// deleted when you turn this off" holds for the switch and for the sign-out.
        @Test func theSignOutPurgeDeletesTheWidgetFolderAndTheWidgetShowsOff() async throws {
            let world = try World(enabled: true)
            await world.show([world.item("a", 2025)])
            #expect(world.storedYears() == [1])
            BackupLocalDataPurge.requestPurgeOnSignOut(defaults: world.defaults, persistentDomainName: world.suiteName)
            #expect(world.defaults.string(forKey: OnThisDayWidgetExporter.ownerKey) != nil, "the wipe keeps the mark")
            let written = try #require(
                OnThisDayWidgetLocation.writtenFolder(defaults: world.defaults, folder: { world.folder }))
            let claim = try #require(BackupLocalDataPurge.claimSignOutPurge(defaults: world.defaults, roots: [written]))
            #expect(claim.perform(defaults: world.defaults).succeeded)
            #expect(!FileManager.default.fileExists(atPath: world.folder.path))
            world.exporter.follow(timeline: nil, account: .signedOut)
            await world.exporter.settle()
            #expect(world.defaults.string(forKey: OnThisDayWidgetExporter.ownerKey) == nil)
            #expect(world.keychain.storedItems.isEmpty)
            #expect(world.store.folder.read(now: world.clock.now).content == .off)
        }

        /// Turning the switch off deletes the folder and the key: the widget shows its off state.
        @Test func turningTheSwitchOffLeavesTheWidgetOff() async throws {
            let world = try World(enabled: true)
            await world.show([world.item("a", 2025)])
            world.defaults.set(false, forKey: AppSettingsKey.widgetsEnabled)
            await world.settle { !FileManager.default.fileExists(atPath: world.folder.path) }
            await world.exporter.settle()
            #expect(world.store.folder.read(now: world.clock.now).content == .off)
        }

        /// Without an owner mark and without a key, a folder in the group container counts as nothing stored: the
        /// delete neither opens the container nor reloads the widget for it.
        @Test func anUnmarkedFolderCountsAsNothingStored() async throws {
            let world = try World(enabled: false)
            await world.exporter.settle()
            try FileManager.default.createDirectory(at: world.folder, withIntermediateDirectories: true)
            let reloads = world.reloads
            world.exporter.follow(timeline: nil, account: .sessionUnreadable)
            await world.exporter.settle()
            #expect(world.reloads == reloads, "nothing was removed")
            #expect(FileManager.default.fileExists(atPath: world.folder.path), "the group container is not touched")
        }

        @Test func aFailedDeleteIsTriedAgain() async throws {
            let world = try World(enabled: true)
            await world.show([world.item("a", 2025)])
            let reloadsBefore = world.reloads
            world.keychain.failure = -25308  // errSecInteractionNotAllowed
            world.defaults.set(false, forKey: AppSettingsKey.widgetsEnabled)
            await world.settle { !FileManager.default.fileExists(atPath: world.folder.path) }
            await world.exporter.settle()
            world.exporter.sceneDidBecomeActive()
            await world.exporter.settle()
            #expect(world.reloads == reloadsBefore + 1, "a delete that keeps failing reloads the widget once")
            world.keychain.failure = nil
            #expect(!world.keychain.storedItems.isEmpty, "the key stayed after the failed delete")
            #expect(world.defaults.string(forKey: OnThisDayWidgetExporter.ownerKey) != nil)

            world.exporter.sceneDidBecomeActive()
            await world.exporter.settle()
            #expect(world.keychain.storedItems.isEmpty)
            #expect(world.defaults.string(forKey: OnThisDayWidgetExporter.ownerKey) == nil)
        }

        /// Turned on while signed in: the widget shows its placeholder until the first export.
        @Test func turningItOnShowsThePlaceholderFirst() async throws {
            let world = try World(enabled: false)
            world.defaults.set(true, forKey: AppSettingsKey.widgetsEnabled)
            await world.settle { FileManager.default.fileExists(atPath: world.folder.path) }
            await world.exporter.settle()
            #expect(world.content() == .preparing)
            #expect(world.reloads == 1, "the preparing state")

            await world.show([world.item("a", 2025)])
            #expect(world.storedYears() == [1])
        }

        /// Signed in again with the switch still on and nothing stored (a sign-out that the app did not start): the
        /// placeholder, not the hint to turn the widget on.
        @Test func aNewSessionWithNothingStoredShowsThePlaceholder() async throws {
            let world = try World(enabled: true)
            await world.show([world.item("a", 2025)])
            world.end()
            _ = world.store.erase()
            let relaunched = world.relaunch(account: "account")
            await relaunched.settle()
            #expect(world.content() == .preparing)
        }

        /// A folder written for another account is deleted before this account writes: the next account gets a new
        /// key and only its own photos.
        @Test func anotherAccountsFolderIsDeletedFirst() async throws {
            let world = try World(enabled: true)
            await world.show([world.item("a", 2025)])
            let firstKey = try world.storedKey()

            world.consent(of: "other")
            _ = world.relaunch(account: "other")
            await world.show([world.item("b", 2024)])
            #expect(try world.storedKey() != firstKey)
            #expect(world.storedYears() == [2])
        }

        /// While another account's folder cannot be deleted, nothing is written and its owner stays, so the next try
        /// still deletes it.
        @Test func anotherAccountsFolderThatCannotBeDeletedBlocksEveryWrite() async throws {
            let world = try World(enabled: true)
            await world.show([world.item("a", 2025)])
            world.keychain.failure = -25308
            world.consent(of: "other")
            let other = world.relaunch(account: "other")
            await world.show([world.item("b", 2024)])
            #expect(
                world.defaults.string(forKey: OnThisDayWidgetExporter.ownerKey)
                    == OnThisDayWidgetExporter.ownerID("account"))

            world.keychain.failure = nil
            other.sceneDidBecomeActive()
            await other.settle()
            #expect(world.storedYears() == [2])
            #expect(
                world.defaults.string(forKey: OnThisDayWidgetExporter.ownerKey)
                    == OnThisDayWidgetExporter.ownerID("other"))
        }

        /// Another account cancels the export that is still running for the first one.
        @Test func anotherAccountCancelsTheRunningExport() async throws {
            let world = try World(enabled: true)
            let first = world.item("a", 2025)
            await world.exporter.settle()
            world.thumbnails.blocked = [first.uid]
            world.exporter.update(
                library: OnThisDayLibrary(snapshot: TimelineSnapshot(orderedItems: [first]), authority: .authoritative))
            await world.waitUntilRead(first.uid)
            // Without an owner marker (the explicit sign-out wipes the preferences), the account change alone stops it.
            world.defaults.removeObject(forKey: OnThisDayWidgetExporter.ownerKey)
            world.consent(of: "other")
            world.exporter.followHiddenMemories(of: world.onThisDay("other"))
            world.exporter.follow(timeline: nil, account: .signedIn(id: "other"))
            world.thumbnails.blocked = []
            await world.exporter.settle()
            #expect(world.storedYears() == nil, "the first account's photo is never written for the other account")
        }

        /// The sign-out teardown or the local-data purge can delete the folder before the exporter learns of the
        /// sign-out; the widget still shows its last photos, so the delete reloads it although nothing was left.
        @Test func aDeleteReloadsTheWidgetAlsoWhenTheFolderIsAlreadyGone() async throws {
            let world = try World(enabled: true)
            await world.show([world.item("a", 2025)])
            _ = world.store.erase()
            let reloads = world.reloads
            world.exporter.follow(timeline: nil, account: .signedOut)
            await world.exporter.settle()
            #expect(world.reloads == reloads + 1)

            // The next account's start with the switch off finds nothing and asks for no reload.
            world.exporter.follow(timeline: nil, account: .signedIn(id: "other"))
            await world.exporter.settle()
            #expect(world.reloads == reloads + 1)

            // A later sign-out that finds nothing again asks for no reload: the refresh happens once per process.
            world.exporter.follow(timeline: nil, account: .signedOut)
            await world.exporter.settle()
            #expect(world.reloads == reloads + 1)
        }

        /// A start that checks the session and then signs in, with the switch off and nothing stored, asks for no
        /// reload.
        @Test func aSignInWithNothingStoredAsksForNoReload() async throws {
            let world = try World(enabled: false)
            _ = world.relaunch(account: nil)
            world.exporter.follow(timeline: nil, account: .unknown)
            world.exporter.follow(timeline: nil, account: .signedIn(id: "account"))
            await world.exporter.settle()
            #expect(world.reloads == 0)
        }

        /// The person turns the switch off after the purge removed the folder: the widget still shows its last photos,
        /// so it reloads once.
        @Test func turningTheSwitchOffReloadsOnceAlsoWhenTheFolderIsAlreadyGone() async throws {
            let world = try World(enabled: true)
            await world.show([world.item("a", 2025)])
            _ = world.store.erase()
            let reloads = world.reloads
            world.defaults.set(false, forKey: AppSettingsKey.widgetsEnabled)
            await world.settle { world.reloads > reloads }
            await world.exporter.settle()
            #expect(world.reloads == reloads + 1)
        }

        /// A switch that cannot be removed, for example while a launch argument sets it, and that no signed-in account
        /// turned on counts as off: nothing is read or written, and the exporter settles.
        @Test func aSwitchThatCannotBeRemovedWithoutItsAccountWritesNothing() async throws {
            let world = try World(enabled: true, stickySwitch: true)
            world.defaults.removeObject(forKey: world.consentOwnerKey)
            let relaunched = world.relaunch(account: "account")
            await world.show([world.item("a", 2025)])
            await relaunched.settle()
            #expect(WidgetConsentPolicy.isEnabled(defaults: world.defaults), "the preference stays")
            #expect(world.storedYears() == nil)
            #expect(world.thumbnails.reads == 0)
        }

        /// A switch that stayed on, for example through a start that could not read the saved session, does not pass to
        /// another account: that account finds the switch off and decides itself, and nothing is written for it.
        @Test func aKeptSwitchDoesNotPassToAnotherAccount() async throws {
            let world = try World(enabled: true)
            await world.show([world.item("a", 2025)])
            world.exporter.follow(timeline: nil, account: .sessionUnreadable)
            await world.exporter.settle()
            #expect(WidgetConsentPolicy.isEnabled(defaults: world.defaults), "an unreadable session keeps the switch")
            #expect(world.consentOwner == OnThisDayWidgetExporter.ownerID("account"))

            world.exporter.follow(timeline: nil, account: .signedIn(id: "other"))
            await world.show([world.item("b", 2024)])
            #expect(!WidgetConsentPolicy.isEnabled(defaults: world.defaults))
            #expect(world.consentOwner == nil)
            #expect(world.storedYears() == nil)
            #expect(world.keychain.storedItems.isEmpty)
        }

        /// The same account after a start that could not read its session keeps its switch and writes again.
        @Test func theSameAccountAfterAnUnreadableSessionKeepsItsSwitch() async throws {
            let world = try World(enabled: true)
            await world.show([world.item("a", 2025)])
            world.exporter.follow(timeline: nil, account: .sessionUnreadable)
            await world.exporter.settle()
            world.exporter.follow(timeline: nil, account: .signedIn(id: "account"))
            await world.show([world.item("a", 2025)])
            #expect(WidgetConsentPolicy.isEnabled(defaults: world.defaults))
            #expect(world.storedYears() == [1])
        }

        /// A switch that is on without the account that turned it on counts as off: the signed-in account decides.
        @Test func aSwitchWithoutItsAccountIsTurnedOff() async throws {
            let world = try World(enabled: true)
            world.defaults.removeObject(forKey: world.consentOwnerKey)
            let relaunched = world.relaunch(account: "account")
            await world.show([world.item("a", 2025)])
            await relaunched.settle()
            #expect(!WidgetConsentPolicy.isEnabled(defaults: world.defaults))
            #expect(world.storedYears() == nil)
        }

        /// Turning the switch on records the signed-in account; turning it off forgets it.
        @Test func theSwitchBelongsToTheAccountThatTurnedItOn() async throws {
            let world = try World(enabled: false)
            await world.exporter.settle()
            world.defaults.set(true, forKey: AppSettingsKey.widgetsEnabled)
            await world.settle { world.consentOwner != nil }
            #expect(world.consentOwner == OnThisDayWidgetExporter.ownerID("account"))
            world.defaults.set(false, forKey: AppSettingsKey.widgetsEnabled)
            await world.settle { world.consentOwner == nil }
            #expect(world.consentOwner == nil)
        }

        /// A write that failed is tried again at the next return to the foreground.
        @Test func aFailedWriteIsTriedAgainInTheForeground() async throws {
            let world = try World(enabled: true, failingWrites: true)
            await world.show([world.item("a", 2025)])
            #expect(world.storedYears() == nil)
            world.failingWrites.value = false
            world.exporter.sceneDidBecomeActive()
            await world.exporter.settle()
            #expect(world.storedYears() == [1])
        }

        /// The folder names its account before any file is written, so a write that stopped halfway still belongs to
        /// an account and another account deletes it first.
        @Test func theOwnerIsKnownBeforeTheFirstFileIsWritten() async throws {
            let world = try World(enabled: true, failingWrites: true)
            await world.show([world.item("a", 2025)])
            #expect(
                world.defaults.string(forKey: OnThisDayWidgetExporter.ownerKey)
                    == OnThisDayWidgetExporter.ownerID("account"))
        }

        @Test func theSameAccountKeepsItsFolderAcrossARelaunch() async throws {
            let world = try World(enabled: true)
            await world.show([world.item("a", 2025)])
            let firstKey = try world.storedKey()
            _ = world.relaunch(account: "account")
            await world.show([world.item("a", 2025)])
            #expect(try world.storedKey() == firstKey)
        }

        /// A signed-out state, also at a start after a session ended while the app was closed, deletes the key, the
        /// folder and the owner, reloads the widget once, and turns the switch off for the next account.
        @Test func signedOutDeletesEverythingAndTurnsTheSwitchOff() async throws {
            let world = try World(enabled: true)
            await world.show([world.item("a", 2025)])
            let reloads = world.reloads

            let relaunched = world.relaunch(account: nil)
            relaunched.follow(timeline: nil, account: .signedOut)
            await relaunched.settle()
            #expect(world.reloads == reloads + 1)
            #expect(!FileManager.default.fileExists(atPath: world.folder.path))
            #expect(world.keychain.storedItems.isEmpty)
            #expect(world.defaults.string(forKey: OnThisDayWidgetExporter.ownerKey) == nil)
            #expect(!WidgetConsentPolicy.isEnabled(defaults: world.defaults))
            relaunched.follow(timeline: nil, account: .signedOut)
            await relaunched.settle()
            #expect(world.reloads == reloads + 1, "a repeated signed-out state deletes and reloads once")
        }

        /// A switch that cannot be removed, for example while a launch argument sets it, does not keep the copies
        /// through a sign-out: the key and the folder are deleted.
        @Test func aSignOutDeletesAlsoWhenTheSwitchCannotBeRemoved() async throws {
            let world = try World(enabled: true, stickySwitch: true)
            await world.show([world.item("a", 2025)])
            #expect(world.storedYears() == [1])

            let relaunched = world.relaunch(account: nil)
            relaunched.follow(timeline: nil, account: .signedOut)
            await relaunched.settle()
            #expect(WidgetConsentPolicy.isEnabled(defaults: world.defaults), "the preference stays")
            #expect(!FileManager.default.fileExists(atPath: world.folder.path))
            #expect(world.keychain.storedItems.isEmpty)
        }

        /// A start before the first unlock after a restart reads the switch as off. The unknown account deletes
        /// nothing, and after the unlock the signed-in account reads the switch again and exports.
        @Test func aStartBeforeTheFirstUnlockKeepsTheCopiesAndExportsAfterTheUnlock() async throws {
            let world = try World(enabled: true, lockablePreferences: true)
            await world.show([world.item("a", 2025)])
            world.end()

            world.preferencesLocked.value = true
            let relaunched = world.relaunch(account: nil)
            relaunched.follow(timeline: nil, account: .unknown)
            await relaunched.settle()
            #expect(FileManager.default.fileExists(atPath: world.folder.path), "the unknown account deletes nothing")
            #expect(!world.keychain.storedItems.isEmpty)

            world.preferencesLocked.value = false
            relaunched.followHiddenMemories(of: world.onThisDay("account"))
            relaunched.follow(timeline: nil, account: .signedIn(id: "account"))
            await world.show([world.item("b", 2024)])
            #expect(world.storedYears() == [2], "the signed-in account reads the switch again and exports")
        }

        /// The person turns the switch on, and an update runs before the exporter handles the change notice: the switch
        /// belongs to the signed-in account, stays on, and the widget exports.
        @Test func anUpdateBeforeTheChangeNoticeKeepsASwitchTurnedOn() async throws {
            let world = try World(enabled: false)
            world.defaults.set(true, forKey: AppSettingsKey.widgetsEnabled)
            world.exporter.sceneDidBecomeActive()
            await world.show([world.item("a", 2025)])
            #expect(WidgetConsentPolicy.isEnabled(defaults: world.defaults))
            #expect(world.consentOwner == OnThisDayWidgetExporter.ownerID("account"))
            #expect(world.storedYears() == [1])
        }

        /// The person turns the switch off after the purge removed the folder, and an update runs before the exporter
        /// handles the change notice: the widget still shows its last photos, so it reloads once.
        @Test func anUpdateBeforeTheChangeNoticeReloadsForASwitchTurnedOff() async throws {
            let world = try World(enabled: true)
            await world.show([world.item("a", 2025)])
            _ = world.store.erase()
            let reloads = world.reloads
            world.defaults.set(false, forKey: AppSettingsKey.widgetsEnabled)
            world.exporter.sceneDidBecomeActive()
            await world.exporter.settle()
            for _ in 0..<20 { await Task.yield() }
            await world.exporter.settle()
            #expect(world.reloads == reloads + 1)
        }

        /// The sign-in deleted the folder of another account first, and an update reads the switch before its change
        /// notice: turned off, the copies are deleted; turned on again, the widget exports.
        @Test func anUpdateBeforeTheChangeNoticeDeletesAfterAnOwnerChangeAndExportsAgain() async throws {
            let world = try World(enabled: true)
            world.end()
            world.defaults.set(OnThisDayWidgetExporter.ownerID("other"), forKey: OnThisDayWidgetExporter.ownerKey)
            _ = world.relaunch(account: "account")
            await world.show([world.item("a", 2025)])
            #expect(world.storedYears() == [1])

            world.defaults.set(false, forKey: AppSettingsKey.widgetsEnabled)
            world.exporter.sceneDidBecomeActive()
            await world.exporter.settle()
            #expect(!FileManager.default.fileExists(atPath: world.folder.path), "turned off, the copies are deleted")
            #expect(world.keychain.storedItems.isEmpty)

            world.defaults.set(true, forKey: AppSettingsKey.widgetsEnabled)
            world.exporter.sceneDidBecomeActive()
            await world.show([world.item("b", 2024)])
            #expect(world.storedYears() == [2], "turned on again, the widget exports")
        }

        /// After the unlock, an unrelated preference write posts a change notice while the account is still unknown: the
        /// switch keeps its account, and at the sign-in the copies stay and the widget exports.
        @Test func aChangeNoticeWhileTheAccountIsUnknownKeepsTheSwitchAndTheCopies() async throws {
            let world = try World(enabled: true, lockablePreferences: true)
            await world.show([world.item("a", 2025)])
            world.end()
            world.preferencesLocked.value = true
            let relaunched = world.relaunch(account: nil)
            relaunched.follow(timeline: nil, account: .unknown)
            await relaunched.settle()

            world.preferencesLocked.value = false
            world.defaults.set(true, forKey: "OnThisDayWidgetExporterTests.unrelated")
            for _ in 0..<20 { await Task.yield() }
            await relaunched.settle()
            relaunched.followHiddenMemories(of: world.onThisDay("account"))
            relaunched.follow(timeline: nil, account: .signedIn(id: "account"))
            await world.show([world.item("b", 2024)])
            #expect(WidgetConsentPolicy.isEnabled(defaults: world.defaults))
            #expect(!world.keychain.storedItems.isEmpty)
            #expect(world.storedYears() == [2])
        }

        /// While the app cannot tell whether anybody is signed in, the folder stays.
        @Test func anUnknownAccountDeletesNothing() async throws {
            let world = try World(enabled: true)
            await world.show([world.item("a", 2025)])
            let reloads = world.reloads
            world.exporter.follow(timeline: nil, account: .unknown)
            await world.exporter.settle()
            #expect(FileManager.default.fileExists(atPath: world.folder.path))
            #expect(!world.keychain.storedItems.isEmpty)
            #expect(world.reloads == reloads)
        }

        /// The app's session maps to the account state: a session is signed in, a session check or a sign-in in
        /// progress is unknown, a saved session that stays but cannot be read keeps the switch, otherwise nobody is
        /// signed in.
        @Test func theSessionMapsToTheAccountState() {
            typealias Account = OnThisDayWidgetExporter.Account
            struct Session: SessionStateFacts {
                let signedInID: String?
                let isCheckingSession: Bool
                let isSigningIn: Bool
                let savedSessionUnreadable: Bool
            }
            func account(_ id: String?, checking: Bool, signingIn: Bool, unreadable: Bool) -> Account {
                OnThisDayWidgetExporter.account(
                    of: Session(
                        signedInID: id, isCheckingSession: checking, isSigningIn: signingIn,
                        savedSessionUnreadable: unreadable))
            }
            #expect(account("a", checking: true, signingIn: true, unreadable: true) == .signedIn(id: "a"))
            #expect(account(nil, checking: true, signingIn: false, unreadable: true) == .unknown)
            #expect(account(nil, checking: false, signingIn: true, unreadable: false) == .unknown)
            #expect(account(nil, checking: false, signingIn: false, unreadable: true) == .sessionUnreadable)
            #expect(account(nil, checking: false, signingIn: false, unreadable: false) == .signedOut)
        }

        /// A start that could not read the saved session deletes the folder and the key but keeps the switch.
        @Test func anUnreadableSessionDeletesButKeepsTheSwitch() async throws {
            let world = try World(enabled: true)
            await world.show([world.item("a", 2025)])
            let relaunched = world.relaunch(account: nil)
            relaunched.follow(timeline: nil, account: .sessionUnreadable)
            await relaunched.settle()
            #expect(!FileManager.default.fileExists(atPath: world.folder.path))
            #expect(world.keychain.storedItems.isEmpty)
            #expect(WidgetConsentPolicy.isEnabled(defaults: world.defaults))
        }

        /// The first delete of a start reloads the widget also when the folder was already gone, for example after
        /// the local-data purge removed it.
        @Test func theFirstDeleteReloadsTheWidgetEvenWithoutAFolder() async throws {
            let world = try World(enabled: true)
            await world.show([world.item("a", 2025)])
            world.end()
            _ = world.store.erase()
            let reloads = world.reloads
            let relaunched = world.relaunch(account: nil)
            relaunched.follow(timeline: nil, account: .signedOut)
            await relaunched.settle()
            #expect(world.reloads == reloads + 1)
            relaunched.follow(timeline: nil, account: .signedOut)
            relaunched.sceneDidBecomeActive()
            await relaunched.settle()
            #expect(world.reloads == reloads + 1, "only the first delete without a folder reloads")
        }

        /// A second delete that finds nothing, with no write since the first one reloaded, asks for no reload: the
        /// widget already shows its off state.
        @Test func aSecondEmptyDeleteWithoutAWriteAsksForNoReload() async throws {
            let world = try World()
            await world.exporter.settle()
            let exporter = world.relaunch(account: nil)
            let start = world.reloads
            exporter.follow(timeline: nil, account: .signedOut)
            await exporter.settle()
            #expect(world.reloads == start + 1, "the first delete of the start")

            // A sign-in with the switch off deletes again without a reload, and the next sign-out deletes a third
            // time; nothing was written in between.
            exporter.follow(timeline: nil, account: .signedIn(id: "account"))
            await exporter.settle()
            exporter.follow(timeline: nil, account: .signedOut)
            await exporter.settle()
            #expect(world.reloads == start + 1)
            #expect(world.keychain.storedItems.isEmpty)
            #expect(world.content() == .off)
        }

        /// What the folder gets after the sign-in of `aSignOutAfterAWriteReloadsAgainAlsoWithoutAFolder`.
        enum WriteAfterSignIn: CaseIterable {
            /// The placeholder of the switch turned on, then the photos.
            case placeholderThenPhotos
            /// Only the placeholder of the switch turned on.
            case placeholder
            /// Only the photos: the placeholder could not be written.
            case photos
            /// Only the placeholder for hidden memories that cannot be read: the first placeholder could not be written.
            case hiddenMemoriesPlaceholder
        }

        /// The app starts signed out and its first delete reloads. Then the person signs in, turns the switch on and the
        /// folder is written; the sign-out purge removes it before the exporter's delete. That delete finds nothing and
        /// still reloads once, because each write lets the next empty delete reload again.
        @Test(arguments: WriteAfterSignIn.allCases)
        func aSignOutAfterAWriteReloadsAgainAlsoWithoutAFolder(_ write: WriteAfterSignIn) async throws {
            let world = try World()
            await world.exporter.settle()
            let exporter = world.relaunch(account: nil)
            let start = world.reloads
            exporter.follow(timeline: nil, account: .signedOut)
            await exporter.settle()
            #expect(world.reloads == start + 1, "the first delete of the start")

            exporter.followHiddenMemories(of: world.onThisDay("account"))
            exporter.follow(timeline: nil, account: .signedIn(id: "account"))
            await exporter.settle()
            world.failingWrites.value = write == .photos || write == .hiddenMemoriesPlaceholder
            world.hiddenRecordUnreadable.value = write == .hiddenMemoriesPlaceholder
            world.defaults.set(true, forKey: AppSettingsKey.widgetsEnabled)
            exporter.sceneDidBecomeActive()
            await exporter.settle()
            world.failingWrites.value = false
            if write != .placeholder { await world.show([world.item("a", 2025)]) }
            await world.settleHiddenChange()
            if write == .placeholderThenPhotos || write == .photos {
                #expect(world.storedYears() == [1])
            } else {
                #expect(world.content() == .preparing)
            }

            _ = world.store.erase()
            let reloads = world.reloads
            exporter.follow(timeline: nil, account: .signedOut)
            await exporter.settle()
            #expect(world.reloads == reloads + 1)
            exporter.sceneDidBecomeActive()
            await exporter.settle()
            #expect(world.reloads == reloads + 1, "one reload for one write")
        }

        /// The completion of a replaced export with the same request leaves the newer export alone.
        @Test func aStaleCompletionLeavesTheNewerExportAlone() async throws {
            let world = try World(enabled: true)
            let item = world.item("a", 2025)
            await world.exporter.settle()
            world.thumbnails.blocked = [item.uid]
            await world.show([item], waits: false)
            await world.waitUntilRead(item.uid)
            let stale = world.exporter.exportRunForTesting - 1
            world.exporter.finishExportForTesting(run: stale)
            #expect(world.exporter.hasExportTaskForTesting, "the running export keeps its handle")
            world.thumbnails.blocked = []
            await world.exporter.settle()
            #expect(world.storedYears() == [1])
        }

        /// A delete asked while an export runs comes after it and leaves nothing behind.
        @Test func aDeleteAskedDuringAnExportLeavesNothing() async throws {
            let world = try World(enabled: true)
            let item = world.item("a", 2025)
            await world.exporter.settle()
            world.thumbnails.blocked = [item.uid]
            await world.show([item], waits: false)
            await world.waitUntilRead(item.uid)
            world.defaults.set(false, forKey: AppSettingsKey.widgetsEnabled)
            for _ in 0..<50 { await Task.yield() }
            world.thumbnails.blocked = []
            await world.exporter.settle()
            #expect(!FileManager.default.fileExists(atPath: world.folder.path))
            #expect(world.keychain.storedItems.isEmpty)
        }

        /// A background thread that writes the preferences under its own lock never waits for the main thread: the
        /// main thread can wait for that lock meanwhile (the backup status store does exactly this).
        @Test func aBackgroundPreferenceWriteNeverWaitsForTheMainThread() async throws {
            let world = try World(enabled: true)
            await world.exporter.settle()
            #expect(
                Self.mainThreadGetsTheWritersLock(defaults: world.defaults),
                "the preference notification made the writer wait for the main thread")
        }

        /// A background thread takes a lock and writes the preferences; the main thread waits up to 3 seconds for the
        /// lock. Returns false when the writer was stuck waiting for the main thread.
        private static func mainThreadGetsTheWritersLock(defaults: UserDefaults) -> Bool {
            let lock = NSLock()
            let locked = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                lock.lock()
                locked.signal()
                defaults.set("value", forKey: "OnThisDayWidgetExporterTests.unrelated")
                lock.unlock()
            }
            locked.wait()
            let acquired = lock.lock(before: Date().addingTimeInterval(3))
            if acquired { lock.unlock() }
            return acquired
        }

        @Test func aDeletedPhotoLeavesTheFolderAtTheNextUpdate() async throws {
            let world = try World(enabled: true)
            let a = world.item("a", 2025)
            let b = world.item("b", 2024)
            await world.show([a, b])
            await world.show([b])
            #expect(world.storedYears() == [2])
        }

        // MARK: Hidden memories

        /// A memory that the person hid never reaches the widget: a stored state with it is replaced at once.
        @Test func aHiddenPhotoNeverReachesTheWidgetAndReplacesTheStoredState() async throws {
            let world = try World(enabled: true)
            let hidden = world.item("a", 2025)
            let kept = world.item("b", 2022)
            await world.show([hidden, kept])
            #expect(world.storedYears() == [1, 4])

            world.hide(hidden)
            await world.settleHiddenChange()
            #expect(world.storedYears() == [4], "the hidden photo is no longer stored for the widget")
            #expect(world.storedJPEGs().count == 1)
        }

        /// Shown again, the memory comes back to the widget.
        @Test func showingAHiddenPhotoAgainBringsItBack() async throws {
            let world = try World(enabled: true)
            let memory = world.item("a", 2025)
            world.hide(memory)
            await world.show([memory])
            #expect(
                world.content() == .noEarlierPhotos,
                "a library whose only earlier photo is hidden has none for the widget, as in the area")

            world.showAgain(memory)
            await world.settleHiddenChange()
            #expect(world.storedYears() == [1])
        }

        /// A Drive scope recovery deletes the account's local data but keeps its hidden memories: after the recovery,
        /// also after a relaunch, the hidden photo stays out of the widget.
        @Test func aHiddenPhotoStaysOutOfTheWidgetAfterAScopeRecovery() async throws {
            let world = try World(enabled: true)
            let hidden = world.item("a", 2025)
            let kept = world.item("b", 2022)
            world.hide(hidden)
            await world.show([hidden, kept])
            #expect(world.storedYears() == [4])

            #expect(
                LibraryDatabaseLocation.purgeAccountData(
                    uid: "account", in: world.root, keeping: LibraryDatabaseLocation.scopeRecoveryKeptFileNames))
            _ = world.relaunch(account: "account")
            await world.show([hidden, kept])

            #expect(world.storedYears() == [4], "the hidden photo never reaches the widget again")
        }

        /// While the hidden memories cannot be read, any stored photo may be hidden: the widget shows its placeholder
        /// and no photo until the record reads again.
        @Test func anUnreadableHiddenRecordShowsThePlaceholderWithoutPhotos() async throws {
            let world = try World(enabled: true)
            let memory = world.item("a", 2025)
            await world.show([memory])
            #expect(world.storedYears() == [1])
            let reloads = world.reloads

            world.hiddenRecordUnreadable.value = true
            world.exporter.sceneDidBecomeActive()
            await world.settleHiddenChange()
            #expect(world.content() == .preparing)
            #expect(world.storedJPEGs().isEmpty)
            #expect(world.reloads == reloads + 1)

            world.hiddenRecordUnreadable.value = false
            world.exporter.sceneDidBecomeActive()
            await world.settleHiddenChange()
            #expect(world.storedYears() == [1])
        }

        /// A memory hidden while the library still loads: the stored photos may include it, so the widget shows its
        /// placeholder until the ready library exports again, without it.
        @Test func aMemoryHiddenWhileTheLibraryLoadsShowsThePlaceholderUntilTheNextExport() async throws {
            let world = try World(enabled: true)
            let hidden = world.item("a", 2025)
            let kept = world.item("b", 2022)
            await world.show([hidden, kept])
            #expect(world.storedYears() == [1, 4])

            await world.show([hidden, kept], authority: .hydrating)
            world.hide(hidden)
            await world.settleHiddenChange()
            #expect(world.content() == .preparing)
            #expect(world.storedJPEGs().isEmpty)

            await world.show([hidden, kept])
            #expect(world.storedYears() == [4])
        }

        /// A memory shown again while the library still loads comes back only with the next export of the ready
        /// library.
        @Test func aMemoryShownAgainWhileTheLibraryLoadsComesBackOnlyWhenItIsReady() async throws {
            let world = try World(enabled: true)
            let memory = world.item("a", 2025)
            world.hide(memory)
            await world.show([memory])
            #expect(world.content() == .noEarlierPhotos)

            await world.show([memory], authority: .hydrating)
            world.showAgain(memory)
            await world.settleHiddenChange()
            #expect(world.content() == .preparing)

            await world.show([memory])
            #expect(world.storedYears() == [1])
        }

        /// Without the hidden memories of the signed-in account nothing is exported, also not with another account's.
        @Test func withoutTheSignedInAccountsHiddenMemoriesNothingIsExported() async throws {
            for hiddenMemories in [nil, "other"] as [String?] {
                let world = try World(enabled: true)
                world.exporter.followHiddenMemories(of: hiddenMemories.map { world.onThisDay($0) })
                world.exporter.follow(timeline: nil, account: .signedIn(id: "account"))
                await world.show([world.item("a", 2025)])
                #expect(world.storedYears() == nil, "\(hiddenMemories ?? "nil")")
                #expect(world.thumbnails.reads == 0, "\(hiddenMemories ?? "nil")")
            }
        }

        /// The widget follows only what belongs to the signed-in account: its library and its hidden memories, never
        /// another account's, and nothing while nobody is signed in, so a sign-out lets the earlier account go.
        @Test func onlyTheLibraryAndTheHiddenMemoriesOfTheSignedInAccountAreFollowed() throws {
            typealias Exporter = OnThisDayWidgetExporter
            let world = try World(enabled: true)
            let library = "library"
            let a = world.onThisDay("a")
            let mine = Exporter.followed(library, ofAccount: "a", hiddenMemoriesOf: a, for: .signedIn(id: "a"))
            #expect(mine.library == library)
            #expect(mine.hiddenMemories?.id == "a")
            let other = Exporter.followed(library, ofAccount: "a", hiddenMemoriesOf: a, for: .signedIn(id: "b"))
            #expect(other.library == nil)
            #expect(other.hiddenMemories == nil)
            let noLibrary = Exporter.followed(library, ofAccount: nil, hiddenMemoriesOf: a, for: .signedIn(id: "a"))
            #expect(noLibrary.library == nil)
            for account in [Exporter.Account.unknown, .signedOut, .sessionUnreadable] {
                let followed = Exporter.followed(library, ofAccount: "a", hiddenMemoriesOf: a, for: account)
                #expect(followed.library == nil, "\(account)")
                #expect(followed.hiddenMemories == nil, "\(account)")
            }
        }

        /// The hidden memories become unreadable when another window's change makes the record read again, without a
        /// return to the foreground: the widget shows its placeholder.
        @Test func anUnreadableRecordAfterAnotherWindowsChangeShowsThePlaceholder() async throws {
            let world = try World(enabled: true)
            await world.show([world.item("a", 2025)])
            world.hiddenRecordUnreadable.value = true
            NotificationCenter.default.post(name: OnThisDayHiddenSet.changedNotification, object: "account")
            await world.settleHiddenChange()
            #expect(world.content() == .preparing)
        }

        /// While the library loads without memories, the content does not change when the record becomes unreadable;
        /// the widget still shows the placeholder instead of the photos of the last export.
        @Test func anUnreadableRecordWhileTheLibraryLoadsEmptyShowsThePlaceholder() async throws {
            let world = try World(enabled: true)
            await world.show([world.item("a", 2025)])
            await world.show([], authority: .hydrating)
            #expect(world.storedYears() == [1], "a loading library keeps the last export")
            world.hiddenRecordUnreadable.value = true
            NotificationCenter.default.post(name: OnThisDayHiddenSet.changedNotification, object: "account")
            await world.settleHiddenChange()
            #expect(world.content() == .preparing)
        }

        /// A second time the record cannot be read shows the placeholder again.
        @Test func aSecondUnreadablePeriodShowsThePlaceholderAgain() async throws {
            let world = try World(enabled: true)
            let memory = world.item("a", 2025)
            await world.show([memory])
            for _ in 0..<2 {
                world.hiddenRecordUnreadable.value = true
                world.exporter.sceneDidBecomeActive()
                await world.settleHiddenChange()
                #expect(world.content() == .preparing)
                world.hiddenRecordUnreadable.value = false
                world.exporter.sceneDidBecomeActive()
                await world.settleHiddenChange()
                #expect(world.storedYears() == [1])
            }
        }

        /// A placeholder that could not be written is written at the next return to the foreground.
        @Test func aFailedPlaceholderWriteIsTriedAgain() async throws {
            let world = try World(enabled: true)
            await world.show([world.item("a", 2025)])
            world.failingWrites.value = true
            world.hiddenRecordUnreadable.value = true
            world.exporter.sceneDidBecomeActive()
            await world.settleHiddenChange()
            #expect(world.content() != .preparing)

            world.failingWrites.value = false
            world.exporter.sceneDidBecomeActive()
            await world.settleHiddenChange()
            #expect(world.content() == .preparing)
        }

        // MARK: World

        @MainActor private final class World {
            let consentOwnerKey = OnThisDayWidgetExporter.consentOwnerKey
            let root: URL
            let folder: URL
            let suiteName = "OnThisDayWidgetExporterTests.\(UUID().uuidString)"
            /// Each lookup of the folder in the group container.
            let folderLookups = Recorder<String>()
            let keychain = MemoryKeychainStore()
            let thumbnails = Thumbnails()
            let writes: Recorder<String>
            let failingWrites: Flag
            let clock: Clock
            let store: OnThisDayWidgetStore
            let defaults: UserDefaults
            let calendar: Calendar
            private(set) var reloads = 0
            private(set) var exporter: OnThisDayWidgetExporter!
            /// Every read of the accounts' sealed hidden memories fails, as for a record that cannot be opened.
            let hiddenRecordUnreadable = Flag()
            /// Before the first unlock after a restart the app's preferences file cannot be read: every value reads as
            /// its default.
            let preferencesLocked = Flag()

            /// - Parameter failingWrites: every file write fails, as after a crash or a full disk during the write.
            /// - Parameter stickySwitch: the preferences ignore every removal of the switch, as a launch argument does.
            init(
                enabled: Bool = false, failingWrites: Bool = false, stickySwitch: Bool = false,
                lockablePreferences: Bool = false
            ) throws {
                root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                folder = root.appendingPathComponent(OnThisDayWidgetLocation.folderName)
                let writes = Recorder<String>()
                let failing = Flag()
                failing.value = failingWrites
                self.writes = writes
                self.failingWrites = failing
                let lookups = folderLookups
                let url = folder
                store = OnThisDayWidgetStore(
                    folder: OnThisDayWidgetFolder(
                        resolvingURL: {
                            lookups.append("lookup")
                            return url
                        }, keychain: keychain),
                    writeFile: { data, url, options in
                        if failing.value { throw CocoaError(.fileWriteOutOfSpace) }
                        writes.append(url.lastPathComponent)
                        try data.write(to: url, options: options)
                    })
                defaults = try #require(
                    stickySwitch
                        ? StickySwitchDefaults(suiteName: suiteName)
                        : lockablePreferences
                            ? LockedPreferences(suiteName: suiteName, locked: preferencesLocked)
                            : UserDefaults(suiteName: suiteName))
                defaults.set(enabled, forKey: AppSettingsKey.widgetsEnabled)
                if enabled {
                    defaults.set(
                        OnThisDayWidgetExporter.ownerID("account"), forKey: OnThisDayWidgetExporter.consentOwnerKey)
                }
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = TimeZone(identifier: "Europe/Vienna")!
                self.calendar = calendar
                clock = Clock(now: calendar.date(from: DateComponents(year: 2026, month: 11, day: 28, hour: 10))!)
                exporter = makeExporter(account: "account")
            }

            /// A new exporter for `account`, as after a relaunch.
            private func makeExporter(
                account: String?
            ) -> OnThisDayWidgetExporter {
                let clock = clock
                let calendar = calendar
                let exporter = OnThisDayWidgetExporter(
                    store: store, defaults: defaults,
                    thumbnail: { [thumbnails] uid in await thumbnails.read(uid) },
                    reloadTimelines: { [weak self] in self?.reloads += 1 },
                    now: { clock.now }, calendar: { calendar }, observesSystemChanges: false, retryDelay: .zero)
                if let account {
                    exporter.followHiddenMemories(of: onThisDay(account))
                    exporter.follow(timeline: nil, account: .signedIn(id: account))
                }
                return exporter
            }

            /// `account` as the app's windows know it: its hidden memories are sealed in its library directory below
            /// `root`.
            func onThisDay(_ account: String) -> OnThisDayAccount {
                let directory = LibraryDatabaseLocation.accountDirectory(uid: account, in: root)
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let unreadable = hiddenRecordUnreadable
                return OnThisDayAccount(
                    id: account,
                    makeSeenStore: {
                        OnThisDaySealedSeenStore(accountDirectory: directory, accountID: account, keyPassword: "pw")
                    },
                    makeHiddenStore: {
                        HiddenStore(
                            sealed: OnThisDaySealedHiddenStore(
                                accountDirectory: directory, accountID: account, keyPassword: "pw"),
                            unreadable: unreadable)
                    })
            }

            /// Waits until the exporter followed a change of the hidden memories.
            func settleHiddenChange() async {
                for _ in 0..<20 { await Task.yield() }
                await exporter.settle()
            }

            /// Hides `item` as a window of `account` does.
            func hide(_ item: PhotoItem, account: String = "account") {
                onThisDay(account).makeHiddenMemories().hide(item)
            }

            /// Shows `item` again as a window of `account` does.
            func showAgain(_ item: PhotoItem, account: String = "account") {
                onThisDay(account).makeHiddenMemories().showAgain(item.uid)
            }

            /// `account` turned the switch on, as its own choice in the privacy settings.
            func consent(of account: String) {
                defaults.set(OnThisDayWidgetExporter.ownerID(account), forKey: consentOwnerKey)
            }

            var consentOwner: String? { defaults.string(forKey: consentOwnerKey) }

            /// The app ends: its exporter goes away and follows no preference any more.
            func end() { exporter = nil }

            /// A new exporter after the old one ended, as after a relaunch of the app.
            func relaunch(account: String?) -> OnThisDayWidgetExporter {
                end()
                exporter = makeExporter(account: account)
                return exporter
            }

            /// Shows `items` as the library and waits for the export that the observed content starts.
            func show(
                _ items: [PhotoItem], authority: SourceInventoryAuthority = .authoritative, waits: Bool = true
            ) async {
                exporter.update(
                    library: OnThisDayLibrary(snapshot: TimelineSnapshot(orderedItems: items), authority: authority))
                for _ in 0..<20 { await Task.yield() }
                if waits { await exporter.settle() }
            }

            /// Waits until the exporter asked the cache for `uid`.
            func waitUntilRead(_ uid: PhotoUID) async {
                for _ in 0..<500 where !thumbnails.readUIDs.contains(uid) {
                    try? await Task.sleep(for: .milliseconds(2))
                }
            }

            func content() -> OnThisDayWidgetContent {
                store.folder.read(now: clock.now, timeZone: calendar.timeZone).content
            }

            /// The years of the stored photos, or nil when the widget shows no photos.
            func storedYears() -> [Int]? {
                guard case .photos(let photos) = content() else { return nil }
                return photos.map(\.yearsAgo)
            }

            func storedJPEGs() -> [Data] {
                guard case .photos(let photos) = content() else { return [] }
                return photos.compactMap(\.jpeg)
            }

            /// The widget key, or nil when there is none.
            func storedKey() throws -> Data? {
                try keychain.storedItems.first.flatMap { try keychain.data(for: $0) }
            }

            /// Lets the main queue deliver the preference notification until `condition` holds or a second passed.
            func settle(until condition: () -> Bool) async {
                for _ in 0..<100 where !condition() {
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }

            func item(_ id: String, _ year: Int, day: Int = 28, hour: Int = 12) -> PhotoItem {
                PhotoItem(
                    uid: PhotoUID(volumeID: "v", nodeID: id),
                    captureTime: calendar.date(from: DateComponents(year: year, month: 11, day: day, hour: hour))!,
                    mediaType: "image/jpeg")
            }
        }

        /// Preferences whose widget switch cannot be removed.
        /// Preferences that read as their defaults while `locked` is set, as the app's preferences do before the first
        /// unlock after a restart; no change notice comes when they become readable.
        private final class LockedPreferences: UserDefaults, @unchecked Sendable {
            private var locked = Flag()

            convenience init?(suiteName: String, locked: Flag) {
                self.init(suiteName: suiteName)
                self.locked = locked
            }

            override func object(forKey defaultName: String) -> Any? {
                locked.value ? nil : super.object(forKey: defaultName)
            }

            override func bool(forKey defaultName: String) -> Bool {
                locked.value ? false : super.bool(forKey: defaultName)
            }

            override func string(forKey defaultName: String) -> String? {
                locked.value ? nil : super.string(forKey: defaultName)
            }
        }

        private final class StickySwitchDefaults: UserDefaults, @unchecked Sendable {
            override func removeObject(forKey defaultName: String) {
                guard defaultName != AppSettingsKey.widgetsEnabled else { return }
                super.removeObject(forKey: defaultName)
            }
        }

        private final class Clock: @unchecked Sendable {
            private let lock = NSLock()
            private var stored: Date
            init(now: Date) { stored = now }
            var now: Date {
                get { lock.withLock { stored } }
                set { lock.withLock { stored = newValue } }
            }
        }

        private final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var stored = false
            var value: Bool {
                get { lock.withLock { stored } }
                set { lock.withLock { stored = newValue } }
            }
        }

        /// The account's sealed hidden memories, whose reads fail while `unreadable` is set.
        private final class HiddenStore: SealedRecordStoring {
            let sealed: OnThisDaySealedHiddenStore
            let unreadable: Flag
            init(sealed: OnThisDaySealedHiddenStore, unreadable: Flag) {
                self.sealed = sealed
                self.unreadable = unreadable
            }
            func record(forAccount accountID: String) -> StoreLookup<OnThisDayHiddenSet> {
                unreadable.value ? .unknown : sealed.record(forAccount: accountID)
            }
            func save(_ record: OnThisDayHiddenSet, forAccount accountID: String) -> Bool {
                sealed.save(record, forAccount: accountID)
            }
        }

        /// Answers like the encrypted thumbnail cache and counts the reads: a photo in `uncached` has no cached
        /// thumbnail yet, a photo in `blocked` answers only when it leaves the set, and `replace` changes the bytes.
        private final class Thumbnails: @unchecked Sendable {
            private let lock = NSLock()
            private var readList: [PhotoUID] = []
            private var missing: Set<PhotoUID> = []
            private var held: Set<PhotoUID> = []
            private var replaced: [PhotoUID: Data] = [:]
            var reads: Int { lock.withLock { readList.count } }
            var readUIDs: Set<PhotoUID> { lock.withLock { Set(readList) } }
            func reads(of uid: PhotoUID) -> Int { lock.withLock { readList.filter { $0 == uid }.count } }
            var uncached: Set<PhotoUID> {
                get { lock.withLock { missing } }
                set { lock.withLock { missing = newValue } }
            }
            var blocked: Set<PhotoUID> {
                get { lock.withLock { held } }
                set { lock.withLock { held = newValue } }
            }

            func replace(_ uid: PhotoUID, with data: Data) { lock.withLock { replaced[uid] = data } }

            func read(_ uid: PhotoUID) async -> Data? {
                lock.withLock { readList.append(uid) }
                while blocked.contains(uid) { try? await Task.sleep(for: .milliseconds(2)) }
                return lock.withLock { missing.contains(uid) ? nil : (replaced[uid] ?? Self.jpeg(red: 1)) }
            }

            /// The bytes of a cached thumbnail: a small JPEG of one colour.
            static func jpeg(red: Double) -> Data? {
                let context = CGContext(
                    data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
                context?.setFillColor(CGColor(red: red, green: 0.5, blue: 0, alpha: 1))
                context?.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
                return context?.makeImage().flatMap { JPEGEncoding.data(from: $0) }
            }
        }
    }
#endif

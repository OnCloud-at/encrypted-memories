import AppleSecurityCore
import CryptoKit
import Darwin
import Foundation
import KeychainTestSupport
import Testing

@testable import OnThisDayWidgetCore
@testable import OnThisDayWidgetWriter
@testable import PhotosCore

@Suite struct OnThisDayWidgetStoreTests {
    static let writtenDay = DateInterval(start: Date(timeIntervalSince1970: 1_795_824_000), duration: 86_400)
    private let day = writtenDay
    private let timeZone = TimeZone(identifier: "Europe/Vienna")!

    private func photo(_ years: Int, bytes: Int = 2_000, photoCount: Int? = nil) -> OnThisDayWidgetStore.Photo {
        OnThisDayWidgetStore.Photo(
            yearsAgo: years, uid: PhotoUID(volumeID: "v", nodeID: "photo-\(years)"),
            jpeg: Data(repeating: UInt8(years), count: bytes), photoCount: photoCount)
    }

    /// A written day reads as today only within the day and its time zone. Outside it the same photos read as the photos
    /// of an earlier day, with no day limit, until the app writes again.
    @Test func aWrittenDayReadsAsTodayOnlyWithinTheDayAndItsTimeZone() throws {
        let fixture = try Fixture()
        let photos = [photo(1, photoCount: 4), photo(3)]
        #expect(fixture.write(day, photos: photos))

        let inline = fixture.store.folder.read(now: day.start, timeZone: timeZone, includePhotos: false).content
        #expect(
            OnThisDayWidgetPresentation(content: inline, photoIndex: 0, surface: .lockScreen)
                == .years(1, photoCount: 4))
        // Legacy entries have no count field.
        #expect(OnThisDayWidgetPresentation(content: inline, photoIndex: 1, surface: .lockScreen) == .years(3))

        let inside = fixture.store.folder.read(now: day.start.addingTimeInterval(3_600), timeZone: timeZone)
        #expect(inside.content == fixture.expected(photos))
        #expect(inside.validUntil == day.end)
        let earlier = fixture.expected(photos, earlierDay: true)
        for later in [day.end, day.end.addingTimeInterval(3 * 86_400), day.end.addingTimeInterval(400 * 86_400)] {
            let read = fixture.store.folder.read(now: later, timeZone: timeZone)
            #expect(read.content == earlier)
            #expect(read.validUntil == nil)
        }
        let before = day.start.addingTimeInterval(-1)
        #expect(fixture.store.folder.read(now: before, timeZone: timeZone).content == earlier)
        let elsewhere = TimeZone(identifier: "America/New_York")!
        let inTheDay = day.start.addingTimeInterval(3_600)
        #expect(fixture.store.folder.read(now: inTheDay, timeZone: elsewhere).content == earlier)
    }

    @Test func aConfirmedEmptyDayAndADayWithoutStoredThumbnailsReadApart() throws {
        let fixture = try Fixture()
        #expect(fixture.write(day, hasMemories: false, photos: []))
        #expect(fixture.store.folder.read(now: day.start, timeZone: timeZone).content == .noMemories)
        #expect(fixture.write(day, hasMemories: true, photos: []))
        #expect(fixture.store.folder.read(now: day.start, timeZone: timeZone).content == .openApp)
    }

    /// every file is ciphertext under the device key and is excluded from backups.
    @Test func everyFileIsSealedAndExcludedFromBackups() throws {
        let fixture = try Fixture()
        let marker = Data("EXIF-GPS-marker-photo-bytes".utf8)
        #expect(
            fixture.write(
                day,
                photos: [
                    OnThisDayWidgetStore.Photo(yearsAgo: 2, uid: PhotoUID(volumeID: "v", nodeID: "m"), jpeg: marker)
                ]))

        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.folder.path)
        #expect(names.count == 2)
        for name in names {
            let url = fixture.folder.appendingPathComponent(name)
            let raw = try Data(contentsOf: url)
            #expect(raw.range(of: marker) == nil)
            #expect(raw.range(of: Data("yearsAgo".utf8)) == nil)
            #expect(Self.isExcludedItself(url), "\(name) is excluded on its own, not only through its folder")
        }
        #expect(Self.isExcludedItself(fixture.folder))
        let item = try #require(fixture.keychain.storedItems.first)
        #expect(item.accessibility == .afterFirstUnlockThisDeviceOnly)
        #expect(item.accessGroup == OnThisDayWidgetLocation.appGroupIdentifier)
    }

    /// a file opens only under its own name and the device key.
    @Test func aRenamedFileOrAnotherKeyDoesNotOpen() throws {
        let fixture = try Fixture()
        #expect(fixture.write(day, photos: [photo(1), photo(2)]))
        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.folder.path)
            .filter { $0 != OnThisDayWidgetFolder.manifestName }.sorted()
        // Swap the two photo files: both keep their bytes, neither opens under the other name.
        let first = fixture.folder.appendingPathComponent(names[0])
        let second = fixture.folder.appendingPathComponent(names[1])
        let swap = fixture.folder.appendingPathComponent("swap")
        try FileManager.default.moveItem(at: first, to: swap)
        try FileManager.default.moveItem(at: second, to: first)
        try FileManager.default.moveItem(at: swap, to: second)
        #expect(fixture.store.folder.read(now: day.start, timeZone: timeZone).content == .openApp)

        // Another key opens nothing; the widget waits for the app instead of claiming to be off.
        try fixture.keychain.setData(Data(repeating: 7, count: 32), for: OnThisDayWidgetFolder.keyItem)
        #expect(fixture.store.folder.read(now: day.start, timeZone: timeZone).content == .preparing)
    }

    /// every file is written atomically and, on iOS, with the protection until the first unlock.
    @Test func everyFileIsWrittenWithTheProtectionOptions() throws {
        let recorded = Recorder<Data.WritingOptions>()
        let fixture = try Fixture(writeFile: { data, url, options in
            recorded.append(options)
            try data.write(to: url, options: options)
        })
        #expect(fixture.write(day, photos: [photo(1), photo(2)]))
        #expect(recorded.values.count == 3)
        for options in recorded.values {
            #expect(options.contains(.atomic))
            #if os(iOS)
                #expect(options.contains(.completeFileProtectionUntilFirstUserAuthentication))
            #endif
        }
        #if os(iOS)
            #expect(OnThisDayWidgetStore.writingOptions.contains(.completeFileProtectionUntilFirstUserAuthentication))
        #endif
    }

    /// at most six photos, and the sealed folder stays within 1.5 MB.
    @Test func theCountAndSizeCapsHold() throws {
        let fixture = try Fixture()
        #expect(fixture.write(day, photos: (1...9).map { photo($0) }))
        guard case .photos(let six) = fixture.store.folder.read(now: day.start, timeZone: timeZone).content else {
            Issue.record("expected photos")
            return
        }
        #expect(six.map(\.yearsAgo) == [1, 2, 3, 4, 5, 6])

        #expect(fixture.write(day, photos: (1...6).map { photo($0, bytes: 400_000) }))
        guard case .photos(let fitting) = fixture.store.folder.read(now: day.start, timeZone: timeZone).content else {
            Issue.record("expected photos")
            return
        }
        #expect(fitting.map(\.yearsAgo) == [1, 2, 3])
        #expect(try fixture.folderBytes() <= OnThisDayWidgetLimits.maxFolderBytes)
    }

    @Test func aNewWriteLeavesNoFileOfTheEarlierOne() throws {
        let fixture = try Fixture()
        #expect(fixture.write(day, photos: [photo(1), photo(2), photo(3)]))
        #expect(fixture.write(day, photos: [photo(4)]))
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.folder.path).count == 2)
    }

    /// erasing removes the key and every file; the widget then reads as off.
    @Test func eraseRemovesTheKeyAndTheFolder() throws {
        let fixture = try Fixture()
        #expect(fixture.write(day, photos: [photo(1)]))
        #expect(fixture.store.erase())
        #expect(fixture.keychain.storedItems.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fixture.folder.path))
        #expect(fixture.store.folder.read(now: day.start, timeZone: timeZone).content == .off)
    }

    /// Deleting the widget key ends both derived keys: a file sealed before does not open under the next key, and a
    /// token made before is unknown under it.
    @Test func deletingTheKeyEndsBothDerivedKeys() throws {
        let fixture = try Fixture()
        #expect(fixture.write(day, photos: [photo(1)]))
        let before = try #require(try fixture.store.folder.storedKeys())
        let manifestURL = fixture.folder.appendingPathComponent(OnThisDayWidgetFolder.manifestName)
        let manifest = try Data(contentsOf: manifestURL)
        let uid = PhotoUID(volumeID: "v", nodeID: "linked")
        let token = OnThisDayWidgetLink.token(for: uid, keys: before)
        #expect(fixture.store.erase())
        #expect(try fixture.store.folder.storedKeys() == nil)

        #expect(fixture.write(day, photos: [photo(1)]))
        let after = try #require(try fixture.store.folder.storedKeys())
        #expect(OnThisDayWidgetFolder.open(manifest, name: OnThisDayWidgetFolder.manifestName, keys: after) == nil)
        #expect(OnThisDayWidgetLink.photo(for: token, among: [uid], keys: after) == nil)
    }

    /// a write that captured its generation before a delete writes nothing afterwards.
    @Test func aLateWriteLosesAgainstADelete() throws {
        let fixture = try Fixture()
        let generation = fixture.store.newWriteGeneration()
        #expect(fixture.store.erase())
        #expect(
            !fixture.store.write(
                day: day, timeZone: timeZone, hasMemories: true, hasEarlierPhotos: true, photos: [photo(1)],
                generation: generation))
        #expect(!FileManager.default.fileExists(atPath: fixture.folder.path))
        #expect(fixture.keychain.storedItems.isEmpty)
    }

    /// A newer write makes every older token stale: an older write that runs late writes nothing.
    @Test func anOlderWriteLosesAgainstANewerOne() throws {
        let fixture = try Fixture()
        let older = fixture.store.newWriteGeneration()
        let newer = fixture.store.newWriteGeneration()
        #expect(
            fixture.store.write(
                day: day, timeZone: timeZone, hasMemories: true, hasEarlierPhotos: true, photos: [photo(3)],
                generation: newer))
        #expect(
            !fixture.store.write(
                day: day, timeZone: timeZone, hasMemories: true, hasEarlierPhotos: true, photos: [photo(1)],
                generation: older))
        #expect(fixture.store.folder.read(now: day.start, timeZone: timeZone).content == fixture.expected([photo(3)]))
    }

    @Test func withoutAnAppGroupNothingIsWrittenOrRead() {
        let store = OnThisDayWidgetStore(folder: OnThisDayWidgetFolder(url: nil, keychain: MemoryKeychainStore()))
        #expect(
            !store.write(
                day: day, timeZone: timeZone, hasMemories: true, hasEarlierPhotos: true, photos: [photo(1)],
                generation: store.newWriteGeneration()))
        #expect(store.folder.read(now: day.start, timeZone: timeZone).content == .off)
    }

    /// Before the first unlock after a restart the Keychain cannot answer: the widget shows its placeholder and asks
    /// again later, never the hint to turn it on.
    @Test func aKeychainThatCannotBeReadShowsTheLockedPlaceholder() throws {
        let fixture = try Fixture()
        #expect(fixture.write(day, photos: [photo(1)]))
        fixture.keychain.failure = -25308  // errSecInteractionNotAllowed: before the first unlock
        #expect(fixture.store.folder.read(now: day.start, timeZone: timeZone).content == .locked)
        fixture.keychain.failure = nil
        #expect(fixture.store.folder.read(now: day.start, timeZone: timeZone).content == fixture.expected([photo(1)]))
    }

    /// Only the Keychain before the first unlock is locked and asks again after 15 minutes. Any other Keychain error,
    /// for example a missing entitlement, shows the placeholder and asks again after an hour, at most 24 times a day. No
    /// key and no folder is off and asks for nothing. None of them draws a photo or changes the key.
    @Test func onlyAKeychainBeforeTheFirstUnlockCountsAsLocked() throws {
        let fixture = try Fixture()
        #expect(fixture.write(day, photos: [photo(1)]))
        let now = day.start
        func timeline() -> (entries: [OnThisDayWidgetTimeline.Entry], nextReload: Date?) {
            OnThisDayWidgetTimeline.timeline(
                folder: fixture.store.folder, surface: .homeScreen, now: now, timeZone: timeZone)
        }

        fixture.keychain.failure = -25308  // errSecInteractionNotAllowed: before the first unlock
        #expect(timeline().entries == [.init(date: now, content: .locked)])
        #expect(timeline().nextReload == now.addingTimeInterval(15 * 60))

        for status: OSStatus in [-34018, -26275] {  // errSecMissingEntitlement, errSecDecode
            fixture.keychain.failure = status
            #expect(timeline().entries == [.init(date: now, content: .preparing)], "\(status)")
            #expect(timeline().nextReload == now.addingTimeInterval(60 * 60), "\(status)")
        }
        fixture.keychain.failure = nil
        #expect(timeline().entries.first?.content == fixture.expected([photo(1)]), "the key stayed")

        #expect(fixture.store.erase())
        #expect(timeline().entries == [.init(date: now, content: .off)], "no key: not found")
        #expect(timeline().nextReload == nil)
    }

    /// Turned on and not yet exported: the placeholder, not the hint to turn the widget on.
    @Test func aPreparingFolderShowsThePlaceholder() throws {
        let fixture = try Fixture()
        #expect(fixture.write(day, photos: [photo(1)]))
        #expect(fixture.store.writePreparing(generation: fixture.store.newWriteGeneration()))
        #expect(fixture.store.folder.read(now: day.start, timeZone: timeZone).content == .preparing)
        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.folder.path)
        #expect(names == [OnThisDayWidgetFolder.manifestName])
    }

    /// A manifest without its key (a delete in progress) and a key without a manifest (turned on, nothing written yet)
    /// both wait for the app; neither claims that the widget is off.
    @Test func halfAFolderWaitsForTheApp() throws {
        let fixture = try Fixture()
        #expect(fixture.write(day, photos: [photo(1)]))
        try fixture.keychain.removeData(for: OnThisDayWidgetFolder.keyItem)
        #expect(fixture.store.folder.read(now: day.start, timeZone: timeZone).content == .preparing)

        let other = try Fixture()
        _ = try other.keychain.dataOrInsert(Data(repeating: 3, count: 32), for: OnThisDayWidgetFolder.keyItem)
        #expect(other.store.folder.read(now: day.start, timeZone: timeZone).content == .preparing)
    }

    /// The Lock Screen families read the manifest only: not one photo file is opened for them.
    @Test func withoutPhotosTheReaderOpensOnlyTheManifest() throws {
        let fixture = try Fixture()
        #expect(fixture.write(day, photos: [photo(1), photo(2), photo(3)]))
        let reads = Recorder<String>()
        let counting = OnThisDayWidgetFolder(url: fixture.folder, keychain: fixture.keychain) { url in
            reads.append(url.lastPathComponent)
            return try Data(contentsOf: url)
        }
        let years = counting.read(now: day.start, timeZone: timeZone, includePhotos: false).content
        #expect(
            years
                == .photos(
                    [1, 2, 3].map {
                        OnThisDayWidgetPhoto(yearsAgo: $0, jpeg: nil, captureDay: fixture.captureDay(day, yearsAgo: $0))
                    }))
        #expect(reads.values == [OnThisDayWidgetFolder.manifestName])
        _ = counting.read(now: day.start, timeZone: timeZone, includePhotos: true)
        #expect(reads.values.count == 1 + 1 + 3)
    }

    /// A photo too large for the folder is skipped, and the smaller photos after it are kept.
    @Test func aPhotoThatDoesNotFitIsSkippedAndSmallerOnesStay() throws {
        let fixture = try Fixture()
        #expect(fixture.write(day, photos: [photo(1), photo(2, bytes: 1_496_000), photo(3), photo(4)]))
        guard case .photos(let stored) = fixture.store.folder.read(now: day.start, timeZone: timeZone).content else {
            Issue.record("expected photos")
            return
        }
        #expect(stored.map(\.yearsAgo) == [1, 3, 4])
    }

    /// The folder stays within its cap while a write runs: the earlier photos go before the new ones arrive.
    @Test func theSizeCapHoldsWhileAWriteRuns() throws {
        let sizes = Recorder<Int>()
        let fixture = try Fixture(writeFile: { data, url, options in
            try data.write(to: url, options: options)
            sizes.append(Self.bytes(in: url.deletingLastPathComponent()))
        })
        #expect(fixture.write(day, photos: (1...3).map { photo($0, bytes: 450_000) }))
        #expect(fixture.write(day, photos: (4...6).map { photo($0, bytes: 450_000) }))
        #expect(!sizes.values.isEmpty)
        #expect(sizes.values.allSatisfy { $0 <= OnThisDayWidgetLimits.maxFolderBytes }, "sizes: \(sizes.values)")
    }

    /// A write that fails after the earlier photo files went leaves the earlier manifest naming files that are gone:
    /// the widget shows only what it can open, here the open-app text, never wrong bytes, and the next write that
    /// succeeds shows the full set again.
    @Test func aFailedWriteShowsOnlyWhatRemainsUntilTheNextWriteSucceeds() throws {
        let failing = Recorder<Bool>()
        let fixture = try Fixture(writeFile: { data, url, options in
            if failing.values.last == true { throw CocoaError(.fileWriteOutOfSpace) }
            try data.write(to: url, options: options)
        })
        let now = day.start.addingTimeInterval(3_600)
        let earlier = (1...3).map { photo($0) }
        let later = (4...6).map { photo($0) }
        #expect(fixture.write(day, photos: earlier))
        #expect(fixture.store.folder.read(now: now, timeZone: timeZone).content == fixture.expected(earlier))

        failing.append(true)
        #expect(!fixture.write(day, photos: later))
        #expect(fixture.store.folder.read(now: now, timeZone: timeZone).content == .openApp)

        failing.append(false)
        #expect(fixture.write(day, photos: later))
        #expect(fixture.store.folder.read(now: now, timeZone: timeZone).content == fixture.expected(later))
    }

    // MARK: Fixture

    /// True when the item carries its own backup exclusion. `URLResourceValues.isExcludedFromBackup` also reports an
    /// item as excluded when only its folder is, so it cannot tell whether each write set the exclusion.
    private static func isExcludedItself(_ url: URL) -> Bool {
        getxattr(url.path, "com.apple.metadata:com_apple_backup_excludeItem", nil, 0, 0, 0) >= 0
    }

    private static func bytes(in folder: URL) -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.reduce(0) { total, name in
            total + ((try? Data(contentsOf: folder.appendingPathComponent(name)).count) ?? 0)
        }
    }

    private struct Fixture {
        let root: URL
        let folder: URL
        let keychain = MemoryKeychainStore()
        let store: OnThisDayWidgetStore

        init(writeFile: OnThisDayWidgetStore.FileWriter? = nil) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            folder = root.appendingPathComponent(OnThisDayWidgetLocation.folderName)
            let widgetFolder = OnThisDayWidgetFolder(url: folder, keychain: keychain)
            if let writeFile {
                store = OnThisDayWidgetStore(folder: widgetFolder, writeFile: writeFile)
            } else {
                store = OnThisDayWidgetStore(folder: widgetFolder)
            }
        }

        func write(_ day: DateInterval, hasMemories: Bool = true, photos: [OnThisDayWidgetStore.Photo]) -> Bool {
            store.write(
                day: day, timeZone: TimeZone(identifier: "Europe/Vienna")!, hasMemories: hasMemories,
                hasEarlierPhotos: true, photos: photos, generation: store.newWriteGeneration())
        }

        /// What the widget reads back for `photos` of the written day: their years, their JPEG, their link token under
        /// the stored key and their capture day; as today's photos, or as the photos of an earlier day.
        func expected(_ photos: [OnThisDayWidgetStore.Photo], earlierDay: Bool = false) -> OnThisDayWidgetContent {
            guard let keys = try? store.folder.storedKeys() else { return .off }
            let read = photos.map {
                OnThisDayWidgetPhoto(
                    yearsAgo: $0.yearsAgo, jpeg: $0.jpeg, linkToken: OnThisDayWidgetLink.token(for: $0.uid, keys: keys),
                    captureDay: captureDay(OnThisDayWidgetStoreTests.writtenDay, yearsAgo: $0.yearsAgo),
                    photoCount: $0.photoCount)
            }
            return earlierDay ? .otherDayPhotos(read) : .photos(read)
        }

        /// The capture day that the reader gives a photo of `day`, written in Vienna.
        func captureDay(_ day: DateInterval, yearsAgo: Int) -> OnThisDayWidgetCaptureDay? {
            var calendar = Calendar.current
            calendar.timeZone = TimeZone(identifier: "Europe/Vienna")!
            return OnThisDayWidgetCaptureDay(storedDay: day.start, yearsAgo: yearsAgo, calendar: calendar)
        }

        func folderBytes() throws -> Int {
            try FileManager.default.contentsOfDirectory(atPath: folder.path).reduce(0) { total, name in
                total + (try Data(contentsOf: folder.appendingPathComponent(name)).count)
            }
        }
    }
}

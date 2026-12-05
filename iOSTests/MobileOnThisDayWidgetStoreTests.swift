import Foundation
import MemoriesFeature
import OnThisDayWidgetCore
import OnThisDayWidgetWriter
import PhotosCore
import WidgetKit
import XCTest

/// The sealed files of the On This Day widget in the iOS app: the file protection that the widget needs to read them
/// after the first unlock, the purge root, and which widget family may draw a photo.
final class MobileOnThisDayWidgetStoreTests: XCTestCase {
    /// Every widget file is written with `completeUntilFirstUserAuthentication`. The iOS Simulator reports no protection
    /// class for any file, so the test checks the options at the write itself, in the iOS build of the store.
    func testEveryWidgetFileIsWrittenWithTheProtectionUntilTheFirstUnlock() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "widget-protection-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent(OnThisDayWidgetLocation.folderName, isDirectory: true)
        let recorded = Recorder<Data.WritingOptions>()
        let store = OnThisDayWidgetStore(
            folder: OnThisDayWidgetFolder(url: folder, keychain: MemoryKeychainStore()),
            writeFile: { data, url, options in
                recorded.append(options)
                try data.write(to: url, options: options)
            })
        let day = DateInterval(start: Date(timeIntervalSince1970: 1_795_824_000), duration: 86_400)
        XCTAssertTrue(
            store.write(
                day: day, timeZone: TimeZone(identifier: "Europe/Vienna")!, hasMemories: true, hasEarlierPhotos: true,
                photos: [
                    OnThisDayWidgetStore.Photo(
                        yearsAgo: 1, uid: PhotoUID(volumeID: "v", nodeID: "a"), jpeg: Data(repeating: 1, count: 2_000)),
                    OnThisDayWidgetStore.Photo(
                        yearsAgo: 3, uid: PhotoUID(volumeID: "v", nodeID: "b"), jpeg: Data(repeating: 3, count: 2_000)),
                ],
                generation: store.newWriteGeneration()))

        XCTAssertEqual(recorded.values.count, 3, "two photos and the manifest")
        for options in recorded.values {
            XCTAssertTrue(options.contains(.completeFileProtectionUntilFirstUserAuthentication))
            XCTAssertTrue(options.contains(.atomic))
        }
    }

    /// The sign-out route on the app's own App Group folder: the store writes the folder after the owner mark, as the
    /// exporter does; the sign-out request wipes the preferences but keeps the mark; the default purge roots then hold
    /// the App Group folder; the purge removes it; and the signed-out exporter deletes the key and the mark, so the
    /// widget shows its off state.
    @MainActor
    func testTheSignOutPurgeRemovesTheWidgetFolderOfTheAppGroup() async throws {
        let folderURL = try XCTUnwrap(OnThisDayWidgetLocation.folder(), "the app must have its App Group container")
        defer { try? FileManager.default.removeItem(at: folderURL) }
        let suite = "widget-sign-out-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keychain = MemoryKeychainStore()
        let store = OnThisDayWidgetStore(folder: OnThisDayWidgetFolder(url: folderURL, keychain: keychain))
        defaults.set("owner", forKey: OnThisDayWidgetLocation.ownerDefaultsKey)
        let day = DateInterval(start: Calendar.current.startOfDay(for: .now), duration: 86_400)
        XCTAssertTrue(
            store.write(
                day: day, timeZone: .current, hasMemories: true, hasEarlierPhotos: true,
                photos: [
                    .init(yearsAgo: 1, uid: PhotoUID(volumeID: "v", nodeID: "a"), jpeg: Data(repeating: 1, count: 500))
                ],
                generation: store.newWriteGeneration()))

        BackupLocalDataPurge.requestPurgeOnSignOut(defaults: defaults, persistentDomainName: suite)
        let roots = BackupLocalDataPurge.localDataRoots(
            widgetFolder: OnThisDayWidgetLocation.writtenFolder(defaults: defaults))
        XCTAssertTrue(roots.contains(folderURL), "the purge finds the App Group folder after the wipe")
        XCTAssertTrue(BackupLocalDataPurge.purgeAllLocalAccountData(roots: [folderURL]).succeeded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folderURL.path))

        let exporter = OnThisDayWidgetExporter(
            store: store, defaults: defaults, thumbnail: { _ in nil }, reloadTimelines: {},
            observesSystemChanges: false)
        exporter.follow(timeline: nil, account: .signedOut)
        for _ in 0..<200 where defaults.string(forKey: OnThisDayWidgetLocation.ownerDefaultsKey) != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(defaults.string(forKey: OnThisDayWidgetLocation.ownerDefaultsKey))
        XCTAssertTrue(keychain.storedItems.isEmpty)
        XCTAssertEqual(store.folder.read(now: .now).content, .off)
    }

    /// Only the Home Screen families draw a photo; the Lock Screen families never do.
    func testOnlyTheHomeScreenFamiliesDrawAPhoto() {
        for family in [WidgetFamily.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge] {
            XCTAssertTrue(OnThisDayWidgetPresentation.Surface(family: family).drawsPhotos, "\(family)")
        }
        for family in [WidgetFamily.accessoryCircular, .accessoryRectangular, .accessoryInline] {
            XCTAssertEqual(OnThisDayWidgetPresentation.Surface(family: family), .lockScreen, "\(family)")
            XCTAssertFalse(OnThisDayWidgetPresentation.Surface(family: family).drawsPhotos, "\(family)")
        }
    }
}

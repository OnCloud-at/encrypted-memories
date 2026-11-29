import Foundation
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
                day: day, timeZone: TimeZone(identifier: "Europe/Vienna")!, hasMemories: true,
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

    /// The app has an App Group, so its local-data purge removes the widget folder by default, at sign-out too.
    func testTheDefaultLocalDataRootsHoldTheWidgetFolder() throws {
        let folder = try XCTUnwrap(OnThisDayWidgetLocation.folder(), "the app must have its App Group container")
        XCTAssertTrue(BackupLocalDataPurge.localDataRoots().contains(folder))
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

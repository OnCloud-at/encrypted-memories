import AppleSecurityCore
import CryptoKit
import Foundation
import MediaByteCache
import OnThisDayWidgetCore
import PhotosCore

/// The app's one writer of the sealed widget folder (`OnThisDayWidgetFolder` describes its layout).
///
/// Each write is excluded from backups and, on iOS, protected until the first unlock after a restart. Deleting the key
/// makes every file unreadable at once; `erase()` removes the files right after.
///
/// Each write takes a new generation right before it starts, and `erase()` advances the generation before it deletes, so
/// a delete and a write never interleave, and a write that holds an older token writes nothing. The order of writes
/// and deletes comes from the app's serial queue (`OnThisDayWidgetExporter`), not from this store.
public final class OnThisDayWidgetStore: @unchecked Sendable {
    /// Writes one file; tests record the options.
    public typealias FileWriter = @Sendable (Data, URL, Data.WritingOptions) throws -> Void

    /// One photo to store: its number of years, its identity (only for the link token, never stored) and its JPEG.
    public struct Photo: Equatable, Sendable {
        public let yearsAgo: Int
        public let uid: PhotoUID
        public let jpeg: Data
        public let photoCount: Int?

        public init(yearsAgo: Int, uid: PhotoUID, jpeg: Data, photoCount: Int? = nil) {
            self.yearsAgo = yearsAgo
            self.uid = uid
            self.jpeg = jpeg
            self.photoCount = photoCount
        }
    }

    public let folder: OnThisDayWidgetFolder
    private let writeFile: FileWriter
    private let generation = CacheWriterGeneration()

    public init(
        folder: OnThisDayWidgetFolder = OnThisDayWidgetFolder(),
        writeFile: @escaping FileWriter = { data, url, options in try data.write(to: url, options: options) }
    ) {
        self.folder = folder
        self.writeFile = writeFile
    }

    /// The write options of every file.
    public static var writingOptions: Data.WritingOptions { DeviceFileWriting.afterFirstUnlockOptions }

    /// A new generation for the next write. Every earlier token stops being current, so an older write that runs later
    /// writes nothing, and so does every write after a delete.
    public func newWriteGeneration() -> CacheWriterGeneration.Token { generation.invalidate() }

    /// Replaces the folder's content with `photos` for `day`. `hasEarlierPhotos` false says that the library has no
    /// photo from an earlier year. Returns false when nothing was written: the generation
    /// changed (a delete ran), there is no folder, or a file could not be written.
    ///
    /// The earlier photo files go first, so the folder stays within `OnThisDayWidgetLimits.maxFolderBytes` also while
    /// the write runs; until the new manifest lands, the earlier one names files that are gone and the widget shows
    /// fewer photos. A failed export can leave the widget with fewer photos, or the open-app text, until the next
    /// export succeeds. Beyond the six photos, a photo that does not fit is left out and the smaller ones after it stay.
    @discardableResult
    public func write(
        day: DateInterval, timeZone: TimeZone, hasMemories: Bool, hasEarlierPhotos: Bool, photos: [Photo],
        generation token: CacheWriterGeneration.Token
    ) -> Bool {
        write(generation: token) { url, keys in
            try self.removeFiles(in: url, except: [OnThisDayWidgetFolder.manifestName])
            var entries: [OnThisDayWidgetManifest.Photo] = []
            var bytes = 0
            for photo in photos.prefix(OnThisDayWidgetLimits.maxPhotos) {
                let name = UUID().uuidString.lowercased() + ".sealed"
                let sealed = try OnThisDayWidgetFolder.seal(photo.jpeg, name: name, keys: keys)
                // Room stays for the manifest; a photo that does not fit is skipped.
                guard bytes + sealed.count + Self.manifestReserve <= OnThisDayWidgetLimits.maxFolderBytes else {
                    continue
                }
                try self.store(sealed, at: url.appendingPathComponent(name))
                bytes += sealed.count
                entries.append(
                    .init(
                        yearsAgo: photo.yearsAgo, fileName: name,
                        linkToken: OnThisDayWidgetLink.token(for: photo.uid, keys: keys), photoCount: photo.photoCount))
            }
            return OnThisDayWidgetManifest(
                day: day, timeZoneIdentifier: timeZone.identifier, hasMemories: hasMemories,
                hasEarlierPhotos: hasEarlierPhotos, photos: entries)
        }
    }

    /// Marks the folder as preparing: the widget shows its placeholder until the first export of the day.
    @discardableResult
    public func writePreparing(generation token: CacheWriterGeneration.Token) -> Bool {
        write(generation: token) { url, _ in
            try self.removeFiles(in: url, except: [OnThisDayWidgetFolder.manifestName])
            return .preparing
        }
    }

    /// True when a key or a folder exists, or when the Keychain cannot tell. `includingFolder` false looks at the key
    /// only and leaves the folder alone.
    public func hasContent(includingFolder: Bool = true) -> Bool {
        if includingFolder, let url = folder.url, FileManager.default.fileExists(atPath: url.path) { return true }
        do { return try folder.storedKeys() != nil } catch { return true }
    }

    /// Deletes the key and the folder. A write that started before returns false. Returns false when the key or a
    /// file is still there. `includingFolder` false deletes the key only and leaves the folder alone.
    @discardableResult
    public func erase(includingFolder: Bool = true) -> Bool {
        generation.invalidateAndPerform {
            var erased = true
            do { try folder.keychain.removeData(for: OnThisDayWidgetFolder.keyItem) } catch { erased = false }
            if includingFolder, let url = folder.url {
                do {
                    if FileManager.default.fileExists(atPath: url.path) {
                        try FileManager.default.removeItem(at: url)
                    }
                } catch {
                    erased = false
                }
            }
            return erased
        }.result
    }

    // MARK: Files

    /// Room kept for the sealed manifest of six photos.
    static let manifestReserve = 4_096

    /// Runs `body` for the current generation with the folder and the keys, then writes the manifest that it returns.
    private func write(
        generation token: CacheWriterGeneration.Token,
        _ body: (URL, OnThisDayWidgetFolder.Keys) throws -> OnThisDayWidgetManifest
    ) -> Bool {
        guard let url = folder.url else { return false }
        return generation.performIfCurrent(token) {
            do {
                let keys = try storedOrNewKeys()
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                try DeviceFileWriting.excludeFromBackup(url)
                let manifest = try body(url, keys)
                let sealed = try OnThisDayWidgetFolder.seal(
                    JSONEncoder().encode(manifest), name: OnThisDayWidgetFolder.manifestName, keys: keys)
                try store(sealed, at: url.appendingPathComponent(OnThisDayWidgetFolder.manifestName))
                return true
            } catch {
                return false
            }
        } ?? false
    }

    private func store(_ data: Data, at url: URL) throws {
        try writeFile(data, url, Self.writingOptions)
        try DeviceFileWriting.excludeFromBackup(url)
    }

    private func removeFiles(in folder: URL, except kept: Set<String>) throws {
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) where !kept.contains(name) {
            try FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    private func storedOrNewKeys() throws -> OnThisDayWidgetFolder.Keys {
        let fresh = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let stored = try folder.keychain.dataOrInsert(fresh, for: OnThisDayWidgetFolder.keyItem)
        return OnThisDayWidgetFolder.Keys(widgetKey: SymmetricKey(data: stored))
    }
}

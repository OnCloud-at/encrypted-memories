import AppleSecurityCore
import CryptoKit
import Foundation
import PhotosCore

/// The sealed widget folder in the App Group container, as the widget reads it: its layout, its key and its cipher.
/// The app's writer (`OnThisDayWidgetStore` in OnThisDayWidgetWriter) uses the same layout.
///
/// Every file is ciphertext of the thumbnail cache's cipher under a key derived from a random key that only this
/// device keeps, in the Keychain with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, shared with the widget
/// through the App Group. The cipher binds each file to its name, so a file renamed or copied under another name does
/// not open.
public struct OnThisDayWidgetFolder: Sendable {
    /// Reads one file; tests count the reads.
    public typealias FileReader = @Sendable (URL) throws -> Data

    public static let manifestName = "manifest.sealed"
    public static let keyItem = AppleKeychainItem(
        service: OnThisDayWidgetLocation.keychainService, account: "on-this-day",
        accessibility: .afterFirstUnlockThisDeviceOnly, accessGroup: OnThisDayWidgetLocation.appGroupIdentifier)

    /// The folder; nil when the group container cannot be found, then nothing is read. On iOS that is a process without
    /// the App Group; on macOS the system returns a URL also without it, and the read fails later, at the Keychain or
    /// the file. It is found at each use, never when the folder value is made, so a process looks up the group
    /// container only when it reads or writes the folder.
    public var url: URL? { resolveURL() }
    public let keychain: any AppleKeychainStoring
    private let resolveURL: @Sendable () -> URL?
    private let readFile: FileReader

    public init(
        url: URL?,
        keychain: any AppleKeychainStoring = SystemAppleKeychainStore(),
        readFile: @escaping FileReader = { try Data(contentsOf: $0) }
    ) {
        self.init(resolvingURL: { url }, keychain: keychain, readFile: readFile)
    }

    /// The folder that `resolvingURL` finds at each use; by default the folder in this process's App Group container.
    public init(
        resolvingURL: @escaping @Sendable () -> URL? = { OnThisDayWidgetLocation.folder() },
        keychain: any AppleKeychainStoring = SystemAppleKeychainStore(),
        readFile: @escaping FileReader = { try Data(contentsOf: $0) }
    ) {
        self.resolveURL = resolvingURL
        self.keychain = keychain
        self.readFile = readFile
    }

    /// What the widget shows at `now` in `timeZone`, the end of the stored day, and whether the Keychain read failed
    /// with another status than `errSecInteractionNotAllowed`.
    ///
    /// - No key and no manifest: `.off`. A Keychain that answers `errSecInteractionNotAllowed`, or a manifest that
    ///   exists but cannot be read (before the first unlock after a restart): `.locked`. Any other Keychain error, for
    ///   example a missing entitlement: `.preparing` with `keychainFailed`. A key without a manifest, a manifest without
    ///   a key, a manifest that does not open, and the "preparing" manifest: `.preparing`. Neither is ever `.off`.
    /// - A manifest of today: today's photos, or `.noMemories` (`.noEarlierPhotos` when the library has no photo from an
    ///   earlier year). A manifest of another day (earlier, later, or of another
    ///   time zone): that day's photos as `.otherDayPhotos`, with no day limit, until the app writes the folder again.
    ///   Without a photo that opens, both show `.openApp`.
    /// - `includePhotos` false reads the manifest only and no photo file: the Lock Screen families get the years, or
    ///   the capture dates.
    /// - `calendar` gives each photo its capture day, in the stored day's time zone.
    public func read(
        now: Date, timeZone: TimeZone = .current, calendar: Calendar = .current, includePhotos: Bool = true
    ) -> (content: OnThisDayWidgetContent, validUntil: Date?, keychainFailed: Bool) {
        guard let url else { return (.off, nil, false) }
        let manifestURL = url.appendingPathComponent(Self.manifestName)
        let keys: Keys
        do {
            guard let stored = try storedKeys() else {
                // No key: the widget is off, unless a manifest is still there, which a delete in progress removes.
                return (FileManager.default.fileExists(atPath: manifestURL.path) ? .preparing : .off, nil, false)
            }
            keys = stored
        } catch let error as AppleSecurityError where error.status == errSecInteractionNotAllowed {
            return (.locked, nil, false)
        } catch {
            return (.preparing, nil, true)
        }
        let stored = read(
            in: url, keys: keys, now: now, timeZone: timeZone, calendar: calendar, includePhotos: includePhotos)
        return (stored.content, stored.validUntil, false)
    }

    /// The content of the folder at `url` under `keys`.
    private func read(
        in url: URL, keys: Keys, now: Date, timeZone: TimeZone, calendar: Calendar, includePhotos: Bool
    ) -> (content: OnThisDayWidgetContent, validUntil: Date?) {
        let manifestURL = url.appendingPathComponent(Self.manifestName)
        let blob: Data
        do {
            blob = try readFile(manifestURL)
        } catch {
            // A manifest that exists but cannot be read yet is protected until the first unlock; a missing one means
            // the widget was turned on and the app has not written yet.
            return (FileManager.default.fileExists(atPath: manifestURL.path) ? .locked : .preparing, nil)
        }
        guard let plain = Self.open(blob, name: Self.manifestName, keys: keys),
            let manifest = try? JSONDecoder().decode(OnThisDayWidgetManifest.self, from: plain)
        else { return (.preparing, nil) }
        if manifest.isPreparing { return (.preparing, nil) }
        guard manifest.version == OnThisDayWidgetManifest.currentVersion else { return (.openApp, nil) }
        let isToday = manifest.isValid(at: now, timeZone: timeZone)
        if isToday, !manifest.hasMemories {
            // A manifest without the field reads as a library with earlier photos.
            return (manifest.hasEarlierPhotos == false ? .noEarlierPhotos : .noMemories, manifest.validUntil)
        }
        var dayCalendar = calendar
        dayCalendar.timeZone = TimeZone(identifier: manifest.timeZoneIdentifier) ?? timeZone
        // At most `maxPhotos`, also when a manifest names more: a timeline holds no more bitmaps than that.
        let photos = manifest.photos.prefix(OnThisDayWidgetLimits.maxPhotos).compactMap {
            entry -> OnThisDayWidgetPhoto? in
            let captureDay = OnThisDayWidgetCaptureDay(
                storedDay: manifest.validFrom, yearsAgo: entry.yearsAgo, calendar: dayCalendar)
            guard includePhotos else {
                return OnThisDayWidgetPhoto(
                    yearsAgo: entry.yearsAgo, jpeg: nil, captureDay: captureDay, photoCount: entry.photoCount)
            }
            guard let blob = try? readFile(url.appendingPathComponent(entry.fileName)),
                let jpeg = Self.open(blob, name: entry.fileName, keys: keys)
            else { return nil }
            return OnThisDayWidgetPhoto(
                yearsAgo: entry.yearsAgo, jpeg: jpeg, linkToken: entry.linkToken, captureDay: captureDay,
                photoCount: entry.photoCount)
        }
        if photos.isEmpty { return (.openApp, isToday ? manifest.validUntil : nil) }
        // The photos of another day stay, with their capture date, until the app writes the folder again.
        return isToday ? (.photos(photos), manifest.validUntil) : (.otherDayPhotos(photos), nil)
    }

    /// The two keys derived from the stored widget key with HKDF-SHA256: one seals the files, the other makes the link
    /// tokens, so no key serves two algorithms. Deleting the stored key makes both unusable.
    public struct Keys: Sendable {
        let seal: SymmetricKey
        let link: SymmetricKey

        public init(widgetKey: SymmetricKey) {
            seal = Self.derive(from: widgetKey, label: "seal")
            link = Self.derive(from: widgetKey, label: "link")
        }

        private static func derive(from key: SymmetricKey, label: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: key, info: Data(label.utf8), outputByteCount: 32)
        }
    }

    /// The keys of the stored widget key; nil when there is none. Throws when the Keychain cannot answer, for example
    /// before the first unlock after a restart.
    public func storedKeys() throws -> Keys? {
        try keychain.data(for: Self.keyItem).map { Keys(widgetKey: SymmetricKey(data: $0)) }
    }

    // MARK: Cipher

    private static func cipher(_ key: SymmetricKey) -> SecureBlobCipher {
        SecureBlobCipher(key: key, namespace: "on-this-day-widget", accountUID: "device", derivative: "widget")
    }

    private static func fileUID(_ name: String) -> PhotoUID { PhotoUID(volumeID: "widget", nodeID: name) }

    public static func seal(_ data: Data, name: String, keys: Keys) throws -> Data {
        try cipher(keys.seal).seal(data, uid: fileUID(name))
    }

    public static func open(_ blob: Data, name: String, keys: Keys) -> Data? {
        cipher(keys.seal).open(blob, uid: fileUID(name))
    }
}

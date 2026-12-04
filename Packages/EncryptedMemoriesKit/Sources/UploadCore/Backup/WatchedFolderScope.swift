import Foundation

/// The watched folders as a returned file sees them: the folders the app can read now, and every
/// folder the person registered, readable or not.
public struct WatchedFolderScope: Sendable, Equatable {
    /// Where one returned watched file lies.
    public enum Location: Sendable, Equatable {
        /// The file lies in a watched folder that the app can read now.
        case readable(URL)
        /// No registered folder holds the file: the folder it came from is no longer watched.
        case outside
        /// The file may lie in a registered folder that the app cannot read now, for example a
        /// folder that needs a new bookmark, or every folder after the folder backup shut down.
        case unavailable
    }

    /// Root paths of the folders the app can read now, each with a trailing slash.
    private let readableRoots: [String]
    /// Root paths of every registered folder, each with a trailing slash. Nil when a registered
    /// folder has no known path or the registry is not loaded, so no path is proven outside.
    let registeredRoots: [String]?
    /// The recorded volumes of each readable root that has one (`WatchedFolder.volume`), by root (#1628). Two folders
    /// that the app holds at one root keep both: the root is read only on a volume that each of them recorded.
    private let readableVolumes: [String: Set<String>]

    /// No folder is readable and no folder is known.
    public static let unavailable = WatchedFolderScope(readableRoots: [], registeredRoots: nil, readableVolumes: [:])

    /// `registered` holds the path of every registered folder, or nil when the registry could not
    /// be read. A path that is not absolute marks a folder whose location is unknown. `volumes` gives the recorded
    /// volume of a readable folder, by its URL in `readable`; a folder without one is read wherever its path is.
    public init(readable: [URL], registered: [String]?, volumes: [URL: String] = [:]) {
        self.init(readable: readable, registered: registered, recordedVolumes: volumes.map { ($0.key, $0.value) })
    }

    /// `recordedVolumes` gives each recorded volume of a readable folder with its URL in `readable`; one URL may come
    /// more than once.
    init(readable: [URL], registered: [String]?, recordedVolumes: [(URL, String)]) {
        var registeredRoots: [String]?
        if let registered, registered.allSatisfy({ $0.hasPrefix("/") }) {
            registeredRoots = registered.map(Self.root)
        }
        self.init(
            readableRoots: readable.map { Self.root($0.path) }, registeredRoots: registeredRoots,
            readableVolumes: recordedVolumes.reduce(into: [:]) { volumes, recorded in
                volumes[Self.root(recorded.0.path), default: []].insert(recorded.1)
            })
    }

    /// The registered folder bookmarks in a stored value. Only a saved list is known; the app saves an empty list
    /// when the person removes the last folder. No stored value, for example after the settings were reset, and a
    /// value of another type give nil, so no registered folder is known (#1583).
    public static func registeredBookmarks(storedValue: Any?) -> [Data]? {
        storedValue as? [Data]
    }

    private init(readableRoots: [String], registeredRoots: [String]?, readableVolumes: [String: Set<String>]) {
        self.readableRoots = readableRoots
        self.registeredRoots = registeredRoots
        self.readableVolumes = readableVolumes
    }

    /// The file behind a path, when it lies in a folder the app can read now. `volumeAt` reads the volume that holds a
    /// root now, nil when it cannot be read: a folder with a recorded volume is read only on it (#1628).
    public func readableURL(forPath path: String, volumeAt: (String) -> String? = { _ in nil }) -> URL? {
        guard readableRoots.contains(where: { path.hasPrefix($0) && isOnRecordedVolume($0, volumeAt: volumeAt) })
        else { return nil }
        return URL(fileURLWithPath: path)
    }

    /// Only a path outside every known registered folder counts as outside. A path in a readable folder whose path is
    /// on another volume now is unavailable, never outside (#1628).
    public func location(ofPath path: String, volumeAt: (String) -> String? = { _ in nil }) -> Location {
        if let url = readableURL(forPath: path, volumeAt: volumeAt) { return .readable(url) }
        if readableRoots.contains(where: { path.hasPrefix($0) }) { return .unavailable }
        guard let registeredRoots else { return .unavailable }
        return registeredRoots.contains(where: { path.hasPrefix($0) }) ? .unavailable : .outside
    }

    /// The folder files that a backup pass may claim now (#1583). `rootExists` tells whether a readable folder is still
    /// there; a drive that went away leaves its folder readable in the scope until the next folder scan. `volumeAt`
    /// reads the volume that holds a root now, nil when it cannot be read: a folder with a recorded volume is there
    /// only on that volume, so another drive mounted at its path in the meantime is not read (#1628).
    public func claimFilter(
        rootExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        volumeAt: (String) -> String? = { _ in nil }
    ) -> BackupFileClaimFilter {
        BackupFileClaimFilter(
            presentRoots: readableRoots.filter { root in
                rootExists(root) && isOnRecordedVolume(root, volumeAt: volumeAt)
            },
            readableRoots: readableRoots, registeredRoots: registeredRoots)
    }

    /// True when the volume at `root` now is each volume that a folder held there recorded; always for a root without
    /// one. Two folders at one root that recorded different volumes admit no volume.
    private func isOnRecordedVolume(_ root: String, volumeAt: (String) -> String?) -> Bool {
        guard let recorded = readableVolumes[root] else { return true }
        let current = volumeAt(root)
        return recorded.allSatisfy { WatchedFolderVolume.admits(recorded: $0, current: current) }
    }

    private static func root(_ path: String) -> String {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        return standardized.hasSuffix("/") ? standardized : standardized + "/"
    }
}

/// The volume that holds a watched folder: its persistent UUID (`URLResourceKey.volumeUUIDStringKey`, #1628). Two
/// drives with the same name and folder path can take turns at one mount point, for example two camera cards; the path
/// alone cannot tell them apart. The Mac app records the volume of a folder when it first starts the access to it and
/// saves it beside the bookmark. `volumeIdentifierKey` is not persistent across system restarts (NSURL.h), so a saved
/// value of it would differ after each restart.
public enum WatchedFolderVolume {
    /// True when a folder may be read on the volume `current` that holds its path now: always while no volume is
    /// recorded for it (a list that an older version saved, or a volume without a persistent UUID), else only on the
    /// recorded volume. A volume that cannot be read now (nil) is not the recorded one.
    public static func admits(recorded: String?, current: @autoclosure () -> String?) -> Bool {
        guard let recorded else { return true }
        return current() == recorded
    }
}

/// The folder files that a backup pass may claim: a file in a readable folder that is still there, on its recorded
/// volume (#1628), and a file that no registered folder holds. Every other folder file may lie in a folder that the app
/// cannot reach now, for example on a drive that is not mounted: it stays unclaimed and unchanged until its folder is
/// back (#1583). The claim in SQL mirrors `admits(path:)`, and `FileBackupResourceResolver` refuses exactly the files
/// that it does not admit. With nested folders, any readable folder that holds the path and is still there admits it.
/// Other source kinds are not affected.
public struct BackupFileClaimFilter: Sendable, Equatable {
    /// Readable roots that exist now, each with a trailing slash.
    let presentRoots: [String]
    /// Every readable root, also one whose folder went away.
    let readableRoots: [String]
    /// Nil when no path is proven outside the registered folders.
    let registeredRoots: [String]?

    /// True when a backup pass may claim the folder file at `path`.
    public func admits(path: String) -> Bool {
        if presentRoots.contains(where: { path.hasPrefix($0) }) { return true }
        guard let registeredRoots, !readableRoots.contains(where: { path.hasPrefix($0) }) else { return false }
        return !registeredRoots.contains(where: { path.hasPrefix($0) })
    }
}

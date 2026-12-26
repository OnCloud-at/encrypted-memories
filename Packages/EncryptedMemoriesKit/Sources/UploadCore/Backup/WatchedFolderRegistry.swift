import Foundation

/// One folder that the person chose to keep backed up, as the app last resolved its security-scoped bookmark.
public struct WatchedFolder: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var bookmark: Data
    /// The path of the folder, or nil while its bookmark does not resolve, for example on a drive that is not mounted.
    public var path: String?
    /// True while the bookmark does not resolve cleanly: the app does not read the folder.
    public var needsRenewal: Bool
    /// Paths that the folder had before, for example the path its bookmark recorded before its drive was mounted under
    /// another name ("Drive 1"), oldest first. Its rows from then keep that path. While the folder is registered, none of
    /// them counts as outside and none is read; they leave the queue when the person removes the folder (#1583). The app
    /// saves them with the folder list (`WatchedFolderRegistry.pathsToSave`) and keeps the newest
    /// `WatchedFolderRegistry.formerPathLimit`.
    public var formerPaths: [String]
    /// True while the last resolution of the bookmark failed, for example because its drive is not mounted; false while
    /// it resolved, also to a stale bookmark.
    public var isDisconnected: Bool
    /// The path that the bookmark recorded, also while its drive is not mounted.
    public var recordedPath: String?
    /// The volume that held the folder when the app first started its access (`WatchedFolderVolume`, #1628), nil until
    /// then: in a list that an older version saved, for a folder that the person just added, and on a volume without a
    /// persistent UUID. The app saves it beside the bookmark (`WatchedFolderRegistry.volumesToSave`).
    public var volume: String?
    /// The volume that the app found at the folder's path at its last access start while it is not `volume`, for example
    /// after a move to a new Mac, a restore or a format (#1643). The person may use it for the folder. Not saved.
    public var connectedVolume: String?
    /// True while another registered folder holds the folder's location, so the folder waits
    /// (`WatchedFolderScope.admitsScan`, #1641); `waitReason` says why. Not saved.
    public var waitsForOtherFolder: Bool
    /// Why the folder waits while `waitsForOtherFolder` holds (#1643): what the other folders that hold its location
    /// do now, so the line says what is true and what helps. Not saved.
    public var waitReason: WatchedFolderWaitReason

    public init(
        id: UUID = UUID(), bookmark: Data, path: String?, needsRenewal: Bool, formerPaths: [String] = [],
        isDisconnected: Bool = false, recordedPath: String? = nil, volume: String? = nil,
        connectedVolume: String? = nil, waitsForOtherFolder: Bool = false,
        waitReason: WatchedFolderWaitReason = .otherFolderAway
    ) {
        self.id = id
        self.bookmark = bookmark
        self.path = path
        self.needsRenewal = needsRenewal
        self.formerPaths = formerPaths
        self.isDisconnected = isDisconnected
        self.recordedPath = recordedPath
        self.volume = volume
        self.connectedVolume = connectedVolume
        self.waitsForOtherFolder = waitsForOtherFolder
        self.waitReason = waitReason
    }

    /// True when the app may read the folder on the volume `current` that holds its path now, nil when that volume
    /// cannot be read. Another drive at its path is not the folder: it counts as not connected (#1628).
    public func admits(volume current: @autoclosure () -> String?) -> Bool {
        WatchedFolderVolume.admits(recorded: volume, current: current())
    }

    /// The path of the folder for the scope. "?" is no absolute path, so `WatchedFolderScope` treats the folder as one
    /// whose location is unknown: none of its rows count as outside or as deleted.
    public var displayPath: String { path ?? "?" }

    /// The path that the folder list shows: the current path, or else the last path that the app knows for the folder
    /// (the newest saved path, then the path that the bookmark recorded), or else "?".
    public var shownPath: String { path ?? formerPaths.last ?? recordedPath ?? "?" }

    /// The line that the folder list shows under the folder, nil while the app reads the folder.
    /// The first that holds: a bookmark that needs renewal, another drive to use, a wait for another folder. Another
    /// drive wins over a wait: using it never releases a location that another folder holds (#1641), and the folder
    /// then waits.
    public var notice: WatchedFolderNotice? {
        if needsRenewal { return isDisconnected ? .driveNotConnected : .mustBeAddedAgain }
        if connectedVolume != nil { return .otherDriveConnected }
        guard waitsForOtherFolder else { return nil }
        switch waitReason {
        case .otherFolderAway: return .waitsForOtherFolder
        case .otherFolderOffersDrive: return .waitsForOtherFolderToUseDrive
        case .otherFolderAlsoHoldsLocation: return .waitsForOtherFolderHoldingLocation
        }
    }
}

/// Why the app does not read a registered folder, as the folder list tells the person.
public enum WatchedFolderNotice: Sendable, Equatable {
    /// The bookmark did not resolve, for example because the drive is not connected. The folder is read again once the
    /// bookmark resolves.
    case driveNotConnected
    /// The bookmark resolved, but the app may not read the folder with it: the person adds the folder again.
    case mustBeAddedAgain
    /// Another drive than the folder's own one is connected at the folder's path (#1643). The person may use it for the
    /// folder (`WatchedFolderRegistry.useConnectedDrive(for:)`).
    case otherDriveConnected
    /// Another registered folder whose drive is not there holds the folder's path, so the folder waits (#1641).
    case waitsForOtherFolder
    /// The folder waits for another folder that offers the drive connected at the shared location, for example a
    /// watched folder inside this one on the same disk with a new UUID (#1643). That folder's "Use This Drive…" can end
    /// the wait, if that drive holds its photos.
    case waitsForOtherFolderToUseDrive
    /// The folder waits for another folder that also holds its location, for example a folder that moved to another
    /// path and keeps the location as an earlier one (#1641, #1643): removing the other folder frees it.
    case waitsForOtherFolderHoldingLocation
}

extension WatchedFolderNotice {
    /// True for each line of a folder that waits for another folder (#1641, #1643).
    public var isWait: Bool {
        switch self {
        case .waitsForOtherFolder, .waitsForOtherFolderToUseDrive, .waitsForOtherFolderHoldingLocation: true
        case .driveNotConnected, .mustBeAddedAgain, .otherDriveConnected: false
        }
    }
}

/// What the other folders that hold a waiting folder's location do now (#1643). With several of them, each statement
/// holds for every one, and removing one frees the location only when it was the last one there.
public enum WatchedFolderWaitReason: Sendable, Equatable {
    /// Each of them shows "Drive not connected", and the location is the path that its row shows. Removing them frees
    /// the location; connecting a drive does not always, because the drive can mount under another name.
    case otherFolderAway
    /// Each of them shows the offer, the location is its current path, the drive there is the drive that it offers,
    /// and no other folder at that path owns that drive. Its "Use This Drive…" can end the wait, but only the person knows
    /// whether that drive holds its photos. With several of them, each one needs it.
    case otherFolderOffersDrive
    /// Any other case, for example a folder that moved to another path and holds the location as an earlier one, or
    /// two folders that wait for each other: removing the other folders frees the location.
    case otherFolderAlsoHoldsLocation
}

/// What the app learned when it resolved one bookmark.
public enum WatchedFolderBookmarkResolution: Sendable, Equatable {
    /// The bookmark resolved to the folder at `path`. A stale bookmark needs a new one: the person adds the folder
    /// again.
    case resolved(path: String, isStale: Bool)
    /// The bookmark did not resolve, for example because its drive is not mounted.
    case unresolved

    /// The scan of a pass could not use the bookmark: `resolvedPath` is the path that it resolved to, nil when it did
    /// not resolve. A bookmark that resolved but was stale, or whose folder the app may not open, needs a new one.
    public static func afterFailedAccess(resolvedPath: String?) -> Self {
        resolvedPath.map { .resolved(path: $0, isStale: true) } ?? .unresolved
    }

    /// The scan could not read the folder at `rootPath` itself: a missing folder is one whose drive went away, and a
    /// folder that the app may not read needs a new bookmark.
    public static func afterRootReadFailure(_ failure: FolderEnumerationError.FailureClass, rootPath: String) -> Self {
        failure == .missing ? .unresolved : .resolved(path: rootPath, isStale: true)
    }
}

/// The registered watched folders and the rule that turns bookmark resolutions into them (#1583). The Mac app owns the
/// bookmark calls and passes their results in; this type decides the folder list and the scope. `lastKnownPath` gives
/// the path that a bookmark recorded, also while its drive is not mounted.
public struct WatchedFolderRegistry: Sendable, Equatable {
    /// The most earlier paths that one folder keeps besides the path that its bookmark recorded, which it always keeps;
    /// an older one leaves first.
    public static let formerPathLimit = 8

    public private(set) var folders: [WatchedFolder]
    /// False while the saved folder list is missing or could not be read.
    private var listIsKnown: Bool
    /// True from a launch that found the saved paths damaged until the app saved them again.
    private var savedPathsAreDamaged: Bool
    /// False while the saved folder list is missing or could not be read, and while the saved paths of its folders could
    /// not be read and were not saved again (`pathsWereSaved()`): then no folder is known. Adding or removing a folder
    /// makes the list known, but not its lost paths.
    public var isKnown: Bool { listIsKnown && !savedPathsAreDamaged }

    /// `savedBookmarks` is the saved folder list, nil when it is missing or damaged. `savedPaths` is the saved value of
    /// `pathsToSave`: each saved path of a folder counts as an earlier one until its bookmark resolves to it again. A
    /// list that the app saved before it kept the paths has none, and a value of another type is damaged.
    /// `savedVolumes` is the saved value of `volumesToSave`. A list that the app saved before it kept the volumes has
    /// none, and a value of another type counts as none: each folder then records its volume at its next access, and
    /// is read wherever its path is until then (#1628).
    public init(
        savedBookmarks: [Data]?,
        savedPaths: Any? = nil,
        savedVolumes: Any? = nil,
        resolve: (Data) -> WatchedFolderBookmarkResolution,
        lastKnownPath: (Data) -> String? = { _ in nil }
    ) {
        let saved: [String: [String]]? = savedPaths == nil ? [:] : savedPaths as? [String: [String]]
        let volumes = savedVolumes as? [String: String] ?? [:]
        listIsKnown = savedBookmarks != nil
        savedPathsAreDamaged = saved == nil
        var resolvedIDs: Set<WatchedFolder.ID> = []
        folders = (savedBookmarks ?? []).map { bookmark in
            // The last saved path is the one the folder had then; it is no earlier path yet, so it takes no place of the
            // limit until the bookmark resolves elsewhere.
            let paths = saved?[Self.pathKey(of: bookmark)] ?? []
            var folder = WatchedFolder(
                bookmark: bookmark, path: nil, needsRenewal: true,
                formerPaths: Self.formerPaths(
                    paths, besides: nil, keeping: [lastKnownPath(bookmark), paths.last].compactMap { $0 }),
                volume: volumes[Self.pathKey(of: bookmark)])
            let resolution = resolve(bookmark)
            if case .resolved = resolution { resolvedIDs.insert(folder.id) }
            Self.update(&folder, with: resolution, lastKnownPath: lastKnownPath)
            return folder
        }
        mergeFolders(withTheSamePathAmong: resolvedIDs, lastKnownPath: lastKnownPath)
        sort()
    }

    /// The app saved `bookmarks` and `pathsToSave`: saved paths that were damaged at launch are replaced, so the list is
    /// known again once it is known otherwise.
    public mutating func pathsWereSaved() {
        savedPathsAreDamaged = false
    }

    /// True when the saved values of this list differ from those of `before`: its bookmarks or its paths. The app saves
    /// the list, its volumes included, after each change for which this holds.
    public func needsSaving(since before: WatchedFolderRegistry) -> Bool {
        bookmarks != before.bookmarks || pathsToSave != before.pathsToSave
    }

    /// True when only the volumes differ from those of `before` (#1628). The app then saves only `volumesToSave`:
    /// saving the whole list would also replace saved paths that a launch found damaged (`pathsWereSaved()`), and the
    /// next reconcile would remove the rows of the paths that only the damaged value held.
    public func onlyVolumesNeedSaving(since before: WatchedFolderRegistry) -> Bool {
        !needsSaving(since: before) && volumesToSave != before.volumesToSave
    }

    /// The changes of the folder access that the app holds, given the path of each held access: it stops each access
    /// whose folder is no longer readable or now has another path, and starts one for each readable folder without an
    /// access, also for a folder whose access it stops now. So the readable scope always lists the readable folders at
    /// their current paths, also after a drive came back under another name.
    public func accessChanges(
        holding held: [WatchedFolder.ID: String]
    ) -> (stop: Set<WatchedFolder.ID>, start: [WatchedFolder]) {
        let readable = Dictionary(
            uniqueKeysWithValues: readableFolders.compactMap { folder in folder.path.map { (folder.id, $0) } })
        let stop = Set(held.filter { readable[$0.key] != $0.value }.keys)
        let start = readableFolders.filter { held[$0.id] == nil || stop.contains($0.id) }
        return (stop, start)
    }

    /// The bookmarks to save.
    public var bookmarks: [Data] { folders.map(\.bookmark) }

    /// The paths to save beside the bookmarks: a property list that maps the Base64 text of a bookmark to every path of
    /// its folder, the current one last. After a relaunch the current path counts as an earlier one too, should the
    /// bookmark then resolve to another path, so the rows from now keep a registered path. A folder without a path has
    /// no entry.
    public var pathsToSave: [String: [String]] {
        folders.reduce(into: [:]) { saved, folder in
            let paths = folder.formerPaths + [folder.path].compactMap { $0 }
            if !paths.isEmpty { saved[Self.pathKey(of: folder.bookmark)] = paths }
        }
    }

    /// The volumes to save beside the bookmarks: a property list that maps the Base64 text of a bookmark to the volume
    /// of its folder (#1628). A folder without a recorded volume has no entry.
    public var volumesToSave: [String: String] {
        folders.reduce(into: [:]) { saved, folder in
            if let volume = folder.volume { saved[Self.pathKey(of: folder.bookmark)] = volume }
        }
    }

    /// The person confirmed that the drive at the folder's path now holds the folder (#1643): that drive becomes the
    /// folder's volume, and the folder's files, also the ones that wait for its earlier drive, are read there from now
    /// on. The app saves only the volumes (`onlyVolumesNeedSaving(since:)`). Returns false when no other drive was found
    /// at the folder's last access start.
    ///
    /// `expected` is the drive that the person was asked about, and `current` the drive at the folder's path now, read
    /// again when the person confirms, nil when it cannot be read. The folder uses the drive only while both are the
    /// drive that the folder offers. Otherwise nothing is used, and the offer follows `current` (`admit(volume:of:)`):
    /// the person was asked about another drive than the one that is connected now.
    public mutating func useConnectedDrive(for id: WatchedFolder.ID, expected: String, current: String?) -> Bool {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return false }
        guard folders[index].connectedVolume == expected, current == expected,
            !isOwnedByAnotherFolder(expected, at: index)
        else {
            // Only a folder with a recorded volume has an offer to follow; this never records a volume. The row shows
            // what is there now, as a scan would: the offer, nothing for the folder's own drive, or "Drive not
            // connected".
            if folders[index].volume != nil { _ = noteVolumeForScan(current, of: id) }
            return false
        }
        folders[index].volume = expected
        folders[index].connectedVolume = nil
        return true
    }

    /// True when another registered folder recorded `volume` at the same location as the folder at `index`: the same
    /// current path, compared exactly (#1643). That drive is the other folder's own drive. Two folders at different
    /// paths may share a drive, for example two folders on one disk that got a new UUID together; a folder inside
    /// another one is not at the same location.
    private func isOwnedByAnotherFolder(_ volume: String, at index: Int) -> Bool {
        let folder = folders[index]
        return folders.contains { $0.id != folder.id && $0.volume == volume && $0.displayPath == folder.displayPath }
    }

    /// The paths that may hold rows of the folder `id`: its current path and its earlier paths (#1643).
    public func paths(of id: WatchedFolder.ID) -> [String] {
        guard let folder = folders.first(where: { $0.id == id }) else { return [] }
        return ([folder.displayPath] + folder.formerPaths).filter { $0.hasPrefix("/") }
    }

    /// True while a folder offers another drive or waits for another folder (#1643): the backup then needs the
    /// person's attention and never reads as complete.
    public var needsAttention: Bool {
        folders.contains { $0.notice == .otherDriveConnected || $0.notice?.isWait == true }
    }

    /// The scan of a pass found the volume `current` at the path of the folder `id` (#1643), nil when it cannot be read.
    /// Returns true when the scan may read the folder. On the folder's own drive, an earlier offer goes away. Another
    /// drive that no other folder recorded is offered (`admit(volume:of:)`). A volume that cannot be read, and another
    /// folder's own drive, mean that the folder's drive is not connected.
    public mutating func noteVolumeForScan(_ current: String?, of id: WatchedFolder.ID) -> Bool {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return false }
        if admit(volume: current, of: id) { return true }
        if folders[index].connectedVolume == nil {
            Self.update(&folders[index], with: .unresolved, lastKnownPath: { _ in nil })
        }
        return false
    }

    /// Marks each folder of `held` (the folders whose access the app holds, at their URLs) that waits because another
    /// registered folder holds its path (`WatchedFolderScope.admitsScan`, #1641), and clears the mark of every other
    /// folder. Returns true when a mark changed.
    @discardableResult
    public mutating func noteWaitingFolders(
        held: [WatchedFolder.ID: URL], rootExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        volumeAt: (String) -> String? = { _ in nil }
    ) -> Bool {
        let scope = scope(readable: held)
        // Only a folder whose own drive is at its path waits for another folder. Another drive at its path is the
        // offer's case (`admit(volume:of:)`), never a wait.
        var waiting: [WatchedFolder.ID: WatchedFolderWaitReason] = [:]
        for (id, url) in held where folders.first(where: { $0.id == id })?.admits(volume: volumeAt(url.path)) == true {
            let roots = Set(scope.blockingRoots(ofFolderAt: url.path, rootExists: rootExists, volumeAt: volumeAt))
            guard !roots.isEmpty else { continue }
            // The other folders that hold a blocked root, and what the line can say about them: each one is away at
            // the location that its row shows, or each one offers, at its current path, the drive that is there, or
            // else they hold the location in some other way.
            let blockers = folders.filter { other in
                other.id != id && paths(of: other.id).contains { roots.contains(WatchedFolderScope.root($0)) }
            }
            // No other folder holds the location: no line can name one. The scan still skips the folder, and the
            // backup needs attention after the pass.
            guard !blockers.isEmpty else { continue }
            if blockers.allSatisfy({ blocker in
                let current = WatchedFolderScope.root(blocker.displayPath)
                guard blocker.notice == .otherDriveConnected, roots.contains(current),
                    let offered = blocker.connectedVolume, volumeAt(current) == offered,
                    let index = folders.firstIndex(where: { $0.id == blocker.id })
                else { return false }
                // The confirmation refuses a drive that another folder at the same path owns (`useConnectedDrive`).
                return !isOwnedByAnotherFolder(offered, at: index)
            }) {
                waiting[id] = .otherFolderOffersDrive
            } else if blockers.allSatisfy({
                $0.notice == .driveNotConnected && roots.contains(WatchedFolderScope.root($0.shownPath))
            }) {
                waiting[id] = .otherFolderAway
            } else {
                waiting[id] = .otherFolderAlsoHoldsLocation
            }
        }
        var changed = false
        for index in folders.indices {
            let waits = waiting[folders[index].id] != nil
            let reason = waiting[folders[index].id] ?? .otherFolderAway
            if folders[index].waitsForOtherFolder != waits || folders[index].waitReason != reason {
                folders[index].waitsForOtherFolder = waits
                folders[index].waitReason = reason
                changed = true
            }
        }
        return changed
    }

    /// The app started the access to the folder `id`, whose path is now on the volume `current`, nil when that volume
    /// cannot be read. A folder without a recorded volume records it, and is read; a folder with one is read only on it
    /// (`WatchedFolder.admits(volume:)`). This never changes a recorded volume. Only the person changes it: by adding
    /// the folder again (#1628), or with `useConnectedDrive(for:expected:current:)` (#1643). Returns false when the app
    /// must not read the folder.
    public mutating func admit(volume current: String?, of id: WatchedFolder.ID) -> Bool {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return false }
        if folders[index].volume == nil { folders[index].volume = current }
        let admitted = folders[index].admits(volume: current)
        // Another drive at the folder's path is offered to the person (#1643). A volume that cannot be read is not, and
        // neither is a drive that another registered folder recorded at the same location: it is that folder's drive.
        let ownedByAnotherFolder = current.map { isOwnedByAnotherFolder($0, at: index) } ?? false
        folders[index].connectedVolume = admitted || ownedByAnotherFolder ? nil : current
        return admitted
    }

    /// True when the paths of a known folder list differ from `savedPaths`, the value that the app loaded: the launch
    /// saves them, so a path that a bookmark resolved to at this launch counts as an earlier one at the next.
    public func pathsNeedSaving(comparedTo savedPaths: Any?) -> Bool {
        isKnown && pathsToSave != (savedPaths as? [String: [String]] ?? [:])
    }

    /// The folders that the app may read now.
    public var readableFolders: [WatchedFolder] { folders.filter { !$0.needsRenewal && $0.path != nil } }

    /// Applies a new resolution of one folder's bookmark. A bookmark that resolves cleanly again, for example after its
    /// drive was mounted, makes the folder readable with its current path; a path that it had before stays registered.
    /// One that no longer resolves keeps the last path, so its rows stay where they are, and marks the folder. Two
    /// folders never become one here: another folder can still hold the path from before its own drive moved, so only
    /// `refresh` joins folders. Returns true when the folder list changed.
    @discardableResult
    public mutating func apply(
        _ resolution: WatchedFolderBookmarkResolution, to id: WatchedFolder.ID,
        lastKnownPath: (Data) -> String? = { _ in nil }
    ) -> Bool {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return false }
        let before = folders
        Self.update(&folders[index], with: resolution, lastKnownPath: lastKnownPath)
        guard folders != before else { return false }
        sort()
        return true
    }

    /// Applies a new resolution of every folder, then joins the folders whose bookmarks resolved to the same path in
    /// this refresh. A folder whose `resolve` gives nil stays as it is, for example one that the person added while the
    /// bookmarks resolved. Returns true when the folder list changed.
    @discardableResult
    public mutating func refresh(
        resolve: (Data) -> WatchedFolderBookmarkResolution?, lastKnownPath: (Data) -> String? = { _ in nil }
    ) -> Bool {
        let before = folders
        var resolvedIDs: Set<WatchedFolder.ID> = []
        for index in folders.indices {
            guard let resolution = resolve(folders[index].bookmark) else { continue }
            if case .resolved = resolution { resolvedIDs.insert(folders[index].id) }
            Self.update(&folders[index], with: resolution, lastKnownPath: lastKnownPath)
        }
        mergeFolders(withTheSamePathAmong: resolvedIDs, lastKnownPath: lastKnownPath)
        guard folders != before else { return false }
        sort()
        return true
    }

    /// A renewed grant changes neither the drive nor the paths that own pending backup rows.
    public mutating func renew(_ id: WatchedFolder.ID, bookmark: Data, path: String, volume: String?) -> Bool {
        guard isKnown, let volume, let index = folders.firstIndex(where: { $0.id == id }),
            folders[index].notice == .mustBeAddedAgain, folders[index].path == path,
            folders[index].volume == volume
        else { return false }
        folders[index].bookmark = bookmark
        folders[index].recordedPath = path
        folders[index].needsRenewal = false
        return true
    }

    /// Adds the folder at `path`. It replaces a registered folder with the same path, and a folder whose bookmark does
    /// not resolve but recorded the same path (`lastKnownPath`), so a folder that the person adds again leaves no "?"
    /// entry behind. The replaced folders' earlier paths stay registered. The saved list is known from now on.
    public mutating func add(
        bookmark: Data, path: String, lastKnownPath: (Data) -> String?
    ) {
        let replaced = folders.filter { folder in
            folder.path == path || (folder.path == nil && lastKnownPath(folder.bookmark) == path)
        }
        folders.removeAll { folder in replaced.contains { $0.id == folder.id } }
        folders.append(
            WatchedFolder(
                bookmark: bookmark, path: path, needsRenewal: false,
                formerPaths: Self.formerPaths(
                    replaced.flatMap(\.formerPaths), besides: path,
                    keeping: replaced.compactMap { lastKnownPath($0.bookmark) })))
        listIsKnown = true
        sort()
    }

    /// Removes one folder with its earlier paths. The saved list is known from now on, also when it is empty.
    public mutating func remove(_ id: WatchedFolder.ID) {
        folders.removeAll { $0.id == id }
        listIsKnown = true
    }

    /// The scope of the backup, given the folders whose access the app holds now, by folder. Every earlier path of a
    /// folder counts as a registered folder that the app cannot read. A readable folder with a recorded volume is read
    /// only on that volume (#1628).
    public func scope(readable: [WatchedFolder.ID: URL]) -> WatchedFolderScope {
        let volumes = folders.reduce(into: [WatchedFolder.ID: String]()) { $0[$1.id] = $1.volume }
        return WatchedFolderScope(
            readable: Array(readable.values),
            registered: isKnown ? folders.flatMap { [$0.displayPath] + $0.formerPaths } : nil,
            recordedVolumes: readable.compactMap { id, url in volumes[id].map { (url, $0) } },
            registeredVolumes: folders.flatMap { folder in
                folder.volume.map { volume in
                    ([folder.displayPath] + folder.formerPaths).filter { $0.hasPrefix("/") }.map { ($0, volume) }
                } ?? []
            })
    }

    private static func update(
        _ folder: inout WatchedFolder, with resolution: WatchedFolderBookmarkResolution,
        lastKnownPath: (Data) -> String?
    ) {
        let recordedPath = lastKnownPath(folder.bookmark)
        if let recordedPath { folder.recordedPath = recordedPath }
        switch resolution {
        case .resolved(let path, let isStale):
            folder.isDisconnected = false
            // The path that the bookmark recorded is its oldest one; the path until now is the newest.
            let recorded = [recordedPath].compactMap { $0 }
            let earlier = recorded + folder.formerPaths + [folder.path].compactMap { $0 }
            folder.formerPaths = formerPaths(earlier, besides: path, keeping: recorded)
            // A drive found at another path is no offer for this one (#1643).
            if folder.path != path { folder.connectedVolume = nil }
            folder.path = path
            folder.needsRenewal = isStale
        case .unresolved:
            folder.needsRenewal = true
            folder.isDisconnected = true
            folder.connectedVolume = nil
        }
    }

    /// Keeps one folder per path among the folders in `ids`, whose bookmarks all resolved in one pass: the one that the
    /// app may read, or else the first one. It takes the others' earlier paths. A folder outside `ids` keeps its entry,
    /// also with the path of another folder: that path may be the one it had before its own drive moved.
    private mutating func mergeFolders(
        withTheSamePathAmong ids: Set<WatchedFolder.ID>, lastKnownPath: (Data) -> String?
    ) {
        var merged: [WatchedFolder] = []
        for folder in folders {
            guard ids.contains(folder.id), let path = folder.path,
                let index = merged.firstIndex(where: { ids.contains($0.id) && $0.path == path })
            else {
                merged.append(folder)
                continue
            }
            var kept = merged[index].needsRenewal && !folder.needsRenewal ? folder : merged[index]
            let other = kept.id == folder.id ? merged[index] : folder
            // The kept folder keeps its own volume, or takes the other's when it has none. When both have one, the other
            // folder's volume is dropped (#1628); its rows then wait for the kept folder's drive.
            kept.volume = kept.volume ?? other.volume
            kept.formerPaths = Self.formerPaths(
                kept.formerPaths + other.formerPaths, besides: path,
                keeping: [kept, other].compactMap { lastKnownPath($0.bookmark) })
            merged[index] = kept
        }
        folders = merged
    }

    /// `paths` once each, oldest first, without the current path: every path in `recorded` (the paths that bookmarks
    /// recorded, where most rows of a folder usually lie) and at most `formerPathLimit` of the newest others. A path that
    /// comes again counts at its newest place.
    private static func formerPaths(
        _ paths: [String], besides current: String?, keeping recorded: [String]
    ) -> [String] {
        var seen = Set([current].compactMap { $0 })
        var others = 0
        let newestFirst = paths.reversed().filter { seen.insert($0).inserted }.filter { path in
            if recorded.contains(path) { return true }
            others += 1
            return others <= formerPathLimit
        }
        return Array(newestFirst.reversed())
    }

    private static func pathKey(of bookmark: Data) -> String { bookmark.base64EncodedString() }

    /// Sorts the folders by the path that the list shows.
    private mutating func sort() {
        folders.sort { $0.shownPath.localizedCaseInsensitiveCompare($1.shownPath) == .orderedAscending }
    }
}

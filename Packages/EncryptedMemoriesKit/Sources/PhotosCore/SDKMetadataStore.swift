import Foundation

/// The Drive SDK's encrypted, account-scoped on-disk SQLite cache.
public enum SDKMetadataStore {
    public static func encryptedCacheFileNames(uid: String) -> [String] {
        sqliteFamily(base: "sdk-cache-v1-\(uid).sqlite")
    }

    /// File names of the current encrypted SDK cache for `uid`, including SQLite sidecars.
    public static func metadataFileNames(uid: String) -> [String] {
        encryptedCacheFileNames(uid: uid)
    }

    /// Deletes every metadata file for `uid` under `directory`. Returns true when none is left: each file was removed
    /// or never there. False when a file stays, for example because it is busy.
    public static func purgeMetadataCompletely(in directory: URL, uid: String) -> Bool {
        var complete = true
        for name in metadataFileNames(uid: uid)
        where !LocalFileRemoval.removeIfPresent(directory.appendingPathComponent(name)) {
            complete = false
        }
        return complete
    }

    private static func sqliteFamily(base: String) -> [String] {
        [base, base + "-wal", base + "-shm"]
    }
}

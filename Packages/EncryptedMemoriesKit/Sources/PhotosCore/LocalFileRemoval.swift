import Foundation

/// Remove local entries and report whether all requested paths are gone.
public enum LocalFileRemoval {
    package static func isMissing(_ url: URL) -> Bool {
        (try? LocalPurgeItemState.read(at: url)) == .missing
    }

    /// True when the item is gone afterwards: removed now, or never there. False for every other failure, for example a
    /// busy file or a missing permission. `fileExists` is no proof of absence (it is also false for an unreadable
    /// parent), so only the missing-file error counts.
    public static func removeIfPresent(_ url: URL, fileManager: FileManager = .default) -> Bool {
        (try? removeItemIfPresent(url, fileManager: fileManager)) != nil
    }

    package static func removeItemIfPresent(_ url: URL, fileManager: FileManager = .default) throws {
        do {
            try fileManager.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {}
    }

    @discardableResult
    package static func requireDirectoryIfPresent(at directory: URL) throws -> Bool {
        switch try LocalPurgeItemState.read(at: directory) {
        case .missing: return false
        case .directory: return true
        case .other: throw CocoaError(.fileReadInvalidFileName)
        }
    }

    /// Remove eligible children and preserve the first filesystem error for the caller.
    package static func removeContents(of directory: URL, keeping names: Set<String>) throws {
        guard try requireDirectoryIfPresent(at: directory) else { return }
        let fileManager = FileManager.default
        let entries: [URL]
        do {
            entries = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return
        }
        var firstError: (any Error)?
        for entry in entries where !names.contains(entry.lastPathComponent) {
            do {
                try removeItemIfPresent(entry, fileManager: fileManager)
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
    }
}

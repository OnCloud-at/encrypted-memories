import Foundation

/// Shared account paths for Smart Search and the signed-in Drive scope recovery.
package enum SmartSearchLocalFiles {
    package static let productionDirectory = "SmartSearch"
    package static let previewDirectory = "SmartSearch-MLPreview"
    package static let faceDatabase = "ml-face-index-v1.sqlite"
    package static let stateFile = "state.json"
    static let roots: Set<String> = [productionDirectory, previewDirectory]
    private static let retained: Set<String> = [
        stateFile, faceDatabase, faceDatabase + "-wal", faceDatabase + "-shm", faceDatabase + "-journal",
    ]

    /// Keep the closed People store and the existing Smart Search journal in place.
    static func purgeDerivedData(in accountDirectory: URL) -> Bool {
        let files = FileManager.default
        var success = true
        for name in roots {
            let root = accountDirectory.appendingPathComponent(name, isDirectory: true)
            let entries: [URL]
            do {
                let info = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard info.isDirectory == true, info.isSymbolicLink != true else {
                    success = false
                    continue
                }
                entries = try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                continue
            } catch {
                success = false
                continue
            }
            for entry in entries where !retained.contains(entry.lastPathComponent) {
                if !LocalFileRemoval.removeIfPresent(entry, fileManager: files) { success = false }
            }
        }
        return success
    }
}

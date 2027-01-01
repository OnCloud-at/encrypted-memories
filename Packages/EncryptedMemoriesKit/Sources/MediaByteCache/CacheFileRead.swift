import Foundation

/// An atomic replacement changes this identity. A modification date used for LRU does not.
struct CacheFileIdentity: Equatable, Sendable {
    private let device: dev_t
    private let inode: ino_t
    private let createdSeconds: Int
    private let createdNanoseconds: Int
    private let size: off_t

    init?(_ info: stat) {
        guard info.st_mode & S_IFMT == S_IFREG else { return nil }
        device = info.st_dev
        inode = info.st_ino
        createdSeconds = info.st_birthtimespec.tv_sec
        createdNanoseconds = info.st_birthtimespec.tv_nsec
        size = info.st_size
    }

    init?(at url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        self.init(info)
    }
}

/// Keeps the file open through the cache's decision, so an unlinked file's inode cannot be reused.
package struct CacheFileRead: Sendable {
    package let data: Data
    private let handle: FileHandle
    let identity: CacheFileIdentity

    package init?(at url: URL) {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, let identity = CacheFileIdentity(info),
            let data = try? handle.readToEnd() ?? Data()
        else { return nil }
        self.data = data
        self.handle = handle
        self.identity = identity
    }

    /// Call under the cache's write lock. Atomic writes replace the inode; LRU touches keep it.
    package func matchesFile(at url: URL) -> Bool {
        withExtendedLifetime(handle) {
            identity == CacheFileIdentity(at: url)
        }
    }
}

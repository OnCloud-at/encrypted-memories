import Foundation
import PhotosCore

/// One cache-only read. Only a failed decode records the identity of its plaintext input.
public struct FaceAnalysisInput: Sendable {
    public let uid: PhotoUID
    public let rejected: Data?
    public let reject: @Sendable (Data) -> Void
}

/// Account-local interest in previews, independent of the loaded detector and the current inventory.
package final class FacePreviewInputs: @unchecked Sendable {
    private struct Watch {
        var rejected: Data?
        var dirty = false
    }

    private let lock = NSLock()
    private var watched: [PhotoUID: Watch] = [:]
    private var arrivals: [PhotoUID] = []

    /// Register before the read. A concurrent write from this point on belongs to the next attempt.
    package func begin(_ uid: PhotoUID) -> FaceAnalysisInput {
        let previous = lock.withLock {
            watched[uid, default: Watch()].dirty = false
            return watched[uid]?.rejected
        }
        return FaceAnalysisInput(uid: uid, rejected: previous) { [self] digest in
            lock.withLock { watched[uid]?.rejected = digest }
        }
    }

    /// Only the first outstanding arrival has to wake the indexing loop.
    package func arrived(_ uid: PhotoUID) -> Bool {
        lock.withLock {
            guard watched[uid]?.dirty == false else { return false }
            watched[uid]?.dirty = true
            arrivals.append(uid)
            return arrivals.count == 1
        }
    }

    var pending: Bool { lock.withLock { !arrivals.isEmpty } }

    package func reopened(_ photos: Set<PhotoUID>) -> Bool {
        let matches = lock.withLock {
            watched.count < photos.count
                ? watched.keys.filter(photos.contains) : photos.compactMap { watched[$0] == nil ? nil : $0 }
        }
        var wake = false
        for uid in matches where arrived(uid) { wake = true }
        return wake
    }

    func takeArrivals() -> [PhotoUID] {
        lock.withLock {
            defer { arrivals = [] }
            return arrivals
        }
    }

    func changed(_ uid: PhotoUID) -> Bool { lock.withLock { watched[uid]?.dirty == true } }

    func committed(_ uid: PhotoUID) { lock.withLock { watched[uid] = nil } }

    func clear() {
        lock.withLock {
            watched = [:]
            arrivals = []
        }
    }
}

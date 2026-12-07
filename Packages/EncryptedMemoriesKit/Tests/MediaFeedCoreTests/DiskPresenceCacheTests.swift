import PhotosCore
import Testing

@testable import MediaFeedCore

/// `PhotoUID` keys preserve coverage counts and prevent aliasing for IDs containing the `~` separator.
@Suite struct DiskPresenceCacheTests {
    private func uid(_ vol: String, _ node: String) -> PhotoUID { PhotoUID(volumeID: vol, nodeID: node) }

    /// Two UIDs collide under separator concatenation; PhotoUID identity must keep them distinct.
    @Test func collidingStringKeysStayDistinctUnderPhotoUID() {
        let cache = DiskPresenceCache()
        let u1 = uid("a~b", "c")
        let u2 = uid("a", "b~c")
        cache.beginTracking([u1, u2])
        #expect(cache.coverage().total == 2)

        cache.set(u1, present: true)
        #expect(cache.coverage().present == 1, "marking u1 present must NOT also mark the aliasing u2 present")

        cache.set(u2, present: true)
        #expect(cache.coverage().present == 2)
    }
}

import Testing

@testable import PhotoViewerCore

/// The album chips of the viewer's info panels on macOS, iOS and iPadOS identify their titles for SwiftUI. Two albums
/// can carry the same title, so each chip is identified by its title and by how many equal titles precede it. The
/// rendering keeps every title, including a repeated one.
@Suite struct ViewerChipIdentityTests {
    @Test func equalTitlesGetTheirOwnIdentities() {
        let titles = ["Trips", "Trips", "Trips#1", "Trips 1", "Trips"]
        let chips = ViewerChipIdentity.forTitles(titles)
        #expect(chips.map(\.title) == titles)
        #expect(chips.map(\.id.occurrence) == [0, 1, 0, 0, 2])
        #expect(Set(chips.map(\.id)).count == titles.count, "every identity is unique")
    }
}

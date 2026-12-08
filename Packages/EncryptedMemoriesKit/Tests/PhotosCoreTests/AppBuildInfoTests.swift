import XCTest

@testable import PhotosCore

final class AppBuildInfoTests: XCTestCase {
    func testInvalidCommitValuesAreIgnored() {
        for commit in [
            nil, "unknown", "$(ENCRYPTED_MEMORIES_BUILD_COMMIT)", "a1b2c3", "a1b2c3d-dirty",
            String(repeating: "a", count: 41),
        ] {
            let info = AppBuildInfo(version: "1.2.3", build: "683", commit: commit)
            XCTAssertNil(info.commit, "\(commit ?? "nil")")
            XCTAssertNil(info.shortCommit)
            XCTAssertNil(info.commitURL)
        }
    }

    func testOnlyBetaAndDevelopmentChannelsArePrereleaseBuilds() {
        XCTAssertTrue(AppBuildInfo(version: nil, build: nil, releaseChannel: "beta").isPrerelease)
        XCTAssertTrue(AppBuildInfo(version: nil, build: nil, releaseChannel: " Alpha\n").isPrerelease)
        XCTAssertFalse(AppBuildInfo(version: nil, build: nil, releaseChannel: "stable").isPrerelease)
        // A missing or unknown channel never unlocks prerelease features.
        XCTAssertFalse(AppBuildInfo(version: nil, build: nil).isPrerelease)
        XCTAssertFalse(AppBuildInfo(version: nil, build: nil, releaseChannel: "").isPrerelease)
        XCTAssertFalse(
            AppBuildInfo(version: nil, build: nil, releaseChannel: "$(ENCRYPTED_MEMORIES_PROTON_CHANNEL)").isPrerelease)
    }
}

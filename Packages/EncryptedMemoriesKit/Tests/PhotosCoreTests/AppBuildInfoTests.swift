import XCTest

@testable import PhotosCore

final class AppBuildInfoTests: XCTestCase {
    func testBugFormIncludesOnlyTheVersionAndPlatform() throws {
        let info = AppBuildInfo(version: "1.2.3", build: "683", commit: "abcdef0")
        for platform in [AppBuildInfo.Platform.macOS, .iPhone, .iPad] {
            let url = info.bugReportURL(
                platform: platform, system: .init(majorVersion: 27, minorVersion: 1, patchVersion: 2))
            let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(parts.host, "github.com")
            XCTAssertEqual(parts.path, "/OnCloud-at/encrypted-memories/issues/new")
            let name = platform == .macOS ? "macOS" : platform == .iPad ? "iPadOS" : "iOS"
            XCTAssertEqual(
                parts.queryItems,
                [
                    .init(name: "template", value: "bug_report.yml"),
                    .init(name: "app_version", value: "1.2.3 (683)"),
                    .init(name: "os_version", value: "\(name) 27.1.2"),
                    .init(name: "platform", value: platform.rawValue),
                ])
        }
    }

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

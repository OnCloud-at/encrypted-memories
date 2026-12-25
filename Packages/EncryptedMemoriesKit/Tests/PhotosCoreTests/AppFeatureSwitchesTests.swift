import Foundation
import SQLiteTestSupport
import Testing

@testable import PhotosCore

@Suite struct AppFeatureSwitchesTests {
    private static func document(
        _ features: String, head: String = #""kind":"feature-switches","schemaVersion":1,"sequence":4"#
    )
        -> Data
    {
        Data(#"{\#(head),"limits":{"later.maximum":{"iOS":3}},"features":\#(features)}"#.utf8)
    }

    private func availability(
        _ value: String, build: String?, channel: String? = nil
    ) throws -> AppFeatureAvailability {
        try AppFeatureSwitches(document: Self.document(#"{"emptyTrash":{"iOS":\#(value)}}"#), platform: "iOS")
            .availability(of: .emptyTrash, build: AppBuildInfo(version: "1.3.0", build: build, releaseChannel: channel))
    }

    @Test func eachKindOfEntryDecidesByTheBuild() throws {
        #expect(try availability(#""off""#, build: "500") == .switchedOff)
        #expect(try availability("500", build: "499") == .updateAvailable)
        #expect(try availability("500", build: "500") == .available)
        // Until people can get the build, older builds promise nothing, and the beta with the fix runs.
        #expect(try availability(#"{"pausedBelow":500}"#, build: "499") == .switchedOff)
        #expect(try availability(#"{"pausedBelow":500}"#, build: "500", channel: "beta") == .available)
    }

    @Test func aLocalBuildAndAnUnknownBuildNumberIgnoreAMinimumOnly() throws {
        for (build, channel) in [("713", "alpha"), (nil, nil), ("x", nil)] as [(String?, String?)] {
            #expect(try availability("500000000", build: build, channel: channel) == .available)
            #expect(try availability(#""off""#, build: build, channel: channel) == .switchedOff)
        }
    }

    @Test func anUnreadableEntryLeavesItsFeatureOnAndTheOthersInEffect() throws {
        let build = AppBuildInfo(version: "1.3.0", build: "1")
        for entry in [
            #""off""#, "{}", #"{"iOS":"stop"}"#, #"{"iOS":[1]}"#, #"{"macOS":"off"}"#, #"{"iOS":{"after":5}}"#,
        ] {
            let switches = try AppFeatureSwitches(
                document: Self.document(#"{"trashPhotos":\#(entry),"later":{"iOS":"off"},"emptyTrash":{"iOS":"off"}}"#),
                platform: "iOS")
            #expect(switches.availability(of: .trashPhotos, build: build) == .available, "\(entry)")
            #expect(switches.availability(of: .emptyTrash, build: build) == .switchedOff, "\(entry)")
        }
    }

    @Test func anotherSignedFileIsNoSwitchFile() {
        for head in [
            #""schemaVersion":1,"sequence":4"#, #""kind":"feature-switches","schemaVersion":2,"sequence":4"#,
            #""kind":"feature-switches","schemaVersion":1"#,
            #""kind":"feature-switches","schemaVersion":1,"sequence":0"#,
        ] {
            #expect(throws: AppFeatureSwitches.ReadError.unsupported, "\(head)") {
                try AppFeatureSwitches(document: Self.document("{}", head: head), platform: "iOS")
            }
        }
    }

    @Test func aSwitchNeverUnlocksAFeature() {
        let requirements: [AppFeatureID: AppFeatureRequirement] = [
            .peopleRecognition: .init(requiredCapabilities: [.neuralEngine], allowedTiers: [.premium])
        ]
        let policy = AppFeaturePolicy(
            requirements: requirements, switches: { AppFeatureSwitches(off: [.peopleRecognition]) })
        func availability(_ capabilities: Set<AppCapabilityID>, _ tier: AppProductTier) -> AppFeatureAvailability {
            policy.availability(
                of: .peopleRecognition, device: .init(available: capabilities, physicalMemoryBytes: 8 << 30), tier: tier
            )
        }
        #expect(availability([], .premium) == .unavailable)
        #expect(availability([.neuralEngine], .free) == .locked)
        #expect(availability([.neuralEngine], .premium) == .switchedOff)
    }

    /// The list that the publishing tools read names exactly the features of the app.
    @Test func theToolListEqualsTheSwitchableFeatures() throws {
        struct List: Decodable {
            let features: [String]
            let platforms: Set<String>
        }
        let root = URL(filePath: #filePath).appending(path: "../../../../..").standardized
        let list = try JSONDecoder().decode(
            List.self, from: Data(contentsOf: root.appending(path: "Tools/FeatureSwitches/feature-switches.json")))
        let switchable: [AppFeatureID] = [
            .albumRemoval, .duplicateMerge, .editReplacement, .emptyTrash, .originalRevert, .seriesKeepFavorites,
            .smartSearch, .trashPhotos,
        ]
        #expect(list.features == switchable.map(\.rawValue))
        #expect(list.platforms == ["iOS", "macOS"])
    }
}

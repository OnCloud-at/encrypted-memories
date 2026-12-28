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

    @Test func theFirstAllowedVersionIncludesItsBeta() throws {
        func availability(_ minimum: String, _ version: String?) throws -> AppFeatureAvailability {
            let switches = try AppFeatureSwitches(
                document: Self.document(#"{"emptyTrash":{"iOS":"\#(minimum)"}}"#), platform: "iOS", version: version
            )
            let result = switches.availability(of: .emptyTrash)
            #expect(switches.requiresUpdate == (result.restriction == .updateRequired))
            return result
        }
        #expect(try availability("1.2.4", "1.2.3").restriction == .updateRequired)
        #expect(try availability("1.2.4", "1.2.4") == .available)
        #expect(try availability("1.2.4", "1.0.3").restriction == .updateRequired)
        #expect(try availability("1.10.0", "1.9.9").restriction == .updateRequired)
        #expect(try availability("1.9.9", "1.10.0") == .available)
        #expect(try availability("1.2.4", nil) == .available)
        #expect(try availability("off", nil).restriction == .paused)
        for invalid in ["1.2", "1..2", "+2.0.0", "1.2.3-beta", "1.2.99999999999999999999999"] {
            #expect(try availability(invalid, "1.0.0") == .available)
            #expect(try availability("2.0.0", invalid) == .available)
        }
    }

    @Test func anUnreadableEntryLeavesItsFeatureOnAndTheOthersInEffect() throws {
        for entry in [
            #""off""#, "{}", #"{"iOS":"stop"}"#, #"{"iOS":[1]}"#, #"{"macOS":"off"}"#, #"{"iOS":{"after":5}}"#,
        ] {
            let switches = try AppFeatureSwitches(
                document: Self.document(
                    #"{"trashPhotos":\#(entry),"later":{"iOS":"off"},"emptyTrash":{"iOS":"off","macOS":5}}"#),
                platform: "iOS", version: "1.3.0")
            #expect(switches.availability(of: .trashPhotos) == .available, "\(entry)")
            #expect(switches.availability(of: .emptyTrash) == .switchedOff, "\(entry)")
        }
    }

    @Test func anotherSignedFileIsNoSwitchFile() {
        for head in [
            #""kind":"feature-switches","schemaVersion":true,"sequence":4"#,
            #""kind":"feature-switches","schemaVersion":1,"sequence":true"#,
            #""schemaVersion":1,"sequence":4"#, #""kind":"feature-switches","schemaVersion":2,"sequence":4"#,
            #""kind":"feature-switches","schemaVersion":1"#,
            #""kind":"feature-switches","schemaVersion":1,"sequence":0"#,
        ] {
            #expect(throws: AppFeatureSwitches.ReadError.unsupported, "\(head)") {
                try AppFeatureSwitches(document: Self.document("{}", head: head), platform: "iOS", version: "1.3.0")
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

    @Test func excludingALocalPhotoNeverDependsOnTheServerTrash() {
        let policy = AppFeaturePolicy(requirements: [:]) { .init(off: [.trashPhotos]) }
        let local = PhotoUID(localPending: .photoLibrary, identifier: "local")
        let remote = PhotoUID(volumeID: "own", nodeID: "remote")
        #expect(policy.trashRestriction(for: [local]) == nil)
        #expect(policy.trashRestriction(for: [local, remote]) == AppFeatureAvailability.switchedOff.restriction)
    }

    /// The public list includes the expected feature IDs for this version.
    @Test func theToolListEqualsTheSwitchableFeatures() throws {
        struct List: Decodable {
            let features: [String]
            let platforms: Set<String>
        }
        let root = URL(filePath: #filePath).appending(path: "../../../../..").standardized
        let list = try JSONDecoder().decode(
            List.self, from: Data(contentsOf: root.appending(path: "Tools/FeatureSwitches/feature-switches.json")))
        let switchable: [AppFeatureID] = [
            .albumRemoval, .duplicateMerge, .editReplacement, .emptyTrash, .originalRevert, .peopleRecognition,
            .seriesKeepFavorites, .smartSearch, .trashPhotos,
        ]
        #expect(list.features == switchable.map(\.rawValue))
        #expect(list.platforms == ["iOS", "macOS"])
    }
}

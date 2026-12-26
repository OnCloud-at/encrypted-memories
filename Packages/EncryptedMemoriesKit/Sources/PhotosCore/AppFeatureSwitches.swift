import Foundation

/// The features that the project switched off or that need a newer build, read from the signed file of the project
/// server. The file only takes features away: a feature without a readable entry is on, and nothing here can unlock one.
public struct AppFeatureSwitches: Sendable, Equatable {
    private struct Entry: Sendable, Equatable {
        /// The first Apple build number that may run the feature. `Int.max` switches it off in every build.
        let firstBuild: Int
        /// Whether people can get that build. Until then, older builds say only that the feature is paused.
        let isReleased: Bool
    }

    public enum ReadError: Error, Equatable {
        /// No switch file, or one in a layout that this app does not know.
        case unsupported
    }

    #if os(macOS)
        static let platform = "macOS"
    #else
        /// iPhone and iPad.
        static let platform = "iOS"
    #endif

    /// Every feature is on.
    public static let none = AppFeatureSwitches(sequence: 0, entries: [:])

    /// Grows with every published file, so an older signed file never replaces a newer one.
    public let sequence: Int
    private let entries: [AppFeatureID: Entry]

    private init(sequence: Int, entries: [AppFeatureID: Entry]) {
        self.sequence = sequence
        self.entries = entries
    }

    /// Reads the signed document. For each feature and platform it holds `"off"`, the first released build number that may
    /// run the feature, or `{"pausedBelow": N}` while build N is only in a beta test. An entry that this app cannot read is left out and the others stay, so a later kind of
    /// entry never breaks an older app. Unknown top-level fields are ignored too.
    init(document: Data, platform: String) throws {
        guard let root = try JSONSerialization.jsonObject(with: document) as? [String: Any],
            root["kind"] as? String == "feature-switches", root["schemaVersion"] as? Int == 1,
            let sequence = root["sequence"] as? Int, sequence > 0,
            let features = root["features"] as? [String: Any]
        else { throw ReadError.unsupported }
        var entries: [AppFeatureID: Entry] = [:]
        for (id, platforms) in features {
            let value = (platforms as? [String: Any])?[platform]
            if value as? String == "off" {
                entries[AppFeatureID(rawValue: id)] = Entry(firstBuild: .max, isReleased: false)
            } else if let build = value as? Int {
                entries[AppFeatureID(rawValue: id)] = Entry(firstBuild: build, isReleased: true)
            } else if let build = (value as? [String: Any])?["pausedBelow"] as? Int {
                entries[AppFeatureID(rawValue: id)] = Entry(firstBuild: build, isReleased: false)
            }
        }
        self.init(sequence: sequence, entries: entries)
    }

    public init(document: Data) throws { try self.init(document: document, platform: Self.platform) }

    func availability(of feature: AppFeatureID, build: AppBuildInfo) -> AppFeatureAvailability {
        guard let entry = entries[feature] else { return .available }
        // A local build and a build without a readable number count as newer than every published one.
        let number = build.isLocal ? nil : build.build.flatMap(Int.init)
        guard (number ?? .max - 1) < entry.firstBuild else { return .available }
        return entry.isReleased ? .updateAvailable : .switchedOff
    }

    // MARK: - The switches in effect

    private static let lock = NSLock()
    nonisolated(unsafe) private static var inEffect = AppFeatureSwitches.none

    /// The last valid file, or `none` before the first one.
    public static var current: AppFeatureSwitches { lock.withLock { inEffect } }

    /// Only the reader of the signed file calls this, after it verified the signature and the sequence.
    package static func apply(_ switches: AppFeatureSwitches) { lock.withLock { inEffect = switches } }
}

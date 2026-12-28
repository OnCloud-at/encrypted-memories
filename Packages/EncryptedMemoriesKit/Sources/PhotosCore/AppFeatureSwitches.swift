import Foundation

/// Only restrictions that apply to this installation, resolved once when the signed document arrives.
public struct AppFeatureSwitches: Sendable, Equatable {
    private struct Document: Decodable {
        let kind: String
        let schemaVersion: Int
        let sequence: Int
        let features: [String: Entry<[String: Entry<String>]>]
    }

    /// Ignore an unreadable feature or platform without discarding other restrictions.
    private struct Entry<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: Decoder) { value = try? Value(from: decoder) }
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

    public static let none = AppFeatureSwitches()
    public let sequence: Int
    private let restrictions: [String: AppFeatureAvailability]

    package var requiresUpdate: Bool { restrictions.values.contains(.restricted(.updateRequired)) }

    private init() {
        sequence = 0
        restrictions = [:]
    }

    public init(document: Data) throws {
        try self.init(document: document, platform: Self.platform, version: AppBuildInfo().version)
    }

    init(document: Data, platform: String, version: String?) throws {
        guard let file = try? JSONDecoder().decode(Document.self, from: document),
            file.kind == "feature-switches", file.schemaVersion == 1, file.sequence > 0
        else { throw ReadError.unsupported }
        let installed = version.flatMap(Self.components)
        sequence = file.sequence
        restrictions = file.features.compactMapValues { entry in
            guard let value = entry.value?[platform]?.value else { return nil }
            if value == "off" { return .switchedOff }
            guard let installed, let minimum = Self.components(value), installed.lexicographicallyPrecedes(minimum)
            else { return nil }
            return .restricted(.updateRequired)
        }
    }

    private static func components(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        let numbers = parts.compactMap { Int($0) }
        return numbers.count == 3 ? numbers : nil
    }

    func availability(of feature: AppFeatureID) -> AppFeatureAvailability {
        restrictions[feature.rawValue] ?? .available
    }

    // MARK: - The switches in effect

    private static let lock = NSLock()
    nonisolated(unsafe) private static var inEffect = AppFeatureSwitches.none

    /// The last valid file, or `none` before the first one.
    public static var current: AppFeatureSwitches { lock.withLock { inEffect } }

    /// Only the reader of the signed file calls this, after it verified the signature and the sequence.
    package static func apply(_ switches: AppFeatureSwitches) { lock.withLock { inEffect = switches } }
}

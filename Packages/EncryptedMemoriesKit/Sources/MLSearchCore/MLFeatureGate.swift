import Foundation
import PhotosCore

/// The ID of one ML feature in the `mlFeatures` map of the signed model catalog.
public struct MLFeatureID: RawRepresentable, Hashable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public static let smartSearch = MLFeatureID(rawValue: "smartSearch")
}

/// What the signed catalog says about one ML feature.
public enum MLFeatureAvailability: Sendable, Equatable {
    case available
    /// No new activation and no model download. `notice` is the catalog text in the app language, else in English.
    case paused(notice: String?)
}

/// The `mlFeatures` map of the signed catalog. The reader never fails: a map, an entry or a text that it cannot read
/// counts as absent, and an absent entry means available, so a later rename or removal never breaks a feature.
/// The catalog holds only data about ML models and ML features; sharing, family, plans, prices and entitlements never
/// belong there.
public struct MLFeatureStates: Sendable, Equatable, Codable {
    private struct Entry: Sendable, Equatable, Codable {
        enum State: String, Sendable, Codable {
            case available
            case paused
        }

        let state: State
        /// Texts by lowercased language code.
        let notice: [String: String]

        init(state: State, notice: [String: String]) {
            self.state = state
            self.notice = notice
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            // An unknown state throws, so the map ignores the whole entry.
            state = try container.decode(State.self, forKey: .state)
            var texts: [String: String] = [:]
            if container.contains(.notice), try !container.decodeNil(forKey: .notice) {
                let notice = try container.nestedContainer(keyedBy: AnyKey.self, forKey: .notice)
                for key in notice.allKeys {
                    guard let text = try? notice.decode(String.self, forKey: key) else { continue }
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { texts[key.stringValue.lowercased()] = trimmed }
                }
            }
            notice = texts
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(state, forKey: .state)
            if !notice.isEmpty { try container.encode(notice, forKey: .notice) }
        }

        private enum CodingKeys: String, CodingKey {
            case state
            case notice
        }
    }

    private struct AnyKey: CodingKey {
        let stringValue: String
        let intValue: Int? = nil

        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    private let entries: [String: Entry]

    /// No entries: every ML feature is available.
    public static let none = MLFeatureStates(entries: [:])

    private init(entries: [String: Entry]) {
        self.entries = entries
    }

    /// A paused feature with its texts by language code, for tests.
    static func paused(_ id: MLFeatureID, notice: [String: String]) -> MLFeatureStates {
        let texts = Dictionary(uniqueKeysWithValues: notice.map { ($0.lowercased(), $1) })
        return MLFeatureStates(entries: [id.rawValue: Entry(state: .paused, notice: texts)])
    }

    public init(from decoder: any Decoder) throws {
        var entries: [String: Entry] = [:]
        if let container = try? decoder.container(keyedBy: AnyKey.self) {
            for key in container.allKeys {
                if let entry = try? container.decode(Entry.self, forKey: key) { entries[key.stringValue] = entry }
            }
        }
        self.entries = entries
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: AnyKey.self)
        for (id, entry) in entries {
            try container.encode(entry, forKey: AnyKey(stringValue: id))
        }
    }

    /// The gate of one ML feature. A feature is usable only when the app allows it AND this gate is available;
    /// entitlements stay in the app and never come from the catalog.
    public func availability(
        of id: MLFeatureID,
        preferredLanguages: [String] = Self.appLanguages
    ) -> MLFeatureAvailability {
        guard let entry = entries[id.rawValue], entry.state == .paused else { return .available }
        for language in preferredLanguages + ["en"] {
            let code = language.lowercased().replacingOccurrences(of: "_", with: "-")
            if let text = entry.notice[code] ?? code.split(separator: "-").first.flatMap({ entry.notice[String($0)] }) {
                return .paused(notice: text)
            }
        }
        return .paused(notice: nil)
    }

    /// The language the package strings show in. Texts in other languages are never shown.
    public static var appLanguages: [String] { L10n.resourceBundle.preferredLocalizations }
}

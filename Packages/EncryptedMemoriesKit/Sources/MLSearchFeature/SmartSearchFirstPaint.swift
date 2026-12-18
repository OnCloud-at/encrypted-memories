import Foundation
import MLSearchCore
import PhotosCore
import TimelineCore

/// The last completed suggestion rows without their result sets: titles, counts and at most two preview
/// identities per row. A cold start can show it at once, before the favorites, the search model and the whole
/// library check are ready. It is sealed on disk with the account cipher, like the full snapshot.
///
/// It never carries a result set. A row that is shown from it is replaced by the full restore or by a refresh,
/// and a selection waits for that result set. Rows that depend on the current day, on the place policy or on
/// the favorites never enter it: the provisional restore does not bring them back either, so a row that is
/// shown early is never withdrawn when the full data arrives.
struct SmartSearchFirstPaint: Codable, Sendable, Equatable {
    // Bump for an incompatible record or a change of which rows may enter it.
    static let version = 1
    static let maximumRows = 24
    static let maximumPreviewsPerRow = 2

    let version: Int
    /// The search state the rows were computed for: Smart Search on or off and the selected model.
    let identity: String
    /// The language of the titles and counts.
    let language: String
    let rows: [TimelineSearchSuggestion]
    let forYouIDs: [String]
    let chipIDs: [String]

    /// Whether a row may enter the record. Rows whose content depends on the day, the place policy or the
    /// favorites stay out: a saved record cannot check them before the favorites are read. The favorites chip is a
    /// media-type row that lists the favorites.
    static func isEligible(_ row: TimelineSearchSuggestion) -> Bool {
        switch row.kind {
        case .place, .placeSeason, .onThisDay, .favorites: false
        case .mediaType: row.id != "media:\(PhotoTag.favorites.rawValue)"
        case .date, .trip, .season, .concept: true
        }
    }

    static func identity(snapshot: MLSmartSearchSnapshot?) -> String {
        "\(snapshot?.isEnabled == true)|\(snapshot?.selectedModelID?.rawValue ?? "-")"
    }

    static var currentLanguage: String {
        Locale.current.identifier + "|" + Locale.preferredLanguages.joined(separator: "|")
    }

    private static func stripped(_ row: TimelineSearchSuggestion) -> TimelineSearchSuggestion {
        TimelineSearchSuggestion(
            id: row.id, query: row.query, title: row.title, subtitle: row.subtitle, systemImage: row.systemImage,
            kind: row.kind, matchingUIDs: nil,
            representativeUIDs: Array(row.representativeUIDs.prefix(maximumPreviewsPerRow)))
    }

    /// The record of a completed result. A result without an eligible For You row gives an empty record, so a
    /// stale record never outlives the result it described.
    static func make(from snapshot: SmartSearchDiscoveryModel.PersistedSnapshot, identity: String) -> Self {
        let byID = Dictionary(snapshot.candidates.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func eligible(_ ids: [String]) -> [TimelineSearchSuggestion] {
            ids.compactMap { byID[$0] }.filter(isEligible).map(stripped)
        }
        let forYou = Array(eligible(snapshot.forYouIDs).prefix(maximumRows))
        guard !forYou.isEmpty else { return empty(identity: identity) }
        let chips = Array(eligible(snapshot.chipIDs).prefix(maximumRows - forYou.count))
        return Self(
            version: version, identity: identity, language: currentLanguage, rows: forYou + chips,
            forYouIDs: forYou.map(\.id), chipIDs: chips.map(\.id))
    }

    static func empty(identity: String) -> Self {
        Self(version: version, identity: identity, language: currentLanguage, rows: [], forYouIDs: [], chipIDs: [])
    }

    /// The saved record when it still describes this search state and language. The rows are rebuilt, so a
    /// changed file cannot bring a result set, an ineligible row or more previews than the writer allows.
    static func decode(from data: Data, identity: String) throws -> Self? {
        let saved = try PropertyListDecoder().decode(Self.self, from: data)
        guard saved.version == version, saved.identity == identity, saved.language == currentLanguage else {
            return nil
        }
        let rows = saved.rows.filter(isEligible).prefix(maximumRows).map(stripped)
        let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let forYouIDs = saved.forYouIDs.filter { byID[$0] != nil }
        guard !forYouIDs.isEmpty else { return nil }
        return Self(
            version: version, identity: identity, language: saved.language, rows: rows,
            forYouIDs: forYouIDs, chipIDs: saved.chipIDs.filter { byID[$0] != nil })
    }

    func encoded() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(self)
    }

    var previewUIDs: Set<PhotoUID> { Set(rows.flatMap(\.representativeUIDs)) }

    /// The rows whose previews all stay in the library. A row that names a photo the library no longer holds
    /// is dropped, so a removed or inaccessible photo is never shown. Nil when no For You row stays.
    func keeping(previewsIn library: Set<PhotoUID>) -> Self? {
        keeping { library.contains($0) }
    }

    /// The rows that show none of these photos. Nil when no For You row stays.
    func removing(photos: Set<PhotoUID>) -> Self? {
        keeping { !photos.contains($0) }
    }

    /// A row is shown only with at least one preview, and only while every preview passes: a row that the
    /// library cannot confirm is not shown.
    private func keeping(previewsWhere isAllowed: (PhotoUID) -> Bool) -> Self? {
        let kept = rows.filter { !$0.representativeUIDs.isEmpty && $0.representativeUIDs.allSatisfy(isAllowed) }
        let ids = Set(kept.map(\.id))
        let forYou = forYouIDs.filter(ids.contains)
        guard !forYou.isEmpty else { return nil }
        return Self(
            version: version, identity: identity, language: language, rows: kept, forYouIDs: forYou,
            chipIDs: chipIDs.filter(ids.contains))
    }

    func forYouRows() -> [TimelineSearchSuggestion] { rows(for: forYouIDs) }
    func chipRows() -> [TimelineSearchSuggestion] { rows(for: chipIDs) }

    private func rows(for ids: [String]) -> [TimelineSearchSuggestion] {
        let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { byID[$0] }
    }
}

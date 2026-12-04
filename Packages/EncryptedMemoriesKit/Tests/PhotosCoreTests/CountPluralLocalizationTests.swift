import XCTest

@testable import PhotosCore

/// Texts with a count read right for one item and for several, in English and German. Each test reads the compiled
/// catalog of the package bundle. The two-count texts follow the second count, the total (#1663).
final class CountPluralLocalizationTests: XCTestCase {
    private typealias Row = (language: String, count: Int, text: String)
    private typealias PairRow = (language: String, first: Int, second: Int, text: String)

    private func bundle(_ language: String) throws -> Bundle {
        let path = try XCTUnwrap(L10n.resourceBundle.path(forResource: language, ofType: "lproj"), language)
        return try XCTUnwrap(Bundle(path: path), language)
    }

    private func assertRows(_ rows: [Row], _ render: (Int, Bundle, Locale) -> String) throws {
        for row in rows {
            let locale = Locale(identifier: row.language)
            XCTAssertEqual(
                render(row.count, try bundle(row.language), locale), row.text, "\(row.language) \(row.count)")
        }
    }

    private func assertPairRows(_ rows: [PairRow], _ render: (Int, Int, Bundle, Locale) -> String) throws {
        for row in rows {
            let locale = Locale(identifier: row.language)
            XCTAssertEqual(
                render(row.first, row.second, try bundle(row.language), locale), row.text,
                "\(row.language) \(row.first) \(row.second)")
        }
    }

    func testBackupDetailAttentionAgreesWithItsCount() throws {
        try assertRows([
            ("en", 1, "1 file not backed up yet"), ("en", 2, "2 files not backed up yet"),
            ("de", 1, "1 Datei noch nicht gesichert"), ("de", 2, "2 Dateien noch nicht gesichert"),
        ]) { String(localized: "backup.detail_attention \($0)", bundle: $1, locale: $2) }
    }

    func testBackupDedupeWarningAgreesWithItsCount() throws {
        try assertRows([
            (
                "en", 1,
                "1 existing photo could not be checked for exact duplicates. Backup continues and may create duplicates."
            ),
            (
                "en", 2,
                "2 existing photos could not be checked for exact duplicates. Backup continues and may create duplicates."
            ),
            (
                "de", 1,
                "1 vorhandenes Foto konnte nicht auf exakte Duplikate geprüft werden. Das Backup läuft weiter und kann Duplikate erzeugen."
            ),
            (
                "de", 2,
                "2 vorhandene Fotos konnten nicht auf exakte Duplikate geprüft werden. Das Backup läuft weiter und kann Duplikate erzeugen."
            ),
        ]) { String(localized: "backup.warning_dedupe_degraded \($0)", bundle: $1, locale: $2) }
    }

    func testBackupRespectedRemoteDeletionsAgreeWithTheirCount() throws {
        try assertRows([
            ("en", 1, "1 previously backed-up item was not recreated because it was deleted in Proton Drive"),
            ("en", 2, "2 previously backed-up items were not recreated because they were deleted in Proton Drive"),
            ("de", 1, "1 früher gesichertes Objekt wurde nicht erneut angelegt, da es in Proton Drive gelöscht wurde"),
            (
                "de", 2,
                "2 früher gesicherte Objekte wurden nicht erneut angelegt, da sie in Proton Drive gelöscht wurden"
            ),
        ]) { String(localized: "backup.detail_respected_remote_deletions \($0)", bundle: $1, locale: $2) }
    }

    func testSmartSearchPendingDetailAgreesWithItsCount() throws {
        try assertRows([
            ("en", 1, "1 photo or video will be indexed automatically later."),
            ("en", 2, "The remaining 2 photos and videos will be indexed automatically later."),
            ("de", 1, "1 Foto oder Video wird später automatisch indexiert."),
            ("de", 2, "Die übrigen 2 Fotos und Videos werden später automatisch indexiert."),
        ]) { String(localized: "mlsearch.ready_with_pending \($0)", bundle: $1, locale: $2) }
    }

    func testSmartSearchReadyCountAgreesWithItsCount() throws {
        try assertRows([
            ("en", 1, "1 photo or video is searchable."), ("en", 2, "2 photos and videos are searchable."),
            ("de", 1, "1 Foto oder Video ist durchsuchbar."), ("de", 2, "2 Fotos und Videos sind durchsuchbar."),
        ]) { String(localized: "mlsearch.ready_count \($0)", bundle: $1, locale: $2) }
    }

    func testAlbumSyncCompletedDetailAgreesWithItsCount() throws {
        try assertRows([
            ("en", 1, "1 photo in the album"), ("en", 2, "2 photos in the album"),
            ("de", 1, "1 Foto im Album"), ("de", 2, "2 Fotos im Album"),
        ]) { String(localized: "albumsync.detail_completed \($0)", bundle: $1, locale: $2) }
    }

    func testSaveToLibraryPartialAgreesWithTheTotal() throws {
        try assertPairRows([
            ("en", 1, 1, "1 of 1 photo couldn’t be saved"), ("en", 1, 3, "1 of 3 photos couldn’t be saved"),
            ("de", 1, 1, "1 von 1 Foto konnte nicht gesichert werden"),
            ("de", 1, 3, "1 von 3 Fotos konnten nicht gesichert werden"),
        ]) { String(localized: "library.save_to_library_partial \($0) \($1)", bundle: $2, locale: $3) }
    }

    func testAlbumPartialAddAgreesWithTheTotal() throws {
        try assertPairRows([
            ("en", 0, 1, "0 of 1 item was added."), ("en", 1, 3, "1 of 3 items were added."),
            ("de", 0, 1, "0 von 1 Objekt wurde hinzugefügt."), ("de", 1, 3, "1 von 3 Objekten wurden hinzugefügt."),
        ]) { String(localized: "error.album_partial_add \($0) \($1)", bundle: $2, locale: $3) }
    }

    func testBatchActionIncompleteAgreesWithTheTotal() throws {
        try assertPairRows([
            ("en", 1, 1, "The change could not be confirmed for 1 of 1 item."),
            ("en", 1, 3, "The change could not be confirmed for 1 of 3 items."),
            ("de", 1, 1, "Die Änderung konnte für 1 von 1 Objekt nicht bestätigt werden."),
            ("de", 1, 3, "Die Änderung konnte für 1 von 3 Objekten nicht bestätigt werden."),
        ]) { String(localized: "error.batch_action_incomplete \($0) \($1)", bundle: $2, locale: $3) }
    }

    func testMapScanningMessageAgreesWithTheTotal() throws {
        try assertPairRows([
            ("en", 0, 1, "0 of 1 photo scanned. Places appear as they are found."),
            ("en", 1, 3, "1 of 3 photos scanned. Places appear as they are found."),
            ("de", 0, 1, "0 von 1 Foto durchsucht. Orte erscheinen, sobald sie gefunden werden."),
            ("de", 1, 3, "1 von 3 Fotos durchsucht. Orte erscheinen, sobald sie gefunden werden."),
        ]) { String(localized: "map.scanning_message \($0) \($1)", bundle: $2, locale: $3) }
    }

    /// The Settings backup rows of the macOS app show their count next to the text. The App target catalog is not part
    /// of the package bundle, so this test reads its plural variations from the catalog file in the source tree.
    func testMacBackupRowTextsAgreeWithTheirCount() throws {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        let catalog = url.appendingPathComponent("App/Localizable.xcstrings")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: catalog)) as? [String: Any])
        let strings = try XCTUnwrap(json["strings"] as? [String: Any])
        let expected: [(key: String, language: String, one: String, other: String)] = [
            (
                "settings.backup_row_blocked %lld", "en", "Will be re-checked later: %lld",
                "Will be re-checked later: %lld"
            ),
            (
                "settings.backup_row_blocked %lld", "de", "Wird später erneut geprüft: %lld",
                "Werden später erneut geprüft: %lld"
            ),
            ("settings.backup_row_failed %lld", "en", "Needs attention: %lld", "Need attention: %lld"),
            (
                "settings.backup_row_failed %lld", "de", "Benötigt Aufmerksamkeit: %lld",
                "Benötigen Aufmerksamkeit: %lld"
            ),
        ]
        for row in expected {
            let entry = try XCTUnwrap(strings[row.key] as? [String: Any], row.key)
            let localizations = try XCTUnwrap(entry["localizations"] as? [String: Any], row.key)
            let language = try XCTUnwrap(localizations[row.language] as? [String: Any], row.key)
            let variations = try XCTUnwrap(language["variations"] as? [String: Any], "\(row.key) has no variations")
            let plural = try XCTUnwrap(variations["plural"] as? [String: Any], row.key)
            func value(_ category: String) -> String? {
                ((plural[category] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
            }
            XCTAssertEqual(value("one"), row.one, "\(row.key) \(row.language) one")
            XCTAssertEqual(value("other"), row.other, "\(row.key) \(row.language) other")
        }
    }
}

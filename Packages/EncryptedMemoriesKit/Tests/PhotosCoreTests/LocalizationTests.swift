import XCTest

@testable import PhotosCore

/// The catalog-content checks parse the `.xcstrings` JSON directly from the source tree (located via
/// `#filePath`), so they are deterministic regardless of the host's language - they validate the
/// *translations that ship*, not whatever language the test process happens to run in. The runtime
/// checks additionally prove the package bundle advertises both languages and falls back to English.
final class LocalizationTests: XCTestCase {
    func testDeleteQuestionMatchesTheFrozenItems() {
        func item(_ type: String) -> PhotoItem {
            PhotoItem(uid: PhotoUID(volumeID: "v", nodeID: type), captureTime: .distantPast, mediaType: type)
        }
        let photo = item("image/jpeg")
        let video = item("video/quicktime")
        XCTAssertEqual(L10n.deleteTitle(items: [photo]), L10n.string("trash.delete_one"))
        XCTAssertEqual(L10n.deleteTitle(items: [video]), L10n.string("trash.delete_video"))
        XCTAssertEqual(L10n.deleteTitle(items: [photo, video]), L10n.string("trash.delete_items \(2)"))
        XCTAssertEqual(L10n.deleteTitle(items: [item("application/octet-stream")]), L10n.string("trash.delete_item"))
        XCTAssertEqual(
            L10n.deleteTitle(items: [photo], uids: [photo.uid, video.uid]), L10n.string("trash.delete_items \(2)"))
        let local = PhotoUID(localPending: .photoLibrary, identifier: "local")
        XCTAssertEqual(L10n.deleteTitle(items: [photo], uids: [photo.uid, local]), L10n.string("trash.delete_one"))
        XCTAssertEqual(
            L10n.deleteMessage(.init([photo.uid, local])),
            L10n.string("trash.message_one") + "\n" + L10n.string("pending.remove_from_backup") + ": 1")
        XCTAssertEqual(L10n.deleteTitle(items: [], uids: [local]), L10n.string("pending.remove_from_backup"))
        XCTAssertNil(L10n.deleteMessage(.init([local])))
        XCTAssertEqual(L10n.deleteSelectionLabel(count: 1), L10n.string("selection.delete_one"))
        XCTAssertEqual(L10n.deleteSelectionLabel(count: 2), L10n.string("selection.delete_other \(2)"))
    }

    func testAppLockCopyResolvesInEnglishAndGerman() throws {
        let copy = [
            (
                "settings.privacy_app_lock_footer", "Backup continues while the app is locked.",
                "Das Backup läuft weiter, während die App gesperrt ist."
            ),
            ("settings.privacy_app_lock_change_reason", "Confirm this change.", "Bestätige diese Änderung."),
            ("settings.privacy_app_lock_after", "Lock After", "Sperren nach"),
            ("settings.privacy_app_lock_require_method %@", "Require %@", "%@ anfordern"),
            ("settings.privacy_app_lock_unlock_method %@", "Unlock with %@", "Mit %@ entsperren"),
            ("settings.privacy_app_lock_passcode", "Passcode", "Code"),
            ("settings.privacy_app_lock_password", "Password", "Passwort"),
            ("settings.privacy_app_lock_immediately", "Immediately", "Sofort"),
            ("settings.privacy_app_lock_unlock_reason", "Unlock your library.", "Entsperre deine Mediathek."),
            ("settings.privacy_app_lock_locked", "Locked", "Gesperrt"),
            (
                "settings.privacy_app_lock_no_passcode", "Set a device passcode to use this.",
                "Lege einen Gerätecode fest, um dies zu nutzen."
            ),
            (
                "settings.privacy_app_lock_no_password", "Set a login password to use this.",
                "Lege ein Anmeldepasswort fest, um dies zu nutzen."
            ),
        ]
        try checkCopy(copy)
    }

    private func checkCopy(_ copy: [(String, String, String)]) throws {
        for (language, index) in [("en", 1), ("de", 2)] {
            let path = try XCTUnwrap(L10n.resourceBundle.path(forResource: language, ofType: "lproj"), language)
            let bundle = try XCTUnwrap(Bundle(path: path), language)
            for (key, english, german) in copy {
                XCTAssertEqual(
                    bundle.localizedString(forKey: key, value: nil, table: nil), index == 1 ? english : german,
                    "\(language): \(key)")
            }
        }
    }

    private var repoRoot: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url
    }
    private var appCatalog: URL { repoRoot.appendingPathComponent("App/Localizable.xcstrings") }
    private var mobileCatalog: URL { repoRoot.appendingPathComponent("iOSApp/Localizable.xcstrings") }
    private var packageCatalog: URL {
        repoRoot.appendingPathComponent(
            "Packages/EncryptedMemoriesKit/Sources/PhotosCore/Resources/Localizable.xcstrings")
    }

    private struct Catalog {
        let sourceLanguage: String
        /// key to set of languages that have a non-empty value.
        let coverage: [String: Set<String>]
    }

    /// True if a localization node ("en"/"de" value) carries at least one non-empty string - either a
    /// direct `stringUnit` or any `variations` leaf (plurals/device/width).
    private func hasNonEmptyValue(_ node: Any) -> Bool {
        guard let dict = node as? [String: Any] else { return false }
        if let unit = dict["stringUnit"] as? [String: Any],
            let value = unit["value"] as? String, !value.isEmpty
        {
            return true
        }
        if let variations = dict["variations"] as? [String: Any] {
            return variations.values.contains { variantGroup in
                guard let group = variantGroup as? [String: Any] else { return false }
                return group.values.contains { hasNonEmptyValue($0) }
            }
        }
        return false
    }

    private func loadCatalog(_ url: URL) throws -> Catalog {
        let data = try Data(contentsOf: url)
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let source = json["sourceLanguage"] as? String ?? ""
        let strings = json["strings"] as? [String: Any] ?? [:]
        var coverage: [String: Set<String>] = [:]
        for (key, entry) in strings {
            var langs: Set<String> = []
            if let e = entry as? [String: Any], let locs = e["localizations"] as? [String: Any] {
                for (lang, node) in locs where hasNonEmptyValue(node) { langs.insert(lang) }
            }
            coverage[key] = langs
        }
        return Catalog(sourceLanguage: source, coverage: coverage)
    }

    private func localizedValue(_ key: String, language: String, in url: URL) throws -> String? {
        let data = try Data(contentsOf: url)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let strings = json?["strings"] as? [String: Any]
        let entry = strings?[key] as? [String: Any]
        let localizations = entry?["localizations"] as? [String: Any]
        let localization = localizations?[language] as? [String: Any]
        let unit = localization?["stringUnit"] as? [String: Any]
        return unit?["value"] as? String
    }

    private func assertCopy(
        _ texts: [(String, String, String)], in catalog: URL, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        for (key, english, german) in texts {
            XCTAssertEqual(try localizedValue(key, language: "en", in: catalog), english, key, file: file, line: line)
            XCTAssertEqual(try localizedValue(key, language: "de", in: catalog), german, key, file: file, line: line)
        }
    }

    /// The next-memories line of the On This Day area, without and with the year of the day.
    func testOnThisDayNextMemoriesCopyIsEnglishAndGermanWithAndWithoutTheYear() throws {
        let texts: [(String, String, String)] = [
            ("onthisday.next_memories %@", "Next memories on %@", "Nächste Erinnerungen am %@"),
            ("onthisday.next_memories_with_year %@", "Next memories on %@", "Nächste Erinnerungen am %@"),
        ]
        try assertCopy(texts, in: packageCatalog)
    }

    func testSourceLanguageIsEnglish() throws {
        XCTAssertEqual(try loadCatalog(appCatalog).sourceLanguage, "en")
        XCTAssertEqual(try loadCatalog(mobileCatalog).sourceLanguage, "en")
        XCTAssertEqual(try loadCatalog(packageCatalog).sourceLanguage, "en")
    }

    /// The shared "x of y" count fragment and the phrases that compose it carry every progress
    /// count of backup, album sync, smart search and the upload check, so all of them are pinned here.
    func testCountTextFragmentAndPhrasesAreEnglishAndGerman() throws {
        let texts: [(String, String, String)] = [
            ("counts.of_total %lld %lld", "%1$lld of %2$lld", "%1$lld von %2$lld"),
            ("counts.backed_up %@", "%@ backed up", "%@ gesichert"),
            ("counts.checked %@", "%@ checked", "%@ geprüft"),
            ("counts.indexed %@", "%@ photos and videos prepared", "%@ Fotos und Videos vorbereitet"),
            (
                "counts.preparing_backup_index %@", "Preparing backup index: %@",
                "Backup-Index wird vorbereitet: %@"
            ),
        ]
        try assertCopy(texts, in: packageCatalog)
    }

    /// The helper must resolve against the package catalog in any host language, so this test never
    /// pins a language, only that the key exists and both numbers land in order.
    func testOfTotalResolvesThroughThePackageCatalogInAnyHostLanguage() {
        let fragment = L10n.ofTotal(3, of: 7)
        XCTAssertTrue(fragment.hasPrefix("3 "), fragment)
        XCTAssertTrue(fragment.hasSuffix(" 7"), fragment)
        XCTAssertFalse(fragment.contains("counts.of_total"), "the raw key leaked: \(fragment)")
    }

    func testOfTotalComposesIntoThePhrasesThroughThePackageBundle() throws {
        let expected: [(language: String, count: Int, total: Int, checked: String, backedUp: String)] = [
            ("en", 4, 10, "4 of 10 checked", "4 of 10 backed up"),
            ("de", 4, 10, "4 von 10 geprüft", "4 von 10 gesichert"),
        ]
        for (language, count, total, checked, backedUp) in expected {
            let path = try XCTUnwrap(L10n.resourceBundle.path(forResource: language, ofType: "lproj"), language)
            let bundle = try XCTUnwrap(Bundle(path: path), language)
            let locale = Locale(identifier: language)
            let fragment = String(
                localized: "counts.of_total \(count) \(total)", bundle: bundle,
                locale: locale)
            let checkedPhrase = String(
                localized: "counts.checked \(fragment)", bundle: bundle, locale: locale)
            let backedUpPhrase = String(
                localized: "counts.backed_up \(fragment)", bundle: bundle, locale: locale)
            XCTAssertEqual(checkedPhrase, checked, language)
            XCTAssertEqual(backedUpPhrase, backedUp, language)
        }
    }

    /// The waiting line of a backup reads as one file in the singular and keeps the plural text.
    func testBackupWaitingDetailUsesSingularAndPluralInEnglishAndGerman() throws {
        let expected: [(language: String, count: Int, text: String)] = [
            ("en", 1, "1 file will continue on the next run"),
            ("en", 2, "2 files will continue on the next run"),
            ("de", 1, "1 Datei wird beim nächsten Durchlauf fortgesetzt"),
            ("de", 2, "2 Dateien werden beim nächsten Durchlauf fortgesetzt"),
        ]
        for (language, count, text) in expected {
            let path = try XCTUnwrap(L10n.resourceBundle.path(forResource: language, ofType: "lproj"), language)
            let bundle = try XCTUnwrap(Bundle(path: path), language)
            let translated = String(
                localized: "backup.detail_waiting \(count)", bundle: bundle, locale: Locale(identifier: language))
            XCTAssertEqual(translated, text, "\(language) \(count)")
        }
    }

    func testEveryRetryActionHasOneTryAgainTitle() throws {
        XCTAssertEqual(try localizedValue("action.retry", language: "en", in: packageCatalog), "Try again")
        XCTAssertEqual(try localizedValue("action.retry", language: "de", in: packageCatalog), "Erneut versuchen")
        let retiredKeys = ["action.try_again", "sign_out.try_again", "albums.try_again", "backup.failed_sheet_retry"]
        for catalog in [packageCatalog, appCatalog, mobileCatalog] {
            let keys = try loadCatalog(catalog).coverage.keys
            for key in retiredKeys {
                XCTAssertFalse(keys.contains(key), "\(key) duplicates action.retry in \(catalog.lastPathComponent)")
            }
        }
    }

    func testSharedLibraryTitleLivesInCore() throws {
        XCTAssertEqual(try localizedValue("library.title", language: "en", in: packageCatalog), "Library")
        XCTAssertEqual(try localizedValue("library.title", language: "de", in: packageCatalog), "Mediathek")
    }

    func testMadeInAustriaLineIsSharedEnglishOnly() throws {
        let line = "Made with ❤️ in Austria 🇦🇹"
        XCTAssertEqual(try localizedValue("brand.made_in_austria", language: "en", in: packageCatalog), line)
        XCTAssertEqual(try localizedValue("brand.made_in_austria", language: "de", in: packageCatalog), line)
        XCTAssertEqual(ProductBrand.madeInAustria, line)
        XCTAssertNotEqual(ProductBrand.madeInAustria, "brand.made_in_austria")
    }

    func testProductAndProtonTerminology() throws {
        XCTAssertEqual(
            try localizedValue("brand.product_name", language: "en", in: packageCatalog), "Encrypted Memories")
        XCTAssertEqual(
            try localizedValue("brand.product_name", language: "de", in: packageCatalog), "Encrypted Memories")
        XCTAssertEqual(
            try localizedValue("brand.independence_notice", language: "en", in: packageCatalog),
            "Encrypted Memories is not affiliated with or endorsed by Proton AG."
        )
        XCTAssertEqual(
            try localizedValue("login.sign_in_button", language: "en", in: packageCatalog),
            "Log in with Proton"
        )
        XCTAssertEqual(
            try localizedValue("login.account_requirement", language: "en", in: packageCatalog),
            "Existing Proton account required."
        )
        XCTAssertEqual(
            try localizedValue("settings.tip_jar_title", language: "en", in: packageCatalog),
            "Support Encrypted Memories"
        )
    }

    func testVisibleCatalogValuesDoNotUseOldProductName() throws {
        let formerProductName = "Proton" + " Photos"
        let formerDescriptiveName = "Photos for " + "Proton Drive"
        for url in [appCatalog, mobileCatalog, packageCatalog] {
            let data = try Data(contentsOf: url)
            let text = try XCTUnwrap(String(data: data, encoding: .utf8))
            XCTAssertFalse(
                text.localizedCaseInsensitiveContains(formerProductName), "Old product name remains in \(url.path)")
            XCTAssertFalse(
                text.localizedCaseInsensitiveContains(formerDescriptiveName), "Old product name remains in \(url.path)")
        }
    }

    func testSharedSearchScopesUseProductNames() throws {
        XCTAssertEqual(
            try localizedValue("mlsearch.product_name", language: "en", in: packageCatalog),
            "Smart Search"
        )
        XCTAssertEqual(
            try localizedValue("mlsearch.product_name", language: "de", in: packageCatalog),
            "Intelligente Suche"
        )
        for language in ["en", "de"] {
            XCTAssertEqual(
                try localizedValue("mlsearch.scope_text", language: language, in: packageCatalog),
                "OCR"
            )
        }
        XCTAssertNil(try localizedValue("mlsearch.scope_all", language: "en", in: packageCatalog))
        XCTAssertNil(try localizedValue("mlsearch.settings_title", language: "en", in: packageCatalog))
    }

    func testSmartSearchProductNameIsNotDuplicatedAcrossLocalizedValues() throws {
        let data = try Data(contentsOf: packageCatalog)
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let strings = json["strings"] as? [String: Any] ?? [:]
        for (language, productName) in [("en", "Smart Search"), ("de", "Intelligente Suche")] {
            let exactMatches = strings.values.compactMap { entry -> String? in
                let entry = entry as? [String: Any]
                let localizations = entry?["localizations"] as? [String: Any]
                let localization = localizations?[language] as? [String: Any]
                let unit = localization?["stringUnit"] as? [String: Any]
                return unit?["value"] as? String
            }.filter { $0 == productName }
            XCTAssertEqual(exactMatches, [productName])
        }
    }

    func testSharedSelectionAndFileSizePresentation() {
        XCTAssertEqual(L10n.selectionCenterText(selectedCount: -1), L10n.string("selection.select_items"))
        XCTAssertEqual(L10n.selectionCenterText(selectedCount: 0), L10n.string("selection.select_items"))
        XCTAssertEqual(L10n.selectionCenterText(selectedCount: 1), L10n.string("selection.count_selected \(1)"))
        XCTAssertEqual(L10n.selectionCenterText(selectedCount: 3), L10n.string("selection.count_selected \(3)"))
        XCTAssertFalse(L10n.fileSize(1_024).isEmpty)
    }

    /// Every key has both languages. The listed keys must also still exist in their catalog, so a lost key is
    /// reported even though it leaves no entry to check.
    func testEveryKeyHasEnglishAndGerman() throws {
        let required: [(name: String, url: URL, keys: [String])] = [
            (
                "App", appCatalog,
                [
                    "login.tagline", "menu.upload_photos",
                    "a11y.download_count_selected_originals %lld",
                    "export.burst_load_failed",
                ]
            ),
            (
                "Mobile", mobileCatalog,
                [
                    "tab.collections", "loading.library_title", "loading.preparing_count %lld",
                    "auth.sign_in_prompt",
                    "viewer.share_action", "viewer.restore_action",
                    "viewer.share_burst_load_failed", "viewer.share_failed_photos", "viewer.share_failed",
                    "viewer.share_failed_video",
                ]
            ),
            (
                "Package", packageCatalog,
                [
                    "action.delete", "trash.delete_other %lld",
                    "tag.favorites", "library.view_all_photos", "collections.map", "collections.section_albums",
                    "collections.section_media_types", "collections.section_utilities", "collections.trash",
                    "error.video.unsupported_codec", "upload.state_queued",
                    "upload.queue_stats %lld %lld %lld", "action.retry", "infopanel.dimensions",
                    "empty.no_photos_title", "empty.trash_title", "library.title", "action.cancel",
                    "settings.photos_backup_explainer", "map.empty_message", "selection.select_items",
                    "settings.sign_out", "settings.account_tab", "settings.backup_tab", "settings.about",
                    "settings.photos_backup_scope", "settings.release_notes",
                    "auth.progress_waiting_for_browser", "sign_out.confirmation_title %@",
                    "sign_out.confirmation_message", "brand.independence_notice",
                    "login.account_requirement", "settings.tip_jar_title",
                    "settings.bug_report_action", "settings.bug_report_instructions",
                    "settings.bug_report_download",
                    "settings.bug_report_support_failed",
                    "device.requires_metal3 %@",
                    "device.unsupported_reassurance", "device.unsupported_title",
                    "albums.photo_count %lld",
                    "trash.empty_blocked_merge_message", "trash.empty_blocked_journal_message",
                    "trash.empty_failed_message",
                    "trash.delete_one", "trash.delete_video", "trash.delete_item", "trash.delete_items %lld",
                    "trash.message_one", "trash.message_other", "selection.delete_one", "selection.delete_other %lld",
                    "backup.bulk_count_one %@", "backup.bulk_count_other %@", "backup.bulk_action %@",
                    "backup.bulk_title_one %@", "backup.bulk_title_other %@", "backup.bulk_message",
                    "backup.bulk_progress_one %@ %@", "backup.bulk_progress_other %@ %@",
                    "backup.bulk_outcome_one %@ %@ %@", "backup.bulk_outcome_other %@ %@ %@",
                    "backup.bulk_queued_detail", "backup.bulk_cancelled", "backup.bulk_dismiss_result",
                    "albumsync.bulk_action %@", "albumsync.bulk_title_one %@", "albumsync.bulk_title_other %@",
                    "albumsync.bulk_message", "albumsync.bulk_outcome_one %@ %@ %@",
                    "albumsync.bulk_outcome_other %@ %@ %@", "albumsync.bulk_restored_detail",
                    "albumsync.error_restore_photo", "contextmenu.restore", "settings.privacy_widgets",
                    "settings.privacy_widgets_footer", "widget.off", "widget.onthisday.no_earlier_photos",
                    "backup.excluded_include_failed", "error.series_library_unavailable", "viewer.revert_original",
                    "viewer.revert_original_title", "viewer.revert_original_message", "viewer.revert_original_confirm",
                    "viewer.revert_original_failed", "duplicates.merging_title",
                    "duplicates.merge_progress_group %@ %@", "duplicates.merge_progress_size %@ %@",
                    "duplicates.stopping", "duplicates.stop", "duplicates.none_merged",
                    "duplicates.groups_merged %@ %@", "duplicates.thumbnail_unavailable",
                    "backup.phase_first_completed", "backup.hint_large_backup", "backup.hint_large_backup_mac",
                    "backup.detail_first_completed %lld", "backup.summary_waiting", "backup.folder_incomplete",
                    "upload.state_skipped_trashed", "backup.phase_waiting_wifi", "backup.detail_waiting_wifi",
                ]
            ),
        ]
        for (name, url, keys) in required {
            let cov = try loadCatalog(url).coverage
            XCTAssertFalse(cov.isEmpty, "\(name) catalog is empty")
            for (key, langs) in cov {
                XCTAssertTrue(langs.contains("en"), "\(name) catalog: \(key) has no English value")
                XCTAssertTrue(langs.contains("de"), "\(name) catalog: \(key) has no German value")
            }
            for key in keys { XCTAssertNotNil(cov[key], "\(name) catalog lost \(key)") }
        }
    }

    func testEveryLocalizationKeyHasExactlyOneOwningCatalog() throws {
        let catalogs = [
            "macOS": try loadCatalog(appCatalog).coverage,
            "iOS": try loadCatalog(mobileCatalog).coverage,
            "Core": try loadCatalog(packageCatalog).coverage,
        ]
        let names = Array(catalogs.keys).sorted()
        for firstIndex in names.indices {
            for secondIndex in names.indices where secondIndex > firstIndex {
                let first = names[firstIndex]
                let second = names[secondIndex]
                let duplicates = Set(catalogs[first]!.keys).intersection(catalogs[second]!.keys)
                XCTAssertTrue(
                    duplicates.isEmpty,
                    "\(first) and \(second) both own localization keys: \(duplicates.sorted())"
                )
            }
        }
    }

    //
    // note: String Catalogs are compiled to `.lproj/.strings` by Xcode's build system (xcstringstool).
    // Plain command-line SwiftPM (`swift build`/`swift test`) copies the raw `.xcstrings` into the bundle
    // *without* compiling it, so at runtime under `swift test` the package facade can't resolve the
    // catalog. The shipping app is built with `xcodebuild`, where these resolve correctly (verified by
    // the presence of `de.lproj` in the built app and package bundles). The runtime-resolution checks
    // below therefore skip when the catalog isn't compiled, so `swift test` stays green while the checks
    // still run (and pass) under an Xcode build. The catalog-content checks above need no such guard.

    /// Whether the package String Catalog was compiled into the resource bundle (Xcode build) vs. copied
    /// raw (plain SwiftPM).
    private var catalogCompiledIntoBundle: Bool {
        L10n.resourceBundle.localizations.contains("de")
    }

    func testPackageBundleAdvertisesEnglishAndGerman() throws {
        try XCTSkipUnless(
            catalogCompiledIntoBundle,
            "String Catalog not compiled (plain SwiftPM build) - validated under xcodebuild.")
        let available = Set(L10n.resourceBundle.localizations)
        XCTAssertTrue(available.contains("en"), "package bundle should advertise English")
        XCTAssertTrue(available.contains("de"), "package bundle should advertise German")
    }

    func testUnsupportedLanguageFallsBackToEnglish() {
        // A user who prefers an unsupported language (French) resolves to the development language. This
        // exercises the fallback resolution regardless of whether German is compiled into the bundle.
        let available = L10n.resourceBundle.localizations
        let resolved = Bundle.preferredLocalizations(from: available, forPreferences: ["fr-FR", "fr"]).first
        XCTAssertEqual(resolved, "en", "unsupported language should fall back to English")
    }

    func testFacadeResolvesAKnownKey() throws {
        try XCTSkipUnless(
            catalogCompiledIntoBundle,
            "String Catalog not compiled (plain SwiftPM build) - validated under xcodebuild.")
        // The facade returns a real translation, not the raw key.
        let favorites = L10n.string("tag.favorites")
        XCTAssertFalse(favorites.isEmpty)
        XCTAssertNotEqual(favorites, "tag.favorites")
    }

    func testNoReintroducedHardcodedGermanUIStrings() {
        // Specific phrases belong only in the catalogs. Search quoted literals so prose and comments
        // do not trip the guard. (Intentional
        // inline locale fallbacks such as ViewerTitleFormatter's "Foto"/"von" are deliberately excluded.)
        let forbidden = [
            "\"Wiedergabe fehlgeschlagen\"",
            "\"Offline-Mediathek\"",
            "\"Originale & Videos offline behalten\"",
            "\"Dies ist kein Video.\"",
            "\"Mediathek / Offline\"",
            "\"Offline-Cache löschen",
        ]
        let roots = [
            repoRoot.appendingPathComponent("App"),
            repoRoot.appendingPathComponent("iOSApp"),
            repoRoot.appendingPathComponent("iOSWidget"),
            repoRoot.appendingPathComponent("Packages/EncryptedMemoriesKit/Sources"),
        ]
        let fm = FileManager.default
        for root in roots {
            guard let e = fm.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in e where url.pathExtension == "swift" {
                let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
                for phrase in forbidden {
                    XCTAssertFalse(
                        text.contains(phrase),
                        "\(url.lastPathComponent) reintroduced a hardcoded German UI string: \(phrase)")
                }
            }
        }
    }
}

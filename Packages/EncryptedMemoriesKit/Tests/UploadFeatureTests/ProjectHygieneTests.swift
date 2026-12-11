import ImageIO
import XCTest

final class ProjectHygieneTests: XCTestCase {
    /// Returns the repository root, five levels above this test file.
    private var repoRoot: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url
    }

    private var appDir: URL { repoRoot.appendingPathComponent("App") }
    private var uploadCoreDir: URL {
        repoRoot.appendingPathComponent("Packages/EncryptedMemoriesKit/Sources/UploadCore")
    }

    private func appSourceFiles() -> [URL] {
        sourceFiles(in: appDir)
    }

    private func sourceFiles(in directory: URL) -> [URL] {
        let fm = FileManager.default
        guard let e = fm.enumerator(at: directory, includingPropertiesForKeys: nil) else { return [] }
        return e.compactMap { $0 as? URL }
            .filter { ["swift", "m", "h", "mm"].contains($0.pathExtension.lowercased()) }
    }

    private func targetBlock(named target: String, in projectYML: String) -> String {
        guard let start = projectYML.range(of: "  \(target):")?.lowerBound else { return "" }
        let tail = projectYML[start...]
        guard let next = tail.range(of: "\n  [A-Za-z0-9_]+:", options: .regularExpression)?.lowerBound,
            next != tail.startIndex
        else {
            return String(tail)
        }
        return String(tail[..<next])
    }

    /// SwiftLint reads every source folder of the apps and the widget.
    func testSwiftLintIncludesEverySourceFolderOfTheAppsAndTheWidget() throws {
        let project = try String(contentsOf: repoRoot.appendingPathComponent("project.yml"), encoding: .utf8)
        let lint = try String(contentsOf: repoRoot.appendingPathComponent(".swiftlint.yml"), encoding: .utf8)
        let included = Set(
            lint.components(separatedBy: "excluded:")[0].split(separator: "\n")
                .filter { $0.hasPrefix("  - ") }.map { $0.dropFirst(4).trimmingCharacters(in: .whitespaces) })
        var folders: [String] = []
        for target in ["EncryptedMemories", "EncryptedMemoriesMobile", "EncryptedMemoriesMobileWidget"] {
            let block = targetBlock(named: target, in: project)
            guard let sources = block.components(separatedBy: "    sources:\n").dropFirst().first else {
                XCTFail("\(target) has no sources")
                continue
            }
            for line in sources.split(separator: "\n") {
                guard line.hasPrefix("      - ") else { break }
                let entry = line.dropFirst(8).trimmingCharacters(in: .whitespaces)
                if !entry.contains("/"), !entry.contains(".") { folders.append(entry) }
            }
        }
        XCTAssertTrue(folders.contains("iOSWidget"), "the widget target reads its sources from iOSWidget")
        for folder in folders { XCTAssertTrue(included.contains(folder), "SwiftLint must include \(folder)") }
    }

    func testFaceIDPurposeBelongsOnlyToTheMobileApp() throws {
        let project = try String(contentsOf: repoRoot.appendingPathComponent("project.yml"), encoding: .utf8)
        let mac = targetBlock(named: "EncryptedMemories", in: project)
        XCTAssertFalse(mac.contains("NSFaceIDUsageDescription"))
        XCTAssertFalse(mac.contains("InfoPlist.xcstrings"))
        XCTAssertFalse(project.contains("INFOPLIST_KEY_NSFaceIDUsageDescription"))

        let mobileData = try Data(contentsOf: repoRoot.appendingPathComponent("iOSApp/Info.plist"))
        let mobile = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: mobileData, format: nil) as? [String: Any])
        XCTAssertEqual(mobile["NSFaceIDUsageDescription"] as? String, "The app uses Face ID to unlock your library.")
        let german = repoRoot.appendingPathComponent("iOSApp/de.lproj/InfoPlist.strings")
        let translations = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: Data(contentsOf: german), format: nil) as? [String: String]
        )
        XCTAssertEqual(
            translations["NSFaceIDUsageDescription"], "Die App verwendet Face ID, um deine Mediathek zu entsperren."
        )
    }

    /// The iOS catalog declares the dark rendition; both catalogs reference existing files of the declared size.
    /// The iOS renditions must be opaque. The macOS catalog is the light fallback for the Icon Composer document.
    func testAppIconCatalogsHaveValidRenditions() throws {
        for platform in ["App", "iOSApp"] {
            let directory = repoRoot.appendingPathComponent("\(platform)/Assets.xcassets/AppIcon.appiconset")
            let data = try Data(contentsOf: directory.appendingPathComponent("Contents.json"))
            let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let images = try XCTUnwrap(catalog["images"] as? [[String: Any]])
            let dark = images.filter { image in
                let appearances = image["appearances"] as? [[String: String]] ?? []
                return appearances.contains { $0["appearance"] == "luminosity" && $0["value"] == "dark" }
            }
            if platform == "iOSApp" {
                XCTAssertFalse(dark.isEmpty, "\(platform) must declare a dark app icon")
            }
            for image in images {
                let filename = try XCTUnwrap(image["filename"] as? String)
                let url = directory.appendingPathComponent(filename)
                let bytes = try Data(contentsOf: url)
                let source = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil), filename)
                let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil), filename)
                let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
                let size = try XCTUnwrap(image["size"] as? String).split(separator: "x").compactMap { Int($0) }
                let scale = try XCTUnwrap(Int((image["scale"] as? String ?? "1x").dropLast()))
                XCTAssertEqual(size.count, 2, filename)
                guard size.count == 2 else { continue }
                XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int, size[0] * scale, filename)
                XCTAssertEqual(properties[kCGImagePropertyPixelHeight] as? Int, size[1] * scale, filename)
                if platform == "iOSApp" {
                    switch decoded.alphaInfo {
                    case .none, .noneSkipFirst, .noneSkipLast: break
                    default: XCTFail("\(filename) must have no alpha channel")
                    }
                }
            }
        }
    }

    /// macOS 26 takes its dark icon from the Icon Composer document: one layer is visible in the default
    /// appearance, another only in the dark appearance, and both artworks exist and differ.
    func testMacIconComposerDocumentDeclaresDarkAppearance() throws {
        let document = appDir.appendingPathComponent("AppIcon.icon")
        let data = try Data(contentsOf: document.appendingPathComponent("icon.json"))
        let icon = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let groups = try XCTUnwrap(icon["groups"] as? [[String: Any]])
        var visibleDefault: [String] = []
        var visibleDark: [String] = []
        for layer in groups.flatMap({ $0["layers"] as? [[String: Any]] ?? [] }) {
            let name = try XCTUnwrap(layer["image-name"] as? String)
            let artwork = try Data(contentsOf: document.appendingPathComponent("Assets/\(name)"))
            XCTAssertFalse(artwork.isEmpty, "\(name) is empty")
            let specializations = layer["opacity-specializations"] as? [[String: Any]] ?? []
            let defaultOpacity = specializations.first { $0["appearance"] == nil }?["value"] as? Double ?? 1
            let darkOpacity = specializations.first { $0["appearance"] as? String == "dark" }?["value"] as? Double
            if defaultOpacity > 0 { visibleDefault.append(name) }
            if (darkOpacity ?? defaultOpacity) > 0 { visibleDark.append(name) }
        }
        XCTAssertFalse(visibleDefault.isEmpty, "the default appearance shows no layer")
        XCTAssertFalse(visibleDark.isEmpty, "the dark appearance shows no layer")
        XCTAssertTrue(
            Set(visibleDefault).isDisjoint(with: visibleDark),
            "the dark appearance must show other artwork than the default appearance")
        let light = try Data(contentsOf: document.appendingPathComponent("Assets/\(visibleDefault[0])"))
        let darkArtwork = try Data(contentsOf: document.appendingPathComponent("Assets/\(visibleDark[0])"))
        XCTAssertNotEqual(light, darkArtwork)
    }

    /// The offline account must never enter the distributed archive.
    func testUpgradeFixtureFlagIsAbsentFromArchiveConfiguration() throws {
        let marker = "ENCRYPTED_MEMORIES_UPGRADE_TEST"
        for path in ["project.yml", "Packages/EncryptedMemoriesKit/Package.swift"] {
            let contents = try String(contentsOf: repoRoot.appendingPathComponent(path), encoding: .utf8)
            XCTAssertFalse(contents.contains(marker), "\(path) enables an offline entry in the shipping build")
        }
        let workflow = try String(
            contentsOf: repoRoot.appendingPathComponent(".github/workflows/testflight-internal.yml"), encoding: .utf8)
        // The isolated builder supplies the flag. Workflow, job, and step environments must not inherit it.
        XCTAssertFalse(workflow.contains(marker), "The release workflow enables an offline entry in the shipping build")
    }

    // Production app target uses no known private Apple API or framework.
    func testNoPrivateAppleAPIInProductionTarget() {
        let banned = ["PPApplePrivate", "loadPrivateFrameworks", "filterWithType:", "CAFilterClassNames"]
        for url in appSourceFiles() {
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            for marker in banned {
                XCTAssertFalse(
                    text.contains(marker),
                    "\(url.lastPathComponent) contains private-API marker “\(marker)”")
            }
        }
    }

    func testEncryptedMemoriesBundleIdentifiersMatchReleaseConfiguration() throws {
        let project = try String(
            contentsOf: repoRoot.appendingPathComponent("project.yml"),
            encoding: .utf8
        )
        XCTAssertEqual(
            project.components(separatedBy: "PRODUCT_BUNDLE_IDENTIFIER: at.oncloud.encryptedmemories\n").count - 1,
            2,
            "iOS/iPadOS and macOS must use the same universal-purchase bundle identifier"
        )
        XCTAssertTrue(project.contains("PRODUCT_BUNDLE_IDENTIFIER: at.oncloud.encryptedmemories.tests"))
        // An app extension's identifier must extend its app's identifier; the release signs it with its own profile.
        for widget in ["EncryptedMemoriesMobileWidget", "EncryptedMemoriesWidget"] {
            XCTAssertTrue(
                targetBlock(named: widget, in: project)
                    .contains("PRODUCT_BUNDLE_IDENTIFIER: at.oncloud.encryptedmemories.widget\n"), widget)
        }
        XCTAssertFalse(
            project.contains("PRODUCT_BUNDLE_IDENTIFIER: at.oncloud.encryptedmemories.marketing-ui-tests"),
            "The private marketing UI test target must not be present in the public project"
        )

        let macTarget = targetBlock(named: "EncryptedMemories", in: project)
        XCTAssertTrue(macTarget.contains("INFOPLIST_KEY_ITSAppUsesNonExemptEncryption: NO"))

        let mobileInfoData = try Data(
            contentsOf: repoRoot.appendingPathComponent("iOSApp/Info.plist")
        )
        let mobileInfo = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: mobileInfoData, format: nil) as? [String: Any]
        )
        XCTAssertEqual(mobileInfo["ITSAppUsesNonExemptEncryption"] as? Bool, false)
    }

    func testAppleTargetsRequireOS26OrNewer() throws {
        let projectYML = try String(
            contentsOf: repoRoot.appendingPathComponent("project.yml"),
            encoding: .utf8
        )
        for target in [
            "EncryptedMemories",
            "EncryptedMemoriesMobile",
            "EncryptedMemoriesMobileWidget",
            "EncryptedMemoriesWidget",
            "EncryptedMemoriesMobileTests",
            "EncryptedMemoriesMobileUITests",
        ] {
            let block = targetBlock(named: target, in: projectYML)
            XCTAssertFalse(block.isEmpty, "project.yml must define \(target)")
            XCTAssertTrue(block.contains("deploymentTarget: \"26.0\""), "\(target) must require OS 26.0+")
        }

        let manifest = try String(
            contentsOf: repoRoot.appendingPathComponent("Packages/EncryptedMemoriesKit/Package.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(manifest.contains("platforms: [.macOS(\"26.0\"), .iOS(\"26.0\")]"))
    }

    /// The Mac grid adds this type to dragged photos (`PhotoDragReference.typeIdentifier`); the sidebar accepts it
    /// only when the app exports it, so a missing declaration silently disables dropping photos on albums.
    func testMacAppExportsThePhotoDragReferenceType() throws {
        let plist = try String(contentsOf: repoRoot.appendingPathComponent("App/Info.plist"), encoding: .utf8)
        XCTAssertTrue(plist.contains("<key>UTExportedTypeDeclarations</key>"))
        XCTAssertTrue(plist.contains("<string>at.oncloud.encryptedmemories.photo-reference</string>"))
    }

    /// The package gates use only the pinned package versions, and CI stops on an unexpected Xcode.
    func testBuildGatesStopOnPackageDriftAndOnAnotherXcode() throws {
        func read(_ path: String) throws -> String {
            try String(contentsOf: repoRoot.appendingPathComponent(path), encoding: .utf8)
        }
        for script in ["scripts/verify-tests.sh", "scripts/verify-universal-core.sh"] {
            let invocations = try read(script).components(separatedBy: "xcrun swift test").dropFirst()
            XCTAssertFalse(invocations.isEmpty, script)
            for invocation in invocations {
                // The command ends at the first line without a continuation backslash.
                var lines: [String] = []
                for line in invocation.components(separatedBy: "\n") {
                    lines.append(line)
                    if !line.hasSuffix("\\") { break }
                }
                let command = lines.joined(separator: "\n")
                XCTAssertTrue(command.contains("--force-resolved-versions"), "\(script): \(command)")
            }
        }
        let action = try read(".github/actions/prepare-apple-build/action.yml")
        XCTAssertTrue(action.contains("--force-resolved-versions \\\n          resolve"))
        XCTAssertTrue(action.contains("EXPECTED_XCODE_VERSION: ${{ inputs.xcode-version }}"))
        XCTAssertTrue(action.contains("EXPECTED_XCODE_BUILD: ${{ inputs.xcode-build }}"))
        XCTAssertTrue(action.contains("set -euo pipefail\n        bash .github/scripts/verify_xcode_toolchain.sh"))

        let toolchain = try read(".github/scripts/verify_xcode_toolchain.sh")
        XCTAssertTrue(toolchain.contains("set -euo pipefail"))
        // The action inputs hold the only copy of the pins; an empty or missing value fails.
        XCTAssertTrue(
            toolchain.contains(
                #"[[ -n "${EXPECTED_XCODE_VERSION:-}" && -n "${EXPECTED_XCODE_BUILD:-}" ]] || release_fail toolchain"#
            ))
        XCTAssertTrue(toolchain.contains(#"expected_version="$EXPECTED_XCODE_VERSION""#))
        XCTAssertTrue(toolchain.contains(#"expected_build="$EXPECTED_XCODE_BUILD""#))
        XCTAssertFalse(toolchain.contains("27.1"))
        XCTAssertFalse(toolchain.contains("27A9275"))
        // CI stops on another Xcode version. A different build of the reviewed version only warns: the hosted image
        // replaces the build of an Xcode version without notice, and that is no defect of the code (#1773).
        XCTAssertTrue(
            toolchain.contains(#"[[ "$xcode_version" == "$expected_version" ]] || release_fail toolchain"#))
        XCTAssertFalse(toolchain.contains(#""$xcode_build" == "$expected_build" ]] || release_fail"#))
        XCTAssertTrue(toolchain.contains("::warning title=Xcode build differs from the reviewed build::"))
    }

    func testProtonAppVersionHeaderInputsReachEveryShippedApp() throws {
        func read(_ path: String) throws -> String {
            try String(contentsOf: repoRoot.appendingPathComponent(path), encoding: .utf8)
        }
        let project = try read("project.yml")

        // x-pm-appversion is built from these bundle keys; both platforms must carry them.
        for plist in ["iOSApp/Info.plist", "App/Info.plist"] {
            let contents = try read(plist)
            XCTAssertTrue(contents.contains("<key>EncryptedMemoriesBuildCommit</key>"), plist)
            XCTAssertTrue(
                contents.contains(
                    "<key>EncryptedMemoriesProtonChannel</key>\n\t<string>$(ENCRYPTED_MEMORIES_PROTON_CHANNEL)</string>"
                ),
                plist
            )
        }
        XCTAssertTrue(project.contains("INFOPLIST_FILE: App/Info.plist"))
        XCTAssertTrue(project.contains("ENCRYPTED_MEMORIES_PROTON_CHANNEL: alpha"))
    }

    /// Background execution stays limited to the two BGProcessingTask identifiers and the one BGAppRefreshTask
    /// identifier that the app registers. A refresh task needs the `fetch` mode (BackgroundTasks BGTask.h). App Review
    /// rejects keep-alive modes, and an undeclared identifier fails registration only at runtime.
    func testIOSBackgroundTaskDeclarationsStayMinimal() throws {
        let infoData = try Data(contentsOf: repoRoot.appendingPathComponent("iOSApp/Info.plist"))
        let info = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: infoData, options: [], format: nil) as? [String: Any]
        )
        XCTAssertNotNil(info["NSPhotoLibraryUsageDescription"], "photo backup needs a usage description on iOS")
        XCTAssertEqual(
            info["BGTaskSchedulerPermittedIdentifiers"] as? [String],
            [
                "at.oncloud.encryptedmemories.photo-backup.processing",
                "at.oncloud.encryptedmemories.smart-search.processing",
                "at.oncloud.encryptedmemories.photo-backup.refresh",
                // One continued processing task per tap; each submission adds its own suffix (#1108).
                "at.oncloud.encryptedmemories.photo-backup.continued.*",
            ])
        XCTAssertEqual(
            info["UIBackgroundModes"] as? [String], ["fetch", "processing"], "no keep-alive background mode")
    }

    func testPhotoLibraryBackupAdapterStaysUIAndSDKFree() {
        let adapterDir = repoRoot.appendingPathComponent(
            "Packages/EncryptedMemoriesKit/Sources/PhotoLibraryBackupAdapter")
        let files = sourceFiles(in: adapterDir)
        XCTAssertFalse(files.isEmpty, "the PhotoKit adapter target must exist")
        for url in files {
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            let importLines = Set(
                text.split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { $0.hasPrefix("import ") }
            )
            // Photos is this target's purpose; UI frameworks, OS scheduling, and the SDK are not.
            for forbidden in [
                "import UIKit",
                "import AppKit",
                "import SwiftUI",
                "import BackgroundTasks",
                "import ProtonDriveSDK",
                "import ProtonCore",
            ] {
                XCTAssertFalse(
                    importLines.contains(forbidden),
                    "\(url.lastPathComponent) must keep \(forbidden) out of the shared PhotoKit adapter")
            }
        }
    }

    func testAlbumSyncCoreStaysPureSwift() {
        let coreDir = repoRoot.appendingPathComponent("Packages/EncryptedMemoriesKit/Sources/AlbumSyncCore")
        let files = sourceFiles(in: coreDir)
        XCTAssertFalse(files.isEmpty, "the AlbumSyncCore target must exist")
        for url in files {
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            let importLines = Set(
                text.split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { $0.hasPrefix("import ") }
            )
            // The sync engine is universal: platform frameworks, PhotoKit, and the SDK live in
            // adapters only.
            for forbidden in [
                "import UIKit",
                "import AppKit",
                "import SwiftUI",
                "import Photos",
                "import PhotosUI",
                "import BackgroundTasks",
                "import ProtonDriveSDK",
                "import ProtonCore",
            ] {
                XCTAssertFalse(
                    importLines.contains(forbidden),
                    "\(url.lastPathComponent) must keep \(forbidden) out of AlbumSyncCore")
            }
        }
    }

    func testMobileAppStoreDeviceCapabilitiesDeclareRendererFloor() throws {
        let infoData = try Data(contentsOf: repoRoot.appendingPathComponent("iOSApp/Info.plist"))
        let info = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: infoData, options: [], format: nil) as? [String: Any]
        )
        let capabilities = try XCTUnwrap(info["UIRequiredDeviceCapabilities"] as? [String])

        XCTAssertTrue(capabilities.contains("arm64"))
        XCTAssertTrue(capabilities.contains("metal"))
        XCTAssertTrue(
            capabilities.contains("iphone-ipad-minimum-performance-a12"),
            "App Store distribution must exclude devices below the closest available hardware floor"
        )

        let project = try String(
            contentsOf: repoRoot.appendingPathComponent("project.yml"),
            encoding: .utf8
        )
        XCTAssertTrue(project.contains("SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD: NO"))
        XCTAssertTrue(project.contains("SUPPORTS_XR_DESIGNED_FOR_IPHONE_IPAD: NO"))
        XCTAssertTrue(project.contains("INFOPLIST_KEY_NSHumanReadableCopyright:"))
    }

    func testUploadCoreStaysPlatformAndSDKAgnostic() {
        for url in sourceFiles(in: uploadCoreDir) {
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            let importLines = Set(
                text.split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { $0.hasPrefix("import ") }
            )
            for forbidden in [
                "import AppKit",
                "import UIKit",
                "import Photos",
                "import PhotosUI",
                "import BackgroundTasks",
                "import ProtonDriveSDK",
                "import ProtonCore",
            ] {
                XCTAssertFalse(
                    importLines.contains(forbidden),
                    "\(url.lastPathComponent) must keep platform/API adapters out of UploadCore")
            }
        }
    }

    func testMacAppEntitlementsStaySandboxedAndMinimal() throws {
        let entitlementsURL = repoRoot.appendingPathComponent("App/EncryptedMemories.entitlements")
        let data = try Data(contentsOf: entitlementsURL)
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
            "macOS entitlements must remain a dictionary plist"
        )

        for required in [
            "com.apple.security.app-sandbox",
            "com.apple.security.network.client",
            "com.apple.security.files.user-selected.read-write",
            // Folder backup persists the user's chosen folders as security-scoped bookmarks.
            "com.apple.security.files.bookmarks.app-scope",
            // Photos-library backup reads originals through PhotoKit.
            "com.apple.security.personal-information.photos-library",
        ] {
            XCTAssertEqual(plist[required] as? Bool, true, "missing required entitlement \(required)")
        }

        for forbidden in [
            "com.apple.security.cs.disable-library-validation",
            "com.apple.security.cs.allow-unsigned-executable-memory",
            "com.apple.security.cs.allow-jit",
            "com.apple.security.files.downloads.read-write",
            "com.apple.security.files.pictures.read-write",
            "com.apple.security.temporary-exception.files.absolute-path.read-write",
            "com.apple.security.temporary-exception.files.home-relative-path.read-write",
        ] {
            XCTAssertNil(plist[forbidden], "entitlement \(forbidden) must not be present without a documented need")
        }
    }

    /// The widget extension is its own bundle on iOS and macOS: each app embeds it, it declares its own privacy
    /// manifest and both languages of the package catalog, and it collects and tracks nothing. Its Release binary
    /// links PhotosCore code that reads the app's own defaults and checks free space before a write, so it declares
    /// those two reasons, as the app does.
    func testWidgetExtensionShipsItsOwnPrivacyManifestAndLanguages() throws {
        let project = try String(contentsOf: repoRoot.appendingPathComponent("project.yml"), encoding: .utf8)
        let widget = targetBlock(named: "EncryptedMemoriesMobileWidget", in: project)
        XCTAssertTrue(widget.contains("type: app-extension"))
        XCTAssertTrue(widget.contains("      - iOSWidget\n"), "the widget compiles its own tree, with its manifest")
        XCTAssertTrue(widget.contains("APPLICATION_EXTENSION_API_ONLY: YES"))
        XCTAssertTrue(
            targetBlock(named: "EncryptedMemoriesMobile", in: project).contains(
                "      - target: EncryptedMemoriesMobileWidget\n"),
            "the iOS app embeds the widget"
        )
        // The macOS widget compiles the same widget source with the same manifest and Info.plist.
        let macWidget = targetBlock(named: "EncryptedMemoriesWidget", in: project)
        XCTAssertTrue(macWidget.contains("type: app-extension"))
        XCTAssertTrue(macWidget.contains("platform: macOS"))
        XCTAssertTrue(macWidget.contains("      - iOSWidget/OnThisDayWidget.swift\n"))
        XCTAssertTrue(macWidget.contains("      - iOSWidget/PrivacyInfo.xcprivacy\n"))
        XCTAssertTrue(macWidget.contains("INFOPLIST_FILE: iOSWidget/Info.plist"))
        XCTAssertTrue(macWidget.contains("APPLICATION_EXTENSION_API_ONLY: YES"))
        XCTAssertTrue(
            targetBlock(named: "EncryptedMemories", in: project).contains("      - target: EncryptedMemoriesWidget\n"),
            "the macOS app embeds the widget"
        )

        let info = try XCTUnwrap(
            PropertyListSerialization.propertyList(
                from: try Data(contentsOf: repoRoot.appendingPathComponent("iOSWidget/Info.plist")),
                format: nil
            ) as? [String: Any]
        )
        let extensionInfo = try XCTUnwrap(info["NSExtension"] as? [String: Any])
        XCTAssertEqual(extensionInfo["NSExtensionPointIdentifier"] as? String, "com.apple.widgetkit-extension")
        XCTAssertEqual(info["CFBundleLocalizations"] as? [String], ["en", "de"])

        let manifest = try XCTUnwrap(
            PropertyListSerialization.propertyList(
                from: try Data(contentsOf: repoRoot.appendingPathComponent("iOSWidget/PrivacyInfo.xcprivacy")),
                format: nil
            ) as? [String: Any]
        )
        XCTAssertEqual(manifest["NSPrivacyTracking"] as? Bool, false)
        XCTAssertEqual((manifest["NSPrivacyTrackingDomains"] as? [String])?.isEmpty, true)
        XCTAssertEqual(
            (manifest["NSPrivacyCollectedDataTypes"] as? [Any])?.isEmpty, true, "the widget collects nothing")
        let apiTypes = try XCTUnwrap(manifest["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        XCTAssertEqual(
            Dictionary(
                uniqueKeysWithValues: apiTypes.compactMap { entry -> (String, [String])? in
                    guard let type = entry["NSPrivacyAccessedAPIType"] as? String,
                        let reasons = entry["NSPrivacyAccessedAPITypeReasons"] as? [String]
                    else { return nil }
                    return (type, reasons)
                }),
            [
                "NSPrivacyAccessedAPICategoryUserDefaults": ["CA92.1"],
                "NSPrivacyAccessedAPICategoryDiskSpace": ["E174.1"],
            ]
        )
    }

    func testPlatformAppsShipPrivacyManifestsForRequiredReasonAPIs() throws {
        let relativePath = "Shared/PrivacyInfo.xcprivacy"
        let data = try Data(contentsOf: repoRoot.appendingPathComponent(relativePath))
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
            "\(relativePath) must be a dictionary plist"
        )

        XCTAssertEqual(plist["NSPrivacyTracking"] as? Bool, false, "\(relativePath) must not declare tracking")
        let collectedData = try XCTUnwrap(plist["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
        let collectedDataByType = Dictionary(
            uniqueKeysWithValues: collectedData.compactMap { entry -> (String, [String: Any])? in
                guard let type = entry["NSPrivacyCollectedDataType"] as? String else { return nil }
                return (type, entry)
            }
        )
        XCTAssertEqual(
            Set(collectedDataByType.keys),
            [
                "NSPrivacyCollectedDataTypeCrashData",
                "NSPrivacyCollectedDataTypeOtherDiagnosticData",
            ]
        )
        for (type, entry) in collectedDataByType {
            XCTAssertEqual(entry["NSPrivacyCollectedDataTypeLinked"] as? Bool, false, "\(type) must not be linked")
            XCTAssertEqual(entry["NSPrivacyCollectedDataTypeTracking"] as? Bool, false, "\(type) must not track")
            XCTAssertEqual(
                entry["NSPrivacyCollectedDataTypePurposes"] as? [String],
                ["NSPrivacyCollectedDataTypePurposeAppFunctionality"]
            )
        }

        let apiTypes = try XCTUnwrap(
            plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]],
            "\(relativePath) must declare required-reason API use"
        )
        let reasonsByType = Dictionary(
            uniqueKeysWithValues: apiTypes.compactMap { entry -> (String, Set<String>)? in
                guard let type = entry["NSPrivacyAccessedAPIType"] as? String,
                    let reasons = entry["NSPrivacyAccessedAPITypeReasons"] as? [String]
                else { return nil }
                return (type, Set(reasons))
            }
        )

        XCTAssertEqual(reasonsByType["NSPrivacyAccessedAPICategoryUserDefaults"], ["CA92.1"])
        XCTAssertEqual(reasonsByType["NSPrivacyAccessedAPICategoryDiskSpace"], ["E174.1"])
        XCTAssertEqual(
            reasonsByType["NSPrivacyAccessedAPICategoryFileTimestamp"],
            ["C617.1", "3B52.1"]
        )

        let projectYML = try String(contentsOf: repoRoot.appendingPathComponent("project.yml"), encoding: .utf8)
        XCTAssertEqual(
            projectYML.components(separatedBy: "- Shared/PrivacyInfo.xcprivacy").count - 1,
            2,
            "macOS and iOS/iPadOS targets must embed the one shared privacy manifest"
        )
    }

    /// What one key pattern found in the scanned sources: its call sites, the keys it checked, and the keys that
    /// the catalog lacks.
    private struct KeyScan {
        var sites = 0
        var checked = 0
        var missing: [String] = []

        mutating func add(_ other: KeyScan) {
            sites += other.sites
            checked += other.checked
            missing += other.missing
        }
    }

    /// `L10n.string("key")`, with the key in capture group 1.
    private func literalKeyPattern() throws -> NSRegularExpression {
        try NSRegularExpression(pattern: #"L10n\.string\(\s*"((?:[^"\\]|\\.)*)""#)
    }

    /// `L10n.string(condition ? "a" : "b")`, with the keys in capture groups 1 and 2. The condition holds no string
    /// literal, no closing parenthesis and no line break, so a call with another argument followed by a ternary on
    /// the same line is not read as a ternary key.
    private func ternaryKeyPattern() throws -> NSRegularExpression {
        let key = #""((?:[^"\\]|\\.)*)""#
        return try NSRegularExpression(pattern: #"L10n\.string\(\s*[^"\n)]*?\?\s*"# + key + #"\s*:\s*"# + key)
    }

    /// Checks every key that `pattern` captures in `text` against `known`. This is the one place that holds the scan.
    private func scanKeys(
        in text: String, label: String, pattern: NSRegularExpression, known: Set<String>
    ) -> KeyScan {
        var scan = KeyScan()
        for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            scan.sites += 1
            for group in 1..<match.numberOfRanges {
                guard let keyRange = Range(match.range(at: group), in: text) else { continue }
                let key = String(text[keyRange])
                // An interpolated key resolves to a format key such as "a11y.grid.position %lld %lld".
                guard !key.contains("\\(") else { continue }
                scan.checked += 1
                if !known.contains(key) { scan.missing.append("\(label): \(key)") }
            }
        }
        return scan
    }

    /// The waiting lines of a watched folder quote a button and a line of the same row by name (#1643). Each quote
    /// equals the shipped text in English and German, so the person finds what the line names.
    func testTheFolderWaitingLinesQuoteTheShippedNames() throws {
        let data = try Data(contentsOf: repoRoot.appendingPathComponent("App/Localizable.xcstrings"))
        let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try XCTUnwrap(catalog["strings"] as? [String: Any])
        func value(_ key: String, _ language: String) throws -> String {
            let entry = try XCTUnwrap(strings[key] as? [String: Any], key)
            let localizations = try XCTUnwrap(entry["localizations"] as? [String: Any], key)
            let localization = try XCTUnwrap(localizations[language] as? [String: Any], "\(key) \(language)")
            let unit = try XCTUnwrap(localization["stringUnit"] as? [String: Any], "\(key) \(language)")
            return try XCTUnwrap(unit["value"] as? String, "\(key) \(language)")
        }
        for (language, open, close) in [("en", "“", "”"), ("de", "„", "“")] {
            let button = try value("settings.backup_folder_use_drive", language)
            let notConnected = try value("settings.backup_folder_not_connected", language)
            XCTAssertTrue(
                try value("settings.backup_folder_waits_for_other_folder_drive", language)
                    .contains(open + button + close), language)
            XCTAssertTrue(
                try value("settings.backup_folder_waits_for_other_folder", language)
                    .contains(open + notConnected + close), language)
        }
    }

    private func packageCatalogKeys() throws -> Set<String> {
        let data = try Data(
            contentsOf: repoRoot.appendingPathComponent(
                "Packages/EncryptedMemoriesKit/Sources/PhotosCore/Resources/Localizable.xcstrings"))
        let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return Set(try XCTUnwrap(catalog["strings"] as? [String: Any]).keys)
    }

    /// `L10n.string` reads the package catalog only. A literal key that this catalog lacks renders as the raw
    /// key, for example as a VoiceOver label, even when an app catalog holds it.
    ///
    /// The scan reads `L10n.string("key")` and `L10n.string(condition ? "a" : "b")`. Known blind spots, each
    /// unchecked here: interpolated keys, `L10n.string(dynamicKey:)`, a key held in a variable or returned by a
    /// function (`BackupStatus.titleKey`), `String(localized:)` and SwiftUI `Text("key")` reads (without a bundle
    /// they read the app catalog, not the package catalog), a nested ternary, and a ternary whose condition holds a string literal, a call or a line break.
    func testEveryLiteralLocalizationKeyHasACatalogEntry() throws {
        let known = try packageCatalogKeys()
        let patterns = (literal: try literalKeyPattern(), ternary: try ternaryKeyPattern())
        var literal = KeyScan()
        var ternary = KeyScan()
        let roots = ["App", "iOSApp", "iOSWidget", "Packages/EncryptedMemoriesKit/Sources"]
        for root in roots {
            var rootLiteral = KeyScan()
            for url in sourceFiles(in: repoRoot.appendingPathComponent(root)) where url.pathExtension == "swift" {
                let text = try String(contentsOf: url, encoding: .utf8)
                let label = url.lastPathComponent
                rootLiteral.add(scanKeys(in: text, label: label, pattern: patterns.literal, known: known))
                ternary.add(scanKeys(in: text, label: label, pattern: patterns.ternary, known: known))
            }
            XCTAssertGreaterThan(rootLiteral.checked, 0, "the scan must read the keys of \(root)")
            literal.add(rootLiteral)
        }
        XCTAssertGreaterThan(literal.checked, 100, "the scan must find the literal keys")
        // The four ternary calls of today: AlbumActionCoordinator, UIKitTimelineGridHostAccessibility (two) and
        // MobileViewerFilmstrip. A lower bound, so that a new call does not break the test.
        XCTAssertGreaterThanOrEqual(ternary.sites, 4, "the scan must find the ternary calls")
        XCTAssertGreaterThanOrEqual(ternary.checked, 8, "both branches of a ternary are keys")
        XCTAssertEqual(literal.missing + ternary.missing, [], "literal keys without a catalog entry")
    }

    func testTheKeyScanChecksBothBranchesOfATernary() throws {
        let known: Set<String> = ["a11y.video", "a11y.photo"]
        let pattern = try ternaryKeyPattern()

        let broken = #"""
            let kind = L10n.string(item.isVideo ? "a11y.video" : "a11y.phto")
            """#
        let brokenScan = scanKeys(in: broken, label: "fixture", pattern: pattern, known: known)
        XCTAssertEqual(brokenScan.missing, ["fixture: a11y.phto"])
        XCTAssertEqual(brokenScan.sites, 1)
        XCTAssertEqual(brokenScan.checked, 2)
        let literalScan = scanKeys(in: broken, label: "fixture", pattern: try literalKeyPattern(), known: known)
        XCTAssertEqual(literalScan.sites, 0, "the literal pattern does not read a ternary")

        let valid = #"""
            let kind = L10n.string(item.isVideo ? "a11y.video" : "a11y.photo")
            let other = L10n.string(item?.isVideo ?? false ? "a11y.photo" : "a11y.video")
            """#
        let validScan = scanKeys(in: valid, label: "fixture", pattern: pattern, known: known)
        XCTAssertEqual(validScan.missing, [])
        XCTAssertEqual(validScan.sites, 2)
        XCTAssertEqual(validScan.checked, 4)

        let interpolated = #"""
            let kind = L10n.string(item.isVideo ? "a11y.video" : "a11y.count \(count)")
            """#
        let interpolatedScan = scanKeys(in: interpolated, label: "fixture", pattern: pattern, known: known)
        XCTAssertEqual(interpolatedScan.missing, [], "an interpolated key stays out of the scan")
        XCTAssertEqual(interpolatedScan.checked, 1)
    }

    /// The en value of `key` in the string catalog at `catalog` (a path below the repository root).
    private func catalogValue(_ catalog: String, _ key: String) throws -> String {
        let data = try Data(contentsOf: repoRoot.appendingPathComponent(catalog))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try XCTUnwrap(root["strings"] as? [String: Any])
        let entry = try XCTUnwrap(strings[key] as? [String: Any], "\(catalog) has no key \(key)")
        let localizations = try XCTUnwrap(entry["localizations"] as? [String: Any])
        let localization = try XCTUnwrap(localizations["en"] as? [String: Any], "\(key) has no en localization")
        let unit = try XCTUnwrap(localization["stringUnit"] as? [String: Any], "\(key) en has no string unit")
        return try XCTUnwrap(unit["value"] as? String, "\(key) en has no value")
    }

    /// The `static let name = "value"` constants of the upgrade journey's `JourneyStrings` enum, by name.
    private func journeyStringConstants(in journey: String) throws -> [String: String] {
        let pattern = try NSRegularExpression(pattern: #"static let (\w+) = "((?:[^"\\]|\\.)*)""#)
        var constants: [String: String] = [:]
        for match in pattern.matches(in: journey, range: NSRange(journey.startIndex..., in: journey)) {
            guard let nameRange = Range(match.range(at: 1), in: journey),
                let valueRange = Range(match.range(at: 2), in: journey)
            else { continue }
            constants[String(journey[nameRange])] = String(journey[valueRange])
        }
        return constants
    }

    /// The installed-upgrade journey drives the shipped app and waits for its strings (#1772). Its `JourneyStrings`
    /// constants name the catalog key of each expected string; this test pins every constant to the en value of
    /// that key, so a text change fails a pull request here instead of the release upgrade gate.
    func testUpgradeJourneyStringsMatchTheShippedCatalog() throws {
        let journey = try String(
            contentsOf: repoRoot.appendingPathComponent("scripts/upgrade-test/UITests/UpgradeJourneyUITests.swift"),
            encoding: .utf8)
        let constants = try journeyStringConstants(in: journey)
        XCTAssertGreaterThanOrEqual(constants.count, 15, "the scan must find the journey's string constants")

        let photosCore = "Packages/EncryptedMemoriesKit/Sources/PhotosCore/Resources/Localizable.xcstrings"
        let productName = try catalogValue(photosCore, "mlsearch.product_name")
        let expected: [String: String] = [
            "completedBackupHeadline": try catalogValue(photosCore, "backup.phase_completed"),
            "enableBackup": try catalogValue(photosCore, "settings.photos_backup_enable"),
            "turnOffBackup": try catalogValue(photosCore, "settings.photos_backup_disable"),
            "smartSearchReady": String(format: try catalogValue(photosCore, "mlsearch.status_ready %@"), productName),
            "smartSearchProductName": productName,
            "largerThumbnails": try catalogValue("App/Localizable.xcstrings", "toolbar.larger_thumbnails"),
            "libraryMenu": try catalogValue(photosCore, "library.title"),
            "backupTab": try catalogValue("App/Localizable.xcstrings", "settings.backup_tab"),
            "photoLabelPrefix": try catalogValue(photosCore, "a11y.photo") + ", ",
            "accountSettings": try catalogValue("iOSApp/Localizable.xcstrings", "library.account_settings"),
            "searchTab": try catalogValue("iOSApp/Localizable.xcstrings", "tab.search"),
            "settingsTitle": try catalogValue("iOSApp/Localizable.xcstrings", "tab.settings"),
            "done": try catalogValue(photosCore, "action.done"),
            "libraryUpdatingTitle": try catalogValue(photosCore, "library.title_activity"),
        ]
        for (name, shipped) in expected.sorted(by: { $0.key < $1.key }) {
            XCTAssertEqual(
                constants[name], shipped,
                "JourneyStrings.\(name) must equal the shipped en value of its catalog key")
        }

        // The Smart Search switch identifier is not localized; the package must still declare it.
        XCTAssertEqual(constants["smartSearchToggle"], "smartsearch.toggle")
        let declared = sourceFiles(in: repoRoot.appendingPathComponent("Packages/EncryptedMemoriesKit/Sources"))
            .contains { url in
                (try? String(contentsOf: url, encoding: .utf8))?.contains("smartsearch.toggle") == true
            }
        XCTAssertTrue(declared, "no package source declares the smartsearch.toggle accessibility identifier")
    }
}

// swift-tools-version: 6.0
import PackageDescription

// Xcode 26.6 can crash on the Live Photo playback path during dynamic isolation checks.
// Keep this setting until physical-device tests prove that removal is safe.
let disableDynamicActorIsolation: [SwiftSetting] = [
    .unsafeFlags(["-Xfrontend", "-disable-dynamic-actor-isolation"])
]

let sdkBackendSwiftSettings: [SwiftSetting] =
    disableDynamicActorIsolation + [
        // ProtonCore exposes process-global crypto state that Swift 6 language mode rejects.
        .swiftLanguageMode(.v5)
    ]

let package = Package(
    name: "EncryptedMemoriesKit",
    // SwiftPM requires a default before a target can contain localized resources.
    defaultLocalization: "en",
    platforms: [.macOS("26.0"), .iOS("26.0")],
    products: [
        .library(name: "PhotosCore", targets: ["PhotosCore"]),
        .library(name: "AppRouteIntents", targets: ["AppRouteIntents"]),
        .library(name: "LibrarySourceRuntime", targets: ["LibrarySourceRuntime"]),
        .library(name: "LibraryRuntimeAppleAdapter", targets: ["LibraryRuntimeAppleAdapter"]),
        .library(name: "AppleSecurityCore", targets: ["AppleSecurityCore"]),
        .library(name: "DesignSystemCore", targets: ["DesignSystemCore"]),
        .library(name: "DesignSystemUIKitAdapter", targets: ["DesignSystemUIKitAdapter"]),
        .library(name: "DesignSystemAppKitAdapter", targets: ["DesignSystemAppKitAdapter"]),
        .library(name: "DesignSystem", targets: ["DesignSystem"]),
        .library(name: "ProtonAuth", targets: ["ProtonAuth"]),
        .library(name: "ProtonDriveBackend", targets: ["ProtonDriveBackend"]),
        .library(name: "MediaByteCache", targets: ["MediaByteCache"]),
        .library(name: "MediaDecodingCore", targets: ["MediaDecodingCore"]),
        .library(name: "MediaFeedCore", targets: ["MediaFeedCore"]),
        .library(name: "MediaLocationCore", targets: ["MediaLocationCore"]),
        .library(name: "MediaCacheCore", targets: ["MediaCacheCore"]),
        .library(name: "MediaCacheAppKitAdapter", targets: ["MediaCacheAppKitAdapter"]),
        .library(name: "MediaCacheUIKitAdapter", targets: ["MediaCacheUIKitAdapter"]),
        .library(name: "GridCore", targets: ["GridCore"]),
        .library(name: "MetalRenderingCore", targets: ["MetalRenderingCore"]),
        .library(name: "MetalGridTextureCore", targets: ["MetalGridTextureCore"]),
        .library(name: "MetalGridTextureAppKitAdapter", targets: ["MetalGridTextureAppKitAdapter"]),
        .library(name: "MetalGridTextureUIKitAdapter", targets: ["MetalGridTextureUIKitAdapter"]),
        .library(name: "MetalGridComposeCore", targets: ["MetalGridComposeCore"]),
        .library(name: "MediaCache", targets: ["MediaCache"]),
        .library(name: "TimelineCore", targets: ["TimelineCore"]),
        .library(name: "TimelineUIKitAdapter", targets: ["TimelineUIKitAdapter"]),
        .library(name: "TimelineUIKitFeature", targets: ["TimelineUIKitFeature"]),
        .library(name: "TimelineFeature", targets: ["TimelineFeature"]),
        .library(name: "PhotoViewerCore", targets: ["PhotoViewerCore"]),
        .library(name: "PhotoViewerUIKitAdapter", targets: ["PhotoViewerUIKitAdapter"]),
        .library(name: "PhotoViewerFeature", targets: ["PhotoViewerFeature"]),
        .library(name: "AlbumCore", targets: ["AlbumCore"]),
        .library(name: "AlbumsFeature", targets: ["AlbumsFeature"]),
        .library(name: "MemoriesFeature", targets: ["MemoriesFeature"]),
        .library(name: "OnThisDayWidgetCore", targets: ["OnThisDayWidgetCore"]),
        .library(name: "OnThisDayWidgetWriter", targets: ["OnThisDayWidgetWriter"]),
        .library(name: "OnThisDayWidgetUI", targets: ["OnThisDayWidgetUI"]),
        .library(name: "AlbumSyncCore", targets: ["AlbumSyncCore"]),
        .library(name: "AccountStateCore", targets: ["AccountStateCore"]),
        .library(name: "DeviceRootCore", targets: ["DeviceRootCore"]),
        .library(name: "DerivedSegmentsCore", targets: ["DerivedSegmentsCore"]),
        .library(name: "DeviceRootAppleAdapter", targets: ["DeviceRootAppleAdapter"]),
        .library(name: "UploadCore", targets: ["UploadCore"]),
        .library(name: "UploadFeature", targets: ["UploadFeature"]),
        .library(name: "PhotoLibraryBackupAdapter", targets: ["PhotoLibraryBackupAdapter"]),
        .library(name: "MapCore", targets: ["MapCore"]),
        .library(name: "MapUIKitAdapter", targets: ["MapUIKitAdapter"]),
        .library(name: "MapFeature", targets: ["MapFeature"]),
        .library(name: "PrivacyFeature", targets: ["PrivacyFeature"]),
        .library(name: "MLSearchCore", targets: ["MLSearchCore"]),
        .library(name: "MLSearchAppleAdapter", targets: ["MLSearchAppleAdapter"]),
        .library(name: "MLSearchBackgroundAppleAdapter", targets: ["MLSearchBackgroundAppleAdapter"]),
        .library(name: "MLSearchFeature", targets: ["MLSearchFeature"]),
    ],
    dependencies: [
        .package(name: "ProtonDriveSDK", path: "../../Vendor/sdk-swift"),
        // Link only the Drive flavor of the Go crypto library. The standard flavor exports C functions (`pgp_*`,
        // `srp_*`) that the Proton Drive SDK binary defines, too, and the linker would mix both libraries.
        .package(url: "https://github.com/ProtonMail/protoncore_ios.git", exact: "40.0.0"),
    ],
    targets: [
        .testTarget(
            name: "UpgradeFixtureTests",
            dependencies: [
                "PhotosCore", "UploadCore", "PhotoLibraryBackupAdapter", "MLSearchCore", "MediaByteCache",
                "MediaLocationCore",
            ],
            resources: [.copy("Fixtures")],
            swiftSettings: disableDynamicActorIsolation
        ),
        // PhotosCore owns the package-wide localization catalog.
        .target(name: "PhotosCore", resources: [.process("Resources")], swiftSettings: disableDynamicActorIsolation),
        .testTarget(
            name: "PhotosCoreTests", dependencies: ["PhotosCore", "SQLiteTestSupport"],
            swiftSettings: disableDynamicActorIsolation),
        // Test-only SQLite fault helpers that more than one test target uses. No product and no app depends on it.
        .target(
            name: "SQLiteTestSupport", dependencies: ["PhotosCore"], path: "Tests/SQLiteTestSupport",
            swiftSettings: disableDynamicActorIsolation),
        // App Intents for Shortcuts and Siri. They only hand a route to the app; navigation stays in the apps.
        .target(name: "AppRouteIntents", dependencies: ["PhotosCore"], swiftSettings: disableDynamicActorIsolation),
        .testTarget(
            name: "AppRouteIntentsTests", dependencies: ["AppRouteIntents", "PhotosCore"],
            swiftSettings: disableDynamicActorIsolation),
        // AppleSecurityCore is the package boundary for Security.framework.
        .target(name: "AppleSecurityCore", swiftSettings: disableDynamicActorIsolation),
        .testTarget(
            name: "AppleSecurityCoreTests", dependencies: ["AppleSecurityCore"],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "LibraryRuntimeAppleAdapter", dependencies: ["PhotosCore"],
            swiftSettings: disableDynamicActorIsolation),
        .testTarget(
            name: "LibraryRuntimeAppleAdapterTests", dependencies: ["LibraryRuntimeAppleAdapter", "PhotosCore"],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "DesignSystemCore", dependencies: ["GridCore", "MediaFeedCore", "MetalRenderingCore", "PhotosCore"],
            resources: [.process("Resources")],
            swiftSettings: disableDynamicActorIsolation),
        .testTarget(
            name: "DesignSystemCoreTests", dependencies: ["DesignSystemCore"],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "DesignSystemUIKitAdapter", dependencies: ["DesignSystemCore"],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "DesignSystemAppKitAdapter", dependencies: ["DesignSystemCore"],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "DesignSystem", dependencies: ["DesignSystemCore", "DesignSystemAppKitAdapter"],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "ProtonAuth", dependencies: ["AppleSecurityCore", "PhotosCore"],
            swiftSettings: disableDynamicActorIsolation),
        .testTarget(
            name: "ProtonAuthTests",
            dependencies: ["AppleSecurityCore", "KeychainTestSupport", "PhotosCore", "ProtonAuth"],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "ProtonDriveBackend",
            dependencies: [
                "PhotosCore",
                "MediaByteCache",
                "ProtonAuth",
                "AlbumCore",
                "AlbumSyncCore",
                "DeviceRootCore",
                "UploadCore",
                .product(name: "ProtonDriveSDK", package: "ProtonDriveSDK"),
                .product(name: "ProtonCoreDataModel", package: "protoncore_ios"),
                .product(name: "ProtonCoreCrypto", package: "protoncore_ios"),
                .product(name: "ProtonCoreCryptoGoInterface", package: "protoncore_ios"),
                .product(name: "ProtonCoreCryptoDrivePatchedGoImplementation", package: "protoncore_ios"),
            ],
            swiftSettings: sdkBackendSwiftSettings
        ),
        .testTarget(
            name: "ProtonDriveBackendTests",
            dependencies: [
                "ProtonDriveBackend", "ProtonAuth", "PhotosCore", "AlbumSyncCore", "DeviceRootCore", "UploadCore",
                "UploadTestSupport", "KeychainTestSupport", "MediaLocationCore",
                "SQLiteTestSupport",
                .product(name: "ProtonDriveSDK", package: "ProtonDriveSDK"),
                .product(name: "ProtonCoreCryptoGoInterface", package: "protoncore_ios"),
                // Crypto round-trip tests require the implementation injected by the app.
                .product(name: "ProtonCoreCryptoDrivePatchedGoImplementation", package: "protoncore_ios"),
            ],
            resources: [.copy("Fixtures/MainStorage")],
            swiftSettings: sdkBackendSwiftSettings
        ),
        .target(
            name: "LibrarySourceRuntime",
            dependencies: ["PhotosCore", "ProtonDriveBackend", "MediaFeedCore", "MLSearchCore"],
            swiftSettings: disableDynamicActorIsolation
        ),
        .testTarget(
            name: "LibrarySourceRuntimeTests",
            dependencies: [
                "LibrarySourceRuntime", "PhotosCore", "ProtonDriveBackend", "MediaByteCache", "MediaFeedCore",
                "MLSearchCore", "AlbumCore",
            ],
            swiftSettings: disableDynamicActorIsolation
        ),
        .target(name: "MediaByteCache", dependencies: ["PhotosCore"], swiftSettings: disableDynamicActorIsolation),
        .testTarget(
            name: "MediaByteCacheTests", dependencies: ["MediaByteCache", "PhotosCore"],
            swiftSettings: disableDynamicActorIsolation),
        .target(name: "MediaDecodingCore", swiftSettings: disableDynamicActorIsolation),
        .testTarget(
            name: "MediaDecodingCoreTests", dependencies: ["MediaDecodingCore"],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "MediaFeedCore", dependencies: ["PhotosCore", "MediaByteCache", "MediaDecodingCore"],
            // In optimized builds, Swift 6.4 of Xcode 27.1 deletes the return to an actor after a closure that suspends, and
            // the thumbnail crawl changes its state off the actor (https://github.com/swiftlang/swift/issues/92915).
            // Remove this flag when every build, CI and release included, uses Xcode 27.3 or later. It also changes the
            // order of tasks, so other targets do not use it.
            swiftSettings: disableDynamicActorIsolation + [
                .unsafeFlags(["-Xllvm", "-sil-disable-pass=optimize-hop-to-executor"])
            ]),
        .testTarget(
            name: "MediaFeedCoreTests",
            dependencies: [
                "MediaFeedCore", "PhotosCore", "MediaByteCache", "MediaDecodingCore", "MLSearchAppleAdapter",
            ],
            swiftSettings: disableDynamicActorIsolation),
        .target(name: "MediaLocationCore", dependencies: ["PhotosCore"], swiftSettings: disableDynamicActorIsolation),
        .testTarget(
            name: "MediaLocationCoreTests", dependencies: ["MediaLocationCore", "PhotosCore"],
            swiftSettings: disableDynamicActorIsolation),
        .target(name: "MediaCacheCore", dependencies: ["PhotosCore"], swiftSettings: disableDynamicActorIsolation),
        .target(name: "GridCore", swiftSettings: disableDynamicActorIsolation),
        .testTarget(name: "GridCoreTests", dependencies: ["GridCore"], swiftSettings: disableDynamicActorIsolation),
        .target(name: "MetalRenderingCore", swiftSettings: disableDynamicActorIsolation),
        .target(name: "MetalGridTextureCore", dependencies: ["GridCore"], swiftSettings: disableDynamicActorIsolation),
        .testTarget(
            name: "MetalGridTextureCoreTests", dependencies: ["MetalGridTextureCore"],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "MetalGridTextureAppKitAdapter", dependencies: ["MetalGridTextureCore", "GridCore"],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "MetalGridTextureUIKitAdapter", dependencies: ["MetalGridTextureCore", "GridCore"],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "MetalGridComposeCore", dependencies: ["GridCore", "MetalGridTextureCore", "MetalRenderingCore"],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "MediaCacheAppKitAdapter",
            dependencies: ["PhotosCore", "MediaByteCache", "MediaDecodingCore", "MediaFeedCore", "MediaCacheCore"],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "MediaCacheUIKitAdapter",
            dependencies: [
                "PhotosCore", "LibraryRuntimeAppleAdapter", "MediaByteCache", "MediaDecodingCore", "MediaFeedCore",
                "MediaCacheCore",
            ], swiftSettings: disableDynamicActorIsolation),
        .testTarget(
            name: "MediaCacheCoreTests", dependencies: ["MediaCacheCore", "PhotosCore"],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "MediaCache", dependencies: ["MediaCacheCore", "MediaCacheAppKitAdapter"],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "TimelineCore",
            dependencies: ["PhotosCore", "GridCore", "MediaFeedCore", "MediaLocationCore", "UploadCore"],
            resources: [.process("Resources")], swiftSettings: disableDynamicActorIsolation),
        .testTarget(
            name: "TimelineCoreTests",
            dependencies: [
                "TimelineCore", "PhotosCore", "MediaFeedCore", "MediaLocationCore", "UploadCore", "GridCore",
                "SQLiteTestSupport",
            ],
            swiftSettings: disableDynamicActorIsolation),
        .target(name: "TimelineAppleAdapter", swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "TimelineUIKitAdapter", dependencies: ["GridCore", "TimelineCore", "MetalRenderingCore"],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "TimelineUIKitFeature",
            dependencies: [
                "PhotosCore", "GridCore", "TimelineCore", "TimelineUIKitAdapter", "TimelineAppleAdapter",
                "DesignSystemCore", "MetalRenderingCore",
                "MetalGridTextureCore", "MetalGridTextureUIKitAdapter", "MetalGridComposeCore",
                "MediaCacheUIKitAdapter", "MediaFeedCore",
            ], swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "TimelineFeature",
            dependencies: [
                "PhotosCore", "DesignSystem", "MediaCache", "MediaByteCache", "MediaDecodingCore", "MediaFeedCore",
                "GridCore", "TimelineCore", "TimelineAppleAdapter", "MetalRenderingCore", "MetalGridTextureCore",
                "MetalGridTextureAppKitAdapter", "MetalGridComposeCore",
            ],
            swiftSettings: disableDynamicActorIsolation
        ),
        .target(name: "PhotoViewerCore", dependencies: ["PhotosCore"], swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "PhotoViewerUIKitAdapter", dependencies: ["PhotoViewerCore", "PhotosCore", "MediaCacheCore"],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "PhotoViewerFeature",
            dependencies: [
                "PhotosCore", "AlbumCore", "DesignSystem", "MediaCache", "MediaByteCache", "MediaFeedCore",
                "PhotoViewerCore",
            ],
            swiftSettings: disableDynamicActorIsolation
        ),
        .testTarget(
            name: "PhotoViewerFeatureTests", dependencies: ["PhotoViewerFeature", "PhotoViewerCore", "MediaByteCache"],
            swiftSettings: disableDynamicActorIsolation),
        .testTarget(
            name: "TimelineFeatureTests",
            dependencies: [
                "TimelineFeature", "TimelineCore", "GridCore", "MetalRenderingCore", "MetalGridTextureCore",
                "MetalGridTextureAppKitAdapter", "MetalGridTextureUIKitAdapter", "MetalGridComposeCore", "MediaCache",
                "MediaByteCache", "PhotosCore",
            ],
            swiftSettings: disableDynamicActorIsolation
        ),
        .target(name: "AlbumCore", dependencies: ["PhotosCore"], swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "AlbumsFeature",
            dependencies: [
                "AlbumCore", "DesignSystemCore", "MLSearchCore", "MediaFeedCore", "PhotosCore", "TimelineCore",
                "UploadCore",
            ],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "MemoriesFeature",
            dependencies: [
                "DesignSystemCore", "GridCore", "MediaByteCache", "MediaFeedCore", "OnThisDayWidgetCore",
                "OnThisDayWidgetWriter", "PhotoViewerCore", "PhotosCore", "TimelineCore",
            ],
            swiftSettings: disableDynamicActorIsolation),
        .testTarget(
            name: "MemoriesFeatureTests",
            dependencies: [
                "DesignSystemCore", "GridCore", "KeychainTestSupport", "MediaByteCache", "MediaFeedCore",
                "MemoriesFeature", "OnThisDayWidgetCore", "OnThisDayWidgetWriter", "PhotosCore", "TimelineCore",
            ],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "OnThisDayWidgetCore", dependencies: ["AppleSecurityCore", "PhotosCore"],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "OnThisDayWidgetWriter",
            dependencies: [
                "AppleSecurityCore", "MediaByteCache", "MediaDecodingCore", "OnThisDayWidgetCore", "PhotosCore",
            ],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "OnThisDayWidgetUI", dependencies: ["OnThisDayWidgetCore", "PhotosCore"],
            swiftSettings: disableDynamicActorIsolation),
        .testTarget(
            name: "OnThisDayWidgetUITests",
            dependencies: ["DesignSystemCore", "OnThisDayWidgetCore", "OnThisDayWidgetUI", "PhotosCore"],
            swiftSettings: disableDynamicActorIsolation),
        .testTarget(
            name: "OnThisDayWidgetCoreTests",
            dependencies: [
                "AppleSecurityCore", "KeychainTestSupport", "OnThisDayWidgetCore", "OnThisDayWidgetWriter",
                "PhotosCore",
            ],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "KeychainTestSupport", dependencies: ["AppleSecurityCore"], path: "Tests/KeychainTestSupport",
            swiftSettings: disableDynamicActorIsolation),
        .testTarget(
            name: "AlbumsFeatureTests", dependencies: ["AlbumCore", "AlbumsFeature", "PhotosCore"],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "AlbumSyncCore", dependencies: ["AlbumCore", "UploadCore", "PhotosCore"],
            swiftSettings: disableDynamicActorIsolation),
        .testTarget(
            name: "AlbumSyncCoreTests",
            dependencies: ["AlbumSyncCore", "AlbumCore", "UploadCore", "PhotosCore", "SQLiteTestSupport"],
            swiftSettings: disableDynamicActorIsolation),
        // The account state that all of the owner's devices agree on: hidden photos and account settings. Pure Core.
        .target(name: "AccountStateCore", dependencies: ["PhotosCore"]),
        .testTarget(name: "AccountStateCoreTests", dependencies: ["AccountStateCore", "PhotosCore"]),
        .target(name: "DeviceRootCore"),
        .testTarget(name: "DeviceRootCoreTests", dependencies: ["DeviceRootCore"]),
        // Versioned encrypted container for derived per-photo data. Pure Core: CryptoKit and Foundation only.
        .target(name: "DerivedSegmentsCore"),
        .testTarget(name: "DerivedSegmentsCoreTests", dependencies: ["DerivedSegmentsCore"]),
        // PhotosCore: the journal writes and syncs its file through the durable file seam.
        .target(name: "DeviceRootAppleAdapter", dependencies: ["DeviceRootCore", "PhotosCore"]),
        .testTarget(
            name: "DeviceRootAppleAdapterTests",
            dependencies: ["DeviceRootAppleAdapter", "DeviceRootCore", "PhotosCore"]),
        .target(name: "UploadCore", dependencies: ["PhotosCore"]),
        .target(
            name: "UploadTestSupport", dependencies: ["UploadCore"], path: "Tests/UploadTestSupport"),
        .target(
            name: "UploadFeature",
            dependencies: [
                "UploadCore", "PhotosCore", "DesignSystemCore", "MediaFeedCore", "AlbumsFeature",
                "PhotoLibraryBackupAdapter",
            ]),
        // PhotoLibraryBackupAdapter is the package boundary for PhotoKit.
        .target(
            name: "PhotoLibraryBackupAdapter",
            dependencies: [
                "UploadCore", "PhotosCore", "AlbumSyncCore", "MediaFeedCore", "MediaDecodingCore", "TimelineCore",
            ]),
        .testTarget(
            name: "UploadFeatureTests",
            dependencies: [
                "UploadCore", "UploadFeature", "PhotosCore", "PhotoLibraryBackupAdapter", "AlbumSyncCore",
                "UploadTestSupport", "SQLiteTestSupport",
                // The Duplicates screenshots render the shared viewer with its merge tools.
                "PhotoViewerFeature", "MediaCache", "MediaByteCache", "ProtonDriveBackend",
                // The fault-injection sweep fails the writes of the device root enrollment journal.
                "DeviceRootAppleAdapter", "DeviceRootCore",
            ]),
        .target(
            name: "MapCore", dependencies: ["PhotosCore", "MediaLocationCore"],
            swiftSettings: disableDynamicActorIsolation),
        .testTarget(
            name: "MapCoreTests", dependencies: ["MapCore", "PhotosCore", "SQLiteTestSupport"],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "MapUIKitAdapter", dependencies: ["PhotosCore", "MediaLocationCore", "MapCore"],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "MapFeature", dependencies: ["PhotosCore", "MediaLocationCore", "MapCore", "DesignSystem"],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "PrivacyFeature", dependencies: ["PhotosCore", "DesignSystemCore"],
            swiftSettings: disableDynamicActorIsolation),
        .testTarget(
            name: "PrivacyFeatureTests", dependencies: ["PrivacyFeature"], swiftSettings: disableDynamicActorIsolation),
        .target(name: "MLSearchCore", dependencies: ["PhotosCore"], swiftSettings: disableDynamicActorIsolation),
        .testTarget(
            name: "MLSearchCoreTests",
            dependencies: ["MLSearchCore", "MLSearchAppleAdapter", "PhotosCore", "SQLiteTestSupport"],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "MLSearchAppleAdapter", dependencies: ["MLSearchCore", "MediaFeedCore", "PhotosCore"],
            resources: [.process("Resources")], swiftSettings: disableDynamicActorIsolation),
        .testTarget(
            name: "MLSearchAppleAdapterTests",
            dependencies: ["MLSearchAppleAdapter", "MLSearchCore", "PhotosCore", "MediaFeedCore", "MediaByteCache"],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "MLSearchBackgroundAppleAdapter", dependencies: ["MLSearchCore", "PhotosCore"],
            swiftSettings: disableDynamicActorIsolation),
        .target(
            name: "MLSearchFeature", dependencies: ["MLSearchCore", "PhotosCore", "TimelineCore", "DesignSystemCore"],
            swiftSettings: disableDynamicActorIsolation),
        .testTarget(
            name: "MLSearchFeatureTests",
            dependencies: ["MLSearchFeature", "MLSearchCore", "PhotosCore", "TimelineCore", "MediaLocationCore"],
            swiftSettings: disableDynamicActorIsolation
        ),
    ]
)

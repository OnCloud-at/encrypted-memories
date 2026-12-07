import CryptoKit
import Foundation
import MLSearchCore
import MediaByteCache
import MediaFeedCore
import PhotosCore
import Testing

@testable import MLSearchAppleAdapter

/// Default configuration for AppleSmartSearchSession tests.
private func testConfiguration() -> ThumbnailFeedCoreConfiguration {
    ThumbnailFeedCoreConfiguration(
        targetPixels: 16,
        downloadConcurrencyLimit: 2,
        batchSize: 2,
        maxConcurrentDecodes: 1,
        visibleQuietWindow: 0,
        crawlBackoffSeconds: 0,
        downloadTimeoutSeconds: 1
    )
}

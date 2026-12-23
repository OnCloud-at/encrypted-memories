import Foundation

/// Current disk budgets. The limit of opened media follows the free storage of the device; the other values are fixed.
public struct DiskCacheBudgetPolicy: Sendable, Equatable {
    public enum Budget: Sendable, Equatable {
        case unlimited
        case bytes(Int64)
    }

    public let thumbnailBudget: Budget = .unlimited
    public let previewBudget: Budget = .bytes(2 << 30)
    public let locationBudget: Budget = .unlimited
    public let backupMaximumBytes: Int64 = 2 << 30
    public let backupMinimumFreeBytes: Int64 = 1 << 30
    public let lowStorageThresholdBytes: Int64 = 2 << 30
    public let criticalStorageThresholdBytes: Int64 = 512 << 20
    public let storageRecoveryMarginBytes: Int64 = 256 << 20

    public init() {}

    /// The smallest limit of a cache of opened media.
    public static let openedMediaFloorBytes: Int64 = 512 << 20

    /// The limit of a cache of opened media that holds `cacheBytes` in `directory`, or `nil` when the free space is
    /// unknown. A new URL on each call: a URL keeps the resource values it read once.
    public static func openedMediaLimit(
        cacheBytes: Int64, directory: URL,
        availableCapacity: (URL) -> Int64? = DeviceStorage.availableCapacity(at:)
    ) -> Int64? {
        availableCapacity(URL(fileURLWithPath: directory.path)).map {
            openedMediaLimit(availableBytes: $0, cacheBytes: cacheBytes)
        }
    }

    /// A tenth of the space the cache could use (free space plus its own size), from 512 MiB to 50 GiB.
    /// The own size keeps the limit stable while the cache fills.
    static func openedMediaLimit(availableBytes: Int64, cacheBytes: Int64) -> Int64 {
        min(50 << 30, max(openedMediaFloorBytes, max(0, availableBytes) / 10 + max(0, cacheBytes) / 10))
    }
}

/// Current disk budgets. The originals limit follows the free storage of the device; the other values are fixed.
public struct DiskCacheBudgetPolicy: Sendable, Equatable {
    public enum Budget: Sendable, Equatable {
        case unlimited
        case bytes(Int64)
    }

    public let thumbnailBudget: Budget = .unlimited
    public let previewBudget: Budget = .bytes(2 << 30)
    public let videoBudget: Budget = .bytes(512 << 20)
    public let locationBudget: Budget = .unlimited
    public let backupMaximumBytes: Int64 = 2 << 30
    public let backupMinimumFreeBytes: Int64 = 1 << 30
    public let lowStorageThresholdBytes: Int64 = 2 << 30
    public let criticalStorageThresholdBytes: Int64 = 512 << 20
    public let storageRecoveryMarginBytes: Int64 = 256 << 20

    public init() {}

    /// The smallest originals limit.
    public static let originalsFloorBytes: Int64 = 512 << 20

    /// A tenth of the space the originals cache could use (free space plus its own size), from 512 MiB to 50 GiB.
    /// The own size keeps the limit stable while the cache fills.
    public static func originalsLimit(availableBytes: Int64, cacheBytes: Int64) -> Int64 {
        min(50 << 30, max(originalsFloorBytes, max(0, availableBytes) / 10 + max(0, cacheBytes) / 10))
    }
}

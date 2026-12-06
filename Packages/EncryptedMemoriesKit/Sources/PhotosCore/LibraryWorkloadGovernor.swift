import Foundation

/// Platform-neutral pressure level used by shared background-work policy. Platform adapters map
/// ProcessInfo / OS signals into this value; Core policy stays independent from UIKit/AppKit.
public enum LibraryThermalLevel: Int, Sendable, Comparable, Equatable {
    case nominal = 0
    case fair = 1
    case serious = 2
    case critical = 3

    public static func < (lhs: LibraryThermalLevel, rhs: LibraryThermalLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum LibraryWorkloadKind: Sendable, Equatable {
    case visibleMedia
    case userInitiatedBackup
    case backgroundThumbnailCrawl
    case backgroundLocationCrawl
    /// On-device ML embedding of library assets for Smart Search. Fully deferrable: never
    /// competes with visible thumbnails, transfers, thermal headroom or battery.
    case backgroundSemanticIndexing
}

public struct LibraryWorkloadSignals: Sendable, Equatable {
    public var thermalLevel: LibraryThermalLevel
    public var isLowPowerMode: Bool
    public var isNetworkConstrained: Bool
    public var isNetworkExpensive: Bool
    public var hasVisibleMediaDemand: Bool
    public var hasActiveUserInitiatedTransfer: Bool

    public init(
        thermalLevel: LibraryThermalLevel = .nominal,
        isLowPowerMode: Bool = false,
        isNetworkConstrained: Bool = false,
        isNetworkExpensive: Bool = false,
        hasVisibleMediaDemand: Bool = false,
        hasActiveUserInitiatedTransfer: Bool = false
    ) {
        self.thermalLevel = thermalLevel
        self.isLowPowerMode = isLowPowerMode
        self.isNetworkConstrained = isNetworkConstrained
        self.isNetworkExpensive = isNetworkExpensive
        self.hasVisibleMediaDemand = hasVisibleMediaDemand
        self.hasActiveUserInitiatedTransfer = hasActiveUserInitiatedTransfer
    }

    public static let unconstrained = LibraryWorkloadSignals()
}

public struct LibraryWorkloadBudget: Sendable, Equatable {
    public var maxConcurrentItems: Int
    public var shouldYield: Bool
    public var allowsNetwork: Bool

    public init(maxConcurrentItems: Int, shouldYield: Bool = false, allowsNetwork: Bool = true) {
        self.maxConcurrentItems = max(0, maxConcurrentItems)
        self.shouldYield = shouldYield
        self.allowsNetwork = allowsNetwork
    }
}

/// Single shared policy for non-visible library work. It does not start, stop, or serialize jobs;
/// it only returns a small budget so feature code remains idempotent and independently resumable.
public struct LibraryWorkloadGovernorPolicy: Sendable, Equatable {
    public init() {}

    public func budget(
        for workload: LibraryWorkloadKind,
        signals: LibraryWorkloadSignals = .unconstrained,
        baseConcurrency: Int = 1
    ) -> LibraryWorkloadBudget {
        let base = max(1, baseConcurrency)

        // Foreground media retains its full budget while deferrable work yields at critical pressure.
        if signals.thermalLevel == .critical {
            switch workload {
            case .visibleMedia:
                return LibraryWorkloadBudget(maxConcurrentItems: base)
            case .userInitiatedBackup:
                break
            case .backgroundThumbnailCrawl, .backgroundLocationCrawl, .backgroundSemanticIndexing:
                return LibraryWorkloadBudget(maxConcurrentItems: 0, shouldYield: true)
            }
        }

        switch workload {
        case .visibleMedia:
            return LibraryWorkloadBudget(maxConcurrentItems: base)

        case .userInitiatedBackup:
            if signals.isLowPowerMode || signals.isNetworkConstrained || signals.isNetworkExpensive {
                return LibraryWorkloadBudget(maxConcurrentItems: 1)
            }
            switch signals.thermalLevel {
            case .nominal, .fair:
                return LibraryWorkloadBudget(maxConcurrentItems: base)
            case .serious:
                return LibraryWorkloadBudget(maxConcurrentItems: min(base, 2))
            case .critical:
                return LibraryWorkloadBudget(maxConcurrentItems: 1)
            }

        case .backgroundThumbnailCrawl:
            if signals.hasVisibleMediaDemand {
                return LibraryWorkloadBudget(maxConcurrentItems: 0, shouldYield: true)
            }
            if signals.hasActiveUserInitiatedTransfer || signals.thermalLevel >= .serious || signals.isLowPowerMode {
                return LibraryWorkloadBudget(maxConcurrentItems: 1)
            }
            return LibraryWorkloadBudget(maxConcurrentItems: base)

        case .backgroundLocationCrawl:
            if signals.hasVisibleMediaDemand || signals.hasActiveUserInitiatedTransfer
                || signals.thermalLevel >= .serious || signals.isLowPowerMode
            {
                return LibraryWorkloadBudget(maxConcurrentItems: 0, shouldYield: true)
            }
            return LibraryWorkloadBudget(maxConcurrentItems: 1)

        case .backgroundSemanticIndexing:
            // The lifecycle serializes native and semantic indexing. Serious pressure keeps that single lane
            // moving; foreground demand, Low Power Mode, and critical pressure close it.
            if signals.hasVisibleMediaDemand || signals.hasActiveUserInitiatedTransfer
                || signals.isLowPowerMode
            {
                return LibraryWorkloadBudget(maxConcurrentItems: 0, shouldYield: true)
            }
            return LibraryWorkloadBudget(maxConcurrentItems: 1)
        }
    }
}

extension LibraryWorkloadGovernorPolicy {
    /// The lanes of the thumbnail crawl in the foreground, from the shared runtime state. Zero means: wait until the
    /// state changes. The crawl waits on the networks where the backup waits for Wi-Fi (cellular data and Personal
    /// Hotspot while "Use Cellular Data" is off; see `BackupThrottleInputs.waitsForWiFi`), and in Low Data Mode, which
    /// the backup only slows down. Heat, Low Power Mode and a running upload follow the workload rule
    /// `.backgroundThumbnailCrawl`. Photos on screen are not part of this budget: they load at once.
    /// Before the first network path the state reports neither flag, so the crawl does not wait for the path.
    /// Without a network the crawl does not wait either: its batches fail and back off.
    public func thumbnailCrawlBudget(
        for snapshot: LibraryRuntimeSnapshot, usesMobileData: Bool, hasRunningUpload: Bool, baseConcurrency: Int
    ) -> LibraryWorkloadBudget {
        let network = snapshot.network
        if network.isConstrained || (network.isReachable && network.isExpensive && !usesMobileData) {
            return LibraryWorkloadBudget(maxConcurrentItems: 0, shouldYield: true, allowsNetwork: false)
        }
        return budget(
            for: .backgroundThumbnailCrawl,
            signals: LibraryWorkloadSignals(
                thermalLevel: snapshot.thermalLevel,
                isLowPowerMode: snapshot.isLowPowerMode,
                isNetworkConstrained: network.isConstrained,
                isNetworkExpensive: network.isExpensive,
                hasActiveUserInitiatedTransfer: snapshot.activeUserTransferCount > 0 || hasRunningUpload
            ),
            baseConcurrency: baseConcurrency
        )
    }
}

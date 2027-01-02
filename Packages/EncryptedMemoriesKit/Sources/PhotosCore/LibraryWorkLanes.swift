extension LibraryRuntimeSnapshot {
    /// Whether a model may download now without a tap. While the app is open, mobile data and Low Data Mode do not
    /// hold it. The background waits for an unrestricted network.
    package var permitsAutomaticModelTransfer: Bool {
        network.isDetermined && network.isReachable
            && (executionOpportunity.permitsForegroundLibraryStep || !network.isConstrained && !network.isExpensive)
    }
}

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

/// Library work that runs beside the single heavy permit, or that asks this rule before it asks for the permit.
public enum LibraryLaneWork: Sendable {
    case backup
    case timelineOrderPass
    case thumbnailCrawl
    case locationCrawl
    case searchIndex
    case searchSuggestions
    case modelDownload
}

extension LibraryResourcePolicy {
    /// How many steps of `work` may run at once in this state of the device. Zero means: wait until the state changes.
    /// The "Use Cellular Data" switch is not part of this rule: only the backup reads it. With `hasTurn`, the answer is
    /// the one for a turn in a background window that the scheduler has not given yet.
    public static func lanes(
        for work: LibraryLaneWork, _ snapshot: LibraryRuntimeSnapshot, hasRunningUpload: Bool = false,
        hasTurn: Bool = false, base: Int = 1
    ) -> Int {
        let base = max(1, base)
        let isInForeground = snapshot.executionOpportunity.permitsForegroundLibraryStep
        let network = snapshot.network
        if work != .backup, !snapshot.executionOpportunity.permitsLibraryStep { return 0 }
        switch work {
        case .backup:
            // Backup always keeps one lane, so it makes progress at every heat level.
            if snapshot.isLowPowerMode || network.isConstrained || network.isExpensive { return 1 }
            return switch snapshot.thermalLevel {
            case .nominal, .fair: base
            case .serious: min(base, 2)
            case .critical: 1
            }

        case .timelineOrderPass:
            // At critical heat the system asks the app to stop all work that it can defer.
            return snapshot.thermalLevel != .critical ? base : 0

        case .thumbnailCrawl:
            // A video that plays or loads shares the connection with the crawl. A nearly full device cannot keep what
            // the crawl downloads. The network does not matter.
            if snapshot.storagePressure == .critical || hasCriticalPressure(snapshot)
                || snapshot.activeVideoPlaybackCount > 0
            {
                return 0
            }
            return hasRunningUpload || snapshot.activeUserTransferCount > 0 || snapshot.isLowPowerMode
                || snapshot.thermalLevel == .serious ? 1 : base

        case .locationCrawl:
            // Low Power Mode and a running transfer do not matter: a person who keeps Low Power Mode on, or whose first
            // backup runs for days, would otherwise never get the places of the library.
            return snapshot.hasVisibleMediaDemand || snapshot.thermalLevel == .critical ? 0 : base

        case .searchIndex:
            // Serious heat keeps the single lane moving.
            return isInUse(snapshot) || !mayAnalyze(snapshot) || snapshot.isLowPowerMode
                || snapshot.thermalLevel == .critical ? 0 : base

        case .modelDownload:
            // Nobody sees the data use of the background, so this one large download waits there for Wi-Fi. A VPN hides
            // the interface below it, and then the download waits, too.
            return isInForeground
                || (snapshot.executionOpportunity == .backgroundPermitted
                    && snapshot.backgroundTurns.contains(.searchIndex) && mayAnalyze(snapshot)
                    && snapshot.permitsAutomaticModelTransfer && network.usedInterfaces.contains(.wifi))
                ? base : 0

        case .searchSuggestions:
            return (hasTurn || isInForeground || snapshot.backgroundTurns.contains(.suggestions))
                && mayAnalyze(snapshot)
                && !snapshot.isLowPowerMode
                && snapshot.allowsDuplicateCheck
                && snapshot.memoryHeadroom < .constrained && !snapshot.hasActiveUserInteraction
                && !isInUse(snapshot) ? base : 0
        }
    }

    /// Whether a background window can work now: the work has a lane, and the coordinator would admit its heavy steps.
    public static func permits(
        _ work: LibraryLaneWork, _ request: LibraryWorkRequest, _ snapshot: LibraryRuntimeSnapshot
    ) -> Bool {
        lanes(for: work, snapshot) > 0 && Self().budget(for: request, snapshot: snapshot).isAdmitted
    }

    /// The analysis of the library uses much energy, so in the background it runs only while the device charges.
    private static func mayAnalyze(_ snapshot: LibraryRuntimeSnapshot) -> Bool {
        snapshot.executionOpportunity < .backgroundPermitted || snapshot.isOnExternalPower
    }

    /// Something that the person waits for uses the device now: photos on screen, a video, a search or a transfer.
    private static func isInUse(_ snapshot: LibraryRuntimeSnapshot) -> Bool {
        snapshot.hasVisibleMediaDemand || snapshot.activeVideoPlaybackCount > 0 || snapshot.activeSearchCount > 0
            || snapshot.activeUserTransferCount > 0
    }
}

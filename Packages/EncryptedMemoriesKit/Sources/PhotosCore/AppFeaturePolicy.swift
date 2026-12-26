import Foundation

/// Stable feature identity shared by capability checks, product access and UI composition.
public struct AppFeatureID: RawRepresentable, Hashable, Sendable, Codable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let smartSearch = AppFeatureID(rawValue: "smartSearch")
    public static let peopleRecognition = AppFeatureID(rawValue: "peopleRecognition")
    public static let petRecognition = AppFeatureID(rawValue: "petRecognition")

    // Every step that trashes a photo, deletes it for good or cannot be undone has an ID, so the project can switch it
    // off (`AppFeatureSwitches`). `Tools/FeatureSwitches/feature-switches.json` lists the same IDs for the release tools.
    /// The person moves photos to the trash.
    public static let trashPhotos = AppFeatureID(rawValue: "trashPhotos")
    public static let emptyTrash = AppFeatureID(rawValue: "emptyTrash")
    public static let duplicateMerge = AppFeatureID(rawValue: "duplicateMerge")
    /// The backup trashes the earlier upload of an edited photo. The upload itself has no switch.
    public static let editReplacement = AppFeatureID(rawValue: "editReplacement")
    public static let originalRevert = AppFeatureID(rawValue: "originalRevert")
    public static let seriesKeepFavorites = AppFeatureID(rawValue: "seriesKeepFavorites")
    /// Deletes an album, removes photos from it, or leaves a shared album.
    public static let albumRemoval = AppFeatureID(rawValue: "albumRemoval")
}

public struct AppCapabilityID: RawRepresentable, Hashable, Sendable, Codable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let neuralEngine = AppCapabilityID(rawValue: "neuralEngine")
    public static let metal3 = AppCapabilityID(rawValue: "metal3")
}

public struct AppProductTier: RawRepresentable, Hashable, Sendable, Codable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let free = AppProductTier(rawValue: "free")
    public static let premium = AppProductTier(rawValue: "premium")
}

public struct AppDeviceCapabilities: Sendable, Equatable {
    public var available: Set<AppCapabilityID>
    public var physicalMemoryBytes: UInt64

    public init(available: Set<AppCapabilityID>, physicalMemoryBytes: UInt64) {
        self.available = available
        self.physicalMemoryBytes = physicalMemoryBytes
    }
}

public struct AppFeatureRequirement: Sendable, Equatable {
    public var requiredCapabilities: Set<AppCapabilityID>
    public var minimumPhysicalMemoryBytes: UInt64
    public var allowedTiers: Set<AppProductTier>

    public init(
        requiredCapabilities: Set<AppCapabilityID> = [],
        minimumPhysicalMemoryBytes: UInt64 = 0,
        allowedTiers: Set<AppProductTier> = [.free, .premium]
    ) {
        self.requiredCapabilities = requiredCapabilities
        self.minimumPhysicalMemoryBytes = minimumPhysicalMemoryBytes
        self.allowedTiers = allowedTiers
    }
}

public enum AppFeatureAvailability: Sendable, Equatable {
    /// Unsupported device/build: omit the feature and its settings entirely.
    case unavailable
    /// Supported but not included in the current product tier: UI may present an upgrade affordance.
    case locked
    /// The project switched the feature off for this build.
    case switchedOff
    /// The project requires a newer build, which is available.
    case updateAvailable
    case available

    /// What the person reads about a feature that the project restricts; nil for every other case. The text of a
    /// switched-off feature promises no new version, because none may exist yet.
    public var restriction: AppFeatureRestriction? {
        switch self {
        case .switchedOff:
            AppFeatureRestriction(
                title: L10n.string("feature.paused_title"), message: L10n.string("feature.paused_message"))
        case .updateAvailable:
            AppFeatureRestriction(
                title: L10n.string("feature.update_title"), message: L10n.string("feature.update_message"))
        case .unavailable, .locked, .available: nil
        }
    }
}

public struct AppFeatureRestriction: Sendable, Equatable {
    public let title: String
    public let message: String
}

/// An action refused because the project switched its feature off or requires a newer build.
public struct AppFeatureOffError: LocalizedError, Equatable {
    public let availability: AppFeatureAvailability

    package init(availability: AppFeatureAvailability) { self.availability = availability }

    public var errorDescription: String? { availability.restriction?.message }
}

/// Pure Core evaluator. Platform adapters report capabilities; billing adapters report a tier.
public struct AppFeaturePolicy: Sendable {
    private let requirements: [AppFeatureID: AppFeatureRequirement]
    private let build: AppBuildInfo
    private let switches: @Sendable () -> AppFeatureSwitches

    public init(
        requirements: [AppFeatureID: AppFeatureRequirement],
        build: AppBuildInfo = AppBuildInfo(),
        switches: @escaping @Sendable () -> AppFeatureSwitches = { AppFeatureSwitches.current }
    ) {
        self.requirements = requirements
        self.build = build
        self.switches = switches
    }

    public func availability(
        of feature: AppFeatureID,
        device: AppDeviceCapabilities,
        tier: AppProductTier
    ) -> AppFeatureAvailability {
        guard let requirement = requirements[feature],
            requirement.requiredCapabilities.isSubset(of: device.available),
            device.physicalMemoryBytes >= requirement.minimumPhysicalMemoryBytes
        else {
            return .unavailable
        }
        // The switches come last, so they only take away what device and tier already allow.
        return requirement.allowedTiers.contains(tier) ? switchAvailability(of: feature) : .locked
    }

    /// What the switches say about `feature` in this build, without the device and the tier.
    public func switchAvailability(of feature: AppFeatureID) -> AppFeatureAvailability {
        switches().availability(of: feature, build: build)
    }

    /// What the person reads instead of the command; nil while the project does not restrict `feature`.
    public static func restriction(of feature: AppFeatureID) -> AppFeatureRestriction? {
        production.switchAvailability(of: feature).restriction
    }

    /// The check of an action before its first step and before each request that trashes or deletes photos. A recovery
    /// that protects photos never calls it.
    public func require(_ feature: AppFeatureID) throws {
        let availability = switchAvailability(of: feature)
        guard availability == .available else { throw AppFeatureOffError(availability: availability) }
    }

    public static let production = AppFeaturePolicy(requirements: [
        // Smart Search ships with Apple Vision (no model download required); the optional
        // semantic model is dispatched to whatever compute device Core ML picks. The feature
        // must not be gated on a Neural Engine inventory snapshot.
        .smartSearch: AppFeatureRequirement(),
        .peopleRecognition: AppFeatureRequirement(
            requiredCapabilities: [.neuralEngine], allowedTiers: [.premium]
        ),
        .petRecognition: AppFeatureRequirement(
            requiredCapabilities: [.neuralEngine], allowedTiers: [.premium]
        ),
    ])
}

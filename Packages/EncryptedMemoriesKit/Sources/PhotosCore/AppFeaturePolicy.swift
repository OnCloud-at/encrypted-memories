import Foundation

/// Stable feature identity shared by capability checks and UI composition.
public struct AppFeatureID: RawRepresentable, Hashable, Sendable, Codable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let smartSearch = AppFeatureID(rawValue: "smartSearch")
    public static let peopleRecognition = AppFeatureID(rawValue: "peopleRecognition")
    public static let petRecognition = AppFeatureID(rawValue: "petRecognition")
}

public struct AppCapabilityID: RawRepresentable, Hashable, Sendable, Codable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let neuralEngine = AppCapabilityID(rawValue: "neuralEngine")
    public static let metal3 = AppCapabilityID(rawValue: "metal3")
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

    public init(
        requiredCapabilities: Set<AppCapabilityID> = [],
        minimumPhysicalMemoryBytes: UInt64 = 0
    ) {
        self.requiredCapabilities = requiredCapabilities
        self.minimumPhysicalMemoryBytes = minimumPhysicalMemoryBytes
    }
}

public enum AppFeatureAvailability: Sendable, Equatable {
    /// Unsupported device/build: omit the feature and its settings entirely.
    case unavailable
    case available
}

/// Pure Core evaluator. Platform adapters report capabilities.
public struct AppFeaturePolicy: Sendable {
    private let requirements: [AppFeatureID: AppFeatureRequirement]

    public init(requirements: [AppFeatureID: AppFeatureRequirement]) {
        self.requirements = requirements
    }

    public func availability(
        of feature: AppFeatureID,
        device: AppDeviceCapabilities
    ) -> AppFeatureAvailability {
        guard let requirement = requirements[feature],
            requirement.requiredCapabilities.isSubset(of: device.available),
            device.physicalMemoryBytes >= requirement.minimumPhysicalMemoryBytes
        else {
            return .unavailable
        }
        return .available
    }

    public static let production = AppFeaturePolicy(requirements: [
        // Smart Search ships with Apple Vision (no model download required); the optional
        // semantic model is dispatched to whatever compute device Core ML picks. The feature
        // must not be gated on a Neural Engine inventory snapshot.
        .smartSearch: AppFeatureRequirement(),
        .peopleRecognition: AppFeatureRequirement(requiredCapabilities: [.neuralEngine]),
        .petRecognition: AppFeatureRequirement(requiredCapabilities: [.neuralEngine]),
    ])
}

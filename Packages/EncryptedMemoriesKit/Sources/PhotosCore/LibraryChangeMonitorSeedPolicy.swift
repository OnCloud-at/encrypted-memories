import Foundation

/// Adapts the existing persisted validation namespace to the foreground monitor namespace in memory.
/// The validated cursor belongs to the published cache. Only the local revisions come from the cheap probe.
package enum LibraryChangeMonitorSeedPolicy {
    private static let inventoryPrefix = InventoryValidationEnvelope.currentPrefix

    package static func remoteRevision(from validationToken: String) -> String? {
        guard validationToken.hasPrefix(inventoryPrefix) else { return nil }
        return String(validationToken.dropFirst(inventoryPrefix.count))
    }

    package static func baseline(validatedRemoteRevision: String, observedMonitorToken: String) -> String {
        guard let suffix = localSuffix(in: observedMonitorToken) else { return "" }
        return validatedRemoteRevision + suffix
    }

    /// The cursor is opaque. Only the final pair of numeric local revisions belongs to this device.
    package static func onlyLocalChange(from previous: String?, to current: String?) -> Bool {
        guard let previous, let current, previous != current,
            let old = localSuffix(in: previous), let new = localSuffix(in: current),
            old.startIndex != previous.startIndex
        else { return false }
        return previous[..<old.startIndex].utf8.elementsEqual(current[..<new.startIndex].utf8)
    }

    private static func localSuffix(in observedMonitorToken: String) -> Substring? {
        guard let suffixStart = observedMonitorToken.range(of: "#media=", options: .backwards)?.lowerBound else {
            return nil
        }
        let suffix = observedMonitorToken[suffixStart...]
        let fields = suffix.dropFirst().split(separator: "#", omittingEmptySubsequences: false)
        guard fields.count == 2,
            fields[1].hasPrefix("order="),
            isRevision(fields[0].dropFirst("media=".count)),
            isRevision(fields[1].dropFirst("order=".count))
        else { return nil }
        return suffix
    }

    private static func isRevision(_ value: Substring) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { (48...57).contains($0) }
    }
}

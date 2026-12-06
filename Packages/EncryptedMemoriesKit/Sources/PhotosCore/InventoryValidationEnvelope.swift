/// The envelope that precedes the event cursor in a persisted Photos inventory validation token.
/// `TimelineInventoryValidationTokenPolicy` writes and reads it; `LibraryChangeMonitorSeedPolicy` reads the current one.
/// Both use these constants, so a contract bump changes one place.
public enum InventoryValidationEnvelope {
    /// The part of every envelope that stays the same across versions: `photos-inventory-v<digits>:`.
    public static let stem = "photos-inventory-v"
    /// The envelope of the current contract.
    public static let currentPrefix = stem + "3:"

    /// The persisted validation token for an event cursor in the current envelope.
    public static func token(for cursor: String) -> String { currentPrefix + cursor }
}

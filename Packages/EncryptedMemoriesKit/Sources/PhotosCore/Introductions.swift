import Foundation
import Observation

/// One history for this installation, independent of the signed-in account and the app build number.
@MainActor @Observable
public final class Introductions {
    public enum Offer { case welcome, release, backup }
    nonisolated static let key = "introductions"
    private let defaults: UserDefaults
    private let release: Int
    private let existingLibrary: Bool?
    private var seen: Int?
    private var waitUntilTomorrow: Date?

    /// Take this snapshot before opening an account. A surviving Keychain item alone is not an upgrade.
    public init(
        release: Int, defaults: UserDefaults = .standard,
        existingLibrary: () -> Bool? = Introductions.hasLibrary
    ) {
        self.defaults = defaults
        self.release = release
        let record = defaults.dictionary(forKey: Self.key)
        seen = record?["release"] as? Int
        waitUntilTomorrow = record?["day"] as? Date
        self.existingLibrary = record == nil ? existingLibrary() : true
    }

    nonisolated public static func hasLibrary() -> Bool? {
        switch try? LocalPurgeItemState.read(at: LibraryDatabaseLocation.rootDirectory()) {
        case .directory: true
        case .missing: false
        case .other, nil: nil
        }
    }

    public func signedIn(at now: Date) {
        guard let existingLibrary, waitUntilTomorrow == nil else { return }
        record(existingLibrary ? 0 : release, at: now)
    }

    public func releaseAppeared(at now: Date) {
        guard waitUntilTomorrow != nil, (seen ?? 0) < release else { return }
        record(release, at: now)
    }

    private func record(_ number: Int, at now: Date) {
        seen = number
        waitUntilTomorrow = now
        defaults.set(["release": number, "day": now], forKey: Self.key)
    }

    public func offer(
        session: AppRouteSessionState, external: Bool, libraryReady: Bool = false,
        backupAvailableAndOff: @autoclosure () -> Bool = false, now: Date, calendar: Calendar = .current
    ) -> Offer? {
        guard !external, let existingLibrary else { return nil }
        if session == .signedOut { return !existingLibrary && seen == nil ? .welcome : nil }
        guard session == .usable, libraryReady, let day = waitUntilTomorrow else { return nil }
        if (seen ?? 0) < release { return .release }
        return calendar.compare(day, to: now, toGranularity: .day) == .orderedAscending && backupAvailableAndOff()
            ? .backup : nil
    }
}

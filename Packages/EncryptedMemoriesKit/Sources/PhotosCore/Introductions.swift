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
    private var releaseOwner: UUID?

    private var releasePending: Bool { waitUntilTomorrow != nil && (seen ?? 0) < release }

    public var releaseTakesPriority: Bool { releasePending }

    public func claimRelease(for window: UUID) -> Bool {
        guard releasePending, releaseOwner == nil else { return false }
        releaseOwner = window
        return true
    }

    public func closeRelease(for window: UUID) {
        if releaseOwner == window { releaseOwner = nil }
    }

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
        hasLibrary(in: LibraryDatabaseLocation.defaultBaseDirectory())
    }

    nonisolated static func hasLibrary(in base: URL) -> Bool? {
        let root = LibraryDatabaseLocation.rootDirectory(in: base)
        do {
            switch try LocalPurgeItemState.read(at: root) {
            case .missing: return false
            case .other: return nil
            case .directory: break
            }
            // Diagnostics may create the root on first launch. A per-account database is evidence of prior use.
            let entries = try FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)
            for account in entries where try account.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                let database = account.appendingPathComponent(LibraryDatabaseLocation.databaseFileName)
                do {
                    if try database.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true { return true }
                    return nil
                } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile
                {
                    continue
                }
            }
            return false
        } catch {
            return nil
        }
    }

    public func signedIn(at now: Date) {
        guard let existingLibrary, waitUntilTomorrow == nil else { return }
        record(existingLibrary ? 0 : release, at: now)
    }

    public func releaseAppeared() {
        guard let day = waitUntilTomorrow, (seen ?? 0) < release else { return }
        record(release, at: day)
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
        guard let existingLibrary else { return nil }
        if session == .signedOut { return !external && !existingLibrary && seen == nil ? .welcome : nil }
        guard session == .usable, libraryReady, releaseOwner == nil, let day = waitUntilTomorrow else { return nil }
        if releasePending { return .release }
        guard !external else { return nil }
        return calendar.compare(day, to: now, toGranularity: .day) == .orderedAscending && backupAvailableAndOff()
            ? .backup : nil
    }
}

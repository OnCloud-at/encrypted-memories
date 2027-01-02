import Foundation
import Observation

/// One history for this installation, independent of the signed-in account and the app build number.
@MainActor @Observable
public final class Introductions {
    public enum Offer { case welcome, release }
    /// A card in the content that stays until the person closes or uses it.
    public enum Card: String, Sendable { case backup, people }
    nonisolated static let key = "introductions"
    private let defaults: UserDefaults
    private let release: Int
    private let existingLibrary: Bool?
    private var seen: Int?
    private var firstSignIn: Date?
    private var releaseOwner: UUID?
    private var doneCards: Set<String>

    private var releasePending: Bool { firstSignIn != nil && (seen ?? 0) < release }

    public var releaseTakesPriority: Bool { releasePending }

    /// A first sign-in records the day alone. An existing library starts at release zero.
    public var isFirstTour: Bool { seen == nil }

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
        firstSignIn = record?["day"] as? Date
        doneCards = Set(record?["cards"] as? [String] ?? [])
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
        guard let existingLibrary, firstSignIn == nil else { return }
        record(existingLibrary ? 0 : nil, at: now)
    }

    public func releaseAppeared() {
        guard let day = firstSignIn, (seen ?? 0) < release else { return }
        record(release, at: day)
    }

    private func record(_ number: Int?, at now: Date) {
        seen = number
        firstSignIn = now
        save()
    }

    private func save() {
        var history: [String: Any] = ["cards": doneCards.sorted()]
        history["day"] = firstSignIn
        history["release"] = seen
        defaults.set(history, forKey: Self.key)
    }

    /// The person closed or used the card.
    public func finish(_ card: Card) {
        doneCards.insert(card.rawValue)
        save()
    }

    /// The one card to show: backup first, from the day after the first sign-in while it is off, then People.
    /// `offersBackup` is nil while the backup state is unknown: then no card shows. Nothing is read for a finished card.
    public func card(
        now: Date, calendar: Calendar = .current, offersBackup: () -> Bool?, hasPeople: () -> Bool
    ) -> Card? {
        guard let firstSignIn else { return nil }
        if !doneCards.contains(Card.backup.rawValue),
            calendar.startOfDay(for: now) > calendar.startOfDay(for: firstSignIn)
        {
            guard let offered = offersBackup() else { return nil }
            if offered { return .backup }
        }
        return !doneCards.contains(Card.people.rawValue) && hasPeople() ? .people : nil
    }

    public func offer(session: AppRouteSessionState, external: Bool, libraryReady: Bool = false) -> Offer? {
        guard let existingLibrary else { return nil }
        if session == .signedOut { return !external && !existingLibrary && firstSignIn == nil ? .welcome : nil }
        return session == .usable && libraryReady && releaseOwner == nil && releasePending ? .release : nil
    }
}

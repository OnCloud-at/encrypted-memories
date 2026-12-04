import Foundation
import Observation
import PhotosCore

/// The memories that one account hid from On This Day, for one window or one Settings page. The memories area of each
/// window and the Settings list each own one; they share the account's sealed record (`OnThisDayHiddenSet`), and a
/// change in one reaches the others through the record's change notice.
///
/// While the sealed record cannot be read, nothing is known about what is hidden: `isUnknown` is true and On This Day
/// shows no memories. A hide or a show-again is an act with its time; it stays in memory until the store holds it or
/// a later act of its photo. Each refresh joins it into the record, where it wins over every earlier act of the photo,
/// and saves it. The window model refreshes when another window saved, with its next change, when the app returns to
/// the foreground, and when its library model goes away while the account stays signed in; a Settings page when it
/// appears, when another window saved and with its next change. Joining an act that the record holds changes nothing.
/// An act that was never saved is lost when the window closes, the app quits or the account signs out; a Settings page
/// keeps it until the account changes and saves it when it appears again or another window saves.
@MainActor
@Observable
public final class OnThisDayHiddenMemories {
    /// The photos that are hidden now.
    public private(set) var hiddenUIDs: Set<PhotoUID> = []
    /// The hidden photos for the list, the latest capture first.
    public private(set) var hiddenPhotos: [OnThisDayHiddenSet.HiddenPhoto] = []
    /// True while the sealed record cannot be read.
    public private(set) var isUnknown = false

    @ObservationIgnored private let accountID: String
    @ObservationIgnored private let keeper: SealedRecordKeeper<OnThisDayHiddenSet>
    @ObservationIgnored private var observer: NSObjectProtocol?
    @ObservationIgnored private let now: () -> Date
    /// The acts of this window that the record may not hold yet, one for each photo: what this window last wanted.
    @ObservationIgnored private var pending: [PhotoUID: OnThisDayHiddenSet.Act] = [:]
    /// What the window shows: the record with the pending acts on top.
    @ObservationIgnored private var shown = OnThisDayHiddenSet()
    /// Called after the hidden memories changed, here or in another window.
    @ObservationIgnored public var onChange: (@MainActor () -> Void)?

    public init(
        accountID: String, store: any SealedRecordStoring<OnThisDayHiddenSet>, now: @escaping () -> Date = Date.init
    ) {
        self.accountID = accountID
        self.now = now
        keeper = SealedRecordKeeper(accountID: accountID, store: store, now: now)
        refresh()
        observer = NotificationCenter.default.addObserver(
            forName: OnThisDayHiddenSet.changedNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let account = note.object as? String else { return }
            MainActor.assumeIsolated {
                guard let self, account == self.accountID else { return }
                self.readAgain()
            }
        }
    }

    isolated deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    /// Hides `item` from On This Day. The photo stays in the library.
    public func hide(_ item: PhotoItem) {
        let time = now()
        wish { $0.hide(item.uid, capturedAt: item.captureTime, at: time) }
    }

    public func showAgain(_ uid: PhotoUID) {
        let time = now()
        wish { $0.showAgain(uid, at: time) }
    }

    /// Shows every photo of the list again.
    public func showAllAgain() {
        let time = now()
        wish { set in
            for uid in set.hiddenUIDs { set.showAgain(uid, at: time) }
        }
    }

    /// The sealed record may have changed: another window saved it, or the app returned to the foreground. A record
    /// that could not be read is read again now.
    public func readAgain() {
        keeper.readAgain()
        refresh()
    }

    /// Sign-out: forget what this window kept and read the record again.
    public func reset() {
        pending = [:]
        keeper.reset()
        refresh()
    }

    /// How often one refresh saves at most, when writes during its saves keep the store from holding its acts. It is
    /// a bound; the acts that are left stay pending for the next refresh.
    private static let savesPerRefresh = 3

    private func recordWithPending() -> OnThisDayHiddenSet {
        var set = keeper.record(joinedInto: OnThisDayHiddenSet())
        for (uid, act) in pending { set.join(uid, act) }
        return set
    }

    /// Reads the record again when its failed read has stood for `SealedRecordKeeper.unknownRetryInterval`. The caller
    /// reads the result itself, so this refresh does not call `onChange`; a save in it posts the record's change notice,
    /// and the read of that notice calls `onChange` before this method returns.
    public func retryIfUnknown() {
        guard isUnknown else { return }
        refresh(notifies: false)
    }

    /// Makes the acts of `change` on what the window shows pending, one act for each photo that it changes.
    private func wish(_ change: (inout OnThisDayHiddenSet) -> Void) {
        var changed = shown
        change(&changed)
        for (uid, act) in changed.acts where shown.acts[uid] != act { pending[uid] = act }
        refresh()
    }

    /// Publishes the record with this window's pending acts on top, and saves them once the record reads.
    private func refresh(notifies: Bool = true) {
        var set = recordWithPending()
        // The keeper writes nothing while the record is unknown; the acts then stay pending. The store tells every
        // window inside its save, so another window may write during it: an act leaves `pending` only once the store
        // holds it or a later act of its photo, and the window shows what the store holds.
        for _ in 0..<Self.savesPerRefresh where !pending.isEmpty {
            guard keeper.keep(set, saves: true), case .found(let stored) = keeper.storedRecord else { break }
            pending = pending.filter { uid, act in !stored.holds(act, of: uid) }
            set = recordWithPending()
        }
        shown = set
        let unknown = keeper.storedRecordIsUnknown
        let uids = set.hiddenUIDs
        let photos = set.hiddenPhotos
        let changed = uids != hiddenUIDs || unknown != isUnknown || photos != hiddenPhotos
        if unknown != isUnknown { isUnknown = unknown }
        if uids != hiddenUIDs { hiddenUIDs = uids }
        if photos != hiddenPhotos { hiddenPhotos = photos }
        if changed, notifies { onChange?() }
    }
}

/// The hidden memories of the signed-in account for a host's Settings page. It builds them only when the page first
/// asks, and once per account: SwiftUI evaluates a navigation destination and a tab's content on every pass of the
/// parent's body, so the page must never build them itself. The host's model reports every change of its account
/// (`accountChanged(from:to:)`), so nothing of an account outlives its sign-out.
@MainActor
public final class OnThisDayHiddenMemoriesSlot {
    private var current: (accountID: String, memories: OnThisDayHiddenMemories)?
    private let make: (OnThisDayAccount) -> OnThisDayHiddenMemories

    public init(make: @escaping (OnThisDayAccount) -> OnThisDayHiddenMemories = { $0.makeHiddenMemories() }) {
        self.make = make
    }

    /// The hidden memories of `account`, built at its first call. Another account builds new ones; no account drops
    /// them.
    public func memories(for account: OnThisDayAccount?) -> OnThisDayHiddenMemories? {
        guard let account else {
            end()
            return nil
        }
        if let current, current.accountID == account.id { return current.memories }
        end()
        let memories = make(account)
        current = (account.id, memories)
        return memories
    }

    /// The host's signed-in account changed from `old` to `new`, by any path: sign-in, sign-out, a forced sign-out, an
    /// expired session or another account. Ends what Settings kept of the old account and returns true when it
    /// changed.
    @discardableResult
    public func accountChanged(from old: String?, to new: String?) -> Bool {
        guard old != new else { return false }
        end()
        return true
    }

    /// The account ended: sign-out, a forced sign-out or another account. The hidden memories forget what they kept
    /// and are never handed out again; the next request builds new ones.
    public func end() {
        current?.memories.reset()
        current = nil
    }
}

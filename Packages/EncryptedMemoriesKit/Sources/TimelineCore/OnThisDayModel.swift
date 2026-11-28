import Foundation
import Observation
import PhotosCore

/// The library input of On This Day: the active account's Proton library and how complete it is.
public struct OnThisDayLibrary: Sendable {
    public let snapshot: TimelineSnapshot
    public let authority: SourceInventoryAuthority
    /// False while the library cannot be shown at all, for example after its first load failed with no items.
    public let isAvailable: Bool

    public init(snapshot: TimelineSnapshot, authority: SourceInventoryAuthority, isAvailable: Bool = true) {
        self.snapshot = snapshot
        self.authority = authority
        self.isAvailable = isAvailable
    }
}

/// What the memories area can show.
public enum OnThisDayContent: Equatable, Sendable {
    /// No library data: signed out, or the library could not load. Never a statement about the day.
    case unavailable
    /// The inventory is still loading. The stacks hold the matches known so far and may grow.
    case loading([OnThisDayStack])
    /// The inventory is complete. Empty stacks confirm a day without memories.
    case ready([OnThisDayStack])

    public var stacks: [OnThisDayStack] {
        switch self {
        case .unavailable: []
        case .loading(let stacks), .ready(let stacks): stacks
        }
    }

    public var isConfirmedEmpty: Bool {
        if case .ready(let stacks) = self { return stacks.isEmpty }
        return false
    }
}

/// The shown card of a stack: a zero-based index and the number of cards ("2 of 8" is index 1, count 8).
public struct OnThisDayPosition: Equatable, Sendable {
    public let index: Int
    public let count: Int

    public init(index: Int, count: Int) {
        self.index = index
        self.count = count
    }
}

/// The answer to "Show in Library".
public enum OnThisDayReveal: Equatable, Sendable {
    /// The area closed; the library shows this item by its stable identity.
    case reveal(PhotoUID)
    /// The item left the library. The area stays open, shows "No longer in your library", and the library keeps its
    /// place.
    case targetUnavailable
    /// The item is still in the library, but the grid cannot place it. The area closes and the library keeps its
    /// place; no text claims that the photo is gone.
    case notPlaceable
}

/// The photo the existing viewer opens on, and the photos of its year that the viewer pages through.
public struct OnThisDayViewerRequest: Equatable, Sendable {
    public let item: PhotoItem
    public let items: [PhotoItem]
}

/// Whether the library host can show the On This Day area. The area belongs to the whole library in the photo grid:
/// selection mode, a filter or a search show another list. The viewer is not a reason: the area stays open under it
/// and is there again when the viewer closes.
public struct OnThisDayHostState: Equatable, Sendable {
    public var showsWholeLibrary: Bool
    public var isSelecting: Bool
    public var hasFilterOrSearch: Bool
    /// The library shows its photo grid, not the years or months overview of the Mac.
    public var showsPhotoGrid: Bool

    public init(
        showsWholeLibrary: Bool, isSelecting: Bool = false, hasFilterOrSearch: Bool = false,
        showsPhotoGrid: Bool = true
    ) {
        self.showsWholeLibrary = showsWholeLibrary
        self.isSelecting = isSelecting
        self.hasFilterOrSearch = hasFilterOrSearch
        self.showsPhotoGrid = showsPhotoGrid
    }

    /// The area can show in this state.
    public var allowsArea: Bool { showsWholeLibrary && !isSelecting && !hasFilterOrSearch && showsPhotoGrid }

    /// The calendar control can open the area: it switches an overview back to the photo grid itself.
    public var canOpenFromControl: Bool { showsWholeLibrary && !isSelecting && !hasFilterOrSearch }

    /// A link or a Shortcuts action opens the area: the host first ends selection mode, the filter and the search,
    /// returns to the photo grid, and only then opens. Returns what the host must end.
    public var blockersToEndForRoute: (selection: Bool, filterOrSearch: Bool, overview: Bool) {
        (isSelecting, hasFilterOrSearch, !showsPhotoGrid)
    }
}

/// The account that On This Day belongs to, and how to reach its sealed seen record.
public struct OnThisDayAccount {
    public let id: String
    public let makeSeenStore: () -> OnThisDaySeenStoring

    public init(id: String, makeSeenStore: @escaping () -> OnThisDaySeenStoring) {
        self.id = id
        self.makeSeenStore = makeSeenStore
    }

    /// The signed-in account with its seen record sealed in the account's library directory.
    public static func sealed(
        uid: String, keyPassword: String,
        accountDirectory: URL? = nil
    ) -> OnThisDayAccount {
        let directory = accountDirectory ?? LibraryDatabaseLocation.accountDirectory(uid: uid)
        return OnThisDayAccount(id: uid) {
            OnThisDaySealedSeenStore(accountDirectory: directory, accountID: uid, keyPassword: keyPassword)
        }
    }
}

/// What an account saw of one day. One record per account; a new day replaces the old one.
public struct OnThisDaySeenRecord: Codable, Equatable, Sendable {
    public var dayID: String
    public var seenUIDs: Set<PhotoUID>
    /// The day on which the calendar control drew attention once.
    public var attentionDayID: String?

    public init(dayID: String, seenUIDs: Set<PhotoUID> = [], attentionDayID: String? = nil) {
        self.dayID = dayID
        self.seenUIDs = seenUIDs
        self.attentionDayID = attentionDayID
    }
}

/// Keeps the seen record of one account.
public protocol OnThisDaySeenStoring: AnyObject {
    func record(forAccount accountID: String) -> OnThisDaySeenRecord?
    /// Returns false when nothing was saved, for example after the account directory was purged.
    @discardableResult
    func save(_ record: OnThisDaySeenRecord, forAccount accountID: String) -> Bool
}

extension Notification.Name {
    /// A seen record changed; the object is the account identifier. Every window's model of that account follows.
    public static let onThisDaySeenRecordChanged = Notification.Name("OnThisDaySeenRecordChanged")
}

/// The seen record sealed in the account directory: it holds photo identities, so it is encrypted with a key of the
/// account and never kept in the app's preferences. Sign-out, account removal and the deletion of local data remove it
/// with the account directory; a save after that purge writes nothing.
public final class OnThisDaySealedSeenStore: OnThisDaySeenStoring {
    public static let fileName = "on-this-day-seen.sealed"
    private let accountID: String
    private let file: AccountSealedFile

    public init(accountDirectory: URL, accountID: String, keyPassword: String) {
        self.accountID = accountID
        file = AccountSealedFile(
            directory: accountDirectory, name: Self.fileName, accountUID: accountID, keyPassword: keyPassword)
    }

    public func record(forAccount accountID: String) -> OnThisDaySeenRecord? {
        guard accountID == self.accountID, let data = file.read() else { return nil }
        return try? JSONDecoder().decode(OnThisDaySeenRecord.self, from: data)
    }

    @discardableResult
    public func save(_ record: OnThisDaySeenRecord, forAccount accountID: String) -> Bool {
        guard accountID == self.accountID, let data = try? JSONEncoder().encode(record), file.write(data) else {
            return false
        }
        NotificationCenter.default.post(name: .onThisDaySeenRecordChanged, object: accountID)
        return true
    }
}

/// Shared state of the On This Day memories area on every platform.
///
/// Hosts feed the library with `update(library:)`, open and close the area, and draw the stacks. The model decides
/// which photos match, which card each stack shows, which video plays, and whether the calendar control shows its
/// unseen marker.
@MainActor
@Observable
public final class OnThisDayModel {
    public private(set) var content: OnThisDayContent = .unavailable
    public private(set) var isExpanded = false
    /// The video that plays inside its card. Nil unless the person chose Play.
    public private(set) var playingUID: PhotoUID?
    /// True when the inventory is complete and today has matches that this account has not seen yet.
    public private(set) var hasUnseenMemories = false
    /// Counts the "No longer in your library" notices; a new notice ends the earlier one's timer.
    public private(set) var targetUnavailableNotice = 0
    /// True while the notice shows.
    public private(set) var showsTargetUnavailable = false
    /// True while something else covers the library: the viewer, a sheet, Settings or the app lock. Inline playback
    /// stops then and cannot start.
    public private(set) var isLibraryCovered = false
    /// The day the shown memories belong to. The calendar control animates once for each new day.
    public private(set) var dayID: String?

    @ObservationIgnored private let accountID: String
    @ObservationIgnored private let seenStore: OnThisDaySeenStoring
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let calendar: () -> Calendar
    @ObservationIgnored private var library: OnThisDayLibrary?
    /// The day the shown stacks belong to. It stays fixed while the area is open.
    @ObservationIgnored private var referenceDate: Date?
    /// The calendar the shown stacks use. Like the day, it stays fixed while the area is open.
    @ObservationIgnored private var referenceCalendar: Calendar?
    /// True while a host shows the area. Only then do the shown memories count as seen.
    @ObservationIgnored private var isPresented = false
    @ObservationIgnored private var referenceChangeIsPending = false
    /// The seen record this model last kept; it stands in for the stored one when a save failed.
    @ObservationIgnored private var heldRecord: OnThisDaySeenRecord?
    /// The stored seen record once read; nil until the next read.
    @ObservationIgnored private var cachedStoredRecord: OnThisDaySeenRecord??
    /// The shown card of each stack, by stack identity.
    private var shownUIDs: [String: PhotoUID] = [:]
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    public init(
        accountID: String,
        seenStore: OnThisDaySeenStoring,
        now: @escaping () -> Date = Date.init,
        calendar: @escaping () -> Calendar = { Calendar.current },
        observesSystemChanges: Bool = true
    ) {
        self.accountID = accountID
        self.seenStore = seenStore
        self.now = now
        self.calendar = calendar
        if observesSystemChanges { observeSystemChanges() }
        observeSeenRecord()
    }

    isolated deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    // MARK: Inputs

    /// Takes the newest library. Deletions apply at once; the shown cards keep their photos.
    public func update(library: OnThisDayLibrary) {
        self.library = library
        recompute()
    }

    /// Follows the account's library model from now on: every new whole-library snapshot, a change of its
    /// completeness, and a first load that failed with nothing to show. Both platforms call this once per account.
    public func follow(_ timeline: TimelineViewModel) {
        followedTimeline = timeline
        followGeneration &+= 1
        observeFollowedTimeline(generation: followGeneration)
    }

    @ObservationIgnored private weak var followedTimeline: TimelineViewModel?
    /// A newer `follow` or a reset ends the observation of the earlier library model.
    @ObservationIgnored private var followGeneration = 0

    private func observeFollowedTimeline(generation: Int) {
        guard generation == followGeneration, let timeline = followedTimeline else { return }
        let library = withObservationTracking {
            _ = timeline.wholeLibraryContentRevision
            _ = timeline.wholeLibraryRevision
            let snapshot = timeline.wholeLibraryTimeline
            let failed = timeline.initialLibraryLoadState.failure != nil
            return OnThisDayLibrary(
                snapshot: snapshot,
                authority: timeline.wholeLibraryInventoryAuthority,
                isAvailable: !(failed && snapshot.isEmpty))
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeFollowedTimeline(generation: generation) }
        }
        update(library: library)
    }

    /// The day, the time zone, the calendar or the scene activity changed. While the area is open the change waits
    /// until it closes, so a stack that someone browses is not replaced.
    public func referenceContextChanged() {
        if isExpanded {
            referenceChangeIsPending = true
        } else {
            recompute()
        }
    }

    /// Playback stops when the scene loses activity.
    public func sceneDidResignActive() {
        playingUID = nil
    }

    /// The scene is active again. A day that ended while the app was in the background no longer shows; while the
    /// area is open the change waits until it closes.
    public func sceneDidBecomeActive() {
        if dayHasChanged { referenceContextChanged() }
    }

    /// Something else covers the library, or uncovers it again: the viewer from any path, a sheet, Settings or the
    /// app lock. Inline playback stops while the library is covered and cannot start.
    public func setLibraryCovered(_ covered: Bool) {
        isLibraryCovered = covered
        if covered { playingUID = nil }
    }

    /// The calendar of the shown memories; texts about them use it, too.
    public var displayCalendar: Calendar { referenceCalendar ?? calendar() }

    /// Sign-out or another account: forget everything this account showed.
    public func reset() {
        followedTimeline = nil
        followGeneration &+= 1
        library = nil
        referenceDate = nil
        referenceCalendar = nil
        isPresented = false
        showsTargetUnavailable = false
        dayID = nil
        referenceChangeIsPending = false
        heldRecord = nil
        cachedStoredRecord = nil
        shownUIDs = [:]
        playingUID = nil
        isExpanded = false
        hasUnseenMemories = false
        content = .unavailable
    }

    // MARK: Area

    /// Opens the area. The memories count as seen only once a host actually shows the area. Without a library to
    /// show, nothing opens.
    public func open() {
        guard !isExpanded, content != .unavailable else { return }
        isExpanded = true
        if isPresented { markShownAsSeen() }
    }

    public func close() {
        guard isExpanded else { return }
        isExpanded = false
        playingUID = nil
        showsTargetUnavailable = false
        if referenceChangeIsPending || dayHasChanged {
            referenceChangeIsPending = false
            referenceCalendar = nil
            recompute()
        }
    }

    /// A host started or stopped showing the area on screen.
    public func presentationChanged(isPresented: Bool) {
        guard self.isPresented != isPresented else { return }
        self.isPresented = isPresented
        if isPresented, isExpanded { markShownAsSeen() }
    }

    public func toggle() {
        isExpanded ? close() : open()
    }

    /// "Show in Library": closes the area and reveals the item when the grid can place it. A photo that left the
    /// library keeps the area open with its notice; a photo the grid cannot place closes the area silently.
    public func reveal(_ uid: PhotoUID, gridHoldsItem: Bool = true) -> OnThisDayReveal {
        guard library?.snapshot.index(of: uid) != nil else {
            stopPlayback()
            targetUnavailableNotice &+= 1
            showsTargetUnavailable = true
            return .targetUnavailable
        }
        close()
        return gridHoldsItem ? .reveal(uid) : .notPlaceable
    }

    /// Ends the notice that `notice` started. A later notice keeps showing.
    public func hideTargetUnavailable(notice: Int) {
        guard notice == targetUnavailableNotice else { return }
        showsTargetUnavailable = false
    }

    /// The existing viewer opens on the shown card of a stack. Inline playback stops first, so two players never
    /// run at once.
    public func viewerRequest(for uid: PhotoUID, in stackID: String) -> OnThisDayViewerRequest? {
        guard let stack = stack(stackID), let item = stack.items.first(where: { $0.uid == uid }) else { return nil }
        stopPlayback()
        return OnThisDayViewerRequest(item: item, items: stack.items)
    }

    // MARK: Cards

    public func position(in stackID: String) -> OnThisDayPosition? {
        guard let stack = stack(stackID) else { return nil }
        return OnThisDayPosition(index: shownIndex(in: stack), count: stack.items.count)
    }

    public func currentItem(in stackID: String) -> PhotoItem? {
        guard let stack = stack(stackID) else { return nil }
        return stack.items[shownIndex(in: stack)]
    }

    public func select(index: Int, in stackID: String) {
        guard let stack = stack(stackID), stack.items.indices.contains(index) else { return }
        let uid = stack.items[index].uid
        guard shownUIDs[stackID] != uid else { return }
        if playingUID == shownUID(in: stack) { playingUID = nil }
        shownUIDs[stackID] = uid
    }

    public func showNext(in stackID: String) {
        guard let position = position(in: stackID) else { return }
        select(index: position.index + 1, in: stackID)
    }

    public func showPrevious(in stackID: String) {
        guard let position = position(in: stackID) else { return }
        select(index: position.index - 1, in: stackID)
    }

    /// Plays a video inside its card. Only the shown card of an open area can play, and only one video at a time.
    @discardableResult
    public func play(_ uid: PhotoUID) -> Bool {
        guard isExpanded, !isLibraryCovered,
            let stack = content.stacks.first(where: { shownUID(in: $0) == uid }),
            stack.items[shownIndex(in: stack)].isVideo
        else { return false }
        playingUID = uid
        return true
    }

    public func stopPlayback() {
        playingUID = nil
    }

    /// True once per day while unseen matches exist. The host animates the calendar control when it returns true.
    public func consumeAttentionBounce() -> Bool {
        guard hasUnseenMemories, let dayID = dayID else { return false }
        var record = currentRecord(dayID: dayID)
        guard record.attentionDayID != dayID else { return false }
        record.attentionDayID = dayID
        keep(record)
        return true
    }

    // MARK: Computation

    private func recompute() {
        guard let library, library.isAvailable else {
            content = .unavailable
            playingUID = nil
            hasUnseenMemories = false
            return
        }
        // The day and its calendar stay fixed while the area is open; a change waits until it closes.
        if !isExpanded || referenceDate == nil || referenceCalendar == nil {
            referenceDate = now()
            referenceCalendar = calendar()
        }
        let reference = referenceDate ?? now()
        let calendar = referenceCalendar ?? self.calendar()
        let shownDay = Self.dayID(for: reference, calendar: calendar)
        if dayID != shownDay { dayID = shownDay }
        let stacks = OnThisDayQuery.stacks(in: library.snapshot, referenceDate: reference, calendar: calendar)
        content = library.authority == .authoritative ? .ready(stacks) : .loading(stacks)
        keepShownCards(in: stacks)
        if let playingUID, !stacks.contains(where: { shownUID(in: $0) == playingUID }) {
            self.playingUID = nil
        }
        if isExpanded, isPresented { markShownAsSeen() }
        refreshUnseenMarker()
    }

    /// Keeps each stack's shown photo. A deleted photo hands over to the photo that now sits at its old position.
    private func keepShownCards(in stacks: [OnThisDayStack]) {
        let previous = shownUIDs
        var next: [String: PhotoUID] = [:]
        for stack in stacks {
            guard let uid = previous[stack.id] else { continue }
            if stack.items.contains(where: { $0.uid == uid }) {
                next[stack.id] = uid
            } else if let oldStack = lastStacks.first(where: { $0.id == stack.id }),
                let oldIndex = oldStack.items.firstIndex(where: { $0.uid == uid })
            {
                let survivors = oldStack.items[..<oldIndex].filter { item in stack.items.contains { $0.uid == item.uid }
                }
                next[stack.id] = stack.items[min(survivors.count, stack.items.count - 1)].uid
            }
        }
        shownUIDs = next
        lastStacks = stacks
    }

    @ObservationIgnored private var lastStacks: [OnThisDayStack] = []

    private func refreshUnseenMarker() {
        guard case .ready(let stacks) = content, let dayID = dayID else {
            hasUnseenMemories = false
            return
        }
        let seen = currentRecord(dayID: dayID).seenUIDs
        hasUnseenMemories = stacks.contains { stack in stack.items.contains { !seen.contains($0.uid) } }
    }

    private func markShownAsSeen() {
        guard let dayID = dayID else { return }
        var record = currentRecord(dayID: dayID)
        let uids = content.stacks.flatMap { $0.items.map(\.uid) }
        guard !Set(uids).isSubset(of: record.seenUIDs) else {
            hasUnseenMemories = false
            return
        }
        record.seenUIDs.formUnion(uids)
        keep(record)
        hasUnseenMemories = false
    }

    /// The record of the shown day: the stored one, joined with what this model kept when the store could not take
    /// it.
    private func currentRecord(dayID: String) -> OnThisDaySeenRecord {
        var record = OnThisDaySeenRecord(dayID: dayID)
        for kept in [storedRecord, heldRecord] {
            guard let kept, kept.dayID == dayID else { continue }
            record.seenUIDs.formUnion(kept.seenUIDs)
            record.attentionDayID = record.attentionDayID ?? kept.attentionDayID
        }
        return record
    }

    /// Keeps `record` for this model and saves it for the account. A failed save keeps the record in memory, so the
    /// marker and the once-per-day bounce stay settled. A model that still shows a day that has ended never saves: it
    /// would replace the record that another window keeps for today.
    private func keep(_ record: OnThisDaySeenRecord) {
        heldRecord = record
        guard !dayHasChanged else { return }
        if seenStore.save(record, forAccount: accountID) { cachedStoredRecord = .some(record) }
    }

    /// The stored record, read once and again after another window saved its record.
    private var storedRecord: OnThisDaySeenRecord? {
        if let cachedStoredRecord { return cachedStoredRecord }
        let record = seenStore.record(forAccount: accountID)
        cachedStoredRecord = .some(record)
        return record
    }

    private func stack(_ id: String) -> OnThisDayStack? {
        content.stacks.first { $0.id == id }
    }

    private func shownIndex(in stack: OnThisDayStack) -> Int {
        guard let uid = shownUIDs[stack.id] else { return 0 }
        return stack.items.firstIndex { $0.uid == uid } ?? 0
    }

    private func shownUID(in stack: OnThisDayStack) -> PhotoUID {
        stack.items[shownIndex(in: stack)].uid
    }

    /// True when today is no longer the day of the shown memories, or the calendar or its time zone changed.
    private var dayHasChanged: Bool {
        guard let dayID else { return false }
        let current = calendar()
        if let referenceCalendar,
            referenceCalendar.identifier != current.identifier || referenceCalendar.timeZone != current.timeZone
        {
            return true
        }
        return Self.dayID(for: now(), calendar: current) != dayID
    }

    /// Another window of the same account saved its seen record; this window's marker follows.
    private func observeSeenRecord() {
        let token = NotificationCenter.default.addObserver(
            forName: .onThisDaySeenRecordChanged, object: nil, queue: .main
        ) { [weak self] note in
            guard let accountID = note.object as? String else { return }
            MainActor.assumeIsolated {
                guard let self, accountID == self.accountID else { return }
                self.cachedStoredRecord = nil
                self.refreshUnseenMarker()
            }
        }
        observers.append(token)
    }

    static func dayID(for date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.era, .year, .month, .day, .isLeapMonth], from: date)
        let leap = parts.isLeapMonth == true ? "L" : ""
        return
            "\(calendar.identifier)-\(parts.era ?? 0)-\(parts.year ?? 0)-\(leap)\(parts.month ?? 0)-\(parts.day ?? 0)"
    }

    private func observeSystemChanges() {
        let names: [Notification.Name] = [
            .NSCalendarDayChanged, .NSSystemTimeZoneDidChange, NSLocale.currentLocaleDidChangeNotification,
        ]
        for name in names {
            let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.referenceContextChanged() }
            }
            observers.append(token)
        }
    }
}

/// Keeps the On This Day model of the signed-in account and lets it follow the account's shown library model. Each
/// window owns one, so every window keeps its own open area and cards; the seen record is shared through the
/// account's store. Both platforms use it, so a new account, a retired library and a sign-out behave the same
/// everywhere.
@MainActor
@Observable
public final class OnThisDayAccountBinding {
    public private(set) var model: OnThisDayModel?
    @ObservationIgnored private var accountID: String?
    @ObservationIgnored private weak var followed: TimelineViewModel?
    @ObservationIgnored private let makeModel: (OnThisDayAccount) -> OnThisDayModel

    public init(
        makeModel: @escaping (OnThisDayAccount) -> OnThisDayModel = {
            OnThisDayModel(accountID: $0.id, seenStore: $0.makeSeenStore())
        }
    ) {
        self.makeModel = makeModel
    }

    /// The one input of a window: the signed-in account and the library model it shows. No account ends the model;
    /// an account without a library to show, for example while access to it is restored, closes the area and shows
    /// nothing until a library model follows again. Another account starts a new model; the same account keeps its
    /// state.
    public func follow(timeline: TimelineViewModel?, account: OnThisDayAccount?) {
        guard let account else {
            end()
            return
        }
        if accountID != account.id || model == nil {
            model?.reset()
            model = makeModel(account)
            accountID = account.id
            followed = nil
        }
        guard let timeline else {
            followed = nil
            model?.reset()
            return
        }
        guard followed !== timeline else { return }
        followed = timeline
        model?.follow(timeline)
    }

    /// Identifies one input of `follow`, so a host follows again exactly when the account or the library model
    /// changes.
    public static func inputID(timeline: TimelineViewModel?, account: OnThisDayAccount?) -> String {
        let library = timeline.map { "\(ObjectIdentifier($0))" } ?? "none"
        return "\(account?.id ?? "signed-out")|\(library)"
    }

    private func end() {
        followed = nil
        model?.reset()
        model = nil
        accountID = nil
    }
}

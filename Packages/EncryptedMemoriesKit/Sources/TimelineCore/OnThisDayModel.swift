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
    /// The item left the library, or the grid cannot place it. The area stays open, shows its notice, and the
    /// library keeps its place.
    case targetUnavailable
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

    public init(showsWholeLibrary: Bool, isSelecting: Bool = false, hasFilterOrSearch: Bool = false) {
        self.showsWholeLibrary = showsWholeLibrary
        self.isSelecting = isSelecting
        self.hasFilterOrSearch = hasFilterOrSearch
    }

    /// The area can show in this state.
    public var allowsArea: Bool { showsWholeLibrary && !isSelecting && !hasFilterOrSearch }

    /// A link or a Shortcuts action opens the area: the host first ends selection mode, the filter and the search,
    /// and only then opens. Returns what the host must end.
    public var blockersToEndForRoute: (selection: Bool, filterOrSearch: Bool) {
        (isSelecting, hasFilterOrSearch)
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

/// Keeps the seen record. Sign-out clears the app's preferences and with them this record.
public protocol OnThisDaySeenStoring: AnyObject {
    func record(forAccount accountID: String) -> OnThisDaySeenRecord?
    func save(_ record: OnThisDaySeenRecord, forAccount accountID: String)
}

/// The seen record in the app's preferences. It keeps only the newest account's record for the current day.
public final class OnThisDayDefaultsSeenStore: OnThisDaySeenStoring {
    /// The preferences key of the record. Sign-out removes it with the whole preference domain.
    public static let defaultsKey = "onThisDay.seen.v1"
    private struct Stored: Codable {
        let accountID: String
        let record: OnThisDaySeenRecord
    }

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func record(forAccount accountID: String) -> OnThisDaySeenRecord? {
        guard let data = defaults.data(forKey: Self.defaultsKey),
            let stored = try? JSONDecoder().decode(Stored.self, from: data),
            stored.accountID == accountID
        else { return nil }
        return stored.record
    }

    public func save(_ record: OnThisDaySeenRecord, forAccount accountID: String) {
        guard let data = try? JSONEncoder().encode(Stored(accountID: accountID, record: record)) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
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
    @ObservationIgnored private var referenceDayID: String?
    @ObservationIgnored private var referenceChangeIsPending = false
    /// The shown card of each stack, by stack identity.
    private var shownUIDs: [String: PhotoUID] = [:]
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    public init(
        accountID: String,
        seenStore: OnThisDaySeenStoring = OnThisDayDefaultsSeenStore(),
        now: @escaping () -> Date = Date.init,
        calendar: @escaping () -> Calendar = { Calendar.current },
        observesSystemChanges: Bool = true
    ) {
        self.accountID = accountID
        self.seenStore = seenStore
        self.now = now
        self.calendar = calendar
        if observesSystemChanges { observeSystemChanges() }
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

    /// Sign-out or another account: forget everything this account showed.
    public func reset() {
        followedTimeline = nil
        followGeneration &+= 1
        library = nil
        referenceDate = nil
        referenceCalendar = nil
        isPresented = false
        showsTargetUnavailable = false
        referenceDayID = nil
        referenceChangeIsPending = false
        shownUIDs = [:]
        playingUID = nil
        isExpanded = false
        hasUnseenMemories = false
        content = .unavailable
    }

    // MARK: Area

    /// Opens the area. The memories count as seen only once a host actually shows the area.
    public func open() {
        guard !isExpanded else { return }
        isExpanded = true
        if isPresented { markShownAsSeen() }
    }

    public func close() {
        guard isExpanded else { return }
        isExpanded = false
        playingUID = nil
        showsTargetUnavailable = false
        if referenceChangeIsPending {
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

    /// "Show in Library": closes the area when the item is still in the library and the grid can place it.
    /// Otherwise the area stays open and shows its notice.
    public func reveal(_ uid: PhotoUID, gridHoldsItem: Bool = true) -> OnThisDayReveal {
        guard library?.snapshot.index(of: uid) != nil, gridHoldsItem else {
            stopPlayback()
            targetUnavailableNotice &+= 1
            showsTargetUnavailable = true
            return .targetUnavailable
        }
        close()
        return .reveal(uid)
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
        guard isExpanded,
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
        guard hasUnseenMemories, let dayID = referenceDayID else { return false }
        var record = currentRecord(dayID: dayID)
        guard record.attentionDayID != dayID else { return false }
        record.attentionDayID = dayID
        seenStore.save(record, forAccount: accountID)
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
        referenceDayID = Self.dayID(for: reference, calendar: calendar)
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
        guard case .ready(let stacks) = content, let dayID = referenceDayID else {
            hasUnseenMemories = false
            return
        }
        let seen = currentRecord(dayID: dayID).seenUIDs
        hasUnseenMemories = stacks.contains { stack in stack.items.contains { !seen.contains($0.uid) } }
    }

    private func markShownAsSeen() {
        guard let dayID = referenceDayID else { return }
        var record = currentRecord(dayID: dayID)
        let uids = content.stacks.flatMap { $0.items.map(\.uid) }
        guard !Set(uids).isSubset(of: record.seenUIDs) else {
            hasUnseenMemories = false
            return
        }
        record.seenUIDs.formUnion(uids)
        seenStore.save(record, forAccount: accountID)
        hasUnseenMemories = false
    }

    private func currentRecord(dayID: String) -> OnThisDaySeenRecord {
        if let record = seenStore.record(forAccount: accountID), record.dayID == dayID { return record }
        return OnThisDaySeenRecord(dayID: dayID)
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

/// Keeps the On This Day model of the signed-in account and lets it follow the account's shown library model. Both
/// platforms use it, so a new account, a retired library and a sign-out behave the same everywhere.
@MainActor
@Observable
public final class OnThisDayAccountBinding {
    public private(set) var model: OnThisDayModel?
    @ObservationIgnored private var accountID: String?
    @ObservationIgnored private weak var followed: TimelineViewModel?
    @ObservationIgnored private let makeModel: (String) -> OnThisDayModel

    public init(makeModel: @escaping (String) -> OnThisDayModel = { OnThisDayModel(accountID: $0) }) {
        self.makeModel = makeModel
    }

    /// Shows the library of `accountID`. Another account starts a new model; the same account keeps its state.
    public func show(_ timeline: TimelineViewModel, accountID: String) {
        if self.accountID != accountID || model == nil {
            model?.reset()
            model = makeModel(accountID)
            self.accountID = accountID
            followed = nil
        }
        guard followed !== timeline else { return }
        followed = timeline
        model?.follow(timeline)
    }

    /// The library can no longer be shown, for example while access to it is restored. The area closes and shows
    /// nothing until `show` follows the next library model.
    public func hide() {
        followed = nil
        model?.reset()
    }

    /// Sign-out: the account's model ends.
    public func end() {
        hide()
        model = nil
        accountID = nil
    }
}

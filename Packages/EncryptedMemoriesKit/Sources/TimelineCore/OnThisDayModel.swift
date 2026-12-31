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

    /// The library holds a complete inventory: the current listing, or the saved listing of an earlier launch while
    /// the current one cannot finish, for example without a connection. A listing that succeeds later replaces it, and
    /// the memories follow. Nothing removes or hides data on this answer: it only chooses what On This Day and the
    /// widget show. A first listing that still runs is not complete, and neither is a saved library without photos:
    /// like the library grid (`LibraryEmptyPolicy`), a saved zero is no proof of an empty library.
    var isComplete: Bool {
        switch authority {
        case .authoritative: true
        case .cached: !snapshot.isEmpty
        case .hydrating: false
        }
    }
}

/// What the memories area can show.
public enum OnThisDayContent: Equatable, Sendable {
    /// No library data: signed out, or the library could not load. Never a statement about the day.
    case unavailable
    /// The inventory is still loading. The stacks hold the matches known so far and may grow.
    case loading([OnThisDayStack])
    /// The inventory is complete (`OnThisDayLibrary.isComplete`). Empty stacks confirm a day without memories.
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

/// The photo the viewer opens on, and the photos it can page through across the shown years.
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

/// The photos of a complete library that a widget link can open (`OnThisDayModel.linkablePhotos`).
public struct OnThisDayLinkablePhotos: Sendable {
    let snapshot: TimelineSnapshot
    let hidden: Set<PhotoUID>

    public func contains(_ uid: PhotoUID) -> Bool {
        !hidden.contains(uid) && snapshot.index(of: uid) != nil
    }

    /// Every photo of the library in its order, without the hidden memories.
    public var uids: some Sequence<PhotoUID> {
        snapshot.items.lazy.map(\.uid).filter { !hidden.contains($0) }
    }
}

/// A memory that `OnThisDayModel.hide(_:in:)` hid, for its undo.
public struct OnThisDayHiddenMemory: Equatable, Sendable {
    public let uid: PhotoUID
    public let stackID: String
}

/// When the next memories come, for a day without memories in a complete library.
public enum OnThisDayNextMemory: Equatable, Sendable {
    /// The search for the next day runs.
    case searching
    /// The start of the next day with memories, in the calendar of the shown day.
    case day(Date)
    /// The library has a photo from an earlier year, but no day of `OnThisDayQuery.nextMemorySearchDays` has
    /// memories, for example after a leap month of a lunisolar calendar.
    case beyondSearch
    /// The library has no photo from an earlier calendar year than the shown day's that is not hidden
    /// (`OnThisDayQuery.hasPhotoBeforeYear(of:in:calendar:excluding:)`).
    case noEarlierPhotos
}

/// What covers the library for On This Day, on every platform. While anything covers it, a card video stops and
/// cannot start. The hosts only report what they see; this type decides.
public struct OnThisDayLibraryCover: Equatable, Sendable {
    /// The viewer, from any path, from the moment it is asked for.
    public var viewerShows: Bool
    /// A sheet, an alert, a dialog or a cover over the library.
    public var presentationShows: Bool
    /// A menu or a popover over the library, such as the grid's context menu or its share sheet.
    public var menuShows: Bool
    /// The app lock or the privacy cover.
    public var protectedCoverShows: Bool
    /// The scene or the window is not active: another app, another window or the system covers it.
    public var sceneIsInactive: Bool
    /// The library is not the shown screen, for example another tab.
    public var libraryIsHidden: Bool

    public init(
        viewerShows: Bool = false, presentationShows: Bool = false, menuShows: Bool = false,
        protectedCoverShows: Bool = false, sceneIsInactive: Bool = false, libraryIsHidden: Bool = false
    ) {
        self.viewerShows = viewerShows
        self.presentationShows = presentationShows
        self.menuShows = menuShows
        self.protectedCoverShows = protectedCoverShows
        self.sceneIsInactive = sceneIsInactive
        self.libraryIsHidden = libraryIsHidden
    }

    public var isCovered: Bool {
        viewerShows || presentationShows || menuShows || protectedCoverShows || sceneIsInactive || libraryIsHidden
    }

    /// This cover with what the area itself knows: the app lock or the privacy cover, and the context menu of one of
    /// its cards. The host cannot see the card's own menu, so the area adds it on every platform.
    public func adding(protectedCoverShows: Bool, cardMenuShows: Bool) -> OnThisDayLibraryCover {
        var cover = self
        cover.protectedCoverShows = cover.protectedCoverShows || protectedCoverShows
        cover.menuShows = cover.menuShows || cardMenuShows
        return cover
    }
}

/// The account that On This Day belongs to, and how to reach its sealed seen record and its hidden memories.
public struct OnThisDayAccount {
    public let id: String
    public let makeSeenStore: () -> OnThisDaySeenStoring
    public let makeHiddenStore: () -> any SealedRecordStoring<OnThisDayHiddenSet>

    public init(
        id: String, makeSeenStore: @escaping () -> OnThisDaySeenStoring,
        makeHiddenStore: @escaping () -> any SealedRecordStoring<OnThisDayHiddenSet>
    ) {
        self.id = id
        self.makeSeenStore = makeSeenStore
        self.makeHiddenStore = makeHiddenStore
    }

    /// The signed-in account with its seen record and its hidden memories sealed in the account's library directory
    /// below `libraryBaseDirectory`, the base directory of the backend policy that also holds the account's library.
    public static func sealed(uid: String, keyPassword: String, libraryBaseDirectory: URL) -> OnThisDayAccount {
        let directory = LibraryDatabaseLocation.accountDirectory(uid: uid, in: libraryBaseDirectory)
        return OnThisDayAccount(
            id: uid,
            makeSeenStore: {
                OnThisDaySealedSeenStore(accountDirectory: directory, accountID: uid, keyPassword: keyPassword)
            },
            makeHiddenStore: {
                OnThisDaySealedHiddenStore(accountDirectory: directory, accountID: uid, keyPassword: keyPassword)
            })
    }

    /// The hidden memories of this account, for a Settings page.
    @MainActor
    public func makeHiddenMemories() -> OnThisDayHiddenMemories {
        OnThisDayHiddenMemories(accountID: id, store: makeHiddenStore())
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
    /// When the next memories come; nil unless the library is complete and the shown day has no memories.
    public private(set) var nextMemory: OnThisDayNextMemory?
    /// The search for `nextMemory`; a newer library or day replaces it. Tests await it.
    @ObservationIgnored private(set) var nextMemorySearch: Task<Void, Never>?
    /// Finds the next day with memories off the main actor; tests replace it to hold a search.
    @ObservationIgnored var findNextMemoryDay: @Sendable (TimelineSnapshot, Date, Calendar, Set<PhotoUID>) -> Date? = {
        OnThisDayQuery.nextMemoryDay(after: $1, in: $0, calendar: $2, excluding: $3)
    }
    /// Counts the searches; only the newest one may answer.
    @ObservationIgnored private var nextMemoryGeneration = 0
    /// The shown day of the current answer. Until a new search answers for the same day, its answer stays.
    @ObservationIgnored private var nextMemoryDayID: String?
    /// The stacks whose shown card shows too little to play its video (`cardVisibilityChanged`). The Play button of
    /// such a card is off.
    private var stacksOutOfView: Set<String> = []
    /// The day the shown memories belong to. The calendar control animates once for each new day.
    public private(set) var dayID: String?

    @ObservationIgnored private let accountID: String
    /// The seen record of the account: one read, one merge and one save at a time (PhotosCore).
    @ObservationIgnored private let seen: OnThisDaySeenRecordKeeper
    @ObservationIgnored private let now: () -> Date
    /// The monotonic clock of the widget links' deadline; a change of the wall clock does not move it.
    @ObservationIgnored private let linkClock: () -> ContinuousClock.Instant
    @ObservationIgnored private let calendar: () -> Calendar
    @ObservationIgnored private var library: OnThisDayLibrary?
    /// The day the shown stacks belong to. It stays fixed while the area is open.
    @ObservationIgnored private var referenceDate: Date?
    /// The calendar the shown stacks use. Like the day, it stays fixed while the area is open.
    @ObservationIgnored private var referenceCalendar: Calendar?
    /// True while a host shows the area. Only then do the shown memories count as seen.
    @ObservationIgnored private var isPresented = false
    @ObservationIgnored private var referenceChangeIsPending = false
    /// The shown card of each stack, by stack identity.
    private var shownUIDs: [String: PhotoUID] = [:]
    @ObservationIgnored private var cardShares: [String: CardShareAdmission] = [:]
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    /// The memories this account hid. They never show in the area, in the unseen marker or as the next memory.
    @ObservationIgnored public let hiddenMemories: OnThisDayHiddenMemories

    public init(
        accountID: String,
        seenStore: OnThisDaySeenStoring,
        hiddenStore: any SealedRecordStoring<OnThisDayHiddenSet>,
        now: @escaping () -> Date = Date.init,
        calendar: @escaping () -> Calendar = { Calendar.current },
        observesSystemChanges: Bool = true,
        linkClock: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.accountID = accountID
        seen = OnThisDaySeenRecordKeeper(accountID: accountID, store: seenStore, now: now)
        hiddenMemories = OnThisDayHiddenMemories(accountID: accountID, store: hiddenStore, now: now)
        self.now = now
        self.calendar = calendar
        self.linkClock = linkClock
        hiddenMemories.onChange = { [weak self] in self?.recompute() }
        if observesSystemChanges { observeSystemChanges() }
        observeSeenRecord()
        observeInlinePlayback()
    }

    isolated deinit {
        nextMemorySearch?.cancel()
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
        revokeCardShares()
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

    /// The scene is active again. A day that ended while the app was in the background no longer shows; while the
    /// area is open the change waits until it closes.
    public func sceneDidBecomeActive() {
        // A seen record or hidden memories that could not be read are read again now.
        seen.readAgain()
        hiddenMemories.readAgain()
        if dayHasChanged {
            referenceContextChanged()
        } else {
            refreshUnseenMarker()
        }
    }

    /// Something else covers the library, or uncovers it again (`OnThisDayLibraryCover`). Inline playback stops while
    /// the library is covered and cannot start.
    public func setLibraryCovered(_ covered: Bool) {
        isLibraryCovered = covered
        if covered { playingUID = nil }
    }

    /// The shown card of a stack scrolled into or out of view, in the year row or in the area that scrolls at large
    /// text. A card that leaves the view stops its video and cannot start it until it shows again; a card that comes
    /// into view starts nothing.
    public func cardVisibilityChanged(in stackID: String, isVisible: Bool) {
        // Only a real change reaches the views that read it.
        if isVisible {
            if stacksOutOfView.contains(stackID) { stacksOutOfView.remove(stackID) }
            return
        }
        if !stacksOutOfView.contains(stackID) { stacksOutOfView.insert(stackID) }
        guard let playingUID, let stack = stack(stackID), shownUID(in: stack) == playingUID else { return }
        self.playingUID = nil
    }

    /// Whether the shown card of `stackID` shows enough of itself to play its video.
    public func canPlay(in stackID: String) -> Bool { !stacksOutOfView.contains(stackID) }

    /// The calendar of the shown memories; texts about them use it, too.
    public var displayCalendar: Calendar { referenceCalendar ?? calendar() }

    /// The shown day in the display calendar, from its start to the start of the next day; nil before the first
    /// library.
    public var shownDayInterval: DateInterval? {
        referenceDate.flatMap { displayCalendar.dateInterval(of: .day, for: $0) }
    }

    /// Sign-out or another account: forget everything this account showed.
    public func reset() {
        reset(keepingHiddenMemories: false)
    }

    /// With `keepingHiddenMemories`, the account stays signed in and only its library model went away, for example
    /// while a Drive scope recovery rebuilds it. The hidden memories then keep what this window chose, also a change
    /// that is not saved yet, and read the record again; only the end of the account forgets them.
    func reset(keepingHiddenMemories: Bool) {
        revokeCardShares()
        followedTimeline = nil
        followGeneration &+= 1
        library = nil
        referenceDate = nil
        referenceCalendar = nil
        isPresented = false
        showsTargetUnavailable = false
        dayID = nil
        referenceChangeIsPending = false
        seen.reset()
        if keepingHiddenMemories {
            hiddenMemories.readAgain()
        } else {
            hiddenMemories.reset()
        }
        shownUIDs = [:]
        stacksOutOfView = []
        endNextMemorySearch()
        nextMemory = nil
        nextMemoryDayID = nil
        playingUID = nil
        isExpanded = false
        hasUnseenMemories = false
        content = .unavailable
        // A link of the earlier library shows nothing in the next one.
        waitingLink = nil
        linkResolutions = 0
    }

    // MARK: Area

    /// Opens the area. The memories count as seen only once a host actually shows the area. Without a library to
    /// show, nothing opens.
    public func open() {
        guard !isExpanded, content != .unavailable else { return }
        isExpanded = true
        if isPresented { markShownAsSeen() }
    }

    /// Opens the area for a link: the On This Day link opens it, and a widget link to a photo then shows that photo as
    /// "Show in Library" does. Every other route leaves the area as it is. Both apps open their links through this one
    /// step, after they ended what blocks the area on their screen.
    public func open(for route: AppRoute) {
        switch route {
        case .onThisDay:
            open()
        case .onThisDayPhoto(let token):
            open()
            requestLink(token: token)
        case .library, .collection, .privacySettings:
            break
        }
    }

    public func close() {
        revokeCardShares()
        // A link that still waits, also one that the area still resolves, does nothing after the area closed.
        waitingLink = nil
        linkResolutions = 0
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
            showTargetUnavailable()
            return .targetUnavailable
        }
        close()
        return gridHoldsItem ? .reveal(uid) : .notPlaceable
    }

    /// Shows "No longer in your library" in the open area, for a photo that "Show in Library" or a widget link names
    /// and that the complete library no longer offers.
    public func showTargetUnavailable() {
        stopPlayback()
        targetUnavailableNotice &+= 1
        showsTargetUnavailable = true
    }

    /// The photos that a widget link can open while the memories are ready: every photo of the library that On This Day
    /// does not hide, also a photo of another day than the shown one. Nil while the memories are not ready, so a photo
    /// that is not known yet is never taken for gone.
    public var linkablePhotos: OnThisDayLinkablePhotos? {
        guard case .ready = content, let library else { return nil }
        return OnThisDayLinkablePhotos(snapshot: library.snapshot, hidden: hiddenMemories.hiddenUIDs)
    }

    /// A widget link for the library area: its token, until when the area can take it, and its number.
    public struct LinkRequest: Equatable, Sendable {
        public let token: String
        let deadline: ContinuousClock.Instant
        let number: Int
    }

    /// How long a widget link waits for the library area to take it after the app opened it. A link that is older
    /// does nothing, so a later return to the area never jumps to the photo. While the area resolves it, the wait for
    /// the day's memories does not count against it.
    public static let linkRequestLifetime: Duration = .seconds(30)

    /// Counts the widget links; the library area takes each one once.
    public private(set) var linkRequestSignal = 0
    /// The link that waits for the library area until a resolution of it ends.
    @ObservationIgnored private var waitingLink: LinkRequest? {
        didSet { for waiter in linkWaiters.values { waiter.finish() } }
    }
    @ObservationIgnored var waitUntilLinkDeadline: @MainActor (ContinuousClock.Instant) async throws -> Void = {
        try await Task.sleep(until: $0, clock: .continuous)
    }
    @ObservationIgnored private var linkWaiters: [UUID: AsyncStream<Void>.Continuation] = [:]

    /// Each window can stop waiting independently. Read the current library again after a wake, since a
    /// replacement or a hidden-memory update can arrive before this task resumes.
    package func waitForLink(_ request: LinkRequest, timeout: Duration) async {
        guard waitingLink == request, linkablePhotos == nil, timeout > .zero, !Task.isCancelled else { return }
        let id = UUID()
        let (events, waiter) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        linkWaiters[id] = waiter
        let deadline = ContinuousClock.now + timeout
        let timer = Task { [waitUntilLinkDeadline] in
            try? await waitUntilLinkDeadline(deadline)
            waiter.finish()
        }
        defer {
            timer.cancel()
            linkWaiters[id] = nil
        }
        for await _ in events where linkablePhotos != nil { break }
    }

    /// How many resolutions of the waiting link run; while one runs, the link does not expire.
    @ObservationIgnored private var linkResolutions = 0

    /// A widget link asks the library area to show the photo of `token` as "Show in Library" does. It replaces any
    /// earlier link, also one that the area is still resolving.
    func requestLink(token: String) {
        linkRequestSignal &+= 1
        linkResolutions = 0
        waitingLink = LinkRequest(
            token: token, deadline: linkClock().advanced(by: Self.linkRequestLifetime), number: linkRequestSignal)
    }

    /// The link that waits, or nil; an expired link that no resolution holds is discarded.
    public func pendingLink() -> LinkRequest? {
        if let request = waitingLink, linkResolutions == 0, linkClock() > request.deadline { waitingLink = nil }
        return waitingLink
    }

    /// The library area starts to resolve the waiting link; nil when none waits or it expired. The link stays until a
    /// resolution finishes it, so an area whose task SwiftUI starts again, for example when its window shows, takes
    /// the same link again.
    public func takeLink() -> LinkRequest? {
        guard let request = pendingLink() else { return nil }
        linkResolutions += 1
        return request
    }

    /// Ends a resolution of `request` that ran to its end, with or without a photo: true once, while no newer link and
    /// no close replaced it. The link is done then.
    public func finishLink(_ request: LinkRequest) -> Bool {
        guard waitingLink == request else { return false }
        waitingLink = nil
        linkResolutions = 0
        return true
    }

    /// Ends a resolution of `request` that was cancelled: the link waits again for the rest of its lifetime.
    public func releaseLink(_ request: LinkRequest) {
        guard waitingLink == request, linkResolutions > 0 else { return }
        linkResolutions -= 1
    }

    /// Ends the notice that `notice` started. A later notice keeps showing.
    public func hideTargetUnavailable(notice: Int) {
        guard notice == targetUnavailableNotice else { return }
        showsTargetUnavailable = false
    }

    /// Opens the shown card and continues through every stack in its displayed order. Inline playback stops first.
    public func viewerRequest(for uid: PhotoUID, in stackID: String) -> OnThisDayViewerRequest? {
        guard let stack = stack(stackID), let item = stack.items.first(where: { $0.uid == uid }) else { return nil }
        stopPlayback()
        return OnThisDayViewerRequest(item: item, items: content.stacks.flatMap(\.items))
    }

    /// The pages a running viewer may still show after another window changes the hidden set.
    public func visibleViewerItems(in items: [PhotoItem]) -> [PhotoItem] {
        guard !hiddenMemories.isUnknown else { return [] }
        let hidden = hiddenMemories.hiddenUIDs
        return hidden.isEmpty ? items : items.filter { !hidden.contains($0.uid) }
    }

    public enum ViewerPageChange {
        case unchanged
        case close
        case replace(TimelineSnapshot, current: Int)
    }

    /// Keep the current memory if it is still visible. Otherwise use the page that takes its place, or close.
    public func viewerPageChange(in items: [PhotoItem], current: Int) -> ViewerPageChange {
        let visible = visibleViewerItems(in: items)
        guard visible.count < items.count else { return .unchanged }
        guard !visible.isEmpty else { return .close }
        let pages = TimelineSnapshot(trustingOrderOf: visible)
        let currentUID = items.indices.contains(current) ? items[current].uid : nil
        let selected = currentUID.flatMap { pages.index(of: $0) } ?? min(max(0, current), visible.count - 1)
        return .replace(pages, current: selected)
    }

    // MARK: Hiding

    /// Hides the photo `uid` of the stack `stackID` from On This Day. The photo leaves its stack at once and the shown
    /// card hands over to its neighbour; a stack without photos leaves the area. The photo stays in the library and its
    /// seen state stays. Returns what `undoHide` needs.
    @discardableResult
    public func hide(_ uid: PhotoUID, in stackID: String) -> OnThisDayHiddenMemory? {
        guard let stack = stack(stackID), let index = stack.items.firstIndex(where: { $0.uid == uid }) else {
            return nil
        }
        // The card keeps a photo of its own: the photo that it shows, or the next one when it shows the hidden photo.
        // A photo shown again from Settings then returns to its place without moving the card; only Undo moves it.
        let shown = shownUID(in: stack)
        if shown != uid {
            shownUIDs[stackID] = shown
        } else if stack.items.count > 1 {
            shownUIDs[stackID] = stack.items[index + 1 < stack.items.count ? index + 1 : index - 1].uid
        }
        if cardShares[stackID]?.uid == uid { cardShares.removeValue(forKey: stackID)?.isValid = false }
        hiddenMemories.hide(stack.items[index])
        return OnThisDayHiddenMemory(uid: uid, stackID: stackID)
    }

    /// Shows a memory that `hide` just hid again, on the card that showed it.
    public func undoHide(_ memory: OnThisDayHiddenMemory) {
        hiddenMemories.showAgain(memory.uid)
        guard let stack = stack(memory.stackID), stack.items.contains(where: { $0.uid == memory.uid }) else { return }
        shownUIDs[memory.stackID] = memory.uid
        revalidateCardShares()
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

    /// A menu may outlive its card. Never replace the captured photo with whichever one is now showing.
    public func canShareShownItem(_ uid: PhotoUID, in stackID: String) -> Bool {
        guard isExpanded, !hiddenMemories.isUnknown, !hiddenMemories.hiddenUIDs.contains(uid),
            currentItem(in: stackID)?.uid == uid
        else { return false }
        // The followed library can change before its scheduled card refresh runs.
        return (followedTimeline?.wholeLibraryTimeline ?? library?.snapshot)?.item(for: uid) != nil
    }

    @MainActor
    @Observable
    public final class CardShareAdmission {
        fileprivate let uid: PhotoUID
        public fileprivate(set) var isValid = true

        fileprivate init(uid: PhotoUID) { self.uid = uid }
    }

    /// The card's admission is issued when the menu opens. A card returning later needs a fresh menu action.
    public func beginCardShare(_ uid: PhotoUID, in stackID: String) -> CardShareAdmission? {
        guard canShareShownItem(uid, in: stackID) else { return nil }
        if let prior = cardShares[stackID], prior.uid == uid { return prior }
        cardShares.removeValue(forKey: stackID)?.isValid = false
        let admission = CardShareAdmission(uid: uid)
        cardShares[stackID] = admission
        return admission
    }

    private func revalidateCardShares() {
        for (stackID, admission) in cardShares where !canShareShownItem(admission.uid, in: stackID) {
            admission.isValid = false
            cardShares.removeValue(forKey: stackID)
        }
    }

    private func revokeCardShares() {
        for admission in cardShares.values { admission.isValid = false }
        cardShares.removeAll()
    }

    public func select(index: Int, in stackID: String) {
        guard let stack = stack(stackID), stack.items.indices.contains(index) else { return }
        let uid = stack.items[index].uid
        guard shownUIDs[stackID] != uid else { return }
        let previouslyShown = shownUID(in: stack)
        if playingUID == previouslyShown { playingUID = nil }
        if previouslyShown != uid { cardShares.removeValue(forKey: stackID)?.isValid = false }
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

    /// Plays a video inside its card. Only the shown card of an open area can play, and only one video in the whole
    /// app at a time: a card video that starts in one window stops the card video of every other window.
    @discardableResult
    public func play(_ uid: PhotoUID) -> Bool {
        guard isExpanded, !isLibraryCovered,
            let stack = content.stacks.first(where: { shownUID(in: $0) == uid }),
            stack.items[shownIndex(in: stack)].isVideo, canPlay(in: stack.id)
        else { return false }
        playingUID = uid
        NotificationCenter.default.post(name: Self.inlinePlaybackStarted, object: self)
        return true
    }

    public func stopPlayback() {
        playingUID = nil
    }

    /// The video of a card played to its end or gave up: its card shows the photo and Play again. A late report for a
    /// video that no longer plays changes nothing.
    public func playbackFinished(_ uid: PhotoUID) {
        if playingUID == uid { playingUID = nil }
    }

    /// True once per day while unseen matches exist. The host animates the calendar control when it returns true.
    public func consumeAttentionBounce() -> Bool {
        guard hasUnseenMemories, let dayID = dayID else { return false }
        var record = seen.record(dayID: dayID)
        guard record.attentionDayID != dayID else { return false }
        record.attentionDayID = dayID
        keep(record)
        return true
    }

    // MARK: Computation

    private func recompute() {
        guard let library, library.isAvailable else {
            revokeCardShares()
            endNextMemorySearch()
            nextMemory = nil
            nextMemoryDayID = nil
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
        // Hidden memories that could not be read are never taken for none: nothing shows until they read.
        hiddenMemories.retryIfUnknown()
        let hidden = hiddenMemories.hiddenUIDs
        let stacks =
            hiddenMemories.isUnknown
            ? []
            : OnThisDayQuery.stacks(
                in: library.snapshot, referenceDate: reference, calendar: calendar, excluding: hidden)
        // Each sync step of the library recomputes. An equal value notifies no observer (the Observable macro compares
        // Equatable values), so an unchanged result leaves the control and the area alone.
        content = library.isComplete && !hiddenMemories.isUnknown ? .ready(stacks) : .loading(stacks)
        if case .ready = content {
            for waiter in linkWaiters.values { waiter.yield() }
        }
        searchNextMemory(in: library.snapshot, after: reference, calendar: calendar, excluding: hidden)
        keepShownCards(in: stacks)
        revalidateCardShares()
        if let playingUID, !stacks.contains(where: { shownUID(in: $0) == playingUID }) {
            self.playingUID = nil
        }
        if isExpanded, isPresented { markShownAsSeen() }
        refreshUnseenMarker()
    }

    /// Decides the next memories when the complete library has none on the shown day; any other state ends the search.
    /// Without a photo from an earlier year than the shown day's the answer comes at once with the empty day.
    /// Otherwise the search runs off the main actor, and an answer that a newer library or day replaced never shows.
    private func searchNextMemory(
        in snapshot: TimelineSnapshot, after reference: Date, calendar: Calendar, excluding hidden: Set<PhotoUID>
    ) {
        endNextMemorySearch()
        guard content.isConfirmedEmpty else {
            if nextMemory != nil { nextMemory = nil }
            nextMemoryDayID = nil
            return
        }
        let sameDay = nextMemoryDayID == dayID
        nextMemoryDayID = dayID
        guard OnThisDayQuery.hasPhotoBeforeYear(of: reference, in: snapshot, calendar: calendar, excluding: hidden)
        else {
            if nextMemory != .noEarlierPhotos { nextMemory = .noEarlierPhotos }
            return
        }
        // A newer library of the same day keeps the current answer until its own search answers, so the text does not
        // flicker; another day, or a library that had no earlier photo, starts over.
        if !sameDay || nextMemory == nil || nextMemory == .noEarlierPhotos { nextMemory = .searching }
        let generation = nextMemoryGeneration
        let find = findNextMemoryDay
        nextMemorySearch = Task.detached(priority: .utility) { [weak self] in
            let day = find(snapshot, reference, calendar, hidden)
            // The generation decides: a replaced or cancelled search never answers.
            await self?.showNextMemory(day.map(OnThisDayNextMemory.day) ?? .beyondSearch, generation: generation)
        }
    }

    private func showNextMemory(_ next: OnThisDayNextMemory, generation: Int) {
        guard generation == nextMemoryGeneration, nextMemory != next else { return }
        nextMemory = next
    }

    private func endNextMemorySearch() {
        nextMemorySearch?.cancel()
        nextMemorySearch = nil
        nextMemoryGeneration &+= 1
    }

    /// Keeps each stack's shown photo. A deleted photo hands over to the photo that now sits at its old position.
    private func keepShownCards(in stacks: [OnThisDayStack]) {
        let previous = shownUIDs
        let oldStacks = Dictionary(uniqueKeysWithValues: lastStacks.lazy.map { ($0.id, $0) })
        var next: [String: PhotoUID] = [:]
        for stack in stacks {
            guard let uid = previous[stack.id] else { continue }
            if stack.items.contains(where: { $0.uid == uid }) {
                next[stack.id] = uid
            } else if let oldStack = oldStacks[stack.id],
                let oldIndex = oldStack.items.firstIndex(where: { $0.uid == uid })
            {
                let remaining = Set(stack.items.lazy.map(\.uid))
                let survivors = oldStack.items[..<oldIndex].lazy.filter { remaining.contains($0.uid) }.count
                next[stack.id] = stack.items[min(survivors, stack.items.count - 1)].uid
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
        // What this window kept while a read or a save failed reaches the store as soon as it can.
        seen.saveKept(dayID: dayID, saves: !dayHasChanged)
        let seenUIDs = seen.record(dayID: dayID).seenUIDs
        hasUnseenMemories = stacks.contains { stack in stack.items.contains { !seenUIDs.contains($0.uid) } }
    }

    private func markShownAsSeen() {
        guard let dayID = dayID else { return }
        var record = seen.record(dayID: dayID)
        record.seenUIDs.formUnion(content.stacks.flatMap { $0.items.map(\.uid) })
        // The keeper saves only what the store does not hold yet.
        keep(record)
        hasUnseenMemories = false
    }

    /// Keeps `record` for this window and saves it for the account. A failed save keeps it in memory, so the marker
    /// and the once-per-day bounce stay settled. A window that still shows a day that has ended never saves: it would
    /// replace the record that another window keeps for today.
    private func keep(_ record: OnThisDaySeenRecord) {
        seen.keep(record, saves: !dayHasChanged)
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
                self.seen.readAgain()
                self.refreshUnseenMarker()
            }
        }
        observers.append(token)
    }

    /// A card video started in another window.
    private static let inlinePlaybackStarted = Notification.Name("OnThisDayInlinePlaybackStarted")

    /// Every model posts and observes on the main actor, so the other window's video stops before `play` returns.
    private func observeInlinePlayback() {
        let token = NotificationCenter.default.addObserver(
            forName: Self.inlinePlaybackStarted, object: nil, queue: nil
        ) { [weak self] note in
            let starter = (note.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, starter != ObjectIdentifier(self) else { return }
                self.playingUID = nil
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
            OnThisDayModel(accountID: $0.id, seenStore: $0.makeSeenStore(), hiddenStore: $0.makeHiddenStore())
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
            // The account stays: its hidden memories stay, too (a Drive scope recovery keeps their record).
            model?.reset(keepingHiddenMemories: true)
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

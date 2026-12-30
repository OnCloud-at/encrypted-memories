import CryptoKit
import Foundation
import Observation
import OnThisDayWidgetCore
import OnThisDayWidgetWriter
import PhotosCore
import TimelineCore
import WidgetKit

/// Keeps the On This Day widget folder in step with the signed-in account's On This Day memories on this device.
///
/// While the switch in the privacy settings is on, an own `OnThisDayModel` follows the account's library model through
/// `OnThisDayAccountBinding`, with the same selection as the On This Day area. It recomputes the stacks at each library
/// step, as the area does. The widget gets the first card of each of the newest year stacks (at most
/// `OnThisDayWidgetLimits.maxPhotos`), from the thumbnail cache only; nothing is downloaded for the widget. An export
/// starts only when its request changes: the account, the day, the time zone or the cards. A card whose thumbnail is not
/// cached yet is tried again a few times, then at the next change or return to the foreground. The widget timelines
/// reload only when the folder changed.
///
/// Every Keychain and file operation runs on one serial queue away from the main actor, in the order the app asked for
/// it: a delete never overtakes a write, and an export that a newer one replaced writes nothing.
///
/// The key and the folder are deleted when the switch is off (also at a start after it was turned off while the app
/// could not follow), when nobody is signed in, and before another account writes. A delete that fails is tried again at
/// the next update.
///
/// The owner marker (a hash of the account in the app's preferences) is set before the first file and removed only
/// after a successful delete. The explicit sign-out keeps it through the wipe of the preferences domain, so its purge
/// finds and deletes the folder, also after a crash, and the delete at the next update removes it. Without the marker
/// the app wrote no folder, so a delete and the purge never open the group container; the first write after the switch
/// went on looks the folder up before it sets the marker.
@MainActor
public final class OnThisDayWidgetExporter {
    /// The bytes of the thumbnail that the app already shows, from the encrypted thumbnail cache only; nil when it is
    /// not cached. It never starts a download.
    public typealias CachedThumbnail = @Sendable (PhotoUID) async -> Data?

    /// The account state that the widget folder follows.
    public enum Account: Equatable, Sendable {
        /// The app cannot tell yet, for example while it checks the saved session before the first unlock after a
        /// restart, or while a sign-in runs: nothing is written and nothing is deleted, whatever the switch reads.
        case unknown
        /// Nobody is signed in, also at a start after a session ended while the app was closed: the key and the
        /// folder are deleted.
        case signedOut
        /// The saved session could not be read at the start and stays where it is: the key and the folder are deleted,
        /// but the switch stays on for the next start that reads the session.
        case sessionUnreadable
        /// The signed-in account. A folder written for another account is deleted before anything else happens.
        case signedIn(id: String)
    }

    /// Reloads the timelines of every On This Day widget of this app.
    public nonisolated static func reloadWidgetTimelines() {
        for kind in OnThisDayWidgetLocation.widgetKinds { WidgetCenter.shared.reloadTimelines(ofKind: kind) }
    }

    /// The account state of one settled session state, which both apps publish: a session is signed in; a session
    /// check or a sign-in in progress is unknown; a saved session that stays but could not be read at a start keeps the
    /// switch; otherwise, also after a failed sign-in or sign-out, nobody is signed in.
    public static func account(of session: some SessionStateFacts) -> Account {
        if let signedInID = session.signedInID { return .signedIn(id: signedInID) }
        if session.isCheckingSession || session.isSigningIn { return .unknown }
        return session.savedSessionUnreadable ? .sessionUnreadable : .signedOut
    }

    /// How often a card whose thumbnail is not cached is tried again, and how long the exporter waits before each try.
    public static let retryLimit = 3
    public static let retryDelay: Duration = .seconds(40)

    /// How long a background window waits for the photos of a new day. They come from the loaded library.
    public static let windowExportLimit: Duration = .seconds(10)

    private let worker: Worker
    private let now: () -> Date
    private let calendar: () -> Calendar
    private let windowDeadline: @Sendable () async -> Void
    /// Runs after each export while a background window waits for one.
    private var windowExportCompletion: WorkCompletion?
    private let defaults: UserDefaults
    private let thumbnail: CachedThumbnail
    private let reloadTimelines: () -> Void
    private let retryDelay: Duration
    private let binding: OnThisDayAccountBinding
    private weak var timeline: TimelineViewModel?
    private var account: Account = .unknown
    private var followedAccountID: String?
    private weak var followedTimeline: TimelineViewModel?
    private var isEnabled: Bool
    private var isObservingContent = false
    private var observers: [NSObjectProtocol] = []
    /// The last export that was asked for; the same request again starts nothing.
    private var lastRequest: ExportRequest?
    /// The last export left a card out or could not write; the next return to the foreground tries again.
    private var lastExportIncomplete = false
    /// The folder was deleted in the current state (switch off or signed out); a failed delete leaves it false.
    private var isErased = false
    /// A delete failed and the widget was reloaded for it; later failures of the same delete reload nothing.
    private var reloadedForFailedErase = false
    /// The person turned the switch off in this process; the next delete refreshes the widget.
    private var switchTurnedOff = false
    /// A delete that found nothing refreshed the widget, for a sign-out or a switch turned off, since the last write of
    /// this process.
    private var refreshedAfterEmptyErase = false
    /// The account for which the "preparing" state was checked since the switch went on or the account changed.
    private var preparedAccountID: String?
    /// The signed-in account whose sealed hidden memories the widget leaves out, as the app's windows read them.
    private var hiddenMemoriesAccount: OnThisDayAccount?
    /// The hidden memories of the folder's photos: at the last export, or when the model started to follow.
    private var exportedHiddenUIDs: Set<PhotoUID>?
    /// The folder holds, or is getting, the placeholder because its photos may include a hidden one.
    private var placeholderForHiddenMemories = false
    /// The last operation of the serial queue; the next one waits for it.
    private var tail: Task<Void, Never>?
    /// The running export and its pending retry; a newer request cancels both. `exportRun` names the running export,
    /// so the completion of a replaced export with the same request changes nothing.
    private var exportTask: Task<Void, Never>?
    private var exportRun = 0
    private var retryTask: Task<Void, Never>?

    public init(
        store: OnThisDayWidgetStore,
        defaults: UserDefaults = .standard,
        thumbnail: @escaping CachedThumbnail,
        reloadTimelines: @escaping () -> Void = OnThisDayWidgetExporter.reloadWidgetTimelines,
        now: @escaping () -> Date = Date.init,
        calendar: @escaping () -> Calendar = { Calendar.current },
        observesSystemChanges: Bool = true,
        retryDelay: Duration = OnThisDayWidgetExporter.retryDelay,
        windowDeadline: @escaping @Sendable () async -> Void = {
            try? await Task.sleep(for: OnThisDayWidgetExporter.windowExportLimit)
        }
    ) {
        worker = Worker(store: store, defaults: defaults)
        self.now = now
        self.calendar = calendar
        self.windowDeadline = windowDeadline
        self.defaults = defaults
        self.thumbnail = thumbnail
        self.reloadTimelines = reloadTimelines
        self.retryDelay = retryDelay
        isEnabled = WidgetConsentPolicy.isEnabled(defaults: defaults)
        binding = OnThisDayAccountBinding { account in
            OnThisDayModel(
                accountID: account.id, seenStore: account.makeSeenStore(), hiddenStore: account.makeHiddenStore(),
                now: now, calendar: calendar, observesSystemChanges: observesSystemChanges)
        }
        // The switch in the privacy settings writes the preference; the exporter follows it from any scene. The
        // notification can come from another defaults object of the same domain, so it reads its own again. It is
        // delivered on the posting thread and only then hops to the main actor: a delivery on the main queue would make
        // a background writer of the preferences wait for the main thread, which can itself wait for that writer.
        observers.append(
            NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification, object: nil, queue: nil
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.enabledMayHaveChanged() }
            })
        // Another time zone can change the day without changing the stacks.
        observers.append(
            NotificationCenter.default.addObserver(
                forName: .NSSystemTimeZoneDidChange, object: nil, queue: nil
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.scheduleExport() }
            })
    }

    isolated deinit {
        exportTask?.cancel()
        retryTask?.cancel()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    /// Follows `account`, the library model that the app shows for `libraryAccountID` and the hidden memories of
    /// `onThisDay`, the signed-in account of the app's windows; `followed` keeps only what belongs to the signed-in
    /// account.
    public func follow(
        account: Account, library timeline: TimelineViewModel?, ofAccount libraryAccountID: String?,
        hiddenMemoriesOf onThisDay: OnThisDayAccount?
    ) {
        let followed = Self.followed(timeline, ofAccount: libraryAccountID, hiddenMemoriesOf: onThisDay, for: account)
        followHiddenMemories(of: followed.hiddenMemories)
        follow(timeline: followed.library, account: account)
    }

    /// The account whose sealed hidden memories the widget leaves out. Without the signed-in account's hidden memories
    /// nothing is exported, so a hidden photo never reaches the widget.
    func followHiddenMemories(of onThisDay: OnThisDayAccount?) {
        hiddenMemoriesAccount = onThisDay
    }

    /// What the widget follows for `account`: the library model that the app shows for `libraryAccountID` and the
    /// hidden memories of `onThisDay`, each only while it belongs to the signed-in account. Another account's library,
    /// a library while nobody is signed in and, after a sign-out, the earlier account's hidden memories are never
    /// followed.
    nonisolated static func followed<Library>(
        _ library: Library?, ofAccount libraryAccountID: String?, hiddenMemoriesOf onThisDay: OnThisDayAccount?,
        for account: Account
    ) -> (library: Library?, hiddenMemories: OnThisDayAccount?) {
        guard case .signedIn(let id) = account else { return (nil, nil) }
        return (libraryAccountID == id ? library : nil, onThisDay?.id == id ? onThisDay : nil)
    }

    /// Follows the account and the library model it shows.
    public func follow(timeline: TimelineViewModel?, account: Account) {
        let changedAccount = account != self.account
        if changedAccount {
            isErased = false
            // Every sign-out turns the switch off, also one that the app did not start, so the next account decides
            // itself. A start that could not read the saved session is no sign-out and keeps the switch, but only for
            // the account that turned it on (`consentOwnerKey`).
            if account == .signedOut { resetSwitch() }
        }
        self.timeline = timeline
        self.account = account
        update()
        if changedAccount, case .signedIn = account { BackgroundWorkScheduler.shared.requestWindows() }
    }

    /// The scene became active: a day that ended in the background is replaced, and an incomplete export or a failed
    /// delete is tried again.
    public func sceneDidBecomeActive() {
        binding.model?.sceneDidBecomeActive()
        if lastExportIncomplete { lastRequest = nil }
        update()
    }

    #if DEBUG
        /// Gives the model one library instead of a library model, after `follow(timeline: nil, account:)`. The export
        /// follows from the observed content, as it does for a library model. Tests only.
        func update(library: OnThisDayLibrary) {
            binding.model?.update(library: library)
        }

        /// Hands the completion of an export to the exporter as if it came from `run`. Tests only.
        func finishExportForTesting(run: Int) {
            guard let request = lastRequest else { return }
            finish(ExportResult(changed: false, missing: false, failed: false), of: request, run: run, tries: 0)
        }

        var exportRunForTesting: Int { exportRun }
        var hasExportTaskForTesting: Bool { exportTask != nil }

        /// The day or the time zone changed. Tests only.
        func referenceContextChanged() {
            binding.model?.referenceContextChanged()
        }

        /// Waits until the queue, the export and its retries are done. Tests only.
        func settle() async {
            for _ in 0..<200 {
                await Task.yield()
                let pending = [tail, exportTask, retryTask].compactMap { $0 }
                if pending.isEmpty { return }
                for task in pending { await task.value }
                if exportTask == nil, retryTask == nil, tail.map({ pending.contains($0) }) ?? true { return }
            }
        }
    #endif

    // MARK: State

    private func update() {
        // Before the first unlock after a restart the preferences cannot be read and the switch reads as off, so an
        // unknown account deletes nothing. A known account reads the switch again: no change notice comes when the
        // preferences become readable, and a switch turned off while the app could not follow still deletes.
        guard account != .unknown else {
            stopFollowing()
            return
        }
        let enabled = WidgetConsentPolicy.isEnabled(defaults: defaults)
        if enabled != isEnabled { adoptSwitch(enabled) }
        // A switch that the signed-in account did not turn on counts as off, also when the preference cannot be
        // removed, for example while a launch argument sets it.
        var consented = isEnabled
        if consented, case .signedIn(let id) = account,
            defaults.string(forKey: Self.consentOwnerKey) != Self.ownerID(id)
        {
            resetSwitch()
            consented = false
        }
        if !consented || account == .signedOut || account == .sessionUnreadable {
            stopFollowing()
            if !isErased { erase(forOwnerChange: false, refreshesWidget: account == .signedOut || switchTurnedOff) }
            switchTurnedOff = false
            return
        }
        guard case .signedIn(let id) = account else {
            stopFollowing()
            return
        }
        if let owner = defaults.string(forKey: Self.ownerKey), owner != Self.ownerID(id) {
            erase(forOwnerChange: true, refreshesWidget: false)
        }
        guard let hiddenMemories = hiddenMemoriesAccount, hiddenMemories.id == id else {
            stopFollowing()
            return
        }
        // Each library signal of the app follows again; only another account or library model changes the binding.
        if id != followedAccountID || timeline !== followedTimeline || binding.model == nil {
            if id != followedAccountID { cancelExport() }
            followedAccountID = id
            followedTimeline = timeline
            binding.follow(
                timeline: timeline,
                account: OnThisDayAccount(
                    id: id, makeSeenStore: { UnseenRecordStore() },
                    makeHiddenStore: hiddenMemories.makeHiddenStore))
            exportedHiddenUIDs = binding.model?.hiddenMemories.hiddenUIDs
        }
        if preparedAccountID != id {
            preparedAccountID = id
            prepare(ownerID: Self.ownerID(id))
        }
        observeContent()
        scheduleExport()
    }

    /// Without consent or an account, no model follows the library.
    private func stopFollowing() {
        cancelExport()
        followedAccountID = nil
        followedTimeline = nil
        preparedAccountID = nil
        exportedHiddenUIDs = nil
        placeholderForHiddenMemories = false
        binding.follow(timeline: nil, account: nil)
    }

    /// Turns the switch off and forgets whose consent it was.
    private func resetSwitch() {
        defaults.removeObject(forKey: AppSettingsKey.widgetsEnabled)
        defaults.removeObject(forKey: Self.consentOwnerKey)
        isEnabled = WidgetConsentPolicy.isEnabled(defaults: defaults)
    }

    private func cancelExport() {
        exportTask?.cancel()
        retryTask?.cancel()
        exportTask = nil
        retryTask = nil
        lastRequest = nil
    }

    /// On: the widget shows its placeholder until the first export, and the consent belongs to the signed-in account.
    /// Off: the key and the folder are deleted.
    /// While the account is unknown the change waits: the preferences may have just become readable, and the update
    /// at the first known account adopts the switch.
    private func enabledMayHaveChanged() {
        let enabled = WidgetConsentPolicy.isEnabled(defaults: defaults)
        guard enabled != isEnabled, account != .unknown else { return }
        adoptSwitch(enabled)
        update()
    }

    /// Takes a changed switch, from its change notice or from the update that reads it first.
    private func adoptSwitch(_ enabled: Bool) {
        if enabled, case .signedIn(let id) = account {
            defaults.set(Self.ownerID(id), forKey: Self.consentOwnerKey)
        } else {
            defaults.removeObject(forKey: Self.consentOwnerKey)
        }
        switchTurnedOff = !enabled
        isEnabled = enabled
        isErased = false
        preparedAccountID = nil
        BackgroundWorkScheduler.shared.requestWindows()
    }

    // MARK: Queue

    /// Runs `operation` on the worker after every operation asked for before it, away from the main actor, then hands
    /// its result to `completion` on the main actor.
    @discardableResult
    private func enqueue<Result: Sendable>(
        _ operation: @escaping @Sendable (Worker) async -> Result,
        completion: @escaping @MainActor (OnThisDayWidgetExporter, Result) -> Void
    ) -> Task<Void, Never> {
        let previous = tail
        let worker = worker
        let task = Task { [weak self] in
            await previous?.value
            let result = await Self.run(operation, on: worker)
            guard let self else { return }
            completion(self, result)
        }
        tail = task
        return task
    }

    private nonisolated static func run<Result: Sendable>(
        _ operation: @Sendable (Worker) async -> Result, on worker: Worker
    ) async -> Result {
        await operation(worker)
    }

    /// Deletes the key, the folder and, after a successful delete, the owner. A failed delete is tried again at the next
    /// update; for another account it also stops every write. `refreshesWidget`: a sign-out or a switch turned off
    /// asked for the delete.
    private func erase(forOwnerChange: Bool, refreshesWidget: Bool) {
        cancelExport()
        isErased = true
        enqueue(
            { worker in worker.erase(forOwnerChange: forOwnerChange) },
            completion: { exporter, result in exporter.finishErase(result, refreshesWidget: refreshesWidget) })
    }

    /// Reloads the widget when the delete removed something. A delete that found nothing reloads only for a sign-out or
    /// a switch turned off, once per process and again after each write: the local-data purge or the sign-out teardown
    /// can remove the folder first while the widget still shows its last photos. A delete that keeps failing reloads
    /// once.
    private func finishErase(_ result: EraseResult, refreshesWidget: Bool) {
        guard result.erased else {
            isErased = false
            lastExportIncomplete = true
            guard !reloadedForFailedErase else { return }
            reloadedForFailedErase = true
            reloadTimelines()
            return
        }
        lastExportIncomplete = false
        reloadedForFailedErase = false
        if result.removedContent {
            reloadTimelines()
        } else if refreshesWidget, !refreshedAfterEmptyErase {
            refreshedAfterEmptyErase = true
            reloadTimelines()
        }
    }

    /// With nothing stored, the folder says "preparing", so the widget shows its placeholder instead of the hint to turn
    /// it on, until the first export.
    private func prepare(ownerID: String) {
        enqueue(
            { worker in worker.prepare(ownerID: ownerID) },
            completion: { exporter, wrote in if wrote { exporter.folderChanged() } })
    }

    /// A write changed the folder: the widget reloads, and the next delete that finds nothing reloads it again, because
    /// the purge can remove what this write left before that delete runs.
    private func folderChanged() {
        refreshedAfterEmptyErase = false
        reloadTimelines()
    }

    // MARK: Export

    private func observeContent() {
        guard !isObservingContent else { return }
        isObservingContent = true
        trackContent()
    }

    private func trackContent() {
        withObservationTracking {
            _ = binding.model?.content
            _ = binding.model?.dayID
            _ = binding.model?.hiddenMemories.isUnknown
            _ = binding.model?.hiddenMemories.hiddenUIDs
            _ = binding.model?.nextMemory
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.trackContent()
                self?.scheduleExport()
            }
        }
    }

    private func scheduleExport() {
        guard isEnabled, case .signedIn(let id) = account, let model = binding.model else { return }
        let hidden = model.hiddenMemories
        let isReady = if case .ready = model.content { true } else { false }
        // The stored photos may include a photo that is hidden now: while the hidden memories cannot be read, and when
        // they changed while the library is still loading, which exports nothing until it is ready.
        if hidden.isUnknown || (!isReady && hidden.hiddenUIDs != exportedHiddenUIDs) {
            showPlaceholderForHiddenMemories(ownerID: Self.ownerID(id))
            return
        }
        placeholderForHiddenMemories = false
        guard case .ready(let stacks) = model.content, let day = model.shownDayInterval else { return }
        let request = ExportRequest(
            ownerID: Self.ownerID(id), day: day, timeZone: model.displayCalendar.timeZone,
            hasMemories: !stacks.isEmpty,
            // The same answer as the On This Day area: a library without a photo from an earlier year.
            hasEarlierPhotos: model.nextMemory != .noEarlierPhotos,
            cards: Self.cards(of: stacks))
        guard request != lastRequest else { return }
        lastRequest = request
        exportedHiddenUIDs = hidden.hiddenUIDs
        exportTask?.cancel()
        retryTask?.cancel()
        startExport(request, tries: 0)
    }

    /// The widget shows its placeholder and no photo until the next export, because a stored photo may be one that is
    /// hidden now. A write that fails is tried again at the next change or return to the foreground.
    private func showPlaceholderForHiddenMemories(ownerID: String) {
        guard !placeholderForHiddenMemories else { return }
        placeholderForHiddenMemories = true
        cancelExport()
        enqueue(
            { worker in worker.prepare(ownerID: ownerID, replacingContent: true) },
            completion: { exporter, wrote in
                if wrote {
                    exporter.folderChanged()
                } else {
                    exporter.placeholderForHiddenMemories = false
                }
            })
    }

    private func startExport(_ request: ExportRequest, tries: Int) {
        let thumbnail = thumbnail
        exportRun &+= 1
        let run = exportRun
        exportTask = enqueue(
            { worker in await worker.export(request, thumbnail: thumbnail) },
            completion: { exporter, result in exporter.finish(result, of: request, run: run, tries: tries) })
    }

    private func finish(_ result: ExportResult, of request: ExportRequest, run: Int, tries: Int) {
        if result.changed { folderChanged() }
        // A replaced export ends here, also one with the same request; only what it wrote counts, and the reload above
        // told the widget.
        guard run == exportRun, request == lastRequest else { return }
        exportTask = nil
        lastExportIncomplete = result.missing || result.failed
        windowExportCompletion?.finish()
        guard result.missing, !result.failed, tries < Self.retryLimit else { return }
        let retryDelay = retryDelay
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: retryDelay)
            guard !Task.isCancelled, let self, request == self.lastRequest else { return }
            self.retryTask = nil
            self.startExport(request, tries: tries + 1)
        }
    }

    // MARK: Background window

    /// The widget's short background visit checks whether the day changed or an export needs another try.
    public var backgroundWorkUnit: BackgroundWorkUnit {
        BackgroundWorkUnit(
            .widget,
            requests: { [weak self] in
                guard let self else { return [:] }
                if account == .unknown || account == .sessionUnreadable { return [.libraryRefresh: nil] }
                return isEnabled ? [.libraryRefresh: .distantPast] : [:]
            },
            state: { [weak self] _ in
                guard let self else { return .blocked }
                guard isEnabled else { return account == .unknown ? .blocked : .idle }
                guard case .signedIn = account else { return .blocked }
                guard windowExportCompletion != nil || exportTask != nil || needsNewDayExport else { return .idle }
                return .ready
            },
            run: { [weak self] _ in await self?.exportNewDay() ?? .notNeeded })
    }

    private var needsNewDayExport: Bool {
        guard let lastRequest else { return true }
        return lastExportIncomplete || lastRequest.timeZone != calendar().timeZone || !lastRequest.day.contains(now())
    }

    private func exportNewDay() async -> BackgroundWorkUnit.End {
        if let completion = windowExportCompletion {
            await completion.wait()
        } else {
            let completion = WorkCompletion()
            windowExportCompletion = completion
            let deadline = Task { [windowDeadline] in
                await windowDeadline()
                completion.finish()
            }
            defer {
                deadline.cancel()
                windowExportCompletion = nil
            }
            if exportTask == nil { sceneDidBecomeActive() }
            await completion.wait()
        }
        return Task.isCancelled ? .interrupted : .ran
    }

    // MARK: Selection

    /// The first card of each year, in the model's newest-first order, at most `OnThisDayWidgetLimits.maxPhotos`.
    /// The export and the widget link use this one selection.
    nonisolated static func cards(of stacks: [OnThisDayStack]) -> [WidgetStackCard] {
        stacks.prefix(OnThisDayWidgetLimits.maxPhotos).compactMap { stack in
            stack.items.first.map {
                WidgetStackCard(yearsAgo: stack.yearsAgo, uid: $0.uid, photoCount: stack.items.count)
            }
        }
    }

    // MARK: Owner

    /// The account that the folder was written for, as a hash: the app's preferences never hold the identifier.
    nonisolated static let ownerKey = OnThisDayWidgetLocation.ownerDefaultsKey
    /// The account that turned the switch on, as a hash. A delete of the folder keeps it; another account, or a switch
    /// that no signed-in account turned on, finds the switch off and decides itself.
    nonisolated static let consentOwnerKey = "EncryptedMemories.widgetsConsentOwner"

    nonisolated static func ownerID(_ accountID: String) -> String {
        SHA256.hash(data: Data(accountID.utf8)).lowercaseHexString
    }
}

/// The store side of the exporter. Its operations run one after another on the exporter's serial queue, never at the
/// same time, so its state needs no lock of its own.
private final class Worker: @unchecked Sendable {
    let store: OnThisDayWidgetStore
    let defaults: UserDefaults
    /// What the folder holds since the last write of this process; the same content is never written twice.
    private var storedContent: StoredContent?
    /// A delete of another account's folder failed: nothing is written until a delete succeeds.
    private var blockedByOtherOwner = false

    init(store: OnThisDayWidgetStore, defaults: UserDefaults) {
        self.store = store
        self.defaults = defaults
    }

    func erase(forOwnerChange: Bool) -> EraseResult {
        // Without an owner mark the app wrote no folder, so the delete leaves the group container alone.
        let folderMayExist = defaults.string(forKey: OnThisDayWidgetExporter.ownerKey) != nil
        let hadContent = store.hasContent(includingFolder: folderMayExist)
        let erased = store.erase(includingFolder: folderMayExist)
        if erased {
            defaults.removeObject(forKey: OnThisDayWidgetExporter.ownerKey)
            storedContent = nil
            blockedByOtherOwner = false
        } else if forOwnerChange {
            blockedByOtherOwner = true
        }
        return EraseResult(erased: erased, removedContent: erased && hadContent)
    }

    /// The owner comes before any file: after a crash during a write, another account still deletes the folder.
    private func markOwner(_ ownerID: String) {
        OnThisDayWidgetLocation.setOwnerMark(ownerID, defaults: defaults)
    }

    /// The first write after the switch went on: it looks the folder up before it sets the owner mark, because the
    /// person turned the switch on; a delete and the purge never look it up without the mark. `replacingContent` also
    /// replaces stored photos with the placeholder.
    func prepare(ownerID: String, replacingContent: Bool = false) -> Bool {
        guard !blockedByOtherOwner, replacingContent || !store.hasContent() else { return false }
        markOwner(ownerID)
        storedContent = nil
        return store.writePreparing(generation: store.newWriteGeneration())
    }

    /// Reads the cached thumbnails, re-encodes them and writes the folder. Writes nothing when the folder would hold the
    /// same content, when a newer export replaced this one, or while another account's folder is still there.
    func export(_ request: ExportRequest, thumbnail: OnThisDayWidgetExporter.CachedThumbnail) async -> ExportResult {
        guard !blockedByOtherOwner else { return ExportResult(changed: false, missing: false, failed: true) }
        // A retry still reads every card, but unchanged thumbnails already passed JPEG conversion.
        var sources: [(card: ExportRequest.Card, data: Data, identity: StoredContent.Card)] = []
        for card in request.cards {
            guard !Task.isCancelled else { return ExportResult(changed: false, missing: false, failed: false) }
            guard let cached = await thumbnail(card.uid) else { continue }
            sources.append((card, cached, .init(uid: card.uid, digest: Data(SHA256.hash(data: cached)))))
        }
        if let storedContent, storedContent.request == request, sources.map(\.identity) == storedContent.cards {
            return ExportResult(changed: false, missing: sources.count < request.cards.count, failed: false)
        }
        var photos: [OnThisDayWidgetStore.Photo] = []
        var stored: [StoredContent.Card] = []
        for (card, data, identity) in sources {
            guard !Task.isCancelled else { return ExportResult(changed: false, missing: false, failed: false) }
            guard let jpeg = OnThisDayWidgetImage.jpeg(fromThumbnail: data) else { continue }
            photos.append(.init(yearsAgo: card.yearsAgo, uid: card.uid, jpeg: jpeg, photoCount: card.photoCount))
            stored.append(identity)
        }
        let missing = stored.count < request.cards.count
        let content = StoredContent(request: request, cards: stored)
        guard content != storedContent else { return ExportResult(changed: false, missing: missing, failed: false) }
        // A newer export or a delete was asked for meanwhile: it runs next and decides what the folder holds. A delete
        // asked after this check runs after the write and removes it; if the app ends in between, the files stay until
        // the next start, which deletes them while the switch is off.
        guard !Task.isCancelled else { return ExportResult(changed: false, missing: missing, failed: false) }
        markOwner(request.ownerID)
        guard
            store.write(
                day: request.day, timeZone: request.timeZone, hasMemories: request.hasMemories,
                hasEarlierPhotos: request.hasEarlierPhotos, photos: photos, generation: store.newWriteGeneration())
        else {
            storedContent = nil
            return ExportResult(changed: true, missing: missing, failed: true)
        }
        storedContent = content
        return ExportResult(changed: true, missing: missing, failed: false)
    }
}

/// The first photo and count of a shown year.
struct WidgetStackCard: Equatable, Sendable {
    let yearsAgo: Int
    let uid: PhotoUID
    let photoCount: Int
}

/// One export: the account, the day and the first card of each of the newest year stacks.
private struct ExportRequest: Equatable, Sendable {
    let ownerID: String
    let day: DateInterval
    let timeZone: TimeZone
    let hasMemories: Bool
    let hasEarlierPhotos: Bool
    let cards: [WidgetStackCard]
}

/// What one export put into the folder: the request, and each stored card with a digest of its cached thumbnail, so a
/// changed thumbnail of the same photo is written again.
private struct StoredContent: Equatable, Sendable {
    struct Card: Equatable, Sendable {
        let uid: PhotoUID
        let digest: Data
    }

    let request: ExportRequest
    let cards: [Card]
}

private struct ExportResult: Sendable {
    /// The folder changed (also when a write failed halfway); the widget must reload.
    let changed: Bool
    /// A card's thumbnail was not cached.
    let missing: Bool
    /// Nothing could be written.
    let failed: Bool
}

/// `erased`: the key and the folder are gone. `removedContent`: they were there before.
private struct EraseResult: Sendable {
    let erased: Bool
    let removedContent: Bool
}

/// The widget's model never shows its stacks, so it keeps no seen record.
private final class UnseenRecordStore: SealedRecordStoring {
    func record(forAccount accountID: String) -> StoreLookup<OnThisDaySeenRecord> { .absent }
    func save(_ record: OnThisDaySeenRecord, forAccount accountID: String) -> Bool { false }
}

import Foundation
import Observation
import PhotosCore
import Synchronization

/// Publication ownership shared with synchronous task cancellation handlers.
final class ExactDuplicateRankingPublication: Sendable {
    private struct Owners {
        var worker: UUID?
        var merge: UUID?
    }

    private let owners = Mutex(Owners())

    var worker: UUID? {
        get { owners.withLock { $0.worker } }
        set { owners.withLock { $0.worker = newValue } }
    }

    var merge: UUID? {
        get { owners.withLock { $0.merge } }
        set { owners.withLock { $0.merge = newValue } }
    }

    func owns(_ token: UUID) -> Bool {
        owners.withLock { $0.worker == token || $0.merge == token }
    }

    func revoke(_ token: UUID?) {
        guard let token else { return }
        owners.withLock {
            if $0.worker == token { $0.worker = nil }
            if $0.merge == token { $0.merge = nil }
        }
    }

    func cancel(_ task: Task<Void, Never>?, token: UUID?) {
        revoke(token)
        task?.cancel()
    }
}

/// The reads and the merge that the Duplicates screens need. `ExactDuplicateFinder` serves the signed-in account;
/// tests and the offline UI-test account supply their own.
public protocol ExactDuplicateMerging: Sendable {
    /// The groups, read from the content index. Reports how many candidate photos the visibility read covered.
    func duplicateGroups(
        progress: @escaping @Sendable (ExactDuplicateScanProgress) async -> Void
    ) async throws -> ExactDuplicateScan
    /// Builds the content index when none exists, or brings it up to date, and reports the progress of the build.
    /// True when the index changed.
    func prepareIndex(
        progress: @escaping @Sendable (UploadRemoteIndexPreparationProgress) async -> Void
    ) async throws -> Bool
    /// The members of each group in an order that needs no request.
    func fallbackMembers(of groups: [ExactDuplicateGroup]) async -> [String: [PhotoUID]]
    /// The metadata that earlier rankings read for the members of `groups`, kept for as long as the content index
    /// stands at the same cursor. It only splits groups on the screen; a merge reads the server state again.
    func storedFingerprints(of groups: [ExactDuplicateGroup]) async -> [PhotoUID: ExactDuplicateFingerprint]
    /// The capture dates of `members` that the device already knows, without a request. Unknown photos are left out.
    func captureDates(of members: [PhotoUID]) async -> [PhotoUID: Date]
    /// Ranks the members of each group, page by page. A group whose facts cannot be read is not in its page.
    func rankMembers(
        of groups: [ExactDuplicateGroup], ranked: @escaping @Sendable (ExactDuplicateRankingPage) async -> Void
    ) async
    /// Merges each group, keeping its photo. One result for each group, in order. After a cancellation, the groups
    /// without an outcome fail with `CancellationError`. A lost connection ends the merge: the groups after the failed
    /// one have no result.
    func merge(_ requests: [ExactDuplicateMergeRequest]) async -> [Result<ExactDuplicateMergeOutcome, any Error>]
    /// `merge(_:)` for one batch of `run`, which shares its listings across the batches.
    func merge(
        _ requests: [ExactDuplicateMergeRequest], in run: ExactDuplicateMergeRun
    ) async -> [Result<ExactDuplicateMergeOutcome, any Error>]
    /// The requested copies that are still active main photos. Nil if their visibility cannot be established.
    func activeCopiesAfterFailedMerge(_ members: [PhotoUID]) async -> Set<PhotoUID>?
    /// True when no unreadable or outstanding intent can affect the copies in `members`.
    func confirmsNoPendingMerges(overlapping members: Set<PhotoUID>) -> Bool
    func currentKeepSuggestionItems() async -> [PhotoItem]?
    /// Checks the current server and local facts of a refused suggestion without writing.
    func canRetryKeepSuggestion(_ request: ExactDuplicateMergeRequest) async -> Bool
    /// Different files of the library that are possibly the same photo, by `policy`. The copies of `sameBytes` after
    /// their first copy count as one file. Nil while the library cannot be read, and after a lost connection.
    func possibleDuplicates(
        excluding sameBytes: [ExactDuplicateGroup], policy: PossibleDuplicatePolicy
    ) async -> PossibleDuplicateScan?
    /// Checks the merges that an earlier failure or the end of the process left open, and restores a copy of a group
    /// that has none in the library. Reads nothing from the server while no merge is open.
    func resolvePendingMerges() async
    /// Checks the open merges and answers whether none is left. False while the journal cannot be read or a merge still
    /// waits for its check: emptying Recently Deleted then could delete the last copy of a group for good.
    func confirmNoPendingMerges() async -> Bool
    /// Runs `body`, which empties Recently Deleted, while no merge runs, and holds new merges until it ends.
    func excludingMerges(_ body: () async throws -> Void) async throws
}

extension ExactDuplicateFinder: ExactDuplicateMerging {}

extension ExactDuplicateMerging {
    /// Without a local timeline, no date is known.
    public func captureDates(of members: [PhotoUID]) async -> [PhotoUID: Date] { [:] }

    /// Without saved metadata, every group waits for the ranking.
    public func storedFingerprints(of groups: [ExactDuplicateGroup]) async -> [PhotoUID: ExactDuplicateFingerprint] {
        [:]
    }

    public func activeCopiesAfterFailedMerge(_ members: [PhotoUID]) async -> Set<PhotoUID>? { nil }

    /// Mergers without a library read know nothing about possibly identical photos.
    public func possibleDuplicates(
        excluding sameBytes: [ExactDuplicateGroup], policy: PossibleDuplicatePolicy
    ) async -> PossibleDuplicateScan? { nil }

    public func confirmsNoPendingMerges(overlapping members: Set<PhotoUID>) -> Bool { false }

    public func currentKeepSuggestionItems() async -> [PhotoItem]? { nil }

    public func canRetryKeepSuggestion(_ request: ExactDuplicateMergeRequest) async -> Bool { false }

    /// Mergers without a merge journal leave no merge open.
    public func resolvePendingMerges() async {}

    /// Mergers without shared listings merge each batch on its own.
    public func merge(
        _ requests: [ExactDuplicateMergeRequest], in run: ExactDuplicateMergeRun
    ) async -> [Result<ExactDuplicateMergeOutcome, any Error>] {
        await merge(requests)
    }
}

/// A fact of one copy that the screens show as a small badge, in the order of the ranking.
public enum ExactDuplicateBadge: CaseIterable, Equatable, Sendable {
    /// The person shares the photo, or an album that holds it is shared with other people.
    case shared
    /// In one of the person's own albums.
    case album
    case favorite
    /// A local source of this device counts the copy as its backup. Only information: it never decides which copy
    /// stays, because another device backs up other copies.
    case backedUpHere

    /// The spoken name of the badge.
    public var title: String {
        switch self {
        case .shared: L10n.string("duplicates.badge_shared")
        case .album: L10n.string("duplicates.badge_album")
        case .favorite: L10n.string("duplicates.badge_favorite")
        case .backedUpHere: L10n.string("duplicates.badge_backed_up_here")
        }
    }

    func applies(to facts: ExactDuplicateKeepFacts) -> Bool {
        switch self {
        case .shared: facts.isShared || facts.isInSharedAlbum
        case .album: facts.isInOwnAlbum
        case .favorite: facts.isFavorite
        case .backedUpHere: facts.isNamedByManifest
        }
    }

    /// The fact ranks the copy to keep, so it can be the reason why a copy stays.
    var ranksKeep: Bool { self != .backedUpHere }
}

/// Why the copy that a merge keeps stays instead of another copy.
public enum ExactDuplicateStayReason: Equatable, Sendable {
    /// The kept copy has this fact and another copy has not.
    case badge(ExactDuplicateBadge)
    /// No other copy is older, and another copy is newer.
    case oldest
    /// No fact sets the kept copy apart.
    case identical

    public var text: String {
        switch self {
        case .badge(.shared): L10n.string("duplicates.stays_shared")
        case .badge(.album): L10n.string("duplicates.stays_album")
        case .badge(.favorite): L10n.string("duplicates.stays_favorite")
        case .oldest: L10n.string("duplicates.stays_oldest")
        // "Backed up here" never ranks, so it is never the reason.
        case .identical, .badge(.backedUpHere): L10n.string("duplicates.stays_any")
        }
    }
}

/// One short message after a merge that did not move every duplicate to Recently Deleted.
public enum ExactDuplicateMergeNotice: Equatable, Sendable {
    /// `count` duplicates stayed in the library. `reason` is the first of their reasons in a fixed order.
    case keptDuplicates(count: Int, reason: ExactDuplicateKeepReason)
    /// The server did not return the complete photo to keep.
    case keptPhotoUnreadable
    /// A merge failed, for example without a connection.
    case failed
    /// A keep confirmation failed. Nil when the number of copies that stayed is unknown.
    case keepConfirmationFailed(stayed: Int?, connectionLost: Bool = false)
    /// Some groups failed during Merge All.
    case partialFailure(failed: Int, total: Int, canRetry: Bool)
    /// Merge All stopped, because the person stopped it or a whole batch failed. `merged` of `total` groups merged.
    case stopped(merged: Int, total: Int)
    /// The connection was lost for longer than a request waits for it. `merged` of `total` groups merged before; nil
    /// for the merge of one group.
    case connectionLost(merged: Int?, total: Int)

    public var title: String {
        switch self {
        case .keptDuplicates(let count, _): L10n.string("duplicates.kept_title \(count)")
        case .keptPhotoUnreadable: L10n.string("duplicates.not_merged_title")
        case .partialFailure: L10n.string("duplicates.partial_failure_title")
        case .failed, .connectionLost(nil, _): L10n.string("duplicates.merge_failed_title")
        case .keepConfirmationFailed: L10n.string("duplicates.keep_suggested_failed_title")
        case .stopped(let merged, let total), .connectionLost(let merged?, let total):
            L10n.string("duplicates.merge_stopped \(merged.formatted()) \(total.formatted())")
        }
    }

    /// Empty when the title says everything.
    public var message: String {
        switch self {
        case .keptDuplicates(_, .relatedFileWithoutTwin): L10n.string("duplicates.kept_reason_related_file")
        case .keptDuplicates(_, .copyFailed), .keptDuplicates(_, .albumRefusesFile):
            L10n.string("duplicates.kept_reason_copy_failed")
        case .keptDuplicates(_, .waitingForWiFi): L10n.string("duplicates.kept_reason_waiting_for_wifi")
        case .keptDuplicates(_, .deviceStorageFull): L10n.string("duplicates.kept_reason_device_storage")
        case .keptDuplicates(_, .protonStorageFull): L10n.string("duplicates.kept_reason_proton_storage")
        case .keptDuplicates(_, .pendingEditReplacement): L10n.string("duplicates.kept_reason_pending_edit")
        case .keptDuplicates(_, .neededByLocalSource): L10n.string("duplicates.kept_reason_needed_here")
        case .keptDuplicates(_, .shared): L10n.string("duplicates.kept_reason_shared")
        case .keptDuplicates(_, .unreadable): L10n.string("duplicates.kept_reason_unreadable")
        case .keptDuplicates(_, .differentDetails): L10n.string("duplicates.kept_reason_different_details")
        case .keptDuplicates(_, .keptWithItsGroup): L10n.string("duplicates.kept_reason_with_group")
        case .keptPhotoUnreadable: L10n.string("duplicates.kept_photo_unreadable")
        case .partialFailure(let failed, let total, let canRetry):
            L10n.string("duplicates.partial_failure_message \(failed) \(total)")
                + (canRetry ? "" : "\n" + L10n.string("duplicates.merge_unavailable_reason"))
        case .failed: L10n.string("duplicates.merge_failed_message")
        case .connectionLost, .keepConfirmationFailed(_, true): L10n.string("backup.issue_network")
        case .keepConfirmationFailed(let stayed, false):
            if let stayed {
                L10n.string("duplicates.keep_suggested_failed_count \(stayed)")
            } else {
                L10n.string("duplicates.keep_suggested_failed_unknown")
            }
        case .stopped: ""
        }
    }
}

/// The shared state of the Duplicates screens on iOS, iPadOS, and macOS: the groups, the photo to keep in each
/// group, and the merges. The platform views only render it and forward taps.
///
/// A load shows the groups as soon as the scan returns, in an order that needs no request. The ranking then reads the
/// facts of the groups page by page, and the content index builds or refreshes at the same time.
@MainActor
@Observable
public final class ExactDuplicatesModel {
    /// One group as the screens show it.
    public struct Group: Identifiable, Equatable, Sendable {
        public var id: String { scanGroup.id }
        public internal(set) var scanGroup: ExactDuplicateGroup
        /// The members, the photo that the ranking keeps first.
        public internal(set) var members: [PhotoUID]
        /// The photo that a merge keeps. The ranking chooses it until the person taps another member.
        public internal(set) var kept: PhotoUID
        /// Why the last merge of this group left duplicates in the library. Nil before a merge.
        public internal(set) var keptReason: ExactDuplicateKeepReason?
        /// False while `members` holds the fallback order, before the ranking read the facts of the group.
        public internal(set) var isRanked = false
        /// The person tapped the photo to keep, so the ranking no longer changes it.
        public internal(set) var isKeptChosen = false
        /// The size of one copy in bytes. Nil until the manifest or a node read of the ranking knows it.
        public internal(set) var byteSize: Int64?
        /// The members that the person shares, as the ranking read them. Empty before the ranking.
        public internal(set) var sharedMembers: Set<PhotoUID> = []
        /// The facts of each member, as the ranking read them. Empty before the ranking.
        public internal(set) var memberFacts: [PhotoUID: ExactDuplicateKeepFacts] = [:]
        /// The size of a member in bytes where its own node states one. Copies of other bytes can differ in size.
        public internal(set) var memberByteSizes: [PhotoUID: Int64] = [:]
        /// The capture dates that the device knows, without a request.
        public internal(set) var captureDates: [PhotoUID: Date] = [:]
        /// The photos that a merge moves to Recently Deleted.
        public var duplicateCount: Int { members.count - 1 }
        /// A group that an album keeps from merging stays out of Merge All until the person chooses another copy.
        var joinsMergeAll: Bool { keptReason != .albumRefusesFile || isKeptChosen }

        /// The size of `member` in bytes: its own size, else the size of one copy. Nil while unknown.
        public func byteSize(of member: PhotoUID) -> Int64? { memberByteSizes[member] ?? byteSize }

        /// The space that the merge frees: the sizes of every member except the kept one. Nil while one is unknown.
        public var freedBytes: Int64? {
            var total: Int64 = 0
            for member in members where member != kept {
                guard let size = byteSize(of: member) else { return nil }
                total += size
            }
            return total
        }

        /// The short text of `freedBytes`, for example "Merge frees 4.2 MB". Nil while the size is unknown.
        public var freedText: String? {
            freedBytes.map { L10n.string("duplicates.group_frees \(ExactDuplicatesModel.byteText($0))") }
        }

        /// The short text of `keptReason`.
        var keptReasonMessage: String? {
            keptReason.map { ExactDuplicateMergeNotice.keptDuplicates(count: duplicateCount, reason: $0).message }
        }

        /// The badges of `member`, in the order of the ranking. Empty before the ranking read its facts.
        public func badges(of member: PhotoUID) -> [ExactDuplicateBadge] {
            guard let facts = memberFacts[member] else { return [] }
            return ExactDuplicateBadge.allCases.filter { $0.applies(to: facts) }
        }

        /// Why the kept member stays: the first fact in the order of the ranking that it has and another member
        /// has not, then the oldest capture date. Nil before the ranking read the facts of the kept member.
        public var stayReason: ExactDuplicateStayReason? {
            guard isRanked, let keptFacts = memberFacts[kept] else { return nil }
            let others = members.filter { $0 != kept }.map { memberFacts[$0] }
            for badge in ExactDuplicateBadge.allCases where badge.ranksKeep && badge.applies(to: keptFacts) {
                if others.contains(where: { other in !(other.map { badge.applies(to: $0) } ?? false) }) {
                    return .badge(badge)
                }
            }
            if let date = keptFacts.captureDate {
                let dates = others.compactMap { $0?.captureDate }
                if !dates.contains(where: { $0 < date }), dates.contains(where: { $0 > date }) { return .oldest }
            }
            return .identical
        }

        /// One line below the group: why the kept member stays and what the merge frees, or why the last merge left
        /// duplicates. Before the ranking only the freed space; nil while neither is known.
        public var footerText: String? {
            if let reason = keptReasonMessage { return "\(L10n.string("duplicates.not_merged_title")): \(reason)" }
            let parts = [stayReason?.text, freedText].compactMap { $0 }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }

        /// The capture day of the group in the system's numeric date format, or the first and the last day joined
        /// when the members differ. Nil while no date is known.
        public var dateText: String? {
            let days = Set(members.compactMap { captureDates[$0] }.map { Calendar.current.startOfDay(for: $0) })
            guard let first = days.min(), let last = days.max() else { return nil }
            let text = { (day: Date) in day.formatted(date: .numeric, time: .omitted) }
            return first == last ? text(first) : L10n.string("duplicates.dates \(text(first)) \(text(last))")
        }

        /// The title above the group: its date, else its number of copies.
        public var title: String { dateText ?? L10n.string("duplicates.group_title \(members.count)") }

        /// The title of the action that keeps `member`: "Keep This Copy", or "Kept" when a merge keeps it already.
        public func keepTitle(for member: PhotoUID) -> String {
            kept == member ? L10n.string("duplicates.kept") : L10n.string("duplicates.keep_this_copy")
        }

        /// The spoken label of `member`: its position, whether it is kept, its badges, and its size.
        public func accessibilityLabel(of member: PhotoUID) -> String {
            guard members.contains(member) else { return "" }
            var parts = [ExactDuplicatesModel.positionLabel(of: member, in: members)]
            if member == kept { parts.append(L10n.string("duplicates.member_kept")) }
            parts += badges(of: member).map(\.title)
            if let size = byteSize(of: member) { parts.append(ExactDuplicatesModel.byteText(size)) }
            return ExactDuplicatesModel.spokenLabel(parts)
        }

        /// The choice of the person holds for `part`: no copy joined, and no detail that the list showed changed.
        func keepsChoice(in part: ExactDuplicateGroup) -> Bool {
            isKeptChosen && part.members.contains(kept) && Set(part.members).isSubset(of: members)
                && (scanGroup.fingerprint == nil || scanGroup.fingerprint == part.fingerprint)
        }

        /// Drops the photos that a merge moved to Recently Deleted. False when fewer than two members remain.
        mutating func remove(_ trashed: [PhotoUID], keptReason reason: ExactDuplicateKeepReason?) -> Bool {
            let remaining = members.filter { !trashed.contains($0) }
            guard remaining.count > 1 else { return false }
            members = remaining
            scanGroup = scanGroup.keeping(remaining)
            if !remaining.contains(kept) { kept = remaining[0] }
            keptReason = reason
            return true
        }

        /// The parts of this group whose members have equal metadata, two or more, as `ExactDuplicateGroup.split`
        /// forms them. The part with the photo shown as kept comes first and keeps the ID and the person's choice.
        /// Every other part keeps its first member until the ranking orders it.
        func parts(by fingerprints: [PhotoUID: ExactDuplicateFingerprint], isTaken: (String) -> Bool) -> [Group] {
            let split = scanGroup.split(by: fingerprints, keepingIDWith: kept, isTaken: isTaken)
            return (split.filter { $0.id == id } + split.filter { $0.id != id }).map { part in
                var group = self
                group.scanGroup = part
                group.isKeptChosen = keepsChoice(in: part)
                // Mostly every copy has the same metadata, and the group stays whole.
                guard part.members.count < members.count else { return group }
                let current = Set(part.members)
                group.members = members.filter(current.contains)
                group.sharedMembers = sharedMembers.intersection(current)
                group.memberFacts = memberFacts.filter { current.contains($0.key) }
                group.memberByteSizes = memberByteSizes.filter { current.contains($0.key) }
                group.captureDates = captureDates.filter { current.contains($0.key) }
                if part.id != id { group.keptReason = nil }
                if !current.contains(kept) { group.kept = group.members[0] }
                return group
            }
        }

        /// Takes the ranked order. The photo to keep follows it unless the person chose one.
        mutating func rank(
            _ order: [PhotoUID], shared: Set<PhotoUID>, facts: [PhotoUID: ExactDuplicateKeepFacts] = [:],
            sizes: [PhotoUID: Int64] = [:]
        ) {
            let current = Set(members)
            let ranked = order.filter(current.contains)
            members = ranked + members.filter { !ranked.contains($0) }
            sharedMembers = shared.intersection(current)
            memberFacts = facts.filter { current.contains($0.key) }
            memberByteSizes.merge(sizes.filter { current.contains($0.key) }) { _, new in new }
            for (member, fact) in memberFacts {
                if let date = fact.captureDate { captureDates[member] = date }
            }
            isRanked = true
            guard !isKeptChosen else { return }
            kept = members[0]
        }
    }

    public enum Content: Equatable, Sendable {
        case loading
        case failed(String)
        case noDuplicates
        /// No group yet, and the content index still builds.
        case stillChecking
        case groups
    }

    /// How far the library check has come while the content index builds.
    public enum CheckProgress: Equatable, Sendable {
        /// The build reads the library and knows no total yet.
        case indeterminate
        case counted(completed: Int, total: Int)
    }

    /// One titled progress line: a short title, a count line when the total is known, and the completed fraction.
    public struct ProgressLine: Equatable, Sendable {
        public let title: String
        public let detail: String?
        /// Nil while the total is unknown.
        public let fraction: Double?
    }

    private enum Phase: Equatable {
        case idle, loading, loaded
        case failed
    }

    /// The groups shown. Each write publishes one change to the screens, so work that changes many groups, such as a
    /// ranked page or a merge, changes a copy and writes it back once.
    public private(set) var groups: [Group] {
        get {
            access(keyPath: \.groups)
            if let presentedGroups { return presentedGroups }
            let flattened = groupSlots.flatMap { $0 }
            presentedGroups = flattened
            return flattened
        }
        set {
            withMutation(keyPath: \.groups) {
                groupSlots = newValue.map { [$0] }
                groupPositions = Dictionary(
                    groupSlots.indices.map { (groupSlots[$0][0].id, GroupPosition(slot: $0, offset: 0)) },
                    uniquingKeysWith: { first, _ in first })
                groupSlotsByHash = Dictionary(grouping: newValue.indices) { newValue[$0].scanGroup.contentHash }
                presentedGroups = newValue
                let totals = newValue.reduce(into: GroupTotals()) { $0.add($1, sign: 1) }
                if groupTotals != totals { groupTotals = totals }
            }
            groupChanges &+= 1
        }
    }

    private struct GroupTotals: Equatable {
        var groups = 0
        var unranked = 0
        var copies = 0
        var mergeAllGroups = 0
        var mergeAllCopies = 0

        mutating func add(_ group: Group, sign: Int) {
            groups += sign
            if !group.isRanked { unranked += sign }
            copies += sign * group.members.count
            guard group.joinsMergeAll else { return }
            mergeAllGroups += sign
            mergeAllCopies += sign * group.members.count
        }
    }

    private var groupTotals = GroupTotals()

    private struct GroupPosition: Hashable {
        let slot: Int
        let offset: Int
    }

    // A group that splits or leaves keeps its slot until the next scan or list update. Ranking pages can change
    // a slot without shifting the positions of every group after it.
    @ObservationIgnored private var groupSlots: [[Group]] = []
    @ObservationIgnored private var groupPositions: [String: GroupPosition] = [:]
    @ObservationIgnored private var groupSlotsByHash: [String: [Int]] = [:]
    @ObservationIgnored private var presentedGroups: [Group]?

    private func group(at position: GroupPosition) -> Group { groupSlots[position.slot][position.offset] }

    private func publishGroupChanges(_ replacements: [GroupPosition: [Group]], appending additions: [Group] = []) {
        guard !replacements.isEmpty || !additions.isEmpty else { return }
        var totals = groupTotals
        withMutation(keyPath: \.groups) {
            for (slot, changes) in Dictionary(grouping: replacements, by: { $0.key.slot }) {
                for (position, groups) in changes.sorted(by: { $0.key.offset > $1.key.offset }) {
                    let earlier = group(at: position)
                    groupPositions[earlier.id] = nil
                    totals.add(earlier, sign: -1)
                    for group in groups { totals.add(group, sign: 1) }
                    groupSlots[slot].replaceSubrange(position.offset...position.offset, with: groups)
                }
                for (offset, group) in groupSlots[slot].enumerated() {
                    groupPositions[group.id] = GroupPosition(slot: slot, offset: offset)
                }
            }
            for group in additions {
                let slot = groupSlots.count
                groupSlots.append([group])
                groupPositions[group.id] = GroupPosition(slot: slot, offset: 0)
                groupSlotsByHash[group.scanGroup.contentHash, default: []].append(slot)
                totals.add(group, sign: 1)
            }
            presentedGroups = nil
            if groupTotals != totals { groupTotals = totals }
        }
        groupChanges &+= 1
    }
    /// How many changes `groups` published. Tests read it.
    @ObservationIgnored private(set) var groupChanges = 0
    /// The final checked groups that the screen can present as duplicates. Failed candidates remain hidden.
    public var visibleGroups: [Group] {
        isCheckingGroups || hasInvalidatedGroups ? [] : groups.filter(\.isRanked)
    }
    /// The copies with the same bytes whose details differ, each group with the known metadata of every copy. No
    /// merge, count, or freed space includes them. A later check keeps them, so an open list stays while it runs.
    public var differingGroups: [ExactDuplicateReviewGroup] {
        // Observe the groups even when their order is already cached.
        let groups = differingByHash
        if let orderedDifferingGroups { return orderedDifferingGroups }
        let ordered = differingPositions.compactMap { groups[orderedScannedHashes[$0]] }
        orderedDifferingGroups = ordered
        return ordered
    }
    @ObservationIgnored private var orderedDifferingGroups: [ExactDuplicateReviewGroup]?
    private var differingByHash: [String: ExactDuplicateReviewGroup] = [:]
    @ObservationIgnored private var differingPositions = IndexSet()
    @ObservationIgnored private var scannedOrder: [String: Int] = [:]
    private var differingSizes: [PhotoUID: Int64] = [:]
    /// Different files that are possibly the same photo, from the last check that could read the library.
    public private(set) var possibleGroups: [PossibleDuplicateGroup] = []
    /// The file size of each copy of `possibleGroups` that its node states.
    public private(set) var possibleSizes: [PhotoUID: Int64] = [:]
    /// `possibleGroups` as their review list shows them, with a size that differs among their details.
    private var possibleReviewGroups: [ExactDuplicateReviewGroup] = []
    /// The check of possibly identical photos runs.
    public private(set) var isCheckingPossibleDuplicates = false
    /// Keep suggestions that a confirmation could not carry out, with the reason. Each stays hidden while its group,
    /// its suggested copy and the metadata of its copies stay as they were.
    private var refusedKeepSuggestions: [String: RefusedKeep] = [:]
    private var keepSuggestionRevision: UInt64 = 0
    @ObservationIgnored private var dirtyKeepSuggestions: Set<String> = []
    @ObservationIgnored private var presentedSuggestions: [String: KeepSuggestion] = [:]
    @ObservationIgnored private var presentedSuggestionLibraryRevision: UInt64?
    private var sharedReviewMembers: Set<PhotoUID> = []
    /// The facts of each copy that a ranking read, with the same life as `knownFingerprints`.
    @ObservationIgnored private var reviewFacts: [PhotoUID: ExactDuplicateKeepFacts] = [:]
    private var checkedRawTagMembers: Set<PhotoUID> = []
    private var rawReviewTags: [PhotoUID: Set<Int>] = [:]
    @ObservationIgnored private var freshlyRankedGroups: [String: [PhotoUID]] = [:]

    /// A refused keep suggestion and the state of its copies when it was refused.
    private struct RefusedKeep: Equatable {
        let suggestion: KeepSuggestion
        let copies: [CopyState]
        let reason: ExactDuplicateKeepReason?
        let requiresFreshEligibility: Bool
    }

    /// What the list knows of one copy: its metadata, and from the library its Live Photo state, its attached video
    /// and burst files, and its tags.
    private struct CopyState: Equatable {
        let fingerprint: ExactDuplicateFingerprint?
        let isLivePhoto: Bool?
        let relatedVideoID: String?
        let burstMemberIDs: [String]?
        let tags: Set<PhotoTag>?
    }

    private func copyStates(of suggestion: KeepSuggestion, item: (PhotoUID) -> PhotoItem?) -> [CopyState] {
        suggestion.members.map { member in
            let found = item(member)
            return CopyState(
                fingerprint: reviewFingerprint(of: member), isLivePhoto: found?.isLivePhoto,
                relatedVideoID: found?.relatedVideoID, burstMemberIDs: found?.burstMemberIDs, tags: found?.tags)
        }
    }

    /// The last confirmation result for the differing list. A failure remains available on the parent screen.
    private var keepResultOfList: (list: ExactDuplicateReviewList, result: KeepResult)?
    private var keepFailure: ExactDuplicateMergeNotice?
    private var isConfirmingKeepSuggestions = false
    /// The review list whose keep suggestions a confirmation carries out now. Only that list shows its progress.
    public private(set) var keepRunList: ExactDuplicateReviewList?

    /// The result that `list` shows, if a confirmation of that list left one.
    public func keepResult(for list: ExactDuplicateReviewList) -> KeepResult? {
        keepResultOfList.flatMap { $0.list == list ? $0.result : nil }
    }
    /// The last check of possibly identical photos could not read the library; `possibleGroups` are older.
    public private(set) var possibleCheckFailed = false
    /// The rule of `possibleGroups`, so they follow a copy that leaves without a new check.
    @ObservationIgnored private var possiblePolicy: PossibleDuplicatePolicy?
    /// The details of the copies of `possibleGroups`.
    @ObservationIgnored private var possibleFingerprints: [PhotoUID: ExactDuplicateFingerprint] = [:]
    /// The copies that left the library while the check of possibly identical photos ran.
    @ObservationIgnored private var trashedDuringPossibleCheck: Set<PhotoUID> = []
    /// The comparison of pictures of that check. It can wait for a cool device, so no load and no merge waits for it.
    @ObservationIgnored private var pictureCheck: Task<Void, Never>?
    /// The screen waits for its scan and metadata check.
    public private(set) var isCheckingGroups = false
    /// The metadata check, else the running library check, for example while a reopened screen reads its groups.
    public var checkingGroupsLine: ProgressLine {
        rankingLine ?? checkLine
            ?? ProgressLine(title: L10n.string("duplicates.ranking_title"), detail: nil, fraction: nil)
    }
    /// How much of the library the content index covered at the last scan.
    public private(set) var coverage = ExactDuplicateCoverage.complete
    public private(set) var isMerging = false
    /// The progress of the content index build. Nil while no build runs.
    public private(set) var checkProgress: CheckProgress?
    /// The visibility read of the scan while the screen loads. Nil outside a scan.
    public private(set) var scanProgress: ExactDuplicateScanProgress?
    /// The groups that the ranking has covered, of all groups that it ranks. Nil while no ranking runs.
    public private(set) var rankingProgress: ExactDuplicateScanProgress?
    /// The groups of `keepSuggestionList` whose copies were read for the preselection, of all that need it. Nil outside
    /// that check. Saved details show these groups at once after a start of the app, before the check. No merge starts
    /// during it, in neither list, because a merge would void the pages that are still to come.
    private var reviewProgress: ExactDuplicateScanProgress?
    /// The groups that the finished ranking of this load covered, so the progress of both checks is one.
    @ObservationIgnored private var rankedGroups = 0
    /// The message of the last merge, until the person dismisses it.
    public private(set) var notice: ExactDuplicateMergeNotice? {
        get { mergeNotice ?? keepFailure }
        set { mergeNotice = newValue }
    }
    private var mergeNotice: ExactDuplicateMergeNotice?
    /// Only groups with a known temporary failure are offered again. A later merge rechecks them through the finder.
    @ObservationIgnored private var retryMergeGroupIDs: Set<String> = []
    @ObservationIgnored private var nonRetryableMergeGroupIDs: Set<String> = []
    @ObservationIgnored private var retryMergeTotal = 0

    public var canRetryFailedMerges: Bool {
        guard case .partialFailure(_, _, true) = notice else { return false }
        return canMerge && !retryMergeGroupIDs.isEmpty
    }

    public func retryFailedMerges() async {
        guard canMerge, !retryMergeGroupIDs.isEmpty else { return }
        let requested = groups.filter { retryMergeGroupIDs.contains($0.id) }
        guard !requested.isEmpty else { return }
        let previousFailures = nonRetryableMergeGroupIDs
        let total = retryMergeTotal
        await merge(requested, all: true, onlyRequestedIDs: true)
        guard !isRetired, !Task.isCancelled else { return }
        let remaining = groups.filter { previousFailures.contains($0.id) }.count
        guard remaining > 0 else { return }
        // A successful retry of temporary failures does not hide the groups that still need another decision.
        switch notice {
        case nil, .keptDuplicates, .keptPhotoUnreadable:
            notice = .partialFailure(failed: remaining, total: total, canRetry: false)
        case .partialFailure(let failed, _, let canRetry):
            notice = .partialFailure(failed: remaining + failed, total: total, canRetry: canRetry)
        default: return
        }
        nonRetryableMergeGroupIDs.formUnion(previousFailures)
        retryMergeTotal = total
    }
    /// The groups that Merge All finished, of all groups that it merges. Nil outside Merge All and while
    /// Merge All still ranks.
    public private(set) var mergeAllProgress: ExactDuplicateScanProgress?
    /// The finished part of Merge All, with the files that the running group has copied.
    private var mergeAllFraction = 0.0
    private var mergeAllBytes: (copied: Int64, total: Int64)?
    /// Merge All runs, from its ranking to its last batch.
    public private(set) var isMergingAll = false
    /// The person stopped Merge All. Owned copies stop; the rest of the running batch finishes first.
    public private(set) var isStoppingMergeAll = false
    /// Account retirement permanently prevents a queued action from starting another merge.
    private var isRetired = false
    /// A merge waits for the facts of groups that nobody scrolled to. Its progress counts that run's groups;
    /// the screen ranking shows the checked groups of the whole list.
    private var isRankingForMerge = false
    /// Merge All starts no further batch until `resumeMerging()`, for example while the app is in the background.
    @ObservationIgnored private var isMergePaused = false
    /// Merge All waits here while it is paused.
    @ObservationIgnored private var mergeResumers: [UUID: CheckedContinuation<Void, Never>] = [:]
    /// The exact run owns only its related-file copy tasks, including during single-group retirement.
    @ObservationIgnored private var mergeRun: ExactDuplicateMergeRun?
    /// A batch of a merge is with the finder.
    @ObservationIgnored private var isMergeBatchRunning = false
    /// The app went to the background while the current batch of Merge All ran.
    @ObservationIgnored private var batchOverlappedPause = false
    /// They wait until the running batch finished.
    @ObservationIgnored private var batchWaiters: [CheckedContinuation<Void, Never>] = []
    /// The ranking that Merge All waits for. Stop and a pause cancel it.
    @ObservationIgnored private var mergeRanking: Task<Void, Never>?
    /// Identifies the merge ranking that still owns page publication.
    private var mergeRankingToken: UUID? {
        get { rankingPublication.merge }
        set { rankingPublication.merge = newValue }
    }
    /// A pause cancelled the ranking of Merge All; it ranks the remaining groups after the pause.
    @ObservationIgnored private var mergeRankingInterrupted = false
    /// The ranking of a merge lost the connection, so the merge ends before its first group.
    @ObservationIgnored private var mergeRankingLostConnection = false
    /// The groups whose photo to keep a running merge already read. A ranking that lands meanwhile never moves their
    /// checkmark, so the screen shows the photo that the merge keeps.
    @ObservationIgnored private var mergingGroupIDs: Set<String> = []
    private var phase = Phase.idle
    /// A merge invalidated displayed metadata; only a successful scan makes its groups current again.
    private var hasInvalidatedGroups = false
    /// The last build failed, or it finished without an index.
    private var buildFailed = false
    /// The service stopped the last build, for example for a full refresh. The check restarts, after a merge at once.
    @ObservationIgnored private var checkInterrupted = false
    /// The check restarted after an interruption in this load. Outside a merge, another interruption offers Retry.
    @ObservationIgnored private var restartedAfterInterruption = false
    /// The build finished during a merge with a changed index; the screen reads the groups again after the merge.
    @ObservationIgnored private var rescanAfterMerge = false
    private var loadGeneration = 0
    /// The one build of this model. A load while it runs waits for it, and a closed screen leaves it running: the
    /// backup uses the same build, and the build resumes from its checkpoint.
    @ObservationIgnored private var indexBuild: Task<Bool, any Error>?
    /// A screen check requests every candidate once; closing the screen stops it.
    @ObservationIgnored private var checksAllGroups = false
    @ObservationIgnored private var hasOpenedScreen = false
    private var rankingFailed = false
    private var rankingFraction = 0.0
    /// The ranking of the last load. A new load cancels it.
    @ObservationIgnored private var ranking: Task<Void, Never>?
    /// The groups that wait for the ranking, in the order the screen showed them.
    @ObservationIgnored private var rankingQueue: ArraySlice<String> = []
    /// The metadata of each copy that a ranking read. A screen that opens again splits its groups at once by them.
    /// A merge that finds other metadata drops those of its group.
    @ObservationIgnored private var knownFingerprints: [PhotoUID: ExactDuplicateFingerprint] = [:]
    /// The copy that the person marked in each group of the differing copies, with the details that the list showed.
    private var keepChoices: [String: KeepSuggestion] = [:]
    /// The stored fields of each copy that a ranking read, with the same life as `knownFingerprints`.
    @ObservationIgnored private var knownStoredDetails: [PhotoUID: Set<StoredDetail>] = [:]
    /// The copies whose saved metadata a merge found outdated.
    @ObservationIgnored private var outdatedMembers: Set<PhotoUID> = []
    /// The metadata that an earlier launch saved, as the last scan read them.
    @ObservationIgnored private var storedFingerprints: [PhotoUID: ExactDuplicateFingerprint] = [:]
    /// The groups of the last scan in order, without the copies that have since left the library.
    private var scannedGroups: [ExactDuplicateGroup] { orderedScannedHashes.compactMap { scannedByHash[$0] } }
    @ObservationIgnored private var orderedScannedHashes: [String] = []
    @ObservationIgnored private var scannedHashesByMember: [PhotoUID: Set<String>] = [:]
    @ObservationIgnored private var scanRevision: UInt64 = 0
    private var scannedByHash: [String: ExactDuplicateGroup] = [:]
    /// The file size of each content hash of the last scan, for the tiles of the differing copies.
    @ObservationIgnored private var scannedSizes: [String: Int64] = [:]
    /// The candidates of the last scan that a ranking already read and found to be no duplicates. They leave the list,
    /// but the check of a reopened screen counts them as done.
    @ObservationIgnored private var checkedNonDuplicates = 0
    /// The groups that the ranking of this load has read or queued. A failed group waits for the next load or a merge.
    @ObservationIgnored private var rankingRequested: Set<String> = []
    /// The groups that the screen showed since the last pause, until the pause after them ranks their pages.
    @ObservationIgnored private var appearedGroupIDs: Set<String> = []
    /// Counts the groups shown, so the pause restarts while the screen keeps showing groups.
    @ObservationIgnored private var appearances = 0
    /// Waits for the pause after the last group shown. One at a time.
    @ObservationIgnored private var appearanceFollower: Task<Void, Never>?
    /// Identifies the running scroll ranking. A merge shows its own progress, so it never owns this ranking.
    private var rankingWorkerToken: UUID? {
        get { rankingPublication.worker }
        set { rankingPublication.worker = newValue }
    }
    @ObservationIgnored private let rankingPublication = ExactDuplicateRankingPublication()
    /// Cleanup ownership lasts until the cancelled worker is joined or replaced.
    @ObservationIgnored private var rankingTaskToken: UUID?
    /// Identifies the ranking whose progress the screen shows.
    @ObservationIgnored private var rankingToken = UUID()
    @ObservationIgnored private let finder: any ExactDuplicateMerging
    /// Called with the photos that a merge moved to Recently Deleted, so the library stops showing them.
    @ObservationIgnored private let didTrash: @MainActor ([PhotoUID]) async -> Void

    /// The rule of the check of possibly identical photos that an open screen runs. Nil: no such check runs.
    @ObservationIgnored private let possibleDuplicatePolicy: PossibleDuplicatePolicy?
    /// The picture of a photo from its stored thumbnail, for that check. Nil: the check compares no pictures.
    @ObservationIgnored private let picture: (@Sendable (PhotoUID) async -> PictureSignature?)?

    public init(
        finder: any ExactDuplicateMerging, possibleDuplicatePolicy: PossibleDuplicatePolicy? = nil,
        didTrash: @escaping @MainActor ([PhotoUID]) async -> Void = { _ in },
        picture: (@Sendable (PhotoUID) async -> PictureSignature?)? = nil
    ) {
        self.finder = finder
        self.possibleDuplicatePolicy = possibleDuplicatePolicy
        self.picture = picture
        self.didTrash = didTrash
    }

    /// False while the content index misses photos, so more duplicates can appear later.
    public var isComplete: Bool { coverage.isComplete }

    private var isBuilding: Bool { checkProgress != nil }

    public var content: Content {
        if isCheckingGroups { return .groups }
        return switch phase {
        case .idle, .loading: groups.isEmpty ? .loading : .groups
        case .failed: groups.isEmpty ? .failed(L10n.string("duplicates.load_failed")) : .groups
        case .loaded:
            if !groups.isEmpty {
                .groups
            } else if buildFailed, !isBuilding, !isMerging, !isComplete {
                .failed(L10n.string("duplicates.load_failed"))
            } else if case .indexing = coverage {
                .stillChecking
            } else if !isComplete, isBuilding {
                .stillChecking
            } else {
                // A finished check never waits: photos that could not be read get one line instead.
                .noDuplicates
            }
        }
    }

    /// The text of `.noDuplicates` and `.stillChecking`.
    public var emptyStateCopy: PhotoFilterEmptyStateCopy {
        switch content {
        case .stillChecking:
            PhotoFilterEmptyStateCopy(
                title: L10n.string("duplicates.checking_title"), description: L10n.string("duplicates.checking_wait"),
                systemImage: "hourglass")
        case .noDuplicates where uncheckedNote != nil:
            PhotoFilterEmptyStateCopy(
                title: PhotoFilter.duplicates.emptyStateCopy.title, description: uncheckedNote ?? "",
                systemImage: PhotoFilter.duplicates.emptyStateCopy.systemImage)
        default:
            PhotoFilter.duplicates.emptyStateCopy
        }
    }

    /// The title of `.loading`.
    public var loadingTitle: String { L10n.string("duplicates.loading") }

    /// The line of `.loading`: the visibility read of the scan, counted when its total is known.
    public var loadingLine: ProgressLine {
        guard let scanProgress, scanProgress.total > 0 else {
            return ProgressLine(title: loadingTitle, detail: nil, fraction: nil)
        }
        return ProgressLine(
            title: loadingTitle,
            detail: Self.photoCount(scanProgress.completed, of: scanProgress.total),
            fraction: Double(scanProgress.completed) / Double(scanProgress.total))
    }

    /// The counted progress of the library check, for example "1,234 of 15,000 photos". Nil without a total.
    public var checkProgressText: String? {
        guard case .counted(let completed, let total) = checkProgress else { return nil }
        return Self.photoCount(completed, of: total)
    }

    /// The line of a running library check. Nil while no build runs, and for a quick refresh of a complete index.
    public var checkLine: ProgressLine? {
        switch checkProgress {
        case .counted(let completed, let total):
            ProgressLine(
                title: L10n.string("duplicates.checking_title"), detail: checkProgressText,
                fraction: Double(completed) / Double(total))
        case .indeterminate where !isComplete:
            ProgressLine(title: L10n.string("duplicates.checking_title"), detail: nil, fraction: nil)
        case .indeterminate, nil:
            nil
        }
    }

    /// The progress of the metadata check of both lists, or of the ranking that a merge waits for.
    public var rankingLine: ProgressLine? {
        let isRanking = isRankingForMerge || (!hasInvalidatedGroups && !hasCheckedGroups)
        guard (isRanking && rankingProgress != nil) || reviewProgress != nil, let current = checkedFraction else {
            return nil
        }
        let fraction = isRankingForMerge ? current : max(rankingFraction, current)
        let detail = fraction.formatted(.percent.precision(.fractionLength(0)))
        return ProgressLine(title: L10n.string("duplicates.ranking_title"), detail: detail, fraction: fraction)
    }

    /// The part of the groups of both lists that the running check has read.
    private var checkedFraction: Double? {
        let review = isRankingForMerge ? nil : reviewProgress
        let total = (rankingProgress?.total ?? rankedGroups) + (review?.total ?? 0)
        guard total > 0 else { return nil }
        return Double((rankingProgress?.completed ?? rankedGroups) + (review?.completed ?? 0)) / Double(total)
    }

    /// The checked groups while the remaining pages wait for scrolling or Merge All. Nil during active ranking.
    public var metadataCheckNote: String? {
        guard phase == .loaded, !hasInvalidatedGroups, !rankingFailed, !groups.isEmpty, !hasCheckedGroups,
            rankingProgress == nil
        else {
            return nil
        }
        return L10n.string(
            "duplicates.groups_checked \(groups.filter(\.isRanked).count.formatted()) \(groups.count.formatted())")
    }

    /// The line of a merge run with its Stop in `list`, or on the Duplicates screen for a nil `list`: Merge All shows
    /// it on the Duplicates screen, and keeping the suggestions of a review list shows it in that list only. Merge All
    /// ranks the groups that nobody scrolled to first; Stop already applies.
    public func mergeProgressLine(in list: ExactDuplicateReviewList?) -> ProgressLine? {
        guard isMergingAll, keepRunList == list, let line = mergeAllLine ?? rankingLine else { return nil }
        guard isStoppingMergeAll else { return line }
        return ProgressLine(title: line.title, detail: L10n.string("duplicates.stopping"), fraction: line.fraction)
    }

    /// The line of Merge All: the running group, for example "Group 3 of 40", and the size of the file that it
    /// copies. Nil outside Merge All and while it still ranks.
    public var mergeAllLine: ProgressLine? {
        guard let mergeAllProgress, mergeAllProgress.total > 0 else { return nil }
        let group = min(mergeAllProgress.completed + 1, mergeAllProgress.total).formatted()
        var parts = [L10n.string("duplicates.merge_progress_group \(group) \(mergeAllProgress.total.formatted())")]
        if let (copied, total) = mergeAllBytes {
            parts.append(
                L10n.string("duplicates.merge_progress_size \(Self.byteText(copied)) \(Self.byteText(total))"))
        }
        return ProgressLine(
            title: L10n.string("duplicates.merging_title"),
            detail: parts.joined(separator: " · "), fraction: mergeAllFraction)
    }

    /// The person can stop Merge All: it runs and was not stopped yet.
    public var canStopMergeAll: Bool { isMergingAll && !isStoppingMergeAll }

    /// The note while the library is still being checked and groups are shown. Nil once the check finished.
    public var stillCheckingNote: String? {
        phase == .loaded && !isComplete && isBuilding ? L10n.string("duplicates.still_checking") : nil
    }

    /// One line after a finished check that could not read some photos. A retry cannot read them, so it has none.
    public var uncheckedNote: String? {
        guard phase == .loaded, !isBuilding, case .incomplete(let count) = coverage, count > 0 else { return nil }
        return L10n.string("duplicates.unchecked \(count)")
    }

    /// A scan, metadata read, or index build failed while groups are retained. A retry can finish the check.
    public var checkFailedNote: String? {
        guard !isMerging else { return nil }
        if phase == .failed, !groups.isEmpty { return L10n.string("duplicates.load_failed") }
        guard phase == .loaded, !isBuilding else { return nil }
        if rankingFailed { return L10n.string("duplicates.check_failed") }
        guard buildFailed, !isComplete else { return nil }
        return L10n.string("duplicates.check_failed")
    }

    /// The space that merging every group shown frees, counting the groups whose size is known. It grows while the
    /// check finds groups and while sizes become known.
    public var totalFreedBytes: Int64 { visibleGroups.reduce(0) { $0 + ($1.freedBytes ?? 0) } }

    /// The short text of `totalFreedBytes`. Merged duplicates wait in Recently Deleted, so the line says that the
    /// space is free only after that. Nil while no size is known.
    public var totalFreedText: String? {
        let total = totalFreedBytes
        return total > 0 ? L10n.string("duplicates.total_frees \(Self.byteText(total))") : nil
    }

    /// The system's file byte format, for example "4.2 MB".
    nonisolated public static func byteText(_ bytes: Int64) -> String {
        bytes.formatted(.byteCount(style: .file))
    }

    /// The groups in one page of the ranking. The screen ranks the page that it shows and the page after it.
    nonisolated static let rankingPageSize = ExactDuplicateFinder.rankingPageSize
    /// The pause after the last group shown before its pages rank. The macOS list shows every section at once.
    nonisolated static let appearancePause: Duration = .milliseconds(150)
    /// The pages that wait for the ranking at most. Older pages that the screen scrolled past wait for their next
    /// appearance.
    nonisolated static let maximumQueuedPages = 4
    /// The groups that Merge All hands to the finder at once. The screen shows the outcome of each batch before the
    /// next one starts, and Stop waits for the running batch only.
    nonisolated static let mergeBatchSize = 25

    /// Every copy of every group shown, kept copies included.
    public var copyCount: Int { groupTotals.copies }

    /// The number of copies shown, for example "14 identical copies". Nil until every group is checked and current,
    /// or while no groups remain.
    public var copyCountText: String? {
        hasCheckedGroups ? L10n.string("duplicates.copy_count \(copyCount)") : nil
    }

    /// The groups of `list`, in the order of the list. The model builds them once for each change of the list.
    public func reviewGroups(_ list: ExactDuplicateReviewList) -> [ExactDuplicateReviewGroup] {
        switch list {
        case .differing: differingGroups
        case .possible: possibleReviewGroups
        }
    }

    /// The number of groups in `list`, without ordering its groups for display.
    public func reviewGroupCount(_ list: ExactDuplicateReviewList) -> Int {
        switch list {
        case .differing: differingByHash.count
        case .possible: possibleReviewGroups.count
        }
    }

    /// The file size of `member` on its tile in `list`. Nil while no read stated it.
    public func byteSize(of member: PhotoUID, in list: ExactDuplicateReviewList) -> Int64? {
        switch list {
        case .differing: differingSizes[member]
        case .possible: possibleSizes[member]
        }
    }

    /// The listed group `id` of `list`.
    public func reviewGroup(_ list: ExactDuplicateReviewList, id: String) -> ExactDuplicateReviewGroup? {
        switch list {
        case .differing: differingByHash[id]
        case .possible: possibleReviewGroups.first { $0.id == id }
        }
    }

    /// The spoken label of a copy of a review list: its position among the copies of its group, its size, and
    /// whether the rule suggests keeping it.
    public func accessibilityLabel(
        of member: PhotoUID, in group: ExactDuplicateReviewGroup, of list: ExactDuplicateReviewList,
        suggested: Bool = false
    ) -> String {
        var parts = [Self.positionLabel(of: member, in: group.members)]
        if let size = byteSize(of: member, in: list) { parts.append(Self.byteText(size)) }
        if suggested { parts.append(L10n.string("duplicates.member_suggested")) }
        return Self.spokenLabel(parts)
    }

    /// One spoken label of a tile from its parts, such as its position and its size, with a pause between them.
    nonisolated static func spokenLabel(_ parts: [String]) -> String {
        parts.joined(separator: ", ")
    }

    /// "Copy 2 of 3" for `member` of `members`.
    nonisolated static func positionLabel(of member: PhotoUID, in members: [PhotoUID]) -> String {
        guard let position = members.firstIndex(of: member) else { return "" }
        return L10n.string("duplicates.member_label \(position + 1) \(members.count)")
    }

    /// The group count in the row that opens `list`, for example "15 groups". Nil while no group is listed, and while
    /// `visibleGroups` is empty for a check, so the screen shows a count only from a finished check.
    public func reviewRowCount(_ list: ExactDuplicateReviewList) -> String? {
        isCheckingGroups || hasInvalidatedGroups || reviewGroupCount(list) == 0 ? nil : reviewCountText(list)
    }

    /// The group count above the groups of `list`.
    public func reviewCountText(_ list: ExactDuplicateReviewList) -> String {
        L10n.string("duplicates.group_count \(reviewGroupCount(list))")
    }

    /// How many groups of `list` Merge All covers, `suggested` of them, and how many wait for the person. Nil in every
    /// list but `keepSuggestionList`.
    public func suggestionSummary(of list: ExactDuplicateReviewList, suggested: Int) -> String? {
        guard list == Self.keepSuggestionList else { return nil }
        return L10n.string("duplicates.suggestion_summary \(suggested) \(reviewGroupCount(list) - suggested)")
    }

    /// The line above a group of a review list that names the details that differ. `item` finds a copy in the
    /// library, so a Live Photo among copies that are not is named, too. Nil when no detail differs, for example for
    /// possibly identical photos of the same size, or of sizes that no read stated.
    public func differenceLine(of group: ExactDuplicateReviewGroup, item: (PhotoUID) -> PhotoItem?) -> String? {
        let words = group.differences(with: item).map { detail in
            switch detail {
            case .date: L10n.string("duplicates.detail_date")
            case .place: L10n.string("duplicates.detail_place")
            case .camera: L10n.string("duplicates.detail_camera")
            case .dimensions: L10n.string("duplicates.detail_dimensions")
            case .duration: L10n.string("duplicates.detail_duration")
            case .fileType: L10n.string("duplicates.detail_file_type")
            case .fileSize: L10n.string("duplicates.detail_file_size")
            case .livePhoto: L10n.string("duplicates.detail_live_photo")
            }
        }
        guard !words.isEmpty else { return nil }
        return L10n.string("duplicates.differing_line \(ListFormatter.localizedString(byJoining: words))")
    }

    // MARK: - The keep suggestion of a review list

    /// The metadata of the review-list copies: what an earlier launch saved, and what this session read.
    private func reviewFingerprint(of member: PhotoUID) -> ExactDuplicateFingerprint? {
        knownFingerprints[member] ?? storedFingerprints[member]
    }

    /// The only list that offers a keep suggestion: copies with the same bytes whose details differ. Possibly
    /// identical photos are different files, so their metadata say nothing about which file to keep.
    public static let keepSuggestionList = ExactDuplicateReviewList.differing

    #if DEBUG
        @ObservationIgnored var onScannedGroupProbeForTesting: ((String) -> Void)?
        @ObservationIgnored var onDifferingProjectionProbeForTesting: (() -> Void)?
    #endif

    private func scannedGroup(id: String) -> ExactDuplicateGroup? {
        guard let group = scannedByHash[id] else { return nil }
        #if DEBUG
            onScannedGroupProbeForTesting?(group.id)
        #endif
        return group
    }

    /// A scanned copy left out of the list has unknown details, so the group gets no suggestion.
    private func keepDecision(
        of group: ExactDuplicateReviewGroup, in list: ExactDuplicateReviewList, item: (PhotoUID) -> PhotoItem?
    ) -> KeepSuggestionDecision? {
        if list == .differing, let scanned = scannedGroup(id: group.id),
            !Set(scanned.members).isSubset(of: group.members)
        {
            return .noSuggestion(.detailsUnknown)
        }
        let decision = group.keepDecision(
            fingerprintOf: reviewFingerprint(of:), storedDetails: knownStoredDetails,
            factsOf: { [reviewFacts, sharedReviewMembers] member in
                var facts =
                    reviewFacts[member]
                    ?? .init(
                        isInOwnAlbum: false, isFavorite: false, isNamedByManifest: false, captureDate: nil,
                        fileLoss: nil)
                if sharedReviewMembers.contains(member) { facts.isInSharedAlbum = true }
                return facts
            }, item: item)
        guard case .keep(let kept, _) = decision else { return decision }
        let sources = group.members.filter { $0 != kept }
        if list == Self.keepSuggestionList, sources.count > ExactDuplicateFinder.maximumTrashRequestSize {
            return .noSuggestion(.refused(.unreadable))
        }
        // The merge carries only a category that this app knows. The person can still choose the copy with another one.
        let rawTags = group.members.filter(checkedRawTagMembers.contains).map { ($0, rawReviewTags[$0]) }
        if rawTags.contains(where: { $0.1 == nil }) { return .noSuggestion(.detailsUnknown) }
        let missing = rawTags.reduce(into: Set<Int>()) { $0.formUnion($1.1 ?? []) }
            .subtracting(rawReviewTags[kept] ?? [])
        if missing.contains(where: { PhotoTag(rawValue: $0) == nil }) { return .noSuggestion(.refused(nil)) }
        return decision
    }

    /// Every group of `list` with its preselected copy to keep, in the order of the list. Groups without one are left
    /// out, and so is a suggestion that a confirmation could not carry out while its group stays
    /// as it was. Every list but `keepSuggestionList` has none.
    public func keepSuggestions(
        in list: ExactDuplicateReviewList, groups: [ExactDuplicateReviewGroup]? = nil, item: (PhotoUID) -> PhotoItem?
    ) -> [KeepSuggestion] {
        guard list == Self.keepSuggestionList else { return [] }
        return (groups ?? reviewGroups(list)).compactMap { availableKeepSuggestion(for: $0, in: list, item: item) }
    }

    private func availableKeepSuggestion(
        for group: ExactDuplicateReviewGroup, in list: ExactDuplicateReviewList, item: (PhotoUID) -> PhotoItem?
    ) -> KeepSuggestion? {
        guard let suggestion = preselection(of: group, in: list, item: item),
            (chosenKeep(of: group, in: list, item: item)?.keep ?? suggestion.keep) == suggestion.keep
        else { return nil }
        return refusal(of: suggestion, item: item) == nil ? suggestion : nil
    }

    /// The copy that the rule preselects in `group`, also while a refusal hides it.
    private func preselection(
        of group: ExactDuplicateReviewGroup, in list: ExactDuplicateReviewList, item: (PhotoUID) -> PhotoItem?
    ) -> KeepSuggestion? {
        guard case .keep(let keep, let losesNothing) = keepDecision(of: group, in: list, item: item) else { return nil }
        return losesNothing
            ? KeepSuggestion(groupID: group.id, members: group.members, keep: keep) : choice(of: keep, in: group)
    }

    /// The person marks `uid` as the copy to keep in `group` of the differing copies. Another copy than the suggested
    /// one takes the group out of the suggestions, so Merge All leaves it.
    public func choose(_ uid: PhotoUID, in group: ExactDuplicateReviewGroup) {
        guard !isMerging, group.members.contains(uid) else { return }
        keepChoices[group.id] = choice(of: uid, in: group)
        invalidateKeepSuggestions(for: [group.id])
    }

    /// The person can choose a copy of `group`: the list shows every copy, and the details of each copy are known.
    public func canChoose(
        in group: ExactDuplicateReviewGroup, of list: ExactDuplicateReviewList, item: (PhotoUID) -> PhotoItem?
    ) -> Bool {
        guard list == Self.keepSuggestionList else { return false }
        switch keepDecision(of: group, in: list, item: item) {
        case nil, .noSuggestion(.detailsUnknown), .noSuggestion(.refused(.unreadable)): return false
        case .keep, .noSuggestion: return true
        }
    }

    /// The copy that the person chose in `group`, to confirm. Nil without a choice that the group still allows, and
    /// after a copy joined the group or its details changed: the person has not seen that.
    public func chosenKeep(
        of group: ExactDuplicateReviewGroup, in list: ExactDuplicateReviewList, item: (PhotoUID) -> PhotoItem?
    ) -> KeepSuggestion? {
        guard let choice = keepChoices[group.id], group.members.contains(choice.keep),
            canChoose(in: group, of: list, item: item)
        else { return nil }
        let current = self.choice(of: choice.keep, in: group)
        guard group.members.allSatisfy({ current.shown?[$0] != nil && current.shown?[$0] == choice.shown?[$0] })
        else { return nil }
        return current
    }

    /// `keep` as the copy to keep of `group`, with everything that the list read and that leaves with the others.
    private func choice(of keep: PhotoUID, in group: ExactDuplicateReviewGroup) -> KeepSuggestion {
        KeepSuggestion(
            groupID: group.id, members: group.members, keep: keep,
            shown: group.members.reduce(into: [:]) { $0[$1] = reviewFingerprint(of: $1) },
            givenUp: reviewFacts[keep]?.fileLoss?.givenUp ?? [])
    }

    private func invalidateKeepSuggestions(for hashes: Set<String>) {
        guard !hashes.isEmpty else { return }
        dirtyKeepSuggestions.formUnion(hashes)
        keepSuggestionRevision &+= 1
    }

    /// Recomputes only the groups whose facts changed. A timeline update can affect every suggestion.
    public func presentedKeepSuggestions(
        in list: ExactDuplicateReviewList, libraryRevision: UInt64, item: (PhotoUID) -> PhotoItem?
    ) -> [String: KeepSuggestion] {
        guard list == Self.keepSuggestionList else { return [:] }
        _ = keepSuggestionRevision
        if presentedSuggestionLibraryRevision != libraryRevision {
            presentedSuggestionLibraryRevision = libraryRevision
            presentedSuggestions.removeAll()
            dirtyKeepSuggestions = Set(differingByHash.keys)
        }
        for hash in dirtyKeepSuggestions {
            presentedSuggestions[hash] = differingByHash[hash].flatMap {
                availableKeepSuggestion(for: $0, in: list, item: item)
            }
        }
        dirtyKeepSuggestions.removeAll()
        return presentedSuggestions
    }

    /// The preselected copies that Merge All confirms, in the order of the list. A group that gives up details merges only
    /// with its own confirmation.
    public func mergeAllSuggestions(
        in list: ExactDuplicateReviewList, libraryRevision: UInt64, item: (PhotoUID) -> PhotoItem?
    ) -> [KeepSuggestion] {
        let presented = presentedKeepSuggestions(in: list, libraryRevision: libraryRevision, item: item)
        return reviewGroups(list).compactMap { presented[$0.id] }.filter { !$0.givesUpDetails }
    }

    /// A keep suggestion can be confirmed now: no merge, load, or check runs, as for a merge.
    public var canConfirmKeepSuggestions: Bool {
        !isRetired && !isMerging && !isConfirmingKeepSuggestions && !isCheckingGroups && reviewProgress == nil
            && !hasInvalidatedGroups && phase != .loading
    }

    /// The merge that confirms `suggestion` in `list`, built from the group as the list shows it now. Nil when the
    /// group changed since the confirmation showed it: it left the list, its copies differ, a copy left the library,
    /// or the rule no longer suggests the shown copy. Then every copy of the group stays.
    private func keepRequest(
        for suggestion: KeepSuggestion, in list: ExactDuplicateReviewList, item: (PhotoUID) -> PhotoItem?
    ) -> ExactDuplicateMergeRequest? {
        guard list == Self.keepSuggestionList, let current = reviewGroup(list, id: suggestion.groupID),
            current.members == suggestion.members,
            availableKeepSuggestion(for: current, in: list, item: item) == suggestion
                || chosenKeep(of: current, in: list, item: item) == suggestion,
            let scanned = scannedGroup(id: current.id),
            let shownKept = reviewFingerprint(of: suggestion.keep)
        else { return nil }
        // The merge reads every copy again. It writes nothing when the kept copy left the library or its metadata
        // differ from what the list showed, and it moves the group only as a whole.
        return Self.request(for: suggestion, in: scanned, fingerprint: shownKept)
    }

    private static func request(
        for suggestion: KeepSuggestion, in scanned: ExactDuplicateGroup, fingerprint: ExactDuplicateFingerprint
    ) -> ExactDuplicateMergeRequest {
        let group = ExactDuplicateGroup(
            contentHash: scanned.contentHash, hashKeyEpoch: scanned.hashKeyEpoch, members: suggestion.members,
            fingerprint: fingerprint)
        guard let shown = suggestion.shown else {
            return ExactDuplicateMergeRequest(group: group, suggestedKept: suggestion.keep)
        }
        return ExactDuplicateMergeRequest(
            group: group, confirmedChoice: suggestion.keep, shown: shown, givenUp: suggestion.givenUp)
    }

    /// Confirms `suggestions` of `list`. Each group is read again first; a group that changed since the person saw it
    /// is skipped and keeps its copies. The others merge through the runner of Merge All, in batches, with progress and
    /// Stop, because one group can copy large files: the merge reads every copy on the server again, keeps the suggested copy, gives it
    /// the favorite tag and the own albums of the others, and moves the other copies to Recently Deleted only when all
    /// of them can move. A group that the merge leaves as it was gives its reason to the result that this list shows,
    /// and hides its suggestion until the group changes or a load reads the copies again. After an incomplete merge,
    /// the scan updates the list and a direct visibility read counts any unconfirmed copies that stayed.
    public func confirm(
        _ suggestions: [KeepSuggestion], in list: ExactDuplicateReviewList, item: (PhotoUID) -> PhotoItem?
    ) async -> ReviewKeepOutcome {
        var tally = MergeTally()
        let others = { (suggestion: KeepSuggestion) in suggestion.members.filter { $0 != suggestion.keep } }
        guard canConfirmKeepSuggestions else {
            for suggestion in suggestions {
                tally.count(skipped: nil, group: suggestion.groupID, copies: others(suggestion))
            }
            let outcome = ReviewKeepOutcome(tally: tally)
            return isConfirmingKeepSuggestions ? outcome : finish(outcome, of: list)
        }
        isConfirmingKeepSuggestions = true
        defer { isConfirmingKeepSuggestions = false }
        var confirmed: [KeepSuggestion] = []
        var requests: [ExactDuplicateMergeRequest] = []
        for suggestion in suggestions {
            if let request = keepRequest(for: suggestion, in: list, item: item) {
                confirmed.append(suggestion)
                requests.append(request)
            } else {
                tally.count(skipped: nil, group: suggestion.groupID, copies: others(suggestion))
            }
        }
        guard !requests.isEmpty else { return finish(ReviewKeepOutcome(tally: tally), of: list) }
        isMerging = true
        isMergingAll = true
        keepRunList = list
        var moved: [PhotoUID] = []
        var unsettled: [KeepSuggestion] = []
        var staleGroups: [ExactDuplicateGroup] = []
        let run = ExactDuplicateMergeRun(members: requests.flatMap(\.group.members))
        let end = await runMergeBatches(requests, all: true, in: run) { range, results in
            var batchMoved: [PhotoUID] = []
            for (index, result) in zip(range, results) {
                let suggestion = confirmed[index]
                switch result {
                case .success(.merged(let keeper, let trashed, let keptDuplicates)):
                    let remaining =
                        keeper == suggestion.keep
                        ? others(suggestion) : suggestion.members.filter { keptDuplicates[$0] != nil }
                    tally.count(moved: trashed, keptDuplicates: keptDuplicates, others: remaining)
                    if keeper != suggestion.keep || keptDuplicates.values.contains(.differentDetails) {
                        staleGroups.append(requests[index].group)
                    }
                    batchMoved += trashed
                    if let reason = Self.firstReason(in: keptDuplicates.values), !reason.isUnfinishedCopy {
                        refuse(suggestion, because: reason, item: item)
                    }
                case .success(.skipped(let reason)):
                    // The merge wrote nothing, or put back every copy that it had moved.
                    tally.count(skipped: reason, group: suggestion.groupID, copies: others(suggestion))
                    refuse(suggestion, because: nil, item: item, requiresFreshEligibility: reason == .keptUnreadable)
                    if reason != .keptUnreadable { staleGroups.append(requests[index].group) }
                case .failure:
                    // A failed trash can still have moved some copies.
                    unsettled.append(suggestion)
                }
            }
            moved += batchMoved
            if !batchMoved.isEmpty {
                didTrashElsewhere(batchMoved)
                await didTrash(batchMoved)
            }
        }
        // The groups after a stop wrote nothing.
        for suggestion in confirmed[end.handled...] { tally.count(unattempted: others(suggestion)) }
        let userStopped = (isStoppingMergeAll || Task.isCancelled) && end.handled < confirmed.count
        endMergeRun()
        keepRunList = nil
        // A group whose metadata changed reads them again, and the library is read again after it or after a failed
        // group, so the list shows the real state. The groups keep their known metadata until the fresh ones replace
        // them, so no group leaves the list on the way, and the screen that confirmed stays open.
        if !staleGroups.isEmpty, !isRetired { await readFreshFingerprints(of: staleGroups) }
        if !isRetired, !staleGroups.isEmpty || !unsettled.isEmpty { _ = await scan(generation: loadGeneration) }
        await refreshAfterMergeRun(reload: false)
        // Every number comes from the tally of the whole run, of every group that the person confirmed.
        let stop = userStopped ? KeepStop(merged: tally.mergedGroups, total: suggestions.count) : nil
        var stayed: [PhotoUID]? = tally.stayed
        let failed = !unsettled.isEmpty
        if failed {
            if let present = isRetired ? nil : await finder.activeCopiesAfterFailedMerge(unsettled.flatMap(\.members)) {
                var activeDuplicates: [PhotoUID] = []
                var couldNotReconcile = false
                for suggestion in unsettled {
                    let active = others(suggestion).filter(present.contains)
                    activeDuplicates += active
                    // A lone keeper proves only visibility. A failed operation may have ended before recording its intent.
                    if active.isEmpty { couldNotReconcile = true }
                }
                stayed = couldNotReconcile ? nil : tally.stayed + activeDuplicates
            } else {
                stayed = nil
            }
        }
        return finish(
            ReviewKeepOutcome(
                moved: moved, stayed: stayed, skipped: tally.skippedGroups, failed: failed,
                connectionLost: end.connectionLost, stop: stop, reason: tally.reason),
            of: list)
    }

    /// Keeps the confirmation result and lets the parent screen show an unresolved failure when it is visible.
    private func finish(_ outcome: ReviewKeepOutcome, of list: ExactDuplicateReviewList) -> ReviewKeepOutcome {
        keepFailure = Self.keepFailure(for: outcome)
        keepResultOfList = reviewGroupCount(list) == 0 ? nil : Self.keepResult(for: outcome).map { (list, $0) }
        return outcome
    }

    /// The review list shows its result, and the person closed it.
    public func dismissKeepResult() {
        keepResultOfList = nil
        keepFailure = nil
    }

    private static func keepFailure(for outcome: ReviewKeepOutcome) -> ExactDuplicateMergeNotice? {
        guard outcome.failed, outcome.stayed?.isEmpty != true else { return nil }
        return .keepConfirmationFailed(stayed: outcome.stayed?.count, connectionLost: outcome.connectionLost)
    }

    /// The one text after a confirmation that did not move every copy, from the counts of the whole run. A failure
    /// names the copies left, or that their number is unknown. Stop says how many groups merged. Otherwise the
    /// number of copies that stayed, with the sentence of the first reason. Nil when every copy moved.
    static func keepResult(for outcome: ReviewKeepOutcome) -> KeepResult? {
        if let failure = keepFailure(for: outcome) {
            return KeepResult(title: failure.title, message: failure.message)
        }
        if let stop = outcome.stop {
            return KeepResult(
                title: ExactDuplicateMergeNotice.stopped(merged: stop.merged, total: stop.total).title, message: "")
        }
        guard let stayed = outcome.stayed, !stayed.isEmpty else { return nil }
        return KeepResult(
            title: L10n.string("duplicates.kept_title \(stayed.count)"),
            message: sentence(for: outcome.reason ?? .refused(nil), copies: stayed.count))
    }

    /// Reads the metadata of the copies of `groups` again and puts them in place of the known ones, without a
    /// moment in which the groups have none.
    private func readFreshFingerprints(of groups: [ExactDuplicateGroup]) async {
        let revision = scanRevision
        await finder.rankMembers(of: groups) { [weak self] page in
            await self?.takeFreshFingerprints(page, revision: revision)
        }
    }

    private func takeFreshFingerprints(_ page: ExactDuplicateRankingPage, revision: UInt64) {
        guard !isRetired, revision == scanRevision else { return }
        rememberReviewTags(page)
        for (id, fingerprints) in page.fingerprints {
            remember(
                fingerprints, storedDetails: page.storedDetails[id] ?? [:], facts: page.facts[id] ?? [:],
                shared: page.shared[id] ?? [])
        }
        var added: [Group] = []
        var replacements: [GroupPosition: [Group]] = [:]
        var used: Set<String> = []
        for (hash, order) in page.members.sorted(by: {
            scannedOrder[$0.key, default: .max] < scannedOrder[$1.key, default: .max]
        }) {
            guard let scanned = scannedByHash[hash], let fingerprints = page.fingerprints[hash],
                Set(order) == Set(scanned.members), scanned.members.allSatisfy({ fingerprints[$0] != nil }),
                let first = order.first
            else { continue }
            let positions = groupSlotsByHash[hash, default: []].flatMap { slot in
                groupSlots[slot].indices.map { GroupPosition(slot: slot, offset: $0) }
            }
            let existing = positions.map { group(at: $0) }
            let anchor = positions.first { group(at: $0).id == scanned.id } ?? positions.first
            let earlier = anchor.map { group(at: $0) }
            let keep = earlier.map(\.kept) ?? first
            var group = Group(scanGroup: earlier.map { scanned.withID($0.id) } ?? scanned, members: order, kept: keep)
            group.byteSize = page.byteSizes[hash] ?? scannedSizes[hash]
            group.captureDates = fingerprints.compactMapValues(\.captureTime)
            var parts = group.parts(by: fingerprints) { groupPositions[$0] != nil || used.contains($0) }
            for index in parts.indices {
                parts[index].rank(
                    order, shared: page.shared[hash] ?? [], facts: page.facts[hash] ?? [:],
                    sizes: page.memberByteSizes[hash] ?? [:])
            }
            for index in parts.indices {
                if let chosen = existing.first(where: { $0.keepsChoice(in: parts[index].scanGroup) }) {
                    parts[index].kept = chosen.kept
                    parts[index].isKeptChosen = true
                }
            }
            let isUnchanged =
                parts.count == existing.count
                && existing.allSatisfy { old in
                    parts.contains { part in
                        Set(part.members) == Set(old.members)
                            && (old.scanGroup.fingerprint ?? part.scanGroup.fingerprint) == part.scanGroup.fingerprint
                    }
                }
            guard !isUnchanged else { continue }
            used.formUnion(parts.map(\.id))
            if let anchor {
                for position in positions { replacements[position] = position == anchor ? parts : [] }
                if parts.isEmpty { checkedNonDuplicates += 1 }
            } else {
                if !parts.isEmpty { checkedNonDuplicates = max(0, checkedNonDuplicates - 1) }
                added += parts
            }
        }
        publishGroupChanges(replacements, appending: added)
        updateDifferingGroups(for: Set(page.fingerprints.keys))
    }

    /// Hides `suggestion` until the group changes or a fresh read clears its refusal.
    private func refuse(
        _ suggestion: KeepSuggestion, because reason: ExactDuplicateKeepReason?, item: (PhotoUID) -> PhotoItem?,
        requiresFreshEligibility: Bool = false
    ) {
        // A refused choice of the person says nothing about the preselected copy of the group.
        guard !suggestion.givesUpDetails || keepChoices[suggestion.groupID] == nil else { return }
        invalidateKeepSuggestions(for: [suggestion.groupID])
        refusedKeepSuggestions[suggestion.groupID] = RefusedKeep(
            suggestion: suggestion, copies: copyStates(of: suggestion, item: item), reason: reason,
            requiresFreshEligibility: requiresFreshEligibility || reason != nil)
    }

    private func refusal(of suggestion: KeepSuggestion, item: (PhotoUID) -> PhotoItem?) -> KeepSuggestionAbsence? {
        guard let refusal = refusedKeepSuggestions[suggestion.groupID],
            refusal.suggestion.members == suggestion.members,
            refusal.requiresFreshEligibility
                || (refusal.suggestion == suggestion
                    && refusal.copies == copyStates(of: suggestion, item: item))
        else { return nil }
        return .refused(refusal.reason)
    }

    /// Why `group` of `list` has no copy to keep. Nil when it has one, and in every list but `keepSuggestionList`.
    public func keepAbsence(
        of group: ExactDuplicateReviewGroup, in list: ExactDuplicateReviewList, item: (PhotoUID) -> PhotoItem?
    ) -> KeepSuggestionAbsence? {
        guard list == Self.keepSuggestionList else { return nil }
        if let suggestion = preselection(of: group, in: list, item: item) { return refusal(of: suggestion, item: item) }
        guard case .noSuggestion(let absence) = keepDecision(of: group, in: list, item: item) else { return nil }
        return absence
    }

    /// The one short sentence below a group of `list` that has no copy to keep, which says why. Nil when the group
    /// has a suggestion.
    public func keepAbsenceLine(
        of group: ExactDuplicateReviewGroup, in list: ExactDuplicateReviewList, item: (PhotoUID) -> PhotoItem?
    ) -> String? {
        keepAbsence(of: group, in: list, item: item).map { Self.sentence(for: $0, copies: group.members.count) }
    }

    /// The one short sentence for `absence`, below a group and in the result of a confirmation. `copies` is the number
    /// of copies that it speaks about.
    static func sentence(for absence: KeepSuggestionAbsence, copies: Int) -> String {
        switch absence {
        case .detailsUnknown: L10n.string("duplicates.keep_none_unknown_details")
        case .refused(.shared): L10n.string("duplicates.keep_none_shared")
        case .refused(.relatedFileWithoutTwin): L10n.string("duplicates.keep_none_related_file")
        case .refused(.unreadable): L10n.string("duplicates.keep_none_unreadable")
        case .refused(.neededByLocalSource): L10n.string("duplicates.keep_none_needed_here")
        // The sentences of the merge name no single copy, so they fit a whole group.
        case .refused(let reason?)
        where [.pendingEditReplacement, .waitingForWiFi, .deviceStorageFull, .protonStorageFull].contains(reason):
            ExactDuplicateMergeNotice.keptDuplicates(count: 1, reason: reason).message
        case .refused:
            copies == 1
                ? L10n.string("duplicates.kept_reason_copy_failed") : L10n.string("duplicates.keep_none_refused")
        }
    }

    /// The spoken label of the circle that marks `member` as the copy to keep.
    public static func keepLabel(of member: PhotoUID, in members: [PhotoUID]) -> String {
        spokenLabel([L10n.string("duplicates.keep_this_copy"), positionLabel(of: member, in: members)])
    }

    /// The spoken label of the button that keeps the suggested copy of `suggestion`: its action and the position
    /// of the suggested copy in its group, so each button of the list says which group it acts on.
    public static func keepButtonAccessibilityLabel(for suggestion: KeepSuggestion) -> String {
        spokenLabel([
            keepButtonTitle(for: suggestion), positionLabel(of: suggestion.keep, in: suggestion.members),
        ])
    }

    /// The title of the button that keeps the copy of `suggestion`.
    public static func keepButtonTitle(for suggestion: KeepSuggestion) -> String {
        suggestion.givesUpDetails
            ? L10n.string("duplicates.keep_this_copy") : L10n.string("duplicates.keep_suggested")
    }

    /// The message of the confirmation of one group: the shown copy stays, and what moves.
    public func keepConfirmationMessage(for suggestion: KeepSuggestion) -> String {
        guard !suggestion.givesUpDetails else { return L10n.string("duplicates.keep_chosen_message") }
        return L10n.string("duplicates.keep_suggested_message \(suggestion.members.count - 1)")
    }

    /// The summary of the confirmation of `suggestions`: how many copies stay, and how many move to Recently Deleted. The
    /// screen reads it once when it opens the confirmation, so the numbers stay as the person read them.
    public static func keepAllSummary(of suggestions: [KeepSuggestion]) -> String {
        let moved = suggestions.reduce(0) { $0 + $1.members.count - 1 }
        return L10n.string("duplicates.keep_suggested_all_stay \(suggestions.count)") + " "
            + L10n.string("duplicates.keep_suggested_all_move \(moved)")
    }

    /// The title and the text of the explanation beside `copyCountText`.
    public var infoTitle: String { L10n.string("duplicates.info_title") }
    public var infoMessage: String { L10n.string("duplicates.info_message") }

    /// The photos that Merge All moves to Recently Deleted.
    public var duplicateCount: Int { groupTotals.copies - groupTotals.groups }

    private var hasCheckedGroups: Bool {
        !hasInvalidatedGroups && groupTotals.groups > 0 && groupTotals.unranked == 0
    }

    /// The count for the Duplicates entry. Nil until every remaining group passed the metadata check, or if empty.
    public var knownDuplicateCount: Int? {
        hasCheckedGroups ? duplicateCount : nil
    }

    public var canMerge: Bool {
        !isRetired && !isMerging && !isConfirmingKeepSuggestions && !isCheckingGroups && reviewProgress == nil
            && !hasInvalidatedGroups && phase != .loading && !groups.isEmpty
    }

    public var canMergeAll: Bool { canMerge && groupTotals.mergeAllGroups > 0 }

    public var mergeAllTitle: String {
        hasCheckedGroups
            ? L10n.string("duplicates.merge_all_title \(groupTotals.mergeAllCopies)")
            : L10n.string("duplicates.merge_all_title_unchecked")
    }
    public var mergeAllMessage: String {
        hasCheckedGroups
            ? L10n.string("duplicates.merge_all_message \(groupTotals.mergeAllCopies - groupTotals.mergeAllGroups)")
            : L10n.string("duplicates.merge_all_message_unchecked")
    }
    /// The short confirming button of the Merge All dialog; the title carries the count.
    public var mergeAllConfirmTitle: String { mergeTitle }

    /// The group with `id`. Nil after a merge removed it.
    public func group(withID id: String) -> Group? { groups.first { $0.id == id } }

    // MARK: - The viewer of a group

    /// The group that holds `member` now. A group can split while the viewer shows one of its photos, so every action
    /// of the viewer finds the group of the photo on screen when the person taps it.
    public func group(containing member: PhotoUID) -> Group? {
        groups.first { $0.members.contains(member) }
    }

    /// The title of the action that keeps `member`: "Keep This Copy", or "Kept" when a merge keeps it already.
    public func keepTitle(for member: PhotoUID) -> String {
        group(containing: member)?.keepTitle(for: member) ?? L10n.string("duplicates.keep_this_copy")
    }

    /// The symbol of the action that keeps `member`: a filled checkmark once a merge keeps it.
    public func keepSymbol(for member: PhotoUID) -> String {
        group(containing: member)?.kept == member ? "checkmark.circle.fill" : "checkmark.circle"
    }

    /// The person can keep `member` instead: it is in a group, not kept yet, and no merge runs.
    public func canKeep(_ member: PhotoUID) -> Bool {
        guard !isMerging, let group = group(containing: member) else { return false }
        return group.kept != member
    }

    /// Keeps `member` instead of the photo shown as kept in its group.
    public func keep(_ member: PhotoUID) {
        guard let groupID = group(containing: member)?.id else { return }
        keep(member, inGroup: groupID)
    }

    /// The title and the symbol of the action that merges a group.
    public var mergeTitle: String { L10n.string("duplicates.merge") }
    public var mergeSymbol: String { "arrow.triangle.merge" }

    /// The group of `member` can be merged now: the photo is still in a group, and no merge or load runs.
    public func canMerge(containing member: PhotoUID) -> Bool {
        canMerge && group(containing: member) != nil
    }

    /// Merges the group that holds `member` now, with the photo shown as kept.
    public func merge(containing member: PhotoUID) async {
        guard let groupID = group(containing: member)?.id else { return }
        await merge(groupID: groupID)
    }

    /// The photos to show in the viewer when the person opens `member`: the members of its group that `item` finds,
    /// in the order of the group, and the position of `member` among them. Nil while `item` does not find `member`,
    /// for example right after launch before the library shows it.
    public func viewerItems(
        opening member: PhotoUID, inGroup groupID: String, item: (PhotoUID) -> PhotoItem?
    ) -> (items: [PhotoItem], index: Int)? {
        group(withID: groupID).flatMap { Self.viewerItems(opening: member, among: $0.members, item: item) }
    }

    /// The photos to show in the viewer when the person opens `member` of group `groupID` of `list`, as
    /// `viewerItems(opening:inGroup:item:)` finds them. The viewer offers no merge for them.
    public func viewerItems(
        opening member: PhotoUID, in list: ExactDuplicateReviewList, groupID: String, item: (PhotoUID) -> PhotoItem?
    ) -> (items: [PhotoItem], index: Int)? {
        reviewGroup(list, id: groupID).flatMap { Self.viewerItems(opening: member, among: $0.members, item: item) }
    }

    private static func viewerItems(
        opening member: PhotoUID, among members: [PhotoUID], item: (PhotoUID) -> PhotoItem?
    ) -> (items: [PhotoItem], index: Int)? {
        guard members.contains(member) else { return nil }
        let items = members.compactMap(item)
        guard let index = items.firstIndex(where: { $0.uid == member }) else { return nil }
        return (items, index)
    }

    /// The person moved photos to Recently Deleted elsewhere, for example in the viewer. They leave their groups at
    /// once; a group with fewer than two copies left leaves the list, and a trashed checked copy hands the checkmark
    /// to the next copy.
    public func didTrashElsewhere(_ uids: [PhotoUID]) {
        let trashed = Set(uids)
        let hashes = Set(trashed.flatMap { scannedHashesByMember[$0] ?? [] })
        var replacements: [GroupPosition: [Group]] = [:]
        for slot in hashes.flatMap({ groupSlotsByHash[$0] ?? [] }) {
            for (offset, original) in groupSlots[slot].enumerated()
            where original.members.contains(where: trashed.contains) {
                var group = original
                let keptLeft = trashed.contains(group.kept)
                let remains = group.remove(uids, keptReason: group.keptReason)
                if keptLeft { group.isKeptChosen = false }
                replacements[GroupPosition(slot: slot, offset: offset)] = remains ? [group] : []
            }
        }
        publishGroupChanges(replacements)
        leaveDerivedLists(trashed)
    }

    /// Checks the library for different files that are possibly the same photo, by `policy`. The copies of the
    /// groups of the last scan after their first copy count as one file. A check that cannot read the library keeps
    /// the last groups and sets `possibleCheckFailed`; a cancelled check keeps them, too. A copy that leaves the library
    /// during the check is not listed. With `picture`, the groups show later, once their pictures are compared. A newer
    /// check or load ends that comparison.
    public func checkPossibleDuplicates(policy: PossibleDuplicatePolicy) async {
        guard !isRetired, !isCheckingPossibleDuplicates else { return }
        stopPictureCheck()
        isCheckingPossibleDuplicates = true
        trashedDuringPossibleCheck = []
        defer { isCheckingPossibleDuplicates = false }
        let scan = await finder.possibleDuplicates(excluding: scannedGroups, policy: policy)
        // A cancelled check may have read only a part of the candidates.
        guard !Task.isCancelled else { return }
        guard let scan else {
            possibleCheckFailed = true
            return
        }
        possibleCheckFailed = false
        guard let picture else { return show(scan.groups, of: scan, by: policy) }
        pictureCheck = Task(priority: .utility) { [weak self] in
            let groups = await policy.groupsOfSamePictures(in: scan, picture: picture)
            guard !Task.isCancelled else { return }
            self?.show(groups, of: scan, by: policy)
        }
    }

    private func show(
        _ groups: [PossibleDuplicateGroup], of scan: PossibleDuplicateScan, by policy: PossibleDuplicatePolicy
    ) {
        pictureCheck = nil
        possiblePolicy = policy
        possibleFingerprints = scan.fingerprints
        possibleSizes = scan.byteSizes
        possibleGroups = groups
        showPossibleGroups()
        leavePossibleGroups(trashedDuringPossibleCheck)
    }

    private func stopPictureCheck() {
        pictureCheck?.cancel()
        pictureCheck = nil
    }

    /// Reads the groups, then ranks the first two pages, or every page for an open screen, and brings the content
    /// index up to date at the same time. Reads the groups again when the index changed. A choice of the person and
    /// the ranking of a group with the same members stay. A load reads groups with a refused keep again.
    public func load(checkAllGroups: Bool = false) async {
        guard !isRetired else { return }
        if checkAllGroups {
            checksAllGroups = true
            hasOpenedScreen = true
        }
        guard !isMerging else { return }
        rankingFailed = false
        stopPictureCheck()
        loadGeneration += 1
        let generation = loadGeneration
        defer { if generation == loadGeneration, ranking == nil { isCheckingGroups = false } }
        phase = .loading
        restartedAfterInterruption = false
        checkInterrupted = false
        rescanAfterMerge = false
        stopRanking()
        freshlyRankedGroups.removeAll()
        isCheckingGroups = checksAllGroups
        reviewProgress = nil
        rankedGroups = 0
        rankingFraction = 0
        guard await scan(generation: generation) else { return }
        let unread = groupsWithoutStoredFields.count
        if unread > 0 { reviewProgress = ExactDuplicateScanProgress(completed: 0, total: unread) }
        async let ranked: Void = rank(around: 0)
        async let built: Void = buildAndRescan(generation: generation)
        _ = await (ranked, built)
        // A copy that leaves the library during the check voids the pages that are still to come, so the rest runs again.
        var revision: UInt64
        repeat {
            revision = scanRevision
            await refreshKeepRefusals(generation: generation)
        } while revision != scanRevision && generation == loadGeneration && !Task.isCancelled
        if generation == loadGeneration { reviewProgress = nil }
        // An open screen checks for possibly identical photos once the identical copies are known.
        if checksAllGroups, let possibleDuplicatePolicy, generation == loadGeneration, !Task.isCancelled {
            await checkPossibleDuplicates(policy: possibleDuplicatePolicy)
        }
    }

    /// The groups that `keepSuggestionList` shows from saved details, which do not hold what the preselection needs.
    private var groupsWithoutStoredFields: Set<String> {
        Set(
            differingByHash.values.lazy.filter { group in
                group.members.count - 1 <= ExactDuplicateFinder.maximumTrashRequestSize
                    && group.members.contains(where: { self.knownStoredDetails[$0] == nil })
            }.map(\.id))
    }

    /// Refreshes known sharing and categories when this load reused an earlier ranking.
    private func refreshKeepRefusals(generation: Int) async {
        guard !isRetired, !isMerging, generation == loadGeneration, !Task.isCancelled else { return }
        let refusedIDs = Set(refusedKeepSuggestions.keys)
        let membersToRecheck = sharedReviewMembers.union(checkedRawTagMembers)
        let missingFields = groupsWithoutStoredFields
        guard !refusedIDs.isEmpty || !membersToRecheck.isEmpty || !missingFields.isEmpty else { return }
        let groups = scannedGroups.lazy.filter {
            self.freshlyRankedGroups[$0.id] != $0.members
                && (refusedIDs.contains($0.id) || missingFields.contains($0.id)
                    || $0.members.contains(where: membersToRecheck.contains))
        }
        let requested = Array(groups.prefix(checksAllGroups ? scannedByHash.count : 2 * Self.rankingPageSize))
        let revision = scanRevision
        if !requested.isEmpty {
            if reviewProgress == nil { rankingFraction = 0 }
            reviewProgress = ExactDuplicateScanProgress(completed: 0, total: requested.count)
            await finder.rankMembers(of: requested) { [weak self] page in
                await self?.takeRefreshedRefusals(page, generation: generation, revision: revision)
            }
        }
        guard !refusedIDs.isEmpty, let items = await finder.currentKeepSuggestionItems(),
            !isRetired, !isMerging, generation == loadGeneration, !Task.isCancelled
        else { return }
        let byID = Dictionary(items.map { ($0.uid, $0) }, uniquingKeysWith: { first, _ in first })
        for id in refusedIDs {
            guard let refusal = refusedKeepSuggestions[id],
                let current = reviewGroup(.differing, id: id), current.members == refusal.suggestion.members,
                let scanned = scannedByHash[id], Set(scanned.members) == Set(current.members),
                freshlyRankedGroups[id] == scanned.members,
                let suggestion = preselection(of: current, in: .differing, item: { byID[$0] }),
                let fingerprint = reviewFingerprint(of: suggestion.keep)
            else { continue }
            let request = Self.request(for: suggestion, in: scanned, fingerprint: fingerprint)
            let eligible = await finder.canRetryKeepSuggestion(request)
            guard !isRetired, !isMerging, generation == loadGeneration, !Task.isCancelled else { return }
            if eligible, refusedKeepSuggestions[id] == refusal, reviewGroup(.differing, id: id) == current {
                refusedKeepSuggestions[id] = nil
                invalidateKeepSuggestions(for: [id])
            }
        }
    }

    private func takeRefreshedRefusals(_ page: ExactDuplicateRankingPage, generation: Int, revision: UInt64) {
        if generation == loadGeneration, let progress = reviewProgress {
            reviewProgress = ExactDuplicateScanProgress(
                completed: min(progress.completed + page.groupCount, progress.total), total: progress.total)
            rankingFraction = max(rankingFraction, checkedFraction ?? 0)
        }
        guard !isRetired, !isMerging, generation == loadGeneration, revision == scanRevision, !Task.isCancelled
        else { return }
        takeFreshFingerprints(page, revision: revision)
        for id in page.fingerprints.keys { noteFreshRanking(page, id: id, hash: id) }
    }

    private func noteFreshRanking(_ page: ExactDuplicateRankingPage, id: String, hash: String) {
        guard let scanned = scannedByHash[hash], let fingerprints = page.fingerprints[id],
            let facts = page.facts[id], let stored = page.storedDetails[id],
            scanned.members.allSatisfy({ fingerprints[$0] != nil && facts[$0] != nil && stored[$0] != nil })
        else { return }
        freshlyRankedGroups[hash] = scanned.members
    }

    /// The screen shows the group. After a short pause without another group shown, ranks the pages of the first and
    /// of the last group shown since the last pause, each with the page after it, unless they are ranked. A list that
    /// shows many sections at once, as on macOS, ranks around those two only.
    public func groupAppeared(_ groupID: String) {
        appearedGroupIDs.insert(groupID)
        appearances &+= 1
        guard appearanceFollower == nil else { return }
        appearanceFollower = Task { [weak self] in await self?.followAppearances() }
    }

    private func followAppearances() async {
        var seen: Int?
        while seen != appearances {
            seen = appearances
            try? await Task.sleep(for: Self.appearancePause)
            // A load stopped this follower and may have started the next one.
            if Task.isCancelled { return }
        }
        appearanceFollower = nil
        let shown = groups.indices.filter { appearedGroupIDs.contains(groups[$0].id) }
        appearedGroupIDs = []
        guard let first = shown.first, let last = shown.last else { return }
        _ = requestRanking(around: [first, last])
    }

    /// The screen went away. Stops its metadata check and appearance follower; a merge keeps running.
    public func screenDisappeared() {
        checksAllGroups = false
        isCheckingGroups = false
        stopPictureCheck()
        stopFollowingAppearances()
        rankingPublication.cancel(ranking, token: rankingWorkerToken)
    }

    private func stopFollowingAppearances() {
        appearanceFollower?.cancel()
        appearanceFollower = nil
        appearedGroupIDs = []
    }

    /// Reads the groups and shows them in the fallback order. A group with the same members keeps its ranking and the
    /// choice of the person. False when the read failed or a newer load replaced this one.
    private func scan(generation: Int) async -> Bool {
        let report: @Sendable (ExactDuplicateScanProgress) async -> Void = { [weak self] progress in
            await self?.showScan(progress, generation: generation)
        }
        var published = false
        defer {
            if generation == loadGeneration {
                scanProgress = nil
                if !published, ranking == nil { isCheckingGroups = false }
            }
        }
        do {
            let scan = try await finder.duplicateGroups(progress: report)
            let fallback = await finder.fallbackMembers(of: scan.groups)
            let dates = await finder.captureDates(of: scan.groups.flatMap(\.members))
            // A merge read other details than the saved ones, so only a new read counts for these copies.
            let stored = await finder.storedFingerprints(of: scan.groups).filter { !outdatedMembers.contains($0.key) }
            guard generation == loadGeneration, !isMerging else { return false }
            if let epoch = scan.groups.first?.hashKeyEpoch,
                let earlierEpoch = orderedScannedHashes.first.flatMap({ scannedByHash[$0]?.hashKeyEpoch }),
                epoch != earlierEpoch
            {
                knownFingerprints.removeAll()
                knownStoredDetails.removeAll()
                checkedRawTagMembers.removeAll()
                rawReviewTags.removeAll()
                sharedReviewMembers.removeAll()
                reviewFacts.removeAll()
                freshlyRankedGroups.removeAll()
                refusedKeepSuggestions.removeAll()
            }
            // Prefer a fresh ranking to the fingerprints that an earlier launch saved.
            let known = stored.merging(knownFingerprints) { _, read in read }
            let earlier = Dictionary(groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let earlierByHash = Dictionary(grouping: groups, by: \.scanGroup.contentHash)
            var shown: [Group] = []
            shown.reserveCapacity(scan.groups.count)
            var usedIDs: Set<String> = []
            var nonDuplicates = 0
            for scanned in scan.groups {
                let order = fallback[scanned.id] ?? scanned.members
                let parts = knownParts(of: scanned, known: known, earlier: earlier, avoiding: usedIDs)
                if parts.isEmpty { nonDuplicates += 1 }
                for part in parts {
                    let groupDates = Dictionary(
                        part.members.compactMap { member in dates[member].map { (member, $0) } },
                        uniquingKeysWith: { first, _ in first })
                    let size = scan.byteSizes[part.contentHash]
                    // A group keeps its ranking and the person's choice while its members and metadata stay, also when
                    // another part of its bytes took its place meanwhile, for example after that part merged.
                    let isSame = { (earlier: Group) in
                        earlier.scanGroup.hashKeyEpoch == part.hashKeyEpoch && Set(earlier.members) == Set(part.members)
                            && earlier.scanGroup.fingerprint == part.fingerprint
                    }
                    let same =
                        earlier[part.id].flatMap { isSame($0) ? $0 : nil }
                        ?? earlierByHash[part.contentHash]?.first(where: isSame)
                    let group = Self.unique(part, preferring: same?.id ?? part.id, used: &usedIDs)
                    if let same {
                        var kept = same
                        kept.scanGroup = group
                        kept.byteSize = size ?? same.byteSize
                        kept.captureDates.merge(groupDates) { _, new in new }
                        shown.append(kept)
                        continue
                    }
                    let members =
                        group.members.count == order.count ? order : order.filter(Set(group.members).contains)
                    let choice = earlier[group.id].flatMap { $0.keepsChoice(in: group) ? $0.kept : nil }
                    var new = Group(scanGroup: group, members: members, kept: choice ?? members[0])
                    new.isKeptChosen = choice != nil
                    new.byteSize = size ?? earlier[group.id]?.byteSize
                    new.captureDates = groupDates
                    shown.append(new)
                }
            }
            groups = shown
            if scannedGroups != scan.groups { scanRevision &+= 1 }
            orderedScannedHashes = scan.groups.map(\.contentHash)
            scannedByHash = Dictionary(
                scan.groups.map { ($0.contentHash, $0) }, uniquingKeysWith: { first, _ in first })
            scannedOrder = Dictionary(
                orderedScannedHashes.enumerated().map { ($0.element, $0.offset) },
                uniquingKeysWith: { first, _ in first })
            scannedHashesByMember = [:]
            for group in scan.groups {
                for member in group.members { scannedHashesByMember[member, default: []].insert(group.contentHash) }
            }
            scannedSizes = scan.byteSizes
            storedFingerprints = stored
            pruneScannedMetadata()
            showDifferingGroups()
            checkedNonDuplicates = nonDuplicates
            // A hash whose members changed needs another verdict, even if it was checked before this rescan.
            rankingRequested.formIntersection(Set(rankingQueue).union(shown.filter(\.isRanked).map(\.id)))
            hasInvalidatedGroups = false
            coverage = scan.coverage
            phase = .loaded
            // A background rescan keeps the checked list until it actually finds candidates that need checking.
            isCheckingGroups = checksAllGroups && (ranking != nil || shown.contains { !$0.isRanked })
            published = true
            return true
        } catch {
            guard generation == loadGeneration else { return false }
            isCheckingGroups = checksAllGroups && ranking != nil
            phase = .failed
            return false
        }
    }

    /// The parts of a scanned group by the metadata that a ranking read already, so a screen that opens again reads
    /// nothing for them. The whole group while the metadata of a member are unknown.
    private func knownParts(
        of scanned: ExactDuplicateGroup, known: [PhotoUID: ExactDuplicateFingerprint], earlier: [String: Group],
        avoiding used: Set<String>
    ) -> [ExactDuplicateGroup] {
        guard !known.isEmpty, scanned.members.allSatisfy({ known[$0] != nil }) else {
            return [scanned]
        }
        return scanned.split(by: known, keepingIDWith: earlier[scanned.id]?.kept, avoiding: used)
    }

    /// `group` under `preferred`, else under its own ID, else under an ID from its first member, whichever no group in
    /// `used` has. Adds the ID to `used`.
    private static func unique(
        _ group: ExactDuplicateGroup, preferring preferred: String, used: inout Set<String>
    ) -> ExactDuplicateGroup {
        let id = [preferred, group.id].first { !used.contains($0) } ?? "\(group.id)#\(group.members[0].nodeID)"
        used.insert(id)
        return id == group.id ? group : group.withID(id)
    }

    private func showScan(_ progress: ExactDuplicateScanProgress, generation: Int) {
        guard generation == loadGeneration, phase == .loading else { return }
        scanProgress = progress
    }

    /// Ranks the page of the group at `index` and the page after it, and waits for that ranking.
    private func rank(around index: Int) async {
        guard let task = requestRanking(around: [index]) else { return }
        let publication = rankingPublication
        let token = rankingWorkerToken
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            publication.cancel(task, token: token)
        }
    }

    /// Queues the unranked groups of two pages from the page of each of `indices`. Returns the ranking that reads them.
    private func requestRanking(around indices: [Int]) -> Task<Void, Never>? {
        guard !isRetired, !hasOpenedScreen || checksAllGroups else { return nil }
        let size = Self.rankingPageSize
        // The screen checks every page without needing an unchecked row to appear. The existing worker still
        // reads one page at a time, with the finder's unchanged concurrency.
        let pages = checksAllGroups ? Array(stride(from: 0, to: groups.count, by: 2 * size)) : indices
        var wanted: [String] = []
        var wantedIDs: Set<String> = []
        for index in pages {
            let start = index / size * size
            for group in groups[start..<min(start + 2 * size, groups.count)]
            where !group.isRanked && !rankingRequested.contains(group.id) && wantedIDs.insert(group.id).inserted {
                wanted.append(group.id)
            }
        }
        guard !wanted.isEmpty else {
            if ranking == nil { isCheckingGroups = false }
            return ranking
        }
        rankingRequested.formUnion(wanted)
        rankingQueue += wanted
        // The oldest queued groups give way, never those of this request; the screen requests them again when it
        // shows them again.
        let kept = checksAllGroups ? rankingQueue.count : max(Self.maximumQueuedPages * size, wanted.count)
        let dropped = rankingQueue.prefix(max(0, rankingQueue.count - kept))
        rankingRequested.subtract(dropped)
        rankingQueue.removeFirst(dropped.count)
        if let ranking {
            if rankingToken == rankingWorkerToken, let progress = rankingProgress {
                rankingProgress = ExactDuplicateScanProgress(
                    completed: progress.completed, total: progress.total + wanted.count - dropped.count)
            }
            return ranking
        }
        let token = UUID()
        rankingWorkerToken = token
        rankingTaskToken = token
        // During a merge its own progress row stays; the scroll ranking runs without one.
        if !isMerging {
            rankingToken = token
            // Freeze the workload before splitting or dropping groups. Each attempted candidate counts once,
            // including unreadable candidates; disappearing groups cannot move progress backwards.
            // The groups that `reviewProgress` counts are still to be read.
            let checked =
                checksAllGroups
                ? max(0, groups.filter(\.isRanked).count + checkedNonDuplicates - (reviewProgress?.total ?? 0)) : 0
            rankingFraction = 0
            rankingProgress = ExactDuplicateScanProgress(completed: checked, total: checked + wanted.count)
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.drainRankingQueue(token: token)
        }
        ranking = task
        return task
    }

    /// Ranks the queued groups page by page until the queue is empty or the ranking is cancelled.
    private func drainRankingQueue(token: UUID) async {
        let finder = finder
        while !Task.isCancelled, !rankingQueue.isEmpty {
            let ids = Array(rankingQueue.prefix(Self.rankingPageSize))
            rankingQueue.removeFirst(ids.count)
            let page = ids.compactMap { id -> ExactDuplicateGroup? in
                guard let position = groupPositions[id] else { return nil }
                let current = group(at: position)
                return current.isRanked ? nil : current.scanGroup
            }
            if page.count < ids.count {
                apply(
                    ExactDuplicateRankingPage(members: [:], groupCount: ids.count - page.count), token: token,
                    revision: scanRevision)
            }
            guard !page.isEmpty else { continue }
            let revision = scanRevision
            let apply: @Sendable (ExactDuplicateRankingPage) async -> Void = { [weak self] ranked in
                await self?.apply(ranked, token: token, revision: revision)
            }
            await finder.rankMembers(of: page, ranked: apply)
            if revision != scanRevision, rankingPublication.owns(token) {
                let queued = Set(rankingQueue)
                for id in ids where !queued.contains(id) {
                    guard let position = groupPositions[id], !group(at: position).isRanked else { continue }
                    rankingRequested.insert(id)
                    rankingQueue.append(id)
                }
            }
        }
        guard rankingTaskToken == token else { return }
        if Task.isCancelled {
            // A closed screen stops the ranking. Groups that it did not rank can be requested again.
            let ranked = Set(groups.filter(\.isRanked).map(\.id))
            rankingRequested.formIntersection(ranked)
        }
        if !Task.isCancelled {
            rankingFailed = groups.contains { !$0.isRanked && rankingRequested.contains($0.id) }
        }
        ranking = nil
        rankingQueue = []
        rankingWorkerToken = nil
        rankingTaskToken = nil
        isCheckingGroups = false
        if rankingToken == token {
            rankedGroups = rankingProgress?.total ?? 0
            rankingProgress = nil
        }
    }

    /// Stops the ranking. A group that it did not read can be requested again.
    private func stopRanking() {
        isCheckingGroups = false
        stopFollowingAppearances()
        rankingPublication.cancel(ranking, token: rankingWorkerToken)
        ranking = nil
        rankingQueue = []
        rankingRequested = []
        rankingWorkerToken = nil
        rankingTaskToken = nil
        rankingToken = UUID()
        rankingProgress = nil
    }

    /// Takes the ranked order, the size, and the metadata of each group in `page`. Only copies with equal metadata
    /// stay one group: a group splits in place, and leaves when no two copies match. The part with the photo shown
    /// as kept keeps the group's ID and the person's choice. Only active rankings can publish a page.
    private func apply(_ page: ExactDuplicateRankingPage, token: UUID, revision: UInt64) {
        if page.connectionLost, token == mergeRankingToken { mergeRankingLostConnection = true }
        guard rankingPublication.owns(token), revision == scanRevision else { return }
        rememberReviewTags(page)
        if token == rankingToken || token == mergeRankingToken, let progress = rankingProgress {
            rankingProgress = ExactDuplicateScanProgress(
                completed: min(progress.completed + page.groupCount, progress.total), total: progress.total)
            // An index rescan can add work to this worker; hold its displayed percentage until it catches up.
            if !isRankingForMerge { rankingFraction = max(rankingFraction, checkedFraction ?? 0) }
        }
        var replacements: [GroupPosition: [Group]] = [:]
        var affectedHashes: Set<String> = []
        var additionalIDs: Set<String> = []
        for (id, size) in page.byteSizes {
            guard let index = groupPositions[id] else { continue }
            var group = group(at: index)
            guard group.byteSize == nil else { continue }
            group.byteSize = size
            replacements[index] = [group]
        }
        for (id, order) in page.members {
            // Without the metadata of its copies, the group stays whole and unranked, so no merge takes it.
            guard let index = groupPositions[id], let fingerprints = page.fingerprints[id] else { continue }
            let group = replacements[index]?.first ?? group(at: index)
            let shownKept = group.kept
            remember(
                fingerprints, storedDetails: page.storedDetails[id] ?? [:], facts: page.facts[id] ?? [:],
                shared: page.shared[id] ?? [])
            let hash = group.scanGroup.contentHash
            noteFreshRanking(page, id: id, hash: hash)
            affectedHashes.insert(hash)
            var parts = group.parts(by: fingerprints) { groupPositions[$0] != nil || additionalIDs.contains($0) }
            additionalIDs.formUnion(parts.map(\.id))
            for position in parts.indices {
                let showsKept = parts[position].kept == shownKept
                parts[position].rank(
                    order, shared: page.shared[id] ?? [], facts: page.facts[id] ?? [:],
                    sizes: page.memberByteSizes[id] ?? [:])
                if showsKept, mergingGroupIDs.contains(parts[position].id) { parts[position].kept = shownKept }
            }
            replacements[index] = parts
        }
        publishGroupChanges(replacements)
        updateDifferingGroups(for: affectedHashes)
    }

    private func rememberReviewTags(_ page: ExactDuplicateRankingPage) {
        guard !page.checkedRawTagMembers.isEmpty else { return }
        invalidateKeepSuggestions(for: Set(page.checkedRawTagMembers.flatMap { scannedHashesByMember[$0] ?? [] }))
        checkedRawTagMembers.formUnion(page.checkedRawTagMembers)
        for member in page.checkedRawTagMembers { rawReviewTags[member] = page.rawTags[member] }
    }

    private func remember(
        _ fingerprints: [PhotoUID: ExactDuplicateFingerprint], storedDetails: [PhotoUID: Set<StoredDetail>],
        facts: [PhotoUID: ExactDuplicateKeepFacts], shared: Set<PhotoUID>
    ) {
        knownFingerprints.merge(fingerprints) { _, fresh in fresh }
        for member in fingerprints.keys {
            knownStoredDetails[member] = storedDetails[member]
            if let fact = facts[member] {
                reviewFacts[member] = fact
                if fact.isShared || fact.isInSharedAlbum {
                    sharedReviewMembers.insert(member)
                } else {
                    sharedReviewMembers.remove(member)
                }
            }
        }
        sharedReviewMembers.formUnion(shared)
    }

    private func pruneScannedMetadata() {
        let members = Set(scannedGroups.flatMap(\.members))
        knownFingerprints = knownFingerprints.filter { members.contains($0.key) }
        storedFingerprints = storedFingerprints.filter { members.contains($0.key) }
        knownStoredDetails = knownStoredDetails.filter { members.contains($0.key) }
        rawReviewTags = rawReviewTags.filter { members.contains($0.key) }
        sharedReviewMembers.formIntersection(members)
        reviewFacts = reviewFacts.filter { members.contains($0.key) }
        checkedRawTagMembers.formIntersection(members)
        keepChoices = keepChoices.filter { members.contains($0.value.keep) }
        freshlyRankedGroups = freshlyRankedGroups.filter { scannedByHash[$0.key]?.members == $0.value }
        refusedKeepSuggestions = refusedKeepSuggestions.filter { id, refusal in
            guard let group = scannedByHash[id] else { return false }
            return Set(group.members) == Set(refusal.suggestion.members)
        }
    }

    /// Rebuilds the differing list after a scan or after copies leave the library.
    private func showDifferingGroups() {
        orderedDifferingGroups = nil
        differingPositions = IndexSet(differingByHash.keys.compactMap { scannedOrder[$0] })
        let hashes = Set(scannedByHash.keys).union(differingByHash.keys)
        updateDifferingGroups(for: hashes)
    }

    /// A ranking page changes only the differing groups whose facts it read.
    private func updateDifferingGroups(for hashes: Set<String>) {
        invalidateKeepSuggestions(for: hashes)
        for hash in hashes {
            #if DEBUG
                onDifferingProjectionProbeForTesting?()
            #endif
            let earlier = differingByHash[hash]
            let scanned = scannedByHash[hash]
            let current = scanned?.differing(fingerprintOf: reviewFingerprint(of:))
            if earlier != current {
                orderedDifferingGroups = nil
                differingByHash[hash] = current
                if let position = scannedOrder[hash] {
                    if current == nil {
                        differingPositions.remove(position)
                    } else {
                        differingPositions.insert(position)
                    }
                }
            }
            let shown = Set(current?.members ?? [])
            for member in earlier?.members ?? [] where !shown.contains(member) { differingSizes[member] = nil }
            for member in shown where differingSizes[member] != scannedSizes[hash] {
                differingSizes[member] = scannedSizes[hash]
            }
            for member in scanned?.members ?? [] where !shown.contains(member) {
                knownStoredDetails[member] = nil
            }
        }
        if differingByHash.isEmpty, keepResultOfList?.list == .differing { keepResultOfList = nil }
    }

    /// Builds the review groups of `possibleGroups`. Different files mostly differ in size, and the size is no detail of
    /// the fingerprint, so a size that differs joins the details that differ.
    private func showPossibleGroups() {
        possibleReviewGroups = possibleGroups.map { group in
            let sizes = Set(group.members.compactMap { possibleSizes[$0] })
            let differences = group.differences + (sizes.count > 1 ? [.fileSize] : [])
            return ExactDuplicateReviewGroup(
                id: group.id, members: group.members,
                differences: ExactDuplicateDetail.allCases.filter(differences.contains))
        }
    }

    /// The copies in `trashed` left the library, so they leave every list that the scans and checks derived, at once.
    private func leaveDerivedLists(_ trashed: Set<PhotoUID>) {
        leaveDifferingGroups(trashed)
        leavePossibleGroups(trashed)
    }

    /// The copies in `trashed` leave the possibly identical photos without a new check. The other copies of a group
    /// form their groups again by the same rule, so a group whose first copy left follows its next copy.
    private func leavePossibleGroups(_ trashed: Set<PhotoUID>) {
        if isCheckingPossibleDuplicates || pictureCheck != nil { trashedDuringPossibleCheck.formUnion(trashed) }
        guard let possiblePolicy, possibleGroups.contains(where: { $0.members.contains(where: trashed.contains) })
        else { return }
        possibleGroups = possiblePolicy.groups(
            of: possibleGroups.map { $0.members.filter { !trashed.contains($0) } }, fingerprints: possibleFingerprints)
        let members = Set(possibleGroups.flatMap(\.members))
        possibleSizes = possibleSizes.filter { members.contains($0.key) }
        possibleFingerprints = possibleFingerprints.filter { members.contains($0.key) }
        showPossibleGroups()
    }

    /// The copies in `trashed` left the library, so they leave the differing copies at once, without a new scan.
    private func leaveDifferingGroups(_ trashed: Set<PhotoUID>) {
        let hashes = Set(trashed.flatMap { scannedHashesByMember[$0] ?? [] })
        guard !hashes.isEmpty else { return }
        scanRevision &+= 1
        for hash in hashes {
            guard let group = scannedByHash[hash] else { continue }
            let remaining = group.members.filter { !trashed.contains($0) }
            scannedByHash[hash] = group.keeping(remaining)
            freshlyRankedGroups[hash] = nil
            refusedKeepSuggestions[hash] = nil
        }
        for member in trashed {
            scannedHashesByMember[member] = nil
            knownFingerprints[member] = nil
            storedFingerprints[member] = nil
            knownStoredDetails[member] = nil
            rawReviewTags[member] = nil
            sharedReviewMembers.remove(member)
            reviewFacts[member] = nil
            checkedRawTagMembers.remove(member)
        }
        updateDifferingGroups(for: hashes)
    }

    private func buildAndRescan(generation: Int) async {
        guard !isRetired, generation == loadGeneration else { return }
        let changed: Bool
        do {
            changed = try await buildIndex()
            buildFailed = false
            checkInterrupted = false
        } catch is CancellationError where !Task.isCancelled {
            // The service stopped the build. Restart once now, or after the active merge.
            guard generation == loadGeneration else { return }
            checkInterrupted = true
            if !isMerging, !restartedAfterInterruption {
                restartedAfterInterruption = true
                await buildAndRescan(generation: generation)
            } else if !isMerging {
                failBuild()
            }
            return
        } catch {
            guard generation == loadGeneration else { return }
            failBuild()
            return
        }
        guard generation == loadGeneration else { return }
        if changed {
            guard !isMerging, await scan(generation: generation) else {
                // A merge holds the list; the groups are read again after it.
                if isMerging { rescanAfterMerge = true }
                return
            }
            await rank(around: 0)
        } else if isMerging {
            return
        } else if case .indexing = coverage {
            // The build finished and left no index: waiting longer cannot help, a retry can.
            buildFailed = true
            if groups.isEmpty { phase = .failed }
        }
    }

    private func failBuild() {
        buildFailed = true
        // Retain shown groups; outside a merge, an empty unfinished library offers Retry instead of waiting.
        if !isMerging, groups.isEmpty, !isComplete { phase = .failed }
    }

    /// Runs the build of the content index, or waits for the build that already runs.
    private func buildIndex() async throws -> Bool {
        if let indexBuild {
            PhotoDiagnostics.shared.increment("duplicates.indexBuildJoined")
            return try await indexBuild.value
        }
        let finder = finder
        let report: @Sendable (UploadRemoteIndexPreparationProgress) async -> Void = { [weak self] progress in
            await self?.show(progress)
        }
        let build = Task { try await finder.prepareIndex(progress: report) }
        indexBuild = build
        checkProgress = .indeterminate
        defer {
            indexBuild = nil
            checkProgress = nil
        }
        return try await build.value
    }

    private func show(_ progress: UploadRemoteIndexPreparationProgress) {
        guard indexBuild != nil, progress.phase != .ready else { return }
        if let total = progress.total, total > 0 {
            checkProgress = .counted(completed: min(progress.completed, total), total: total)
        } else {
            checkProgress = .indeterminate
        }
    }

    private static func photoCount(_ completed: Int, of total: Int) -> String {
        L10n.string("duplicates.checking_progress \(completed.formatted()) \(total.formatted())")
    }

    /// Keeps `uid` instead of the ranked photo when the group is merged.
    public func keep(_ uid: PhotoUID, inGroup groupID: String) {
        guard !isMerging, let index = groups.firstIndex(where: { $0.id == groupID }),
            groups[index].members.contains(uid)
        else { return }
        var group = groups[index]
        group.kept = uid
        group.isKeptChosen = true
        groups[index] = group
    }

    /// Merges one group and keeps the photo that the screen shows as kept, or, in a group that is not ranked yet,
    /// the copy that the rule ranks first. A photo that the screen preselected stays a preselection for the finder,
    /// which keeps it only while it still ranks first.
    public func merge(groupID: String) async {
        guard canMerge, let index = groups.firstIndex(where: { $0.id == groupID }) else { return }
        await merge([groups[index]], all: false)
    }

    /// The copy that the person chose in a group of identical copies, to confirm. Nil while the preselection stands, and
    /// while the details of the copies are unknown.
    public static func chosenKeep(of group: Group) -> KeepSuggestion? {
        guard group.isKeptChosen, let details = group.scanGroup.fingerprint else { return nil }
        return KeepSuggestion(
            groupID: group.id, members: group.members, keep: group.kept,
            shown: group.members.reduce(into: [:]) { $0[$1] = details },
            givenUp: group.memberFacts[group.kept]?.fileLoss?.givenUp ?? [])
    }

    /// Merges the group of `choice` after the person confirmed it. A group that changed since then stays.
    public func merge(confirming choice: KeepSuggestion) async {
        guard canMerge, let group = group(withID: choice.groupID), Self.chosenKeep(of: group) == choice else { return }
        await merge([group], all: false, confirmed: choice)
    }

    /// Merges every group shown, batch by batch, with progress. The screen shows the outcome of each batch before the
    /// next one starts. Stop cancels owned copies and lets the rest of the batch finish. The run also ends after a batch in which no
    /// group merged, for example without a connection. A run does not survive the app: it never resumes after a quit.
    public func mergeAll() async {
        guard canMergeAll else { return }
        await merge(groups.filter(\.joinsMergeAll), all: true)
    }

    /// Ends this account's ownership. Owned copies stop; other batch work joins before ownership ends.
    func retire() {
        isRetired = true
        reviewProgress = nil
        stopPictureCheck()
        mergeRun?.stopCopies()
        // Invalidate suspended reads without cancelling the joined index build.
        loadGeneration += 1
        rescanAfterMerge = false
        stopRanking()
        rankingPublication.cancel(mergeRanking, token: mergeRankingToken)
        stopMergeAll()
    }

    /// Stops owned copies and ranking. Other work in the active batch finishes; no further batch starts.
    public func stopMergeAll() {
        guard canStopMergeAll else { return }
        mergeRun?.stopCopies()
        isStoppingMergeAll = true
        rankingPublication.cancel(mergeRanking, token: mergeRankingToken)
        // A paused run wakes up to stop.
        wakeMergeResumers()
    }

    /// Merge All starts no further batch until `resumeMerging()`, and its ranking stops until then. The pause applies at
    /// once, so a `resumeMerging()` that follows always wins.
    public func pauseMerging() {
        guard isMergingAll else { return }
        isMergePaused = true
        if isMergeBatchRunning { batchOverlappedPause = true }
        if let mergeRanking {
            mergeRankingInterrupted = true
            rankingPublication.cancel(mergeRanking, token: mergeRankingToken)
        }
    }

    /// Returns when no batch of a merge and no stopped ranking runs any more, so the platform can hold the app awake
    /// until then.
    public func runningMergeWorkEnded() async {
        if let mergeRanking { await mergeRanking.value }
        while isMergeBatchRunning {
            await withCheckedContinuation { batchWaiters.append($0) }
        }
    }

    /// Continues a paused Merge All.
    public func resumeMerging() {
        isMergePaused = false
        wakeMergeResumers()
    }

    private func wakeMergeResumers() {
        let resumers = mergeResumers.values
        mergeResumers = [:]
        resumers.forEach { $0.resume() }
    }

    private func waitWhileMergePaused() async {
        while isMergePaused, !isStoppingMergeAll, !Task.isCancelled {
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    guard !Task.isCancelled else {
                        continuation.resume()
                        return
                    }
                    mergeResumers[id] = continuation
                }
            } onCancel: { [weak self] in
                Task { @MainActor [weak self] in
                    // Removal makes cancellation, resume and stop retire this waiter only once.
                    self?.mergeResumers.removeValue(forKey: id)?.resume()
                }
            }
        }
    }

    public func dismissNotice() {
        if mergeNotice == nil, keepFailure != nil {
            dismissKeepResult()
        } else {
            notice = nil
        }
    }

    /// Merges `requested`. Every group reads the metadata of its copies first, because only copies with equal
    /// metadata merge. With `all`, every part of a requested group merges; otherwise a group that split or changed
    /// its kept photo meanwhile stays, so the person sees it first. A group whose metadata could not be read stays,
    /// and the merge reports a failure. A group that was not ranked and whose photo the person did not choose follows
    /// its ranking. With `all`, the groups merge in batches with progress, and the run can stop.
    private func merge(
        _ requested: [Group], all: Bool, onlyRequestedIDs: Bool = false,
        confirmed: KeepSuggestion? = nil
    ) async {
        isMerging = true
        isMergingAll = all
        notice = nil
        retryMergeGroupIDs = []
        nonRetryableMergeGroupIDs = []
        retryMergeTotal = 0
        // The groups that nobody scrolled to rank page by page, with progress. The merge keeps the copy that the rule
        // ranks first in such a group, as every device does: the person saw no preselection there, only the order
        // that needs no request. A photo that the person chose stays.
        let unranked = requested.filter { !$0.isRanked }.map(\.scanGroup)
        if !unranked.isEmpty {
            let token = UUID()
            rankingToken = token
            rankingProgress = ExactDuplicateScanProgress(completed: 0, total: unranked.count)
            isRankingForMerge = true
            await rankForMerge(unranked)
            isRankingForMerge = false
            if rankingToken == token { rankingProgress = nil }
            if mergeRankingLostConnection, !isStoppingMergeAll, !Task.isCancelled, !isRetired {
                endMergeRun()
                notice = .connectionLost(merged: all ? 0 : nil, total: requested.count)
                await refreshAfterMergeRun(reload: false)
                return
            }
        }
        let requestedHashes = Set(requested.map(\.scanGroup.contentHash))
        let requestedByID = Dictionary(requested.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let candidates = groups.filter { group in
            if all {
                // A selective retry never expands into a permanent-failure part of the same content hash.
                return onlyRequestedIDs
                    ? requestedByID[group.id] != nil
                    : group.joinsMergeAll && requestedHashes.contains(group.scanGroup.contentHash)
            }
            guard let request = requestedByID[group.id] else { return false }
            let followsRanking = !request.isRanked && !request.isKeptChosen
            return Set(request.members) == Set(group.members) && (followsRanking || request.kept == group.kept)
        }
        // Never a group whose metadata are unknown.
        let selected = candidates.filter { $0.isRanked && $0.scanGroup.fingerprint != nil }
        mergingGroupIDs = Set(selected.map(\.id))
        var tally = MergeTally()
        var failed = selected.count < candidates.count
        var failedGroupCount = candidates.count - selected.count
        var retryableGroups: Set<String> = []
        var nonRetryableGroups = Set(candidates.map(\.id)).subtracting(selected.map(\.id))
        var stale = false
        var failedBeforeBatch = 0
        var batchHasRetryableFailure = false
        // One favorites listing and one album listing serve every batch.
        let run = ExactDuplicateMergeRun(members: selected.flatMap(\.scanGroup.members))
        let requests = selected.map {
            if let confirmed, let shown = confirmed.shown {
                ExactDuplicateMergeRequest(
                    group: $0.scanGroup, confirmedChoice: $0.kept, shown: shown, givenUp: confirmed.givenUp)
            } else {
                ExactDuplicateMergeRequest(group: $0.scanGroup, kept: $0.kept, isKeptChosen: $0.isKeptChosen)
            }
        }
        let end = await runMergeBatches(requests, all: all, in: run) { range, results in
            let batch = selected[range]
            // The outcome of every group of the batch is one change of the screen.
            failedBeforeBatch = failedGroupCount
            batchHasRetryableFailure = false
            var replacements: [GroupPosition: [Group]] = [:]
            var trashed: [PhotoUID] = []
            for (group, result) in zip(batch, results) {
                do {
                    switch try result.get() {
                    case .merged(let keptPhoto, let moved, let keptDuplicates):
                        tally.count(moved: moved, keptDuplicates: keptDuplicates)
                        if moved.isEmpty, keptDuplicates.isEmpty { failed = true }
                        if keptPhoto != group.kept, !moved.contains(group.kept), keptDuplicates[group.kept] == nil {
                            stale = true
                        }
                        trashed += moved
                        if keptDuplicates.values.contains(.differentDetails) {
                            // The metadata changed since the ranking read them; a new scan reads them again.
                            forgetFingerprints(of: group)
                            stale = true
                        }
                        // A group with a duplicate left keeps its reason, so the person can keep another photo instead.
                        if let position = groupPositions[group.id] {
                            var current = self.group(at: position)
                            if current.remove(moved, keptReason: Self.firstReason(in: keptDuplicates.values)) {
                                if current.members.contains(keptPhoto) { current.kept = keptPhoto }
                                if current != self.group(at: position) { replacements[position] = [current] }
                            } else {
                                replacements[position] = []
                            }
                        }
                    case .skipped(let reason):
                        tally.count(skipped: reason, group: group.id)
                        if reason == .groupChanged {
                            for member in group.members where member != group.kept {
                                tally.kept[member] = .keptWithItsGroup
                            }
                        }
                        if reason == .keptLeftLibraryDuringMerge { failed = true }
                        // The library changed since the scan; a new scan shows what is left.
                        if reason != .keptUnreadable {
                            forgetFingerprints(of: group)
                            stale = true
                        }
                    }
                } catch
                    where (Task.isCancelled || isStoppingMergeAll)
                    && (error is CancellationError || UploadError.isCancellation(error))
                {
                    continue
                } catch {
                    failed = true
                    failedGroupCount += 1
                    if Self.canRetryMerge(after: error) {
                        batchHasRetryableFailure = true
                        retryableGroups.insert(group.id)
                    } else {
                        nonRetryableGroups.insert(group.id)
                    }
                }
            }
            publishGroupChanges(replacements)
            leaveDerivedLists(Set(trashed))
            if !trashed.isEmpty { await didTrash(trashed) }
        }
        var stopped = end.stopped
        // No group of the last batch merged, for example without a connection: the unattempted groups stay in the
        // library, too. A temporary failure can try them with the failed batch.
        if end.endedWithoutMerge, failedGroupCount > failedBeforeBatch {
            failedGroupCount += selected.count - end.handled
            if batchHasRetryableFailure {
                retryableGroups.formUnion(selected[end.handled...].map(\.id))
            } else {
                nonRetryableGroups.formUnion(selected[end.handled...].map(\.id))
            }
        }
        // A stop before the ranking reported a page leaves no group to merge, and the run still ends as stopped.
        if all, isStoppingMergeAll || Task.isCancelled, tally.mergedGroups < candidates.count { stopped = true }
        let userStopped = isStoppingMergeAll || Task.isCancelled || isRetired
        mergingGroupIDs = []
        endMergeRun()
        if end.connectionLost, !userStopped {
            notice = .connectionLost(merged: all ? tally.mergedGroups : nil, total: candidates.count)
        } else if all, failedGroupCount > 0, !userStopped {
            retryMergeGroupIDs = retryableGroups
            nonRetryableMergeGroupIDs = nonRetryableGroups
            retryMergeTotal = candidates.count
            notice = .partialFailure(
                failed: failedGroupCount, total: candidates.count, canRetry: !retryableGroups.isEmpty)
        } else {
            notice =
                stopped
                ? .stopped(merged: tally.mergedGroups, total: candidates.count)
                : Self.notice(kept: tally.kept, keptPhotoUnreadable: tally.keptPhotoUnreadable, failed: failed)
        }
        await refreshAfterMergeRun(reload: stale)
    }

    /// What the groups of a merge run did, counted once for Merge All and for the keep suggestions of a review list.
    fileprivate struct MergeTally {
        /// The groups with a confirmed move.
        var mergedGroups = 0
        /// Every copy that stayed for a reason, with its reason.
        var kept: [PhotoUID: ExactDuplicateKeepReason] = [:]
        /// A group skipped because the server did not return its kept photo.
        var keptPhotoUnreadable = false
        /// The groups that were skipped before anything was written: by the merge, or before it.
        var skippedGroups: [String] = []
        /// The copies that should have moved and stayed: kept for a reason, in a skipped group, or after Stop.
        var stayed: [PhotoUID] = []

        /// Counts a merged group. `others` are the copies that should move, when the caller counts the copies.
        mutating func count(
            moved: [PhotoUID], keptDuplicates: [PhotoUID: ExactDuplicateKeepReason], others: [PhotoUID] = []
        ) {
            if !moved.isEmpty { mergedGroups += 1 }
            kept.merge(keptDuplicates) { first, _ in first }
            stayed += others.filter { !moved.contains($0) }
        }

        /// Counts a group skipped by the merge, or before it with a nil `reason`, whose `copies` all stayed.
        mutating func count(skipped reason: ExactDuplicateSkipReason?, group: String, copies: [PhotoUID] = []) {
            skippedGroups.append(group)
            if reason == .keptUnreadable { keptPhotoUnreadable = true }
            stayed += copies
        }

        /// Counts the `copies` of a group that the run did not reach, because Stop ended it.
        mutating func count(unattempted copies: [PhotoUID]) {
            stayed += copies
        }

        /// Why copies stayed: the first reason of the merge in its fixed order, else an unreadable kept copy, else a
        /// skipped group. Nil when nothing stayed for a reason.
        var reason: KeepSuggestionAbsence? {
            if let first = ExactDuplicatesModel.firstReason(in: kept.values) { return .refused(first) }
            if keptPhotoUnreadable { return .refused(.unreadable) }
            return skippedGroups.isEmpty ? nil : .refused(nil)
        }
    }

    /// How a run of `runMergeBatches` ended.
    private struct MergeRunEnd {
        /// The requests that went to the finder.
        let handled: Int
        /// The run ended before its last request: a stop, the end of the account, or a batch without a merge.
        let stopped: Bool
        /// No request of the last batch merged, so the run did not send the next batch.
        let endedWithoutMerge: Bool
        /// The last request lost the connection, so the run tried none after it.
        var connectionLost = false
    }

    /// The one runner of merges, for Merge All and for the keep suggestions of a review list. It sends `requests` in
    /// batches of `mergeBatchSize` and hands each batch's results to `handle`. With `all`, it waits while the app is
    /// in the background, stops on Stop, shows its progress, retries a failure that preceded all writes in a batch that overlapped a
    /// pause, and ends after a batch in which nothing merged. `run` shares its listings across the batches
    /// and owns the related-file copies.
    private func runMergeBatches(
        _ requests: [ExactDuplicateMergeRequest], all: Bool, in run: ExactDuplicateMergeRun,
        handle: (Range<Int>, [Result<ExactDuplicateMergeOutcome, any Error>]) async -> Void
    ) async -> MergeRunEnd {
        if all {
            mergeAllProgress = ExactDuplicateScanProgress(completed: 0, total: requests.count)
            mergeAllFraction = 0
            mergeAllBytes = nil
        }
        mergeRun = run
        defer { if mergeRun === run { mergeRun = nil } }
        var handled = 0
        while handled < requests.count {
            if all {
                await waitWhileMergePaused()
                // A stop during the ranking merges nothing.
                if isStoppingMergeAll || Task.isCancelled {
                    return MergeRunEnd(handled: handled, stopped: true, endedWithoutMerge: false)
                }
            }
            if isRetired { return MergeRunEnd(handled: handled, stopped: true, endedWithoutMerge: false) }
            let batch = handled..<min(handled + Self.mergeBatchSize, requests.count)
            batchOverlappedPause = false
            var results = await mergeBatch(batch, of: requests, in: run)
            if all, batchOverlappedPause {
                results = await retryInterruptedGroups(of: Array(requests[batch]), results: results, in: run)
            }
            // A lost connection leaves the requests after the failed one without a result.
            let range = handled..<(handled + results.count)
            handled = range.upperBound
            await handle(range, results)
            if results.endsWithLostConnection {
                return MergeRunEnd(handled: handled, stopped: true, endedWithoutMerge: false, connectionLost: true)
            }
            guard all else { continue }
            advanceMergeAll(to: (handled, 0, nil), in: run)
            // No request of the batch merged, for example without a connection: the next batch would fail, too.
            if !results.isEmpty, !results.contains(where: { (try? $0.get()) != nil }), handled < requests.count {
                return MergeRunEnd(handled: handled, stopped: true, endedWithoutMerge: true)
            }
        }
        return MergeRunEnd(handled: handled, stopped: false, endedWithoutMerge: false)
    }

    /// The progress of `run` only grows: a late report, or a group that merges again after a pause, changes nothing.
    private func advanceMergeAll(to progress: ExactDuplicateMergeRun.Progress, in run: ExactDuplicateMergeRun) {
        guard mergeRun === run, let current = mergeAllProgress else { return }
        let fraction = (Double(progress.groups) + progress.part) / Double(current.total)
        if progress.groups > current.completed {
            mergeAllProgress = ExactDuplicateScanProgress(completed: progress.groups, total: current.total)
        }
        guard fraction >= mergeAllFraction else { return }
        mergeAllFraction = fraction
        mergeAllBytes = progress.bytes
    }

    /// Ends the state of a merge run, so the screens allow the next one.
    private func endMergeRun() {
        isMerging = false
        isMergingAll = false
        isStoppingMergeAll = false
        isMergePaused = false
        mergeAllProgress = nil
        wakeMergeResumers()
    }

    /// Reads the library again after a merge run: all of it with `reload`, otherwise the scan that a change during the
    /// run asked for. A check that the run interrupted starts again. True when a read ran and succeeded, false when it
    /// failed, nil when none ran.
    @discardableResult
    private func refreshAfterMergeRun(reload: Bool) async -> Bool? {
        guard !isRetired else { return nil }
        if reload {
            await load()
            return phase == .loaded
        }
        let generation = loadGeneration
        var scanned: Bool?
        if rescanAfterMerge {
            rescanAfterMerge = false
            let succeeded = await scan(generation: generation)
            scanned = succeeded
            if succeeded { await rank(around: 0) }
        }
        if checkInterrupted, !isComplete, indexBuild == nil {
            // The check was stopped while the merge ran. It starts again and shows its progress.
            checkInterrupted = false
            Task { await self.buildAndRescan(generation: generation) }
        }
        return scanned
    }

    /// Runs one batch through the finder and wakes the platform that waits for its end.
    private func mergeBatch(
        _ range: Range<Int>, of requests: [ExactDuplicateMergeRequest], in run: ExactDuplicateMergeRun
    ) async -> [Result<ExactDuplicateMergeOutcome, any Error>] {
        run.beginBatch { [weak self, weak run] progress in
            Task { @MainActor in
                guard let run else { return }
                var progress = progress
                progress.groups += range.lowerBound
                self?.advanceMergeAll(to: progress, in: run)
            }
        }
        isMergeBatchRunning = true
        let results = await finder.merge(Array(requests[range]), in: run)
        isMergeBatchRunning = false
        let waiters = batchWaiters
        batchWaiters = []
        waiters.forEach { $0.resume() }
        return results
    }

    /// Retry after a pause only when the finder knows that the request failed before it wrote anything.
    private func retryInterruptedGroups(
        of batch: [ExactDuplicateMergeRequest], results: [Result<ExactDuplicateMergeOutcome, any Error>],
        in run: ExactDuplicateMergeRun
    ) async -> [Result<ExactDuplicateMergeOutcome, any Error>] {
        let interrupted = zip(batch.indices, results).compactMap { index, result -> Int? in
            guard case .failure(let error) = result, !UploadError.isCancellation(error),
                run.failedBeforeWriting(batch[index].group.id)
            else { return nil }
            return index
        }
        guard !interrupted.isEmpty else { return results }
        await waitWhileMergePaused()
        // The end of the account stops Merge All, too.
        guard !isStoppingMergeAll, !Task.isCancelled else { return results }
        let retried = await mergeBatch(interrupted.indices, of: interrupted.map { batch[$0] }, in: run)
        var updated = results
        for (index, result) in zip(interrupted, retried) { updated[index] = result }
        return updated
    }

    /// Ranks `unranked` for a merge. A pause cancels the ranking; after the pause, the groups that it did not rank
    /// rank again. A stop ends it.
    private func rankForMerge(_ unranked: [ExactDuplicateGroup]) async {
        let finder = finder
        let publication = rankingPublication
        var pending = unranked
        while !pending.isEmpty {
            await waitWhileMergePaused()
            if isStoppingMergeAll || Task.isCancelled { return }
            mergeRankingInterrupted = false
            mergeRankingLostConnection = false
            let page = pending
            let token = UUID()
            let revision = scanRevision
            let apply: @Sendable (ExactDuplicateRankingPage) async -> Void = { [weak self] page in
                await self?.apply(page, token: token, revision: revision)
            }
            let task = Task { await finder.rankMembers(of: page, ranked: apply) }
            mergeRankingToken = token
            mergeRanking = task
            await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                publication.cancel(task, token: token)
            }
            mergeRanking = nil
            publication.revoke(token)
            // Only a pause ranks again; a group whose facts cannot be read stays unranked.
            guard mergeRankingInterrupted, !isStoppingMergeAll, !Task.isCancelled else { return }
            let unrankedIDs = Set(groups.filter { !$0.isRanked }.map(\.id))
            pending = pending.filter { unrankedIDs.contains($0.id) }
        }
    }

    /// A scroll page that read the metadata before the merge can still publish while the merge reports its trash, before
    /// the reload stops the ranking. Its publication ends first, so no old metadata come back. The worker keeps running;
    /// its pages no longer publish until the reload stops it, or until it ends on its own.
    private func forgetFingerprints(of group: Group) {
        rankingPublication.revoke(rankingWorkerToken)
        invalidateKeepSuggestions(for: [group.scanGroup.contentHash])
        hasInvalidatedGroups = true
        outdatedMembers.formUnion(group.scanGroup.members)
        for member in group.scanGroup.members {
            knownFingerprints[member] = nil
            knownStoredDetails[member] = nil
        }
    }

    /// Unknown failures and permanent rejections need a new decision, not a blanket retry.
    private static func canRetryMerge(after error: any Error) -> Bool {
        if case UploadError.retryableBackend = error { return true }
        return BackupSyncRunner.isTransientNetwork(error)
    }

    /// One reason only: a failure first, then the unreadable photo to keep, then the kept duplicates.
    private static func notice(
        kept: [PhotoUID: ExactDuplicateKeepReason], keptPhotoUnreadable: Bool, failed: Bool
    ) -> ExactDuplicateMergeNotice? {
        if failed { return .failed }
        if keptPhotoUnreadable { return .keptPhotoUnreadable }
        guard let reason = firstReason(in: kept.values) else { return nil }
        return .keptDuplicates(count: kept.count, reason: reason)
    }

    /// The first of `reasons` in a fixed order. Nil when `reasons` is empty.
    nonisolated private static func firstReason(
        in reasons: some Collection<ExactDuplicateKeepReason>
    ) -> ExactDuplicateKeepReason? {
        let order: [ExactDuplicateKeepReason] = [
            .differentDetails, .relatedFileWithoutTwin, .albumRefusesFile, .deviceStorageFull, .protonStorageFull,
            .copyFailed,
            .waitingForWiFi, .pendingEditReplacement, .neededByLocalSource, .shared,
            .unreadable, .keptWithItsGroup,
        ]
        return order.first(where: reasons.contains)
    }
}

extension ReviewKeepOutcome {
    /// The outcome of a confirmation that wrote nothing: every group was skipped before the merge.
    fileprivate init(tally: ExactDuplicatesModel.MergeTally) {
        self.init(stayed: tally.stayed, skipped: tally.skippedGroups, reason: tally.reason)
    }
}

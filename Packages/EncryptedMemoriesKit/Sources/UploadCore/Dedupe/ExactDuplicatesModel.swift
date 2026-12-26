import Foundation
import Observation
import PhotosCore
import Synchronization

/// Publication ownership shared with synchronous task cancellation handlers.
final class ExactDuplicateRankingPublication: Sendable {
    private let owner = Mutex<UUID?>(nil)

    var worker: UUID? {
        get { owner.withLock { $0 } }
        set { owner.withLock { $0 = newValue } }
    }

    func owns(_ token: UUID) -> Bool { worker == token }

    func revoke(_ token: UUID?) {
        owner.withLock { if $0 == token { $0 = nil } }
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
    /// Different files of the library that belong together by `policy`. The copies of each group in `known` after their
    /// first copy count as one file. Nil while the library cannot be read, and after a lost connection.
    func possibleDuplicates(
        excluding known: [[PhotoUID]], policy: PossibleDuplicatePolicy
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
    /// Without saved metadata, every group waits for the ranking.
    public func storedFingerprints(of groups: [ExactDuplicateGroup]) async -> [PhotoUID: ExactDuplicateFingerprint] {
        [:]
    }

    public func activeCopiesAfterFailedMerge(_ members: [PhotoUID]) async -> Set<PhotoUID>? { nil }

    /// Mergers without a library read know nothing about different files.
    public func possibleDuplicates(
        excluding known: [[PhotoUID]], policy: PossibleDuplicatePolicy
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

    static func badges(for facts: ExactDuplicateKeepFacts?) -> [Self] {
        guard let facts else { return [] }
        return allCases.filter { $0.applies(to: facts) }
    }

    private func applies(to facts: ExactDuplicateKeepFacts) -> Bool {
        switch self {
        case .shared: facts.isShared || facts.isInSharedAlbum
        case .album: facts.isInOwnAlbum
        case .favorite: facts.isFavorite
        case .backedUpHere: facts.isNamedByManifest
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
        case .failed, .connectionLost(nil, _): L10n.string("duplicates.merge_failed_title")
        case .partialFailure(let failed, let total, _): Self.summary(merged: total - failed, total: total)
        case .stopped(let merged, let total), .connectionLost(let merged?, let total):
            Self.summary(merged: merged, total: total)
        }
    }

    static func summary(merged: Int, total: Int) -> String {
        merged == 0 ? L10n.string("duplicates.none_merged")
            : L10n.string("duplicates.groups_merged \(merged.formatted()) \(total.formatted())")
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
        case .partialFailure: ""
        case .failed: L10n.string("duplicates.merge_failed_message")
        case .connectionLost: L10n.string("backup.issue_network")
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
        /// The photo that a merge keeps.
        public internal(set) var kept: PhotoUID
        /// Why the last merge of this group left duplicates in the library. Nil before a merge.
        public internal(set) var keptReason: ExactDuplicateKeepReason?
        /// False while `members` holds the fallback order, before the ranking read the facts of the group.
        public internal(set) var isRanked = false
        /// The size of one copy in bytes when known.
        public internal(set) var byteSize: Int64?
        /// The facts of each member, as the ranking read them. Empty before the ranking.
        public internal(set) var memberFacts: [PhotoUID: ExactDuplicateKeepFacts] = [:]
        /// The size of a member in bytes where its own node states one. Copies of other bytes can differ in size.
        public internal(set) var memberByteSizes: [PhotoUID: Int64] = [:]
        public internal(set) var rotated: Set<PhotoUID> = []

        /// The size of `member` in bytes: its own size, else the size of one copy. Nil while unknown.
        public func byteSize(of member: PhotoUID) -> Int64? { memberByteSizes[member] ?? byteSize }

        public var keptReasonMessage: String? {
            keptReason.map { ExactDuplicateMergeNotice.keptDuplicates(count: members.count - 1, reason: $0).message }
        }

        /// The badges of `member`, in the order of the ranking. Empty before the ranking read its facts.
        public func badges(of member: PhotoUID) -> [ExactDuplicateBadge] {
            ExactDuplicateBadge.badges(for: memberFacts[member])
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
        /// forms them. The part with the photo shown as kept comes first and keeps the ID.
        /// Every other part keeps its first member until the ranking orders it.
        func parts(by fingerprints: [PhotoUID: ExactDuplicateFingerprint], isTaken: (String) -> Bool) -> [Group] {
            let split = scanGroup.split(by: fingerprints, keepingIDWith: kept, isTaken: isTaken)
            return (split.filter { $0.id == id } + split.filter { $0.id != id }).map { part in
                var group = self
                group.scanGroup = part
                // Mostly every copy has the same metadata, and the group stays whole.
                guard part.members.count < members.count else { return group }
                let current = Set(part.members)
                group.members = members.filter(current.contains)
                group.memberFacts = memberFacts.filter { current.contains($0.key) }
                group.memberByteSizes = memberByteSizes.filter { current.contains($0.key) }
                if part.id != id { group.keptReason = nil }
                if !current.contains(kept) { group.kept = group.members[0] }
                return group
            }
        }

        /// Every device keeps the first ranked copy.
        mutating func rank(
            _ order: [PhotoUID], facts: [PhotoUID: ExactDuplicateKeepFacts] = [:],
            sizes: [PhotoUID: Int64] = [:]
        ) {
            let current = Set(members)
            let ranked = order.filter(current.contains)
            let placed = Set(ranked)
            members = ranked + members.filter { !placed.contains($0) }
            memberFacts = facts.filter { current.contains($0.key) }
            memberByteSizes.merge(sizes.filter { current.contains($0.key) }) { _, new in new }
            isRanked = true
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

        mutating func add(_ group: Group, sign: Int) {
            groups += sign
            if !group.isRanked { unranked += sign }
            copies += sign * group.members.count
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
    /// Each content group with differing details appears once, including copies with equal metadata.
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
    private var additionalCopies = 0
    @ObservationIgnored private var additionalByHash: [String: Int] = [:]
    private var differingSizes: [PhotoUID: Int64] = [:]
    /// The lists of different files, each from its last check that could read the library.
    private var checkedLists: [ExactDuplicateReviewList: CheckedReviewList] = [:]
    /// The copies that left the library since the last load started: the stored timeline can still hold them.
    @ObservationIgnored private var trashedSinceLoad: Set<PhotoUID> = []
    /// The checks for different files. They can take long or wait for a cool device, so no load and no merge waits for
    /// them. A newer load, leaving the screen, or the end of the account stops them.
    @ObservationIgnored private var differentFileChecks: Task<Void, Never>?
    /// Keep suggestions that a confirmation could not carry out, with the reason. Each stays hidden while its group,
    /// its suggested copy and the metadata of its copies stay as they were.
    private var refusedKeepSuggestions: [String: RefusedKeep] = [:]
    private var keepSuggestionRevision: UInt64 = 0
    @ObservationIgnored private var dirtyKeepSuggestions: Set<String> = []
    @ObservationIgnored private var presented = Sections()
    @ObservationIgnored private var pendingReasons: [String: String] = [:]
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
    fileprivate struct CopyState: Equatable {
        let fingerprint: ExactDuplicateFingerprint?
        let stored: Set<StoredDetail>?
        let isLivePhoto: Bool?
        let relatedVideoID: String?
        let burstMemberIDs: [String]?
        let tags: Set<PhotoTag>?
    }

    private func copyStates(of members: [PhotoUID], item: (PhotoUID) -> PhotoItem?) -> [CopyState] {
        members.map { member in
            let found = item(member)
            return CopyState(
                fingerprint: reviewFingerprint(of: member), stored: knownStoredDetails[member],
                isLivePhoto: found?.isLivePhoto,
                relatedVideoID: found?.relatedVideoID, burstMemberIDs: found?.burstMemberIDs, tags: found?.tags)
        }
    }

    /// What the last confirmation of keep suggestions left undone.
    private(set) var keepResult: ExactDuplicateMergeResult?
    private var isReconciling = false
    /// The copies that the last merge run moved to Recently Deleted.
    private var mergedCopies = 0

    struct GroupCounts: Equatable {
        var merged = 0
        var waiting = 0
        var failed = 0
        var total: Int { merged + waiting + failed }
    }

    private(set) var counts = GroupCounts()

    /// The result of the last merge run: the number of merged copies, and what it left undone. Nil while a run goes on,
    /// before the first one, and after the person closed it.
    public var mergeResult: ExactDuplicateMergeResult? {
        guard !isMerging && !isReconciling else { return nil }
        if counts.merged < counts.total {
            return ExactDuplicateMergeResult(
                title: ExactDuplicateMergeNotice.summary(merged: counts.merged, total: counts.total), message: "")
        }
        let undone = keepResult ?? notice.map { notice in
            if case .keptDuplicates = notice { return ExactDuplicateMergeResult(title: notice.title, message: "") }
            return ExactDuplicateMergeResult(title: notice.title, message: notice.message)
        }
        guard mergedCopies > 0 else { return undone }
        return ExactDuplicateMergeResult(
            title: L10n.string("duplicates.merged_count \(mergedCopies)"),
            message: [undone?.title, undone?.message].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n"))
    }

    /// The person closed the result, or the next run starts.
    public func dismissMergeResult() {
        notice = nil
        retryEntries = []
        counts = GroupCounts()
        keepResult = nil
        mergedCopies = 0
    }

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
    /// Progress of the check for differing copies. Nil outside
    /// that check. Saved details show these groups at once after a start of the app, before the check. No merge starts
    /// during it, in neither list, because a merge would void the pages that are still to come.
    private var reviewProgress: ExactDuplicateScanProgress?
    /// The groups that the finished ranking of this load covered, so the progress of both checks is one.
    @ObservationIgnored private var rankedGroups = 0
    /// What the last merge of identical copies left undone.
    private(set) var notice: ExactDuplicateMergeNotice?
    private var retryEntries: [Entry] = []

    public func canRetryFailedMerges(item: (PhotoUID) -> PhotoItem?) -> Bool {
        guard canConfirmKeepSuggestions else { return false }
        return retryEntries.contains { stillEligible($0, item: item) }
    }

    public func retryFailedMerges(item: (PhotoUID) -> PhotoItem?) async {
        guard canConfirmKeepSuggestions else { return }
        let eligible = retryEntries.filter { stillEligible($0, item: item) }
        guard !eligible.isEmpty else { return }
        await perform(eligible, bulk: true, item: item, retrying: true)
    }

    /// Completed groups of the frozen plan. Nil outside Merge All.
    public private(set) var mergeAllProgress: ExactDuplicateScanProgress?
    /// The finished part of Merge All, with the files that the running group has copied.
    private var mergeAllFraction = 0.0
    var completedFraction: Double { mergeAllReachedItsEnd ? 1 : mergeAllFraction }
    private var mergeAllBytes: (copied: Int64, total: Int64)?
    /// Merge All runs through reconciliation of the last batch.
    public private(set) var isMergingAll = false {
        didSet {
            if isMergingAll, !oldValue {
                mergeID = UUID()
                mergeAllReachedItsEnd = false
                continuesInBackground = false
            }
        }
    }
    public private(set) var mergeID = UUID()
    /// A platform that suspends apps submits one continuation for each Merge All action.
    @ObservationIgnored public var mergeAllStarted: (@MainActor () -> Void)?
    /// A continued processing task carries Merge All, so the background does not pause it.
    @ObservationIgnored public internal(set) var continuesInBackground = false
    /// The last run completed and merged at least one group.
    @ObservationIgnored private(set) var mergeAllReachedItsEnd = false
    /// The person stopped Merge All. Owned copies stop; the running group finishes first.
    public private(set) var isStoppingMergeAll = false
    /// Account retirement permanently prevents a queued action from starting another merge.
    private var isRetired = false
    /// Merge All starts no further batch until `resumeMerging()`, for example while the app is in the background.
    @ObservationIgnored private(set) var isMergePaused = false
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

    /// An open screen also checks for different files that belong together.
    @ObservationIgnored private let checksDifferentFiles: Bool
    /// The picture of a photo from its stored thumbnail, for the possibly identical photos. Nil: no picture is compared.
    @ObservationIgnored private let picture: (@Sendable (PhotoUID) async -> PictureSignature?)?

    public init(
        finder: any ExactDuplicateMerging, checksDifferentFiles: Bool = false,
        didTrash: @escaping @MainActor ([PhotoUID]) async -> Void = { _ in },
        picture: (@Sendable (PhotoUID) async -> PictureSignature?)? = nil
    ) {
        self.finder = finder
        self.checksDifferentFiles = checksDifferentFiles
        self.picture = picture
        self.didTrash = didTrash
    }

    /// False while the content index misses photos, so more duplicates can appear later.
    public var isComplete: Bool { coverage.isComplete }

    private var isBuilding: Bool { checkProgress != nil }

    public var content: Content {
        let empty = groups.isEmpty && differingByHash.isEmpty
        if isCheckingGroups { return .groups }
        return switch phase {
        case .idle, .loading: empty ? .loading : .groups
        case .failed: empty ? .failed(L10n.string("duplicates.load_failed")) : .groups
        case .loaded:
            if !empty {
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

    /// Progress of the metadata check for both lists.
    public var rankingLine: ProgressLine? {
        let isRanking = !hasInvalidatedGroups && !hasCheckedGroups
        guard (isRanking && rankingProgress != nil) || reviewProgress != nil, let current = checkedFraction else {
            return nil
        }
        let fraction = max(rankingFraction, current)
        let detail = fraction.formatted(.percent.precision(.fractionLength(0)))
        return ProgressLine(title: L10n.string("duplicates.ranking_title"), detail: detail, fraction: fraction)
    }

    /// The part of the groups of both lists that the running check has read.
    private var checkedFraction: Double? {
        let review = reviewProgress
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

    /// The progress of a merge and its Stop action.
    public var mergeProgressLine: ProgressLine? {
        guard isMergingAll, let line = mergeAllLine else { return nil }
        guard isStoppingMergeAll else { return line }
        return ProgressLine(title: line.title, detail: L10n.string("duplicates.stopping"), fraction: line.fraction)
    }

    /// The line of Merge All: the running group, for example "Group 3 of 40", and the size of the file that it
    /// copies. Nil outside Merge All.
    public var mergeAllLine: ProgressLine? {
        guard let mergeAllProgress, mergeAllProgress.total > 0 else { return nil }
        let totalGroups = mergeAllProgress.total
        let group = min(mergeAllProgress.completed + 1, totalGroups).formatted()
        var parts = [L10n.string("duplicates.merge_progress_group \(group) \(totalGroups.formatted())")]
        if let (copied, total) = mergeAllBytes {
            parts.append(
                L10n.string("duplicates.merge_progress_size \(Self.byteText(copied)) \(Self.byteText(total))"))
        }
        return ProgressLine(
            title: L10n.string("duplicates.merging_title"),
            detail: parts.joined(separator: " · "),
            fraction: mergeAllFraction)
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
        guard !isMerging && !isReconciling else { return nil }
        if phase == .failed, !groups.isEmpty || !differingByHash.isEmpty {
            return L10n.string("duplicates.load_failed")
        }
        guard phase == .loaded, !isBuilding else { return nil }
        if rankingFailed { return L10n.string("duplicates.check_failed") }
        guard buildFailed, !isComplete else { return nil }
        return L10n.string("duplicates.check_failed")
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

    /// The same number of extra copies as in Collections. Nil until every group is checked and current,
    /// or while no groups remain.
    public var copyCountText: String? {
        knownDuplicateCount.map { L10n.string("duplicates.copy_count \($0)") }
    }

    /// The groups of `list`, in the order of the list. The model builds them once for each change of the list.
    public func reviewGroups(_ list: ExactDuplicateReviewList) -> [ExactDuplicateReviewGroup] {
        switch list {
        case .differing: differingGroups
        case .possible, .moments: checkedLists[list]?.groups ?? []
        }
    }

    /// The number of groups in `list`, without ordering its groups for display.
    public func reviewGroupCount(_ list: ExactDuplicateReviewList) -> Int {
        switch list {
        case .differing: differingByHash.count
        case .possible, .moments: reviewGroups(list).count
        }
    }

    /// The file size of `member` on its tile in `list`. Nil while no read stated it.
    public func byteSize(of member: PhotoUID, in list: ExactDuplicateReviewList) -> Int64? {
        switch list {
        case .differing: differingSizes[member]
        case .possible, .moments: checkedLists[list]?.scan.byteSizes[member]
        }
    }

    /// The listed group `id` of `list`.
    public func reviewGroup(_ list: ExactDuplicateReviewList, id: String) -> ExactDuplicateReviewGroup? {
        switch list {
        case .differing: differingByHash[id]
        case .possible, .moments: reviewGroups(list).first { $0.id == id }
        }
    }

    public func badges(of member: PhotoUID) -> [ExactDuplicateBadge] {
        ExactDuplicateBadge.badges(for: reviewFacts[member])
    }

    /// The spoken label of a copy of a review list: its position among the copies of its group, its size, its
    /// file type, and whether the rule suggests keeping it.
    public func accessibilityLabel(
        of member: PhotoUID, in group: ExactDuplicateReviewGroup, of list: ExactDuplicateReviewList,
        suggested: Bool = false
    ) -> String {
        var parts = [Self.positionLabel(of: member, in: group.members)]
        if let size = byteSize(of: member, in: list) { parts.append(Self.byteText(size)) }
        if let type = fileType(of: member, in: list) {
            parts.append("\(L10n.string("duplicates.detail_file_type")) \(type)")
        }
        if list == .differing { parts += badges(of: member).map(\.title) }
        if suggested { parts.append(L10n.string("duplicates.member_kept")) }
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

    /// A finished check listed groups in `list`.
    func isListed(_ list: ExactDuplicateReviewList) -> Bool {
        !isCheckingGroups && !hasInvalidatedGroups && reviewGroupCount(list) > 0
    }

    /// The file type as a short label on each photo, even if the types match.
    public func fileType(of member: PhotoUID, in list: ExactDuplicateReviewList) -> String? {
        checkedLists[list]?.scan.fingerprints[member]?.mimeType?.split(separator: "/").last.map { $0.uppercased() }
    }

    // MARK: - The keep suggestion of a review list

    /// The metadata of the review-list copies: what an earlier launch saved, and what this session read.
    private func reviewFingerprint(of member: PhotoUID) -> ExactDuplicateFingerprint? {
        knownFingerprints[member] ?? storedFingerprints[member]
    }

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

    private func hasReadableOrientation(_ member: PhotoUID) -> Bool {
        guard let fields = knownStoredDetails[member] else { return false }
        return fields.filter { $0.names("Camera", "Orientation") }.count <= 1
    }

    /// An absent field and a stored orientation are different. Mark the stored value in that case.
    func rotatedCopies(in members: [PhotoUID]) -> Set<PhotoUID> {
        let known = members.compactMap { member in
            knownStoredDetails[member].map { (member, $0.filter { $0.names("Camera", "Orientation") }) }
        }
        guard let first = known.first?.1, known.contains(where: { $0.1 != first }) else { return [] }
        let reference = known.contains(where: { $0.1.isEmpty }) ? [] : first
        return Set(known.compactMap { member, fields in fields == reference ? nil : member })
    }

    /// A scanned copy left out of the list has unknown details, so the group gets no suggestion.
    private func keepDecision(
        of group: ExactDuplicateReviewGroup, item: (PhotoUID) -> PhotoItem?
    ) -> KeepSuggestionDecision? {
        if let scanned = scannedGroup(id: group.id),
            !Set(scanned.members).isSubset(of: group.members)
        {
            return .noSuggestion(.detailsUnknown)
        }
        guard group.members.allSatisfy(hasReadableOrientation) else { return .noSuggestion(.detailsUnknown) }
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
        if group.members.count > ExactDuplicateFinder.maximumTrashRequestSize + 1 {
            return .noSuggestion(.refused(.unreadable))
        }
        // The merge carries only a category that this app knows.
        let rawTags = group.members.filter(checkedRawTagMembers.contains).map { ($0, rawReviewTags[$0]) }
        if rawTags.contains(where: { $0.1 == nil }) { return .noSuggestion(.detailsUnknown) }
        let missing = rawTags.reduce(into: Set<Int>()) { $0.formUnion($1.1 ?? []) }
            .subtracting(rawReviewTags[kept] ?? [])
        if missing.contains(where: { PhotoTag(rawValue: $0) == nil }) { return .noSuggestion(.refused(nil)) }
        return decision
    }

    func selection(
        of group: ExactDuplicateReviewGroup, item: (PhotoUID) -> PhotoItem?, checkingRefusal: Bool = true
    ) -> (suggestion: KeepSuggestion?, absence: KeepSuggestionAbsence?) {
        let decision = keepDecision(of: group, item: item)
        if case .noSuggestion(let absence) = decision { return (nil, absence) }
        guard let choice = suggestion(for: group, decision: decision) else { return (nil, .detailsUnknown) }
        if checkingRefusal, let absence = refusal(of: choice, item: item) { return (nil, absence) }
        return (choice, nil)
    }

    private func suggestion(for group: ExactDuplicateReviewGroup, decision: KeepSuggestionDecision?) -> KeepSuggestion? {
        guard case .keep(let keep, let losesNothing) = decision else { return nil }
        return losesNothing
            ? KeepSuggestion(groupID: group.id, members: group.members, keep: keep)
            : KeepSuggestion(
                groupID: group.id, members: group.members, keep: keep,
                shown: group.members.reduce(into: [:]) { $0[$1] = reviewFingerprint(of: $1) },
                givenUp: reviewFacts[keep]?.givenUp ?? [])
    }

    private func invalidateKeepSuggestions(for hashes: Set<String>) {
        guard !hashes.isEmpty else { return }
        dirtyKeepSuggestions.formUnion(hashes)
        keepSuggestionRevision &+= 1
    }

    private func bulkRequest(_ request: ExactDuplicateMergeRequest) -> ExactDuplicateMergeRequest {
        var frozen = request
        frozen.bulkDetails = request.group.members.reduce(into: [:]) { shown, member in
            if let fingerprint = reviewFingerprint(of: member), let fields = knownStoredDetails[member] {
                shown[member] = (fingerprint, fields)
            }
        }
        return frozen
    }

    /// Only a whole, freshly ranked content group can have an ordinary merge action.
    private func exactAbsence(_ group: Group) -> KeepSuggestionAbsence? {
        let hash = group.scanGroup.contentHash
        guard group.isRanked, group.scanGroup.fingerprint != nil, differingByHash[hash] == nil,
            scannedByHash[hash]?.members.count == group.members.count,
            group.members.allSatisfy({ hasReadableOrientation($0) && group.memberFacts[$0]?.fileLoss != nil })
        else { return .detailsUnknown }
        if group.members.count > ExactDuplicateFinder.maximumTrashRequestSize + 1 { return .refused(.unreadable) }
        if group.members.contains(where: { $0 != group.kept && group.memberFacts[$0]?.isShared == true }) {
            return .refused(.shared)
        }
        if group.keptReason == .albumRefusesFile { return .refused(.albumRefusesFile) }
        return nil
    }

    private func exactAction(_ group: Group) -> Bool {
        exactAbsence(group) == nil && group.rotated.isEmpty && Self.keepToConfirm(of: group) == nil
    }

    private func decide(_ hash: String, at index: Int, item: (PhotoUID) -> PhotoItem?) -> Card? {
        let rotation = L10n.string("duplicates.orientation")
        if let group = differingByHash[hash] {
            let rotated = rotatedCopies(in: group.members)
            let choice = selection(of: group, item: item)
            let reason = pendingReasons[hash] ?? choice.absence.map(Self.sentence)
            return Card(
                index: index, exact: nil, review: group, list: .differing,
                suggestion: choice.suggestion, rotated: rotated,
                reason: reason ?? (rotated.isEmpty ? nil : rotation), canMerge: false)
        }
        guard let slot = groupSlotsByHash[hash]?.first(where: { !groupSlots[$0].isEmpty }),
            let group = groupSlots[slot].first, group.isRanked
        else { return nil }
        let absence = exactAbsence(group)
        let suggestion = absence == nil ? Self.keepToConfirm(of: group) : nil
        return Card(
            index: index, exact: group, review: nil, list: nil, suggestion: suggestion,
            rotated: group.rotated, reason: pendingReasons[hash] ?? absence.map(Self.sentence) ?? group.keptReasonMessage
                ?? (group.rotated.isEmpty ? nil : rotation),
            canMerge: absence == nil && suggestion == nil && group.rotated.isEmpty)
    }

    /// The stable scan positions let a page replace just its own decisions and section membership.
    public struct Sections {
        fileprivate var byPosition: [Int: Card] = [:]
        fileprivate var regular = IndexSet()
        fileprivate var separate = IndexSet()

        public var ready: [Int] { Array(regular) }
        public var review: [Int] { Array(separate) }
        public subscript(_ position: Int) -> Card? {
            guard var card = byPosition[position] else { return nil }
            let start = card.list == nil ? 0 : position - card.index
            card.index = regular.count(in: start..<position) + separate.count(in: start..<position)
            return card
        }
    }

    public func sections(libraryRevision: UInt64, item: (PhotoUID) -> PhotoItem?) -> Sections {
        guard !hasInvalidatedGroups else { return Sections() }
        _ = keepSuggestionRevision
        if presentedSuggestionLibraryRevision != libraryRevision {
            presentedSuggestionLibraryRevision = libraryRevision
            dirtyKeepSuggestions.formUnion(differingByHash.keys)
        }
        for hash in dirtyKeepSuggestions {
            guard let position = scannedOrder[hash] else { continue }
            let other = position + orderedScannedHashes.count
            let key = differingByHash[hash] == nil ? position : other
            for old in [position, other] where presented.byPosition[old] != nil {
                presented.byPosition[old] = nil
                presented.regular.remove(old)
                presented.separate.remove(old)
            }
            guard let card = decide(hash, at: position, item: item) else { continue }
            presented.byPosition[key] = card
            if card.needsReview { presented.separate.insert(key) } else { presented.regular.insert(key) }
        }
        dirtyKeepSuggestions.removeAll()
        return presented
    }

    public func reviewed(_ card: Card) {
        guard pendingReasons[card.id] == L10n.string("duplicates.group_changed") else { return }
        pendingReasons[card.id] = nil
        invalidateKeepSuggestions(for: [card.id])
    }

    public func hasMergeCandidates(libraryRevision: UInt64, item: (PhotoUID) -> PhotoItem?) -> Bool {
        !sections(libraryRevision: libraryRevision, item: item).regular.isEmpty
    }

    fileprivate struct Entry {
        let request: ExactDuplicateMergeRequest
        let exact: Group?
        let suggested: KeepSuggestion?
        let copies: [CopyState]
        var id: String { request.group.id }
        var others: [PhotoUID] { request.group.members.filter { $0 != request.kept } }
    }

    public struct MergePlan {
        fileprivate let entries: [Entry]
        public var isEmpty: Bool { entries.isEmpty }
        private var copies: Int { entries.reduce(0) { $0 + $1.request.group.members.count } }
        public var title: String { L10n.string("duplicates.merge_all_title \(copies)") }
        public var message: String { L10n.string("duplicates.merge_all_message \(copies - entries.count)") }
    }

    public func mergePlan(libraryRevision: UInt64, item: (PhotoUID) -> PhotoItem?) -> MergePlan {
        guard canConfirmKeepSuggestions else { return MergePlan(entries: []) }
        let cards = sections(libraryRevision: libraryRevision, item: item)
        return MergePlan(entries: cards.regular.compactMap { position in
            guard let card = cards[position] else { return nil }
            let request: ExactDuplicateMergeRequest
            if let exact = card.exact {
                request = .init(group: exact.scanGroup, kept: exact.kept)
            } else if let suggestion = card.suggestion, let scanned = scannedByHash[suggestion.groupID],
                let fingerprint = reviewFingerprint(of: suggestion.keep)
            {
                request = Self.request(for: suggestion, in: scanned, fingerprint: fingerprint)
            } else { return nil }
            return Entry(
                request: bulkRequest(request), exact: card.exact, suggested: card.suggestion,
                copies: copyStates(of: request.group.members, item: item))
        })
    }

    private func stillEligible(_ entry: Entry, item: (PhotoUID) -> PhotoItem?) -> Bool {
        let request = entry.request
        guard entry.copies == copyStates(of: request.group.members, item: item) else { return false }
        if let exact = entry.exact {
            return group(withID: entry.id) == exact && exactAction(exact)
        }
        guard let suggestion = entry.suggested, rotatedCopies(in: suggestion.members).isEmpty,
            let fresh = keepRequest(for: suggestion, in: .differing, item: item)
        else { return false }
        return fresh.group == request.group
    }

    public func mergeAll(_ plan: MergePlan, item: (PhotoUID) -> PhotoItem?) async {
        guard canConfirmKeepSuggestions, !plan.isEmpty else { return }
        await perform(plan.entries, bulk: true, item: item)
    }

    /// A keep suggestion can be confirmed now: no merge, load, or check runs, as for a merge.
    public var canConfirmKeepSuggestions: Bool {
        !isRetired && !isMerging && !isReconciling && !isCheckingGroups && reviewProgress == nil
            && !hasInvalidatedGroups && phase != .loading
    }

    /// The merge that confirms `suggestion` in `list`, built from the group as the list shows it now. Nil when the
    /// group changed since the confirmation showed it: it left the list, its copies differ, a copy left the library,
    /// or the rule no longer suggests the shown copy. Then every copy of the group stays.
    private func keepRequest(
        for suggestion: KeepSuggestion, in list: ExactDuplicateReviewList, item: (PhotoUID) -> PhotoItem?
    ) -> ExactDuplicateMergeRequest? {
        guard list == .differing, let current = reviewGroup(list, id: suggestion.groupID),
            current.members == suggestion.members,
            selection(of: current, item: item).suggestion == suggestion,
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

    /// Recheck a confirmation against the current mark. Only Merge All can submit a background task.
    public func confirm(
        _ suggestions: [KeepSuggestion], in list: ExactDuplicateReviewList, item: (PhotoUID) -> PhotoItem?
    ) async -> ReviewKeepOutcome {
        var tally = MergeTally()
        var entries: [Entry] = []
        var admitted: Set<String> = []
        for suggestion in suggestions {
            if canConfirmKeepSuggestions, let request = keepRequest(for: suggestion, in: list, item: item),
                admitted.insert(request.group.id).inserted
            {
                entries.append(Entry(request: request, exact: nil, suggested: suggestion, copies: []))
            } else {
                tally.count(skipped: nil, group: suggestion.groupID, copies: suggestion.members.filter { $0 != suggestion.keep })
            }
        }
        guard !entries.isEmpty else {
            let outcome = ReviewKeepOutcome(tally: tally)
            if !isReconciling && !isMerging {
                dismissMergeResult()
                keepResult = Self.keepResult(for: outcome)
            }
            return outcome
        }
        return await perform(entries, bulk: false, item: item, skipped: tally)
    }

    /// One result after the confirmation finishes.
    static func keepResult(for outcome: ReviewKeepOutcome) -> ExactDuplicateMergeResult? {
        if outcome.failed, outcome.connectionLost || outcome.stayed == nil {
            return ExactDuplicateMergeResult(
                title: L10n.string("duplicates.keep_suggested_failed_title"),
                message: outcome.connectionLost
                    ? L10n.string("backup.issue_network") : L10n.string("duplicates.keep_suggested_failed_unknown"))
        }
        if let stop = outcome.stop {
            return ExactDuplicateMergeResult(
                title: ExactDuplicateMergeNotice.stopped(merged: stop.merged, total: stop.total).title, message: "")
        }
        guard let stayed = outcome.stayed, !stayed.isEmpty else { return nil }
        return ExactDuplicateMergeResult(title: L10n.string("duplicates.kept_title \(stayed.count)"), message: "")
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
        guard !isRetired, !Task.isCancelled, revision == scanRevision else { return }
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
            group.rotated = rotatedCopies(in: scannedByHash[hash]?.members ?? group.members)
            var parts = group.parts(by: fingerprints) { groupPositions[$0] != nil || used.contains($0) }
            for index in parts.indices {
                parts[index].rank(
                    order, facts: page.facts[hash] ?? [:],
                    sizes: page.memberByteSizes[hash] ?? [:])
            }
            guard parts != existing else { continue }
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
        invalidateKeepSuggestions(for: [suggestion.groupID])
        refusedKeepSuggestions[suggestion.groupID] = RefusedKeep(
            suggestion: suggestion, copies: copyStates(of: suggestion.members, item: item), reason: reason,
            requiresFreshEligibility: requiresFreshEligibility || reason != nil)
    }

    private func refusal(of suggestion: KeepSuggestion, item: (PhotoUID) -> PhotoItem?) -> KeepSuggestionAbsence? {
        guard let refusal = refusedKeepSuggestions[suggestion.groupID],
            refusal.suggestion.members == suggestion.members,
            refusal.requiresFreshEligibility
                || (refusal.suggestion == suggestion
                    && refusal.copies == copyStates(of: suggestion.members, item: item))
        else { return nil }
        return .refused(refusal.reason)
    }

    /// Why the group stays in the list.
    static func sentence(for absence: KeepSuggestionAbsence) -> String {
        switch absence {
        case .detailsUnknown: L10n.string("duplicates.keep_none_unknown_details")
        case .refused(.shared): L10n.string("duplicates.kept_reason_shared")
        case .refused(.relatedFileWithoutTwin): L10n.string("duplicates.keep_none_related_file")
        case .refused(.unreadable): L10n.string("duplicates.keep_none_unreadable")
        case .refused(.neededByLocalSource): L10n.string("duplicates.kept_reason_needed_here")
        // The sentences of the merge name no single copy, so they fit a whole group.
        case .refused(let reason?)
        where [.pendingEditReplacement, .waitingForWiFi, .deviceStorageFull, .protonStorageFull].contains(reason):
            ExactDuplicateMergeNotice.keptDuplicates(count: 1, reason: reason).message
        case .refused: L10n.string("duplicates.keep_none_refused")
        }
    }

    /// The spoken label of the button that keeps the suggested copy of `suggestion`: its action and the position
    /// of the suggested copy in its group, so each button of the list says which group it acts on.
    public static func keepButtonAccessibilityLabel(for suggestion: KeepSuggestion, title: String) -> String {
        spokenLabel([title, positionLabel(of: suggestion.keep, in: suggestion.members)])
    }

    /// The message of the confirmation of one group: the shown copy stays, and what moves.
    public func keepConfirmationMessage(for suggestion: KeepSuggestion) -> String {
        if suggestion.givesUpDetails {
            let kept = knownStoredDetails[suggestion.keep] ?? []
            let losesOrientation = suggestion.members.contains { member in
                knownStoredDetails[member]?.contains { $0.names("Camera", "Orientation") && !kept.contains($0) } == true
            }
            if losesOrientation || reviewFacts[suggestion.keep]?.fileLoss?.losesOrientation == true {
                return L10n.string("duplicates.keep_rotated_message")
            }
            return L10n.string("duplicates.keep_chosen_message")
        }
        return L10n.string("duplicates.keep_suggested_message \(suggestion.members.count - 1)")
    }

    /// The title and the text of the explanation beside `copyCountText`.
    public var infoMessage: String { L10n.string("duplicates.info_message") }

    /// Additional copies within exact subsets.
    public var duplicateCount: Int { groupTotals.copies - groupTotals.groups }

    private var hasCheckedGroups: Bool {
        !hasInvalidatedGroups && groupTotals.groups > 0 && groupTotals.unranked == 0
    }

    /// The count for the Duplicates entry. Nil until every remaining group passed the metadata check, or if empty.
    public var knownDuplicateCount: Int? {
        guard !hasInvalidatedGroups, groupTotals.unranked == 0, groupTotals.groups > 0 || !differingByHash.isEmpty else { return nil }
        return duplicateCount + additionalCopies
    }

    /// Keep the route available without a badge while the count is unknown.
    public var collectionBadge: Int { knownDuplicateCount ?? 0 }

    public var canMerge: Bool { canConfirmKeepSuggestions && groupTotals.groups > 0 }

    /// The short confirming button of the Merge All dialog; the title carries the count.
    public var mergeAllConfirmTitle: String { mergeTitle }

    /// The group with `id`. Nil after a merge removed it.
    public func group(withID id: String) -> Group? { groupPositions[id].map { group(at: $0) } }

    // MARK: - The viewer of a group

    /// The group that holds `member` now. A group can split while the viewer shows one of its photos, so every action
    /// of the viewer finds the group of the photo on screen when the person taps it.
    public func group(containing member: PhotoUID) -> Group? {
        groups.first { $0.members.contains(member) }
    }

    /// The title and the symbol of the action that merges a group.
    public var mergeTitle: String { L10n.string("duplicates.merge") }
    public var mergeSymbol: String { "arrow.triangle.merge" }

    /// The group of `member` can be merged now: the photo is still in a group, and no merge or load runs.
    public func canMerge(containing member: PhotoUID) -> Bool {
        canMerge && group(containing: member).map(exactAction) == true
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
                let remains = group.remove(uids, keptReason: group.keptReason)
                replacements[GroupPosition(slot: slot, offset: offset)] = remains ? [group] : []
            }
        }
        publishGroupChanges(replacements)
        leaveDerivedLists(trashed)
    }

    public private(set) var possibleCheckFailed = false

    /// Publish one snapshot. If a read failed, keep only groups that still agree with the newer exclusions.
    func checkSimilar() async {
        var next = checkedLists
        var known = scannedGroups.map(\.members)
        var failed = false
        for list in [ExactDuplicateReviewList.possible, .moments] {
            guard let policy = list.policy, !isRetired, !Task.isCancelled else { return }
            if var scan = await finder.possibleDuplicates(excluding: known, policy: policy) {
                if list == .possible, let picture {
                    scan = PossibleDuplicateScan(
                        groups: await policy.groupsOfSamePictures(in: scan, picture: picture),
                        byteSizes: scan.byteSizes, fingerprints: scan.fingerprints)
                }
                next[list] = CheckedReviewList(scan: scan, policy: policy)
            } else {
                failed = true
                let excluded = Set(known.flatMap { $0.dropFirst() })
                if let left = next[list]?.without(excluded, needsPicture: true) { next[list] = left }
            }
            if list == .possible { known += next[list]?.groups.map(\.members) ?? [] }
        }
        guard !isRetired, !Task.isCancelled else { return }
        possibleCheckFailed = failed
        checkedLists = next.mapValues { $0.without(trashedSinceLoad, needsPicture: picture != nil) ?? $0 }
    }

    private func stopDifferentFileChecks() {
        differentFileChecks?.cancel()
        differentFileChecks = nil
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
        if !isReconciling { pendingReasons.removeAll() }
        reranking?.cancel()
        reranking = nil
        stopDifferentFileChecks()
        loadGeneration += 1
        let generation = loadGeneration
        defer { if generation == loadGeneration, ranking == nil { isCheckingGroups = false } }
        phase = .loading
        trashedSinceLoad = []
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
        // An open screen checks for different files once the identical copies are known.
        guard checksAllGroups, checksDifferentFiles, generation == loadGeneration, !Task.isCancelled else { return }
        differentFileChecks = Task(priority: .utility) { [weak self] in
            await self?.checkSimilar()
        }
    }

    /// Cached fingerprints alone cannot establish whether the marked copy preserves all details.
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
        let missingFields = groupsWithoutStoredFields.union(pendingRanks)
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
                let suggestion = selection(of: current, item: { byID[$0] }, checkingRefusal: false).suggestion,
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
        stopDifferentFileChecks()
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
                let changed = scannedByHash[scanned.contentHash].map { Set($0.members) != Set(scanned.members) } ?? false
                if changed {
                    for member in scanned.members {
                        knownStoredDetails[member] = nil
                        reviewFacts[member] = nil
                    }
                }
                let order = fallback[scanned.id] ?? scanned.members
                let parts = knownParts(of: scanned, known: known, earlier: earlier, avoiding: usedIDs)
                if parts.isEmpty { nonDuplicates += 1 }
                for part in parts {
                    let size = scan.byteSizes[part.contentHash]
                    // A group keeps its ranking while its members and metadata stay, also when
                    // another part of its bytes took its place meanwhile, for example after that part merged.
                    let isSame = { (earlier: Group) in
                        !changed
                            && earlier.scanGroup.hashKeyEpoch == part.hashKeyEpoch && Set(earlier.members) == Set(part.members)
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
                        shown.append(kept)
                        continue
                    }
                    let members =
                        group.members.count == order.count ? order : order.filter(Set(group.members).contains)
                    var new = Group(scanGroup: group, members: members, kept: members[0])
                    new.byteSize = size ?? earlier[group.id]?.byteSize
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
    /// as kept keeps the group's ID. Only active rankings can publish a page.
    private func apply(_ page: ExactDuplicateRankingPage, token: UUID, revision: UInt64) {
        guard rankingPublication.owns(token), revision == scanRevision else { return }
        rememberReviewTags(page)
        if token == rankingToken, let progress = rankingProgress {
            rankingProgress = ExactDuplicateScanProgress(
                completed: min(progress.completed + page.groupCount, progress.total), total: progress.total)
            // An index rescan can add work to this worker; hold its displayed percentage until it catches up.
            rankingFraction = max(rankingFraction, checkedFraction ?? 0)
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
            var group = replacements[index]?.first ?? group(at: index)
            remember(
                fingerprints, storedDetails: page.storedDetails[id] ?? [:], facts: page.facts[id] ?? [:],
                shared: page.shared[id] ?? [])
            let hash = group.scanGroup.contentHash
            noteFreshRanking(page, id: id, hash: hash)
            affectedHashes.insert(hash)
            group.rotated = rotatedCopies(in: scannedByHash[hash]?.members ?? group.members)
            var parts = group.parts(by: fingerprints) { groupPositions[$0] != nil || additionalIDs.contains($0) }
            additionalIDs.formUnion(parts.map(\.id))
            for position in parts.indices {
                parts[position].rank(
                    order, facts: page.facts[id] ?? [:],
                    sizes: page.memberByteSizes[id] ?? [:])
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
            reviewFacts[member] = facts[member]
            if let fact = facts[member] {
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
        freshlyRankedGroups = freshlyRankedGroups.filter { scannedByHash[$0.key]?.members == $0.value }
        refusedKeepSuggestions = refusedKeepSuggestions.filter { id, refusal in
            guard let group = scannedByHash[id] else { return false }
            return Set(group.members) == Set(refusal.suggestion.members)
        }
    }

    /// Rebuilds the differing list after a scan or after copies leave the library.
    private func showDifferingGroups() {
        presented = Sections()
        pendingReasons = pendingReasons.filter { scannedByHash[$0.key] != nil }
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
            let previous = additionalByHash[hash] ?? 0
            let extra = current.map { group in
                group.members.count - 1 - (groupSlotsByHash[hash] ?? []).reduce(0) { count, slot in
                    count + groupSlots[slot].reduce(0) { $0 + $1.members.count - 1 }
                }
            }
            additionalByHash[hash] = extra
            if previous != (extra ?? 0) { additionalCopies += (extra ?? 0) - previous }
            let shown = Set(current?.members ?? [])
            for member in earlier?.members ?? [] where !shown.contains(member) { differingSizes[member] = nil }
            for member in shown where differingSizes[member] != scannedSizes[hash] {
                differingSizes[member] = scannedSizes[hash]
            }
        }
    }

    /// The copies in `trashed` left the library, so they leave every list that the scans and checks derived, at once.
    private func leaveDerivedLists(_ trashed: Set<PhotoUID>) {
        leaveDifferingGroups(trashed)
        trashedSinceLoad.formUnion(trashed)
        // Only a list that changes is assigned, because each assignment draws the screen again.
        for (list, checked) in checkedLists {
            if let left = checked.without(trashed, needsPicture: picture != nil) { checkedLists[list] = left }
        }
    }

    @ObservationIgnored private(set) var reranking: Task<Void, Never>?
    @ObservationIgnored private var pendingRanks: Set<String> = []

    /// The copies in `trashed` left the library, so they leave the differing copies at once, without a new scan.
    private func leaveDifferingGroups(_ trashed: Set<PhotoUID>) {
        let hashes = Set(trashed.flatMap { scannedHashesByMember[$0] ?? [] })
        guard !hashes.isEmpty else { return }
        scanRevision &+= 1
        var replacements: [GroupPosition: [Group]] = [:]
        for hash in hashes {
            guard let group = scannedByHash[hash] else { continue }
            let remaining = group.members.filter { !trashed.contains($0) }
            scannedByHash[hash] = group.keeping(remaining)
            if remaining.count > 1 {
                pendingRanks.insert(hash)
                for member in remaining {
                    knownStoredDetails[member] = nil
                    reviewFacts[member] = nil
                }
                for slot in groupSlotsByHash[hash] ?? [] {
                    for (offset, part) in groupSlots[slot].enumerated() {
                        var updated = part
                        updated.memberFacts = [:]
                        updated.rotated = []
                        replacements[GroupPosition(slot: slot, offset: offset)] = [updated]
                    }
                }
            }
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
        publishGroupChanges(replacements)
        updateDifferingGroups(for: hashes)
        guard !pendingRanks.isEmpty, !isRetired, !hasInvalidatedGroups else { return }
        reranking?.cancel()
        let revision = scanRevision
        let requested = pendingRanks.compactMap { scannedByHash[$0] }.filter { $0.members.count > 1 }
        reranking = Task { [weak self, finder] in
            await finder.rankMembers(of: requested) { [weak self] page in
                await self?.takeFreshFingerprints(page, revision: revision)
            }
            guard let self, !Task.isCancelled, revision == self.scanRevision else { return }
            self.pendingRanks = self.pendingRanks.filter { hash in
                self.scannedByHash[hash]?.members.contains { self.knownStoredDetails[$0] == nil } == true
            }
            self.reranking = nil
        }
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

    public func merge(groupID: String) async {
        guard canMerge, let group = group(withID: groupID), exactAction(group) else { return }
        await merge(group, confirmed: nil)
    }

    /// Only the first ranked copy can give up details after confirmation.
    nonisolated public static func keepToConfirm(of group: Group) -> KeepSuggestion? {
        guard group.kept == group.members.first, let details = group.scanGroup.fingerprint,
            let givenUp = group.memberFacts[group.kept]?.givenUp
        else { return nil }
        if givenUp.isEmpty {
            guard !group.rotated.isEmpty else { return nil }
            return KeepSuggestion(groupID: group.id, members: group.members, keep: group.kept)
        }
        return KeepSuggestion(
            groupID: group.id, members: group.members, keep: group.kept,
            shown: group.members.reduce(into: [:]) { $0[$1] = details },
            givenUp: givenUp)
    }

    /// Merges the group of `choice` after the person confirmed it. A group that changed since then stays.
    public func merge(confirming choice: KeepSuggestion) async {
        guard canMerge, let group = group(withID: choice.groupID), exactAbsence(group) == nil,
            Self.keepToConfirm(of: group) == choice
        else { return }
        await merge(group, confirmed: choice)
    }

    private func merge(_ group: Group, confirmed: KeepSuggestion?) async {
        let request: ExactDuplicateMergeRequest
        if let confirmed, let shown = confirmed.shown {
            request = .init(group: group.scanGroup, confirmedChoice: group.kept, shown: shown, givenUp: confirmed.givenUp)
        } else {
            request = .init(group: group.scanGroup, kept: group.kept)
        }
        await perform([Entry(request: request, exact: group, suggested: nil, copies: [])], bulk: false, item: { _ in nil })
    }

    /// Ends this account's ownership. Owned copies stop; other batch work joins before ownership ends.
    func retire() {
        isRetired = true
        reranking?.cancel()
        reviewProgress = nil
        stopDifferentFileChecks()
        mergeRun?.stopCopies()
        // Invalidate suspended reads without cancelling the joined index build.
        loadGeneration += 1
        rescanAfterMerge = false
        stopRanking()
        stopMergeAll()
    }

    /// Stops owned copies. The running group finishes; no further group starts.
    public func stopMergeAll() {
        guard canStopMergeAll else { return }
        mergeRun?.stopCopies()
        isStoppingMergeAll = true
        // A paused run wakes up to stop.
        wakeMergeResumers()
    }

    /// Merge All starts no further batch until `resumeMerging()`. The pause applies at
    /// once, so a `resumeMerging()` that follows always wins. A Merge All that a continued processing task carries goes on.
    public func pauseMerging() {
        guard isMergingAll, !continuesInBackground else { return }
        isMergePaused = true
        if isMergeBatchRunning { batchOverlappedPause = true }
    }

    /// Returns when the current batch finishes, so the platform can hold the app awake
    /// until then.
    public func runningMergeWorkEnded() async {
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

    /// A single confirmation, Merge All and its retry share one run and publish one result after reconciliation.
    @discardableResult
    private func perform(
        _ entries: [Entry], bulk: Bool, item: (PhotoUID) -> PhotoItem?, skipped: MergeTally = .init(),
        retrying: Bool = false
    ) async -> ReviewKeepOutcome {
        var groups = retrying ? counts : GroupCounts()
        let priorCopies = retrying ? mergedCopies : 0
        if retrying { groups.failed -= entries.count }
        dismissMergeResult()
        var tally = skipped
        let total = entries.count + skipped.skippedGroups.count
        let reportsProgress = bulk || entries.contains { $0.suggested != nil }
        isMerging = true
        isMergingAll = reportsProgress
        if bulk { mergeAllStarted?() }
        var moved: [PhotoUID] = []
        var unsettled: [Entry] = []
        var staleGroups: [ExactDuplicateGroup] = []
        var reload = false
        var failed = groups.failed + groups.waiting
        var retry: [Entry] = []
        let run = ExactDuplicateMergeRun(members: entries.flatMap(\.request.group.members))
        let end = await runMergeBatches(entries, all: reportsProgress, in: run, valid: {
            !bulk || self.stillEligible($0, item: item)
        }) { results in
            var replacements: [GroupPosition: [Group]] = [:]
            var trashed: [PhotoUID] = []
            for (entry, result) in results {
                let id = entry.id
                pendingReasons[id] = nil
                guard let result else {
                    groups.failed += 1
                    tally.count(skipped: nil, group: id, copies: entry.others)
                    pendingReasons[id] = L10n.string("duplicates.group_changed")
                    continue
                }
                switch result {
                case .success(.merged(let keeper, let copies, let kept)):
                    let remaining = keeper == entry.request.kept ? entry.others : entry.request.group.members.filter {
                        kept[$0] != nil
                    }
                    tally.count(moved: copies, keptDuplicates: kept, others: remaining)
                    if Set(copies) == Set(entry.others), kept.isEmpty {
                        groups.merged += 1
                    } else if kept.values.contains(where: { $0.isUnfinishedCopy }) {
                        groups.waiting += 1
                    } else {
                        groups.failed += 1
                    }
                    trashed += copies
                    if copies.isEmpty && kept.isEmpty { failed += 1 }
                    let reason = Self.firstReason(in: kept.values)
                    if let suggestion = entry.suggested {
                        if keeper != suggestion.keep || kept.values.contains(.differentDetails) {
                            staleGroups.append(entry.request.group)
                        }
                        if let reason {
                            if reason.isUnfinishedCopy {
                                pendingReasons[id] = ExactDuplicateMergeNotice.keptDuplicates(count: kept.count, reason: reason).message
                            } else {
                                refuse(suggestion, because: reason, item: item)
                            }
                        }
                    } else if let group = entry.exact, let position = groupPositions[id] {
                        var current = self.group(at: position)
                        if kept.values.contains(.differentDetails)
                            || (keeper != group.kept && !copies.contains(group.kept) && kept[group.kept] == nil)
                        {
                            forgetFingerprints(of: group)
                            reload = true
                        }
                        if current.remove(copies, keptReason: reason) {
                            if current.members.contains(keeper) { current.kept = keeper }
                            if current != self.group(at: position) { replacements[position] = [current] }
                        } else {
                            replacements[position] = []
                        }
                    }
                case .success(.skipped(let reason)):
                    groups.failed += 1
                    tally.count(skipped: reason, group: id, copies: entry.others)
                    pendingReasons[id] = reason == .keptUnreadable
                        ? ExactDuplicateMergeNotice.keptPhotoUnreadable.message : L10n.string("duplicates.group_changed")
                    if let suggestion = entry.suggested {
                        refuse(suggestion, because: nil, item: item, requiresFreshEligibility: reason == .keptUnreadable)
                        if reason != .keptUnreadable { staleGroups.append(entry.request.group) }
                    } else if let group = entry.exact {
                        if reason != .keptUnreadable {
                            forgetFingerprints(of: group)
                            reload = true
                        }
                    }
                    if reason == .keptLeftLibraryDuringMerge { failed += 1 }
                case .failure(let error):
                    if (Task.isCancelled || isStoppingMergeAll) && (error is CancellationError || UploadError.isCancellation(error)) {
                        groups.waiting += 1
                        continue
                    }
                    groups.failed += 1
                    failed += 1
                    if entry.suggested != nil { unsettled.append(entry) }
                    pendingReasons[id] = switch (error as? any FailureClassifiable)?.failureCause {
                    case .accountStorage: L10n.string("duplicates.kept_reason_proton_storage")
                    case .deviceStorage: L10n.string("duplicates.kept_reason_device_storage")
                    case .network: L10n.string("backup.issue_network")
                    default: BackupSyncRunner.isTransientNetwork(error)
                        ? L10n.string("backup.issue_network") : ExactDuplicateMergeNotice.failed.message
                    }
                    if bulk, Self.canRetryMerge(after: error) { retry.append(entry) }
                }
            }
            publishGroupChanges(replacements)
            invalidateKeepSuggestions(for: Set(results.map { $0.0.request.group.contentHash }))
            moved += trashed
            if !trashed.isEmpty {
                didTrashElsewhere(trashed)
                await didTrash(trashed)
            }
        }
        let stopped = isStoppingMergeAll || Task.isCancelled || isRetired
        for entry in entries[end.handled...] { tally.count(unattempted: entry.others) }
        isReconciling = true
        isMerging = false
        if !isRetired, !staleGroups.isEmpty { await readFreshFingerprints(of: staleGroups) }
        if !isRetired, !reload, !staleGroups.isEmpty || !unsettled.isEmpty,
            await scan(generation: loadGeneration)
        {
            await rank(around: 0)
        }
        await refreshAfterMergeRun(reload: reload)
        var stayed: [PhotoUID]? = tally.stayed
        if !unsettled.isEmpty {
            let present = isRetired ? nil : await finder.activeCopiesAfterFailedMerge(unsettled.flatMap(\.request.group.members))
            for entry in unsettled {
                let active = entry.others.filter { present?.contains($0) == true }
                if active.isEmpty { stayed = nil } else { stayed?.append(contentsOf: active) }
            }
        }
        let stop = stopped && tally.mergedGroups < total ? KeepStop(merged: tally.mergedGroups, total: total) : nil
        let outcome = ReviewKeepOutcome(
            moved: moved, stayed: stayed, skipped: tally.skippedGroups, failed: failed > 0,
            connectionLost: end.connectionLost, stop: stop, reason: tally.reason)
        if bulk {
            groups.waiting += entries.count - end.handled
            counts = groups
        }
        mergedCopies = priorCopies + moved.count
        if bulk && !stopped { retryEntries = retry.filter { stillEligible($0, item: item) } }
        if !bulk, entries.contains(where: { $0.suggested != nil }) {
            keepResult = Self.keepResult(for: outcome)
        } else if end.connectionLost && !stopped {
            notice = .connectionLost(merged: bulk ? tally.mergedGroups : nil, total: total)
        } else if bulk, let stop {
            notice = .stopped(merged: stop.merged, total: stop.total)
        } else if bulk && (failed > 0 || !tally.skippedGroups.isEmpty || end.handled < entries.count) {
            let count = groups.failed + groups.waiting
            notice = .partialFailure(failed: count, total: groups.total, canRetry: !retryEntries.isEmpty)
        } else {
            notice = Self.notice(kept: tally.kept, keptPhotoUnreadable: tally.keptPhotoUnreadable, failed: failed > 0)
        }
        mergeAllReachedItsEnd = !end.stopped && !stopped && tally.mergedGroups > 0 && end.handled == entries.count
        endMergeRun()
        isReconciling = false
        return outcome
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

    private struct MergeRunEnd {
        let handled: Int
        let stopped: Bool
        var connectionLost = false
    }

    private typealias Output = Result<ExactDuplicateMergeOutcome, any Error>

    /// The finder returns a contiguous prefix. Pair each answer with its frozen request at that boundary.
    private func runMergeBatches(
        _ entries: [Entry], all: Bool, in run: ExactDuplicateMergeRun, valid: (Entry) -> Bool,
        handle: ([(Entry, Output?)]) async -> Void
    ) async -> MergeRunEnd {
        if all {
            mergeAllProgress = ExactDuplicateScanProgress(completed: 0, total: entries.count)
            mergeAllFraction = 0
            mergeAllBytes = nil
        }
        mergeRun = run
        defer { if mergeRun === run { mergeRun = nil } }
        var handled = 0
        while handled < entries.count {
            if all { await waitWhileMergePaused() }
            guard !isStoppingMergeAll, !Task.isCancelled, !isRetired else {
                return MergeRunEnd(handled: handled, stopped: true)
            }
            let batch = entries[handled..<min(handled + Self.mergeBatchSize, entries.count)]
            let requests = batch.filter(valid).map(\.request)
            batchOverlappedPause = false
            var results = requests.isEmpty ? [] : await mergeBatch(requests, offset: handled, in: run)
            if all, batchOverlappedPause {
                results = await retryInterruptedGroups(of: requests, results: results, in: run)
            }
            let received = Dictionary(uniqueKeysWithValues: zip(requests.map(\.group.id), results))
            let submitted = Set(requests.map(\.group.id))
            var answers: [(Entry, Output?)] = []
            for entry in batch {
                if let result = received[entry.id] {
                    answers.append((entry, result))
                } else if !submitted.contains(entry.id) {
                    answers.append((entry, nil))
                } else { break }
            }
            handled += answers.count
            await handle(answers)
            if all { advanceMergeAll(to: (handled, 0, nil), in: run) }
            if results.endsWithLostConnection {
                return MergeRunEnd(handled: handled, stopped: true, connectionLost: true)
            }
            if answers.isEmpty || (all && !results.isEmpty && results.allSatisfy({ (try? $0.get()) == nil })) {
                return MergeRunEnd(handled: handled, stopped: true)
            }
        }
        return MergeRunEnd(handled: handled, stopped: false)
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
        _ requests: [ExactDuplicateMergeRequest], offset: Int, in run: ExactDuplicateMergeRun
    ) async -> [Result<ExactDuplicateMergeOutcome, any Error>] {
        run.beginBatch { [weak self, weak run] progress in
            Task { @MainActor in
                guard let run else { return }
                var progress = progress
                progress.groups += offset
                self?.advanceMergeAll(to: progress, in: run)
            }
        }
        isMergeBatchRunning = true
        let results = await finder.merge(requests, in: run)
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
        let retried = await mergeBatch(interrupted.map { batch[$0] }, offset: 0, in: run)
        var updated = results
        for (index, result) in zip(interrupted, retried) { updated[index] = result }
        return updated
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

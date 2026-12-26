import CryptoKit
import Foundation
import PhotosCore

/// Decides how a completed timeline enumeration is published and cached.
/// The token read before the listing is the one that is stored, so an event that arrives during the load forces a
/// later validation pass.
struct TimelineLoadCommitDecision: Equatable {
    /// Token stored beside the inventory. Nil keeps a partially enriched result memory-only.
    let persistedValidationToken: String?
    /// Baseline given to the shared change monitor. An empty value forces the next successful probe to refresh.
    let monitorBaseline: String
}

enum TimelineLoadCommitPolicy {
    /// `continuityProofPending` is true for a listing after a lost event history that the quiet window has not proven
    /// yet. Its library can be shown, but it is not saved and its cursor is not kept.
    static func decide(
        startEventToken: String,
        enrichmentComplete: Bool,
        continuityProofPending: Bool = false
    ) -> TimelineLoadCommitDecision {
        guard enrichmentComplete, !continuityProofPending else {
            return TimelineLoadCommitDecision(
                persistedValidationToken: nil,
                monitorBaseline: ""
            )
        }
        return TimelineLoadCommitDecision(
            persistedValidationToken: startEventToken,
            monitorBaseline: startEventToken
        )
    }
}

/// In-memory proof window used only after the server invalidates event history. The server exposes no
/// inventory snapshot marker, so one full listing can still lag the event cursor and must remain uncommitted.
struct TimelineContinuityRecoveryState: Sendable, Equatable {
    let cursor: String
    let inventory: TimelineContinuityInventory
    let firstObservedAt: ContinuousClock.Instant
    let qualifiedPassCount: Int
}

enum TimelineContinuityRecoveryDecision: Sendable, Equatable {
    case restartWindow
    case wait(TimelineContinuityRecoveryState)
    case ready
}

enum TimelineContinuityRecoveryPolicy {
    static let secondPassDelay: Duration = .seconds(12)
    static let finalPassDelay: Duration = .seconds(30)
    /// The listings that may run without a proof before `repeatedListingDelay` applies: two complete windows.
    static let promptListings = 6
    /// The wait between two listings while the proof does not finish, for example because the library always changes.
    static let repeatedListingDelay: Duration = .seconds(600)

    /// Early monitor retries must not traverse the complete Photos listing until the next qualified sample time, and
    /// a proof that does not finish must not list the library without a pause.
    static func isListingDue(
        previous: TimelineContinuityRecoveryState?,
        listings: Int,
        lastListingAt: ContinuousClock.Instant?,
        now: ContinuousClock.Instant
    ) -> Bool {
        if listings >= promptListings, let lastListingAt, lastListingAt.duration(to: now) < repeatedListingDelay {
            return false
        }
        guard let previous else { return true }
        let requiredDelay = previous.qualifiedPassCount >= 2 ? finalPassDelay : secondPassDelay
        return previous.firstObservedAt.duration(to: now) >= requiredDelay
    }

    /// Requires three identical full listings over one quiet window. The first pass starts the window. A
    /// matching pass at 12 seconds qualifies the second sample. A later matching pass at 30 seconds qualifies
    /// the third. Identical means that `namedFiles`, the files that an event named since the cursor of the first pass,
    /// explain every difference. Nil means that these events are not known; then all prior samples are discarded.
    /// The text of a later cursor proves nothing: the server can name another one without an event.
    /// A pass counts from the start of its listing, so a listing that a person asked for early proves nothing.
    static func decide(
        previous: TimelineContinuityRecoveryState?,
        startCursor: String,
        inventory: TimelineContinuityInventory,
        namedFiles: Set<String>?,
        listedAt: ContinuousClock.Instant,
        now: ContinuousClock.Instant
    ) -> TimelineContinuityRecoveryDecision {
        guard let namedFiles else { return .restartWindow }
        guard let previous,
            previous.cursor == startCursor,
            previous.inventory.matches(inventory, namedFiles: namedFiles)
        else {
            return .wait(
                TimelineContinuityRecoveryState(
                    cursor: startCursor,
                    inventory: inventory,
                    firstObservedAt: now,
                    qualifiedPassCount: 1
                ))
        }

        let elapsed = previous.firstObservedAt.duration(to: listedAt)
        if previous.qualifiedPassCount >= 2, elapsed >= finalPassDelay {
            return .ready
        }
        if previous.qualifiedPassCount == 1, elapsed >= secondPassDelay {
            return .wait(
                TimelineContinuityRecoveryState(
                    cursor: previous.cursor,
                    inventory: previous.inventory,
                    firstObservedAt: previous.firstObservedAt,
                    qualifiedPassCount: 2
                ))
        }
        return .wait(previous)
    }
}

/// Stateful bridge seam for the complete continuity-recovery lifecycle. Production and tests use the same
/// eligibility, qualification, and persistence boundary, so a failed save cannot consume the recovery cursor.
final class TimelineContinuityRecoveryCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var storedState: TimelineContinuityRecoveryState?
    /// The listings since the last proof. A restarted window keeps them, so its listings stay bounded, too.
    private var listings = 0
    private var lastListingAt: ContinuousClock.Instant?
    private var personAwaitsListing = false

    var state: TimelineContinuityRecoveryState? {
        lock.withLock { storedState }
    }

    func reset() {
        lock.withLock { storedState = nil }
    }

    /// Lets the next listing run without a wait. The window keeps its times.
    func listAtOnce() {
        lock.withLock { personAwaitsListing = true }
    }

    /// Throws while the next listing must wait, so the monitor sends no request for a load that cannot list.
    func requireListingDue(now: ContinuousClock.Instant) throws {
        let isDue = lock.withLock {
            personAwaitsListing
                || TimelineContinuityRecoveryPolicy.isListingDue(
                    previous: storedState, listings: listings, lastListingAt: lastListingAt, now: now)
        }
        guard isDue else { throw TimelineContinuityRecoveryPendingError() }
    }

    /// Checks the quiet-window schedule before it invokes the production Photos-list closure. Early retries therefore
    /// cannot traverse the complete inventory by accident. A listing counts from its start, also when it fails.
    func fetchInventory<Entry>(
        now: ContinuousClock.Instant,
        fetch: () async throws -> [Entry]
    ) async throws -> [Entry] {
        try requireListingDue(now: now)
        lock.withLock {
            personAwaitsListing = false
            listings += 1
            lastListingAt = now
        }
        return try await fetch()
    }

    /// Records one authoritative inventory pass and returns whether it completes the proof. The caller may show the
    /// library of an unproven pass, but must not save it. `namedFiles` comes from a read of the events since the start
    /// cursor that ran after this listing. Without it the pass throws, and the caller shows nothing.
    func qualify(
        startCursor: String,
        inventory: TimelineContinuityInventory,
        namedFiles: Set<String>?,
        now: ContinuousClock.Instant
    ) throws -> Bool {
        // Nil: the window restarted, so this pass proves nothing and the caller shows nothing.
        let ready = lock.withLock { () -> Bool? in
            switch TimelineContinuityRecoveryPolicy.decide(
                previous: storedState,
                startCursor: startCursor,
                inventory: inventory,
                namedFiles: namedFiles,
                listedAt: lastListingAt ?? now,
                now: now
            ) {
            case .restartWindow:
                storedState = nil
                return nil
            case .wait(let nextState):
                storedState = nextState
                return false
            case .ready:
                return true
            }
        }
        guard let ready else { throw TimelineContinuityRecoveryPendingError() }
        return ready
    }

    /// Runs the real inventory-and-token save boundary. A qualified recovery clears its memory-only proof only
    /// after persistence succeeds. A failed save keeps the proof and forces the monitor to retain its old cursor.
    func persist(
        recoveryQualified: Bool,
        save: () -> Bool
    ) throws -> Bool {
        let cacheSaved = save()
        guard
            TimelineContinuityPersistencePolicy.permitsMonitorAdvance(
                recoveryQualified: recoveryQualified,
                cacheSaved: cacheSaved
            )
        else {
            throw TimelineContinuityRecoveryPendingError()
        }
        if recoveryQualified {
            lock.withLock {
                storedState = nil
                listings = 0
                lastListingAt = nil
            }
        }
        return cacheSaved
    }
}

enum TimelineContinuityPersistencePolicy {
    /// Once the quiet window qualifies, only a successful atomic inventory-and-token save may advance the
    /// monitor. A failed save must retry the same qualified recovery instead of consuming its cursor in memory.
    static func permitsMonitorAdvance(recoveryQualified: Bool, cacheSaved: Bool) -> Bool {
        !recoveryQualified || cacheSaved
    }
}

/// One complete listing, reduced to what the comparison of a recovery window needs: 48 bytes for each photo, and one
/// array with 16 bytes for each attached file. Measured for 200,000 photos: 9 MB without files, 18 MB with one file
/// each, less than a fifth of the listing that the load holds anyway. It is dropped when the proof completes.
struct TimelineContinuityInventory: Sendable, Equatable {
    /// The first half of a SHA-256 digest.
    private typealias Digest = SIMD2<UInt64>

    private struct Photo: Equatable {
        let id: Digest
        let fields: Digest
        /// In listing order, which chooses the motion of a Live Photo.
        let files: [Digest]
    }

    private let photos: [Photo]

    /// Page order and tag order prove nothing, so neither counts.
    init(entries: [PhotosListEntry]) {
        photos = entries.map { entry in
            let tags = entry.tags.sorted().map(String.init).joined(separator: ",")
            return Photo(
                id: Self.digest(entry.linkID), fields: Self.digest("\(entry.captureTime.bitPattern) \(tags)"),
                files: entry.relatedPhotos.map { Self.digest($0.linkID) })
        }.sorted { $0.id == $1.id ? Self.precedes($0.fields, $1.fields) : Self.precedes($0.id, $1.id) }
    }

    /// Whether the events that named `namedFiles` explain every difference to `other`. The next load reads these events
    /// again, so a named photo may differ. A photo that is not named must be in both listings with the same fields and
    /// the same files; only the files that an event named may differ in its list.
    func matches(_ other: Self, namedFiles: Set<String>) -> Bool {
        let named = Set(namedFiles.map(Self.digest))
        var rest = other.photos[...]
        for photo in photos {
            while let next = rest.first, Self.precedes(next.id, photo.id) {
                guard named.contains(next.id) else { return false }
                rest.removeFirst()
            }
            guard let same = rest.first, same.id == photo.id else {
                guard named.contains(photo.id) else { return false }
                continue
            }
            rest.removeFirst()
            if named.contains(photo.id) { continue }
            guard photo.fields == same.fields,
                photo.files.filter({ !named.contains($0) }) == same.files.filter({ !named.contains($0) })
            else { return false }
        }
        return rest.allSatisfy { named.contains($0.id) }
    }

    private static func precedes(_ lhs: Digest, _ rhs: Digest) -> Bool { (lhs.x, lhs.y) < (rhs.x, rhs.y) }

    private static func digest(_ value: String) -> Digest {
        SHA256.hash(data: Data(value.utf8)).withUnsafeBytes { $0.loadUnaligned(as: Digest.self) }
    }
}

struct TimelineLocalInventoryChanged: TimelineInventoryConvergenceError {}

struct TimelineContinuityRecoveryPendingError: LocalizedError, TimelineInventoryConvergenceError {
    var errorDescription: String? {
        "The Proton Photos inventory is still converging after its event history was reset."
    }
}

enum TimelineInventorySource: Equatable {
    case sdkCache
    case authoritativePhotosList
    /// The stored inventory with the local evidence applied. No listing runs (see `TimelineLocalRebuild`).
    case localStore
    /// The stored inventory updated from the volume events since its cursor. No listing runs (see
    /// `TimelineEventDelta`). Only a load that would list the whole library takes it, and only when its checks agreed.
    case eventDelta
}

/// Versioned envelope for the event token paired with a persisted Photos inventory. A contract bump invalidates
/// only fast-path validation and forces one authoritative listing; the cached rows remain visible while it runs.
/// v3: rows that the Proton Drive SDK before 0.34.0 enumerated hold capture times shifted by the device's UTC offset.
/// `LibraryChangeMonitorSeedPolicy` reads the same envelope; `InventoryValidationEnvelope` holds it once.
enum TimelineInventoryValidationTokenPolicy {
    private static let envelopeStem = InventoryValidationEnvelope.stem

    static func persistedToken(remoteEventToken: String) -> String {
        InventoryValidationEnvelope.token(for: remoteEventToken)
    }

    /// The event cursor of any envelope `photos-inventory-v<digits>:`, also of an earlier or a later build, so a saved
    /// cursor stays valid. Such a token never equals a current one unless it carries the current envelope.
    static func remoteEventToken(from persistedToken: String?) -> String? {
        guard let persistedToken else { return nil }
        guard persistedToken.hasPrefix(envelopeStem) else { return persistedToken }
        let afterStem = persistedToken.dropFirst(envelopeStem.count)
        let version = afterStem.prefix(while: { $0.isASCII && $0.isNumber })
        let rest = afterStem.dropFirst(version.count)
        guard !version.isEmpty, rest.first == ":" else { return persistedToken }
        return String(rest.dropFirst())
    }
}

enum TimelineInventoryVisibilityError: LocalizedError, TimelineInventoryConvergenceError {
    case pendingUploadsNotVisible(Int)
    case remoteChangesNotVisible(Int)

    var errorDescription: String? {
        switch self {
        case .pendingUploadsNotVisible(let count):
            "The server listing has not exposed \(count) completed upload(s) yet."
        case .remoteChangesNotVisible(let count):
            "The server listing has not exposed \(count) remotely changed photo(s) yet."
        }
    }
}

/// Uses one complete metadata listing for cold or changed inventories. SDK enumeration is retained only
/// for unchanged inventories: SDK 0.25 otherwise resolves the photos root again for every timeline page
/// and needs separate tag listings afterward.
enum TimelineInventorySourcePolicy {
    static func decide(
        cachedEventToken: String?,
        currentEventToken: String,
        hasPendingLocalUploads: Bool,
        hasUnmaterializedLocalEvidence: Bool,
        canRebuildLocally: Bool = false
    ) -> TimelineInventorySource {
        if hasPendingLocalUploads || hasUnmaterializedLocalEvidence { return .authoritativePhotosList }
        guard let cachedEventToken, cachedEventToken == currentEventToken else { return .authoritativePhotosList }
        return canRebuildLocally ? .localStore : .sdkCache
    }
}

/// The files that the volume events since the cached listing made active or removed. The last event of a file wins.
struct TimelineRemoteEventChanges: Equatable {
    /// Photos-share files the next listing must contain.
    var active: Set<String> = []
    /// Files that were deleted or moved to the trash. The photos listing can still return them for a short time.
    var removed: Set<String> = []
    /// The range in feed order when it fits the comparison limits. Visibility sets can also represent larger ranges.
    var pages: [VolumeEventPage] = []

    /// The feed was read to its last page.
    var isWholeRange = false
    /// An event whose kind or state this app does not know: nobody can say what it changed.
    var hasUnknownEvent = false

    /// Every file that the range made active or removed, or nil when the range does not tell.
    var namedFiles: Set<String>? { isWholeRange && !hasUnknownEvent ? active.union(removed) : nil }
}

/// Which changed files the photos listing must show before a load may commit. A related file, such as the original of
/// an edit, its edit data, or a Live Photo video, shows only through its main photo. When that main photo moves to the
/// trash, the server keeps the related file active and sends no event for it, yet no listing shows it again.
enum TimelineRemoteVisibilityRequirement {
    typealias Link = RemoteLinkVisibility

    /// The main photos whose state decides whether the listing must show the given related files.
    static func mainPhotoLinkIDs(of links: [String: Link]) -> Set<String> {
        Set(links.values.compactMap(\.mainPhotoLinkID))
    }

    /// The missing files that the listing must still show. A file that the server no longer returns or keeps in the
    /// trash never shows; a related file waits only while its main photo is active.
    static func awaited(
        _ missing: Set<String>, links: [String: Link], mainPhotos: [String: Link]
    ) -> Set<String> {
        // An unresolved state cannot release the listing or let it discard upload evidence.
        func mayAppear(_ link: Link) -> Bool { link.isActive || !link.hasExplicitState }
        return missing.filter { id in
            guard let link = links[id], mayAppear(link) else { return false }
            guard let main = link.mainPhotoLinkID else { return true }
            return mainPhotos[main].map(mayAppear) == true
        }
    }
}

enum TimelineRemoteEventVisibilityPolicy {
    static func apply(
        _ events: [VolumeEventPage.Item],
        photosShareID: String,
        to changes: inout TimelineRemoteEventChanges
    ) {
        for event in events {
            if !TimelineEventDelta.isKnown(event) { changes.hasUnknownEvent = true }
            switch TimelineEventDelta.visibility(of: event, photosShareID: photosShareID, allowsSharelessTrash: true) {
            case .success(.removed):
                changes.active.remove(event.linkID)
                changes.removed.insert(event.linkID)
            case .success(.active):
                changes.active.insert(event.linkID)
                changes.removed.remove(event.linkID)
            case .success(.ignored), .failure:
                break
            }
        }
    }
}

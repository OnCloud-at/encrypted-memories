import Foundation
import PhotosCore

/// Presentation-only photo progress. Raw queue totals and OS execution progress remain unchanged.
public struct BackupPhotoDisplayProgress: Sendable, Equatable {
    public var isTotalKnown: Bool
    public var isChecking: Bool
    public var fraction: Double?

    public init(isTotalKnown: Bool, isChecking: Bool, fraction: Double?) {
        self.isTotalKnown = isTotalKnown
        self.isChecking = isChecking
        self.fraction = fraction
    }
}

/// Progress in units for an OS progress surface, such as the system card of the continued backup task and the catalog
/// scan. It is never shown as a backed-up count.
public struct BackupExecutionProgress: Sendable, Equatable {
    public let completedUnitCount: Int64
    public let totalUnitCount: Int64

    public init(completedUnitCount: Int64, totalUnitCount: Int64) {
        self.totalUnitCount = max(0, totalUnitCount)
        self.completedUnitCount = min(max(0, completedUnitCount), self.totalUnitCount)
    }
}

/// Typed failure of an OS execution opportunity. Core owns the semantic categories and wording contract;
/// platform adapters map their native scheduler errors into these cases.
public enum BackupExecutionOpportunityIssue: String, Sendable, Equatable {
    case backgroundRefreshUnavailable
    case backgroundLaunchNotPermitted
    case schedulerCapacity
    case immediateRunIneligible
    case registrationFailed
    case unknown
}

/// THE user-facing backup/sync state surface, shared by every platform. Derived purely from the
/// durable queue progress (or the manual upload queue's preparation aggregate) plus a
/// platform-provided "scanning" flag - it holds no state of its own and invents nothing:
/// when the total is unknown the fraction is nil (indeterminate), and "uploading" is claimed
/// only while bytes actually move.
///
/// Wording contract (single source, keys in the shared PhotosCore catalog):
/// checking work is "Backup-Status wird geprüft" / "Checking backup status" - never "hashing",
/// never "uploading"; `backedUp` is the only count presented as safe.
public struct BackupStatus: Sendable, Equatable {
    public enum Phase: String, Sendable, Equatable {
        /// Nothing to do and nothing known - a calm resting state.
        case idle
        /// Enumerating folders/assets. Totals are still growing - indeterminate by design.
        case scanning
        /// Proving items already backed up (streamed identity + duplicate check).
        case checking
        /// Bytes are moving.
        case uploading
        /// A running pass is held by policy (thermal/power) or items are user-paused.
        case paused
        /// Mobile data is off for backups and the device is online on cellular data or Personal Hotspot. Uploads
        /// resume on Wi-Fi or Ethernet. Deliberately distinct from any offline state.
        case waitingForWiFi
        /// Work remains but nothing runs right now (interrupted pass, draft re-checks pending).
        case waiting
        /// Everything considered is settled and nothing failed.
        case completed
        /// Some items exhausted their retries - recoverable, user-visible.
        case needsAttention
    }

    public var phase: Phase = .idle
    /// The person paused the backup. A pause that the system causes (no network, a zero throttle limit, thermal or
    /// power policy) shares the phase `.paused` but leaves this false, because it can come and go within seconds.
    public var isUserPaused = false
    /// Nil preserves unmanaged folder/manual presentation. The photo projector alone advances its fraction.
    public var photoDisplayProgress: BackupPhotoDisplayProgress?
    /// Items considered so far. `nil` while scanning - any total would be a lie mid-enumeration.
    public var totalConsidered: Int?
    /// Items whose backup-status check finished (whatever the outcome).
    public var checked = 0
    public var alreadyBackedUp = 0
    /// Checked items waiting for their bytes to upload.
    public var uploadQueued = 0
    public var uploaded = 0
    public var failed = 0
    /// Permanent failures whose warning the user acknowledged. They remain outside `backedUp`.
    public var dismissedFailures = 0
    /// Acknowledged missing photos still owed a check; already counted in dismissedFailures.
    public var pendingSourceRechecks = 0
    /// Proven prior Proton copies that were deleted there and deliberately not re-uploaded.
    public var skippedRemoteDeletions = 0
    /// Local files that disappeared before backup.
    public var sourceMissing = 0
    /// Items parked for a later re-check (remote draft backoff).
    public var waitingRetry = 0
    public var currentItemName: String?
    /// Honest progress; `nil` = indeterminate (unknown total or nothing measurable).
    public var fractionCompleted: Double?
    public var remoteIndexCompleted: Int?
    public var remoteIndexTotal: Int?
    public var isPreparingRemoteIndex = false
    public var remoteIndexPreparationFailed = false
    public var remoteIndexPreparationIssue: BackupIssueRecord?
    public var remoteContentIndexHealth: UploadRemoteContentIndexHealth = .complete(indexedCount: 0)
    /// Terminal work of every outcome, used for execution progress only; never labeled backed up.
    public var settled = 0
    /// Ephemeral byte progress for resources currently moving.
    public var activeTransfer: BackupActiveTransferProgress?
    public var activeExecutionItemEquivalents: Double = 0
    /// Rows the backup still works on: waiting, being checked or being uploaded. Failed, missing, dismissed and
    /// draft-blocked rows are not counted.
    public var remainingCount = 0
    /// Work that the backup still owes, also rows that wait for a retry or a Photos re-check. Taken from
    /// `BackupSyncProgress.hasOutstandingWork`, the one rule for it.
    public var hasOutstandingWork = false
    /// Smoothed upload speed. Only the projector knows it; it is nil whenever the backup does not send.
    public var uploadSpeedBytesPerSecond: Double?
    /// The step of the large first backup guide after this status (#275). Nil for backups that no guide follows.
    public var firstBackupGuide: BackupFirstBackupGuide.State?
    /// Dominant typed reason for unfinished work and the next time Core can honestly retry it.
    public var outstandingIssue: BackupIssueKind?
    public var nextAttemptAt: Date?
    public var outstandingCount = 0
    public var executionOpportunityIssue: BackupExecutionOpportunityIssue?
    /// The app has no usable Photos access (denied, restricted, or not determined while the backup is on), so
    /// no pass can run. The person grants the access in the system settings; the status asks for it until then
    /// (#1731, #1765). Only a backup that is on shows its status.
    public var isPhotoAccessDenied = false

    public init() {}

    /// The one SF Symbol for `waitingForWiFi` on every platform. It must never be an offline symbol.
    public static let waitingForWiFiSymbolName = "antenna.radiowaves.left.and.right.slash"

    /// The only number UI may call "backed up".
    public var backedUp: Int { uploaded + alreadyBackedUp }
    /// The count the "N of M backed up" line compares against. Intentional remote deletions are
    /// outside that target: counting them as backed up would lie, while leaving them in M would
    /// make a successfully respected deletion look like a permanent failure.
    public var backupTargetCount: Int? {
        totalConsidered.map { max(0, $0 - skippedRemoteDeletions) }
    }
    /// Rows that are not backed up because of a cause that only the person can fix. Only these make the status a
    /// warning.
    public var needsAttentionCount = 0
    /// The cause of `needsAttentionCount` that the headline names; nil when no row names one (a folder that could not
    /// be read). Missing Photos access names `.permission` also without a row.
    public var attentionIssue: BackupIssueKind?
    /// Failed rows that the app runs again at its next launch. They keep the status waiting, never finished.
    public var relaunchRetries = 0
    /// Parked rows that the problem list shows without asking the person: deletion choices and final rows.
    public var listedParked = 0
    /// The part of `listedParked` without a deletion choice: final rows that the list shows with their reason.
    public var finalParked = 0
    /// Rows the backup still runs after a week in one wait that does not end by itself. The problem list shows them;
    /// their retries continue.
    public var longWaitingCount = 0
    /// Photos per group, each counted once, read by the projector while no pass runs. Nil while a pass runs, for the
    /// manual upload check, and when the read failed: the status then keeps its queue counts and shows no info. The
    /// macOS folder row does not show it.
    public var photoGroups: BackupPhotoGroupCounts?
    /// Files that the last folder scan skipped because the app does not back up their file type. Only a folder backup
    /// sets it; they never enter the queue.
    public var skippedUnsupportedFiles = 0
    /// A calm line for the skipped files. It names the file type, never Proton: the app's own list of supported types
    /// decides. Nil when the scan skipped nothing.
    public var localizedSkippedUnsupportedFiles: String? {
        guard skippedUnsupportedFiles > 0 else { return nil }
        return L10n.string("backup.folder_skipped_unsupported \(skippedUnsupportedFiles)")
    }
    /// Whether the summary counts a row that the problem list must show.
    public var hasPhotosNotBackedUp: Bool {
        needsAttentionCount + relaunchRetries + listedParked + longWaitingCount > 0
    }
    /// The files that wait for the next pass: the one count for the folder row and the shared status. A paused row is
    /// held by the person and a pending Photos re-check has its own wording. A wait of a week still counts: its retries
    /// continue, so it stays visible as waiting.
    public var waitingCount: Int { max(0, outstandingCount - pendingSourceRechecks) }
    /// Changes when a photo can enter or leave the problem list, never on transfer progress alone, so an open
    /// list reloads only when its content can differ.
    public var problemListKey: ProblemListKey {
        ProblemListKey(
            phase: phase,
            counts: [
                failed, sourceMissing, needsAttentionCount, waitingRetry, dismissedFailures, skippedRemoteDeletions,
                outstandingCount, longWaitingCount, relaunchRetries, listedParked, finalParked,
            ],
            issue: outstandingIssue, nextAttemptAt: nextAttemptAt)
    }

    public struct ProblemListKey: Sendable, Equatable {
        let phase: Phase
        let counts: [Int]
        let issue: BackupIssueKind?
        let nextAttemptAt: Date?
    }
    /// Only Photos checks remain, without a separate remote-index operation or failure.
    var hasOnlyDismissedSourceRechecks: Bool {
        pendingSourceRechecks > 0 && outstandingCount == pendingSourceRechecks
            && !isPreparingRemoteIndex && !remoteIndexPreparationFailed && remoteIndexPreparationIssue == nil
    }

    /// The status after a watched folder could not be read. The failing subtree has no queue row, so the status shows
    /// one item that asks the person, rather than claiming that the readable part is the whole tree.
    public func afterFolderEnumerationFailure() -> BackupStatus {
        var status = self
        status.phase = .needsAttention
        // One item that asks the person, added only once: the calm rows keep their count.
        let added = max(0, 1 - status.needsAttentionCount)
        status.failed += added
        status.needsAttentionCount += added
        status.fractionCompleted = nil
        status.currentItemName = nil
        return status
    }

    /// A finished backup that left rows out: hidden, missing, deleted in Proton Drive or final rows.
    /// Files that the backup left out and that are still there: hidden by the person, or ended without anything the
    /// person can fix. The folder row counts them in its calm line.
    var leftFilesOut: Bool { dismissedFailures > 0 || listedParked > 0 }

    public var hasOmissions: Bool {
        dismissedFailures > 0 || sourceMissing > 0 || listedParked > 0 || (photoGroups?.excluded ?? 0) > 0
    }

    public var isActive: Bool {
        phase == .scanning || phase == .checking || phase == .uploading
    }

    // MARK: - Derivation from the folder/asset backup queue

    public init(
        progress: BackupSyncProgress,
        isScanning: Bool,
        isUserPaused: Bool = false,
        executionOpportunityIssue: BackupExecutionOpportunityIssue? = nil,
        isPhotoAccessDenied: Bool = false
    ) {
        self.init()
        self.executionOpportunityIssue = executionOpportunityIssue
        checked =
            progress.uploaded + progress.alreadyBackedUp + progress.skippedRemoteDeletions
            + progress.failed + progress.dismissedFailures + progress.sourceMissing
            + progress.blocked + progress.uploadQueued
        alreadyBackedUp = progress.alreadyBackedUp
        uploadQueued = progress.uploadQueued
        uploaded = progress.uploaded
        failed = progress.failed
        dismissedFailures = progress.dismissedFailures
        pendingSourceRechecks = progress.pendingSourceRechecks
        skippedRemoteDeletions = progress.skippedRemoteDeletions
        sourceMissing = progress.sourceMissing
        needsAttentionCount = min(max(0, progress.attention), progress.needsAttention)
        attentionIssue = needsAttentionCount > 0 ? progress.attentionIssue : nil
        relaunchRetries = max(0, progress.relaunchRetries)
        listedParked = max(0, progress.listedParked)
        finalParked = max(0, progress.finalParked)
        longWaitingCount = min(max(0, progress.longWaiting), progress.waiting)
        waitingRetry = progress.blocked
        remainingCount = progress.waiting + progress.checking + progress.uploading
        hasOutstandingWork = progress.hasOutstandingWork
        settled = progress.settled
        activeTransfer = progress.activeTransfer
        activeExecutionItemEquivalents = max(
            progress.activeExecutionItemEquivalents,
            progress.activeTransfer?.completedItemEquivalents ?? 0
        )
        outstandingIssue = progress.outstanding.issue
        nextAttemptAt = progress.outstanding.nextAttemptAt
        outstandingCount = progress.outstanding.count
        currentItemName = progress.currentItemName
        if let preparation = progress.remoteIndexPreparation, preparation.phase != .ready {
            isPreparingRemoteIndex = true
            remoteIndexCompleted = preparation.completed
            remoteIndexTotal = preparation.total
        }
        remoteIndexPreparationFailed = progress.remoteIndexPreparationFailed
        remoteIndexPreparationIssue = progress.remoteIndexPreparationIssue
        remoteContentIndexHealth = progress.remoteContentIndexHealth
        if let issue = progress.remoteIndexPreparationIssue {
            outstandingIssue = issue.kind
            nextAttemptAt = issue.nextAttemptAt
            outstandingCount = max(1, progress.outstanding.count)
        }
        // An explicit user pause wins over everything: show "Pausiert", not "checking"/"waiting".
        if isUserPaused {
            self.isUserPaused = true
            phase = .paused
            totalConsidered = progress.total
            fractionCompleted = progress.total > 0 ? progress.fraction : nil
            return
        }

        if isScanning {
            phase = .scanning
            totalConsidered = nil
            fractionCompleted = nil
            return
        }

        totalConsidered = progress.total
        fractionCompleted = progress.total > 0 ? progress.fraction : nil

        // Without Photos access no pass runs and no retry comes: the status names the cause that the person can fix,
        // never a completion or a retry time. A person's pause stays first.
        if isPhotoAccessDenied {
            self.isPhotoAccessDenied = true
            phase = .needsAttention
            attentionIssue = .permission
            nextAttemptAt = nil
            return
        }

        // The policy pause names its reason when only the mobile-data setting holds the backup. It outranks
        // item failures so the person sees why the rest waits; the failure count stays in the row.
        if progress.isPausedByPolicy, progress.isWaitingForWiFi, progress.hasOutstandingWork {
            phase = .waitingForWiFi
            return
        }

        if progress.isRunning && (progress.hasOutstandingWork || progress.paused > 0 || isPreparingRemoteIndex) {
            // `waiting` lumps not-yet-examined `discovered` rows with confirmed `queuedForUpload`
            // ones; the unexamined part is `waiting - uploadQueued`. During a first pass over an
            // already-backed-up library almost everything is being checked (and turns out already
            // backed up), while a stray item or two upload. Claiming "uploading" there is the
            // misleading "Sichert neue Objekte" the user sees. Only call it uploading once confirmed
            // new work actually outweighs the still-unexamined backlog; otherwise it's checking.
            let unexamined = max(0, progress.waiting - progress.uploadQueued)
            if progress.isPausedByPolicy {
                phase = .paused
            } else if progress.uploading > 0 && (progress.uploadQueued + progress.uploading) >= unexamined {
                phase = .uploading
            } else {
                phase = .checking
            }
        } else if needsAttentionCount > 0 {
            phase = .needsAttention
        } else if progress.hasOutstandingWork || relaunchRetries > 0 {
            // A failed row runs again at the next launch: the backup is not finished while it waits.
            phase = .waiting
        } else if progress.total > 0 {
            phase = .completed
        } else {
            phase = .idle
        }
    }

    // MARK: - Derivation from the manual upload queue's pre-upload check

    /// Maps the manual upload queue's "checking before upload" aggregate onto the same phases and
    /// wording. The preparation aggregate cannot distinguish byte-upload from post-check work, so
    /// this surface deliberately never claims `.uploading` - the upload queue panel owns that.
    public init(manualUploadCheck status: UploadPreparationStatus) {
        self.init()
        totalConsidered = status.hasItems ? status.total : 0
        checked = status.resolved
        alreadyBackedUp = status.skippedDuplicates
        skippedRemoteDeletions = status.skippedRemoteDeletions
        failed = status.failed
        // A failed manual upload is in the person's own upload list, so each one asks the person.
        needsAttentionCount = status.failed
        fractionCompleted = status.hasItems ? status.progressFraction : nil

        if !status.hasItems {
            phase = .idle
        } else if status.isRunning {
            phase = .checking
        } else if status.failed > 0 {
            phase = .needsAttention
        } else if status.paused > 0 {
            phase = .paused
        } else {
            phase = .completed
        }
    }

    // MARK: - Shared wording (one source for macOS/iOS/iPadOS)

    /// Stable catalog key for the phase headline - exposed so tests can pin wording honesty
    /// (checking is never the uploading key) without compiled string catalogs.
    public var titleKey: String {
        switch phase {
        case .idle: "backup.phase_idle"
        case .scanning: "backup.phase_scanning"
        case .checking:
            hasOnlyDismissedSourceRechecks ? "backup.phase_checking_photos" : "backup.phase_checking"
        case .uploading: "backup.phase_uploading"
        case .paused: "backup.phase_paused"
        case .waitingForWiFi: "backup.phase_waiting_wifi"
        case .waiting:
            hasOnlyDismissedSourceRechecks ? "backup.phase_waiting_photos" : "backup.phase_waiting"
        // The macOS folder row and the manual check have no info: a finished backup that left a file out says so. A
        // file that is gone from its folder needs nothing and stays silent.
        case .completed: leftFilesOut ? "backup.phase_completed_with_omissions" : "backup.phase_completed"
        case .needsAttention: "backup.phase_attention"
        }
    }

    public var localizedTitle: String {
        switch phase {
        case .idle: L10n.string("backup.phase_idle")
        case .scanning: L10n.string("backup.phase_scanning")
        case .checking:
            hasOnlyDismissedSourceRechecks
                ? L10n.string("backup.phase_checking_photos") : L10n.string("backup.phase_checking")
        case .uploading: L10n.string("backup.phase_uploading")
        case .paused: L10n.string("backup.phase_paused")
        case .waitingForWiFi: L10n.string("backup.phase_waiting_wifi")
        case .waiting:
            hasOnlyDismissedSourceRechecks
                ? L10n.string("backup.phase_waiting_photos") : L10n.string("backup.phase_waiting")
        case .completed:
            leftFilesOut
                ? L10n.string("backup.phase_completed_with_omissions") : L10n.string("backup.phase_completed")
        case .needsAttention: L10n.string("backup.phase_attention")
        }
    }

    /// One calm supporting line per phase; nil when the headline says it all.
    public var localizedDetail: String? {
        switch phase {
        case .idle, .scanning, .paused:
            return nil
        case .waitingForWiFi:
            return L10n.string("backup.detail_waiting_wifi")
        case .checking:
            if isPreparingRemoteIndex {
                if let completed = remoteIndexCompleted, let total = remoteIndexTotal, total > 0 {
                    return L10n.string("counts.preparing_backup_index \(L10n.ofTotal(completed, of: total))")
                }
                return L10n.string("backup.detail_preparing_index_indeterminate")
            }
            guard !hasOnlyDismissedSourceRechecks else { return nil }
            guard let total = totalConsidered, total > 0 else { return currentItemName }
            return L10n.string("counts.checked \(L10n.ofTotal(checked, of: total))")
        case .uploading:
            guard let total = totalConsidered, total > 0 else { return nil }
            return L10n.string("counts.backed_up \(L10n.ofTotal(backedUp, of: total))")
        case .waiting:
            guard !hasOnlyDismissedSourceRechecks else { return nil }
            // Rows that wait a week or longer are counted in the calm line; with nothing else left, no line.
            guard waitingCount > 0 else { return nil }
            return L10n.string("backup.detail_waiting \(waitingCount)")
        case .completed:
            guard alreadyBackedUp > 0 else { return nil }
            return L10n.string("backup.detail_already_backed_up \(alreadyBackedUp)")
        case .needsAttention:
            // One count for every file that is not backed up: the one that asks the person and the final ones.
            return L10n.string("backup.detail_attention \(needsAttentionCount + listedParked)")
        }
    }
}

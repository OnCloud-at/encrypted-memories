import Foundation
import PhotosCore

public enum BackupRetryPresentation {
    public static func localizedDescription(for nextAttemptAt: Date?) -> String? {
        guard let nextAttemptAt else { return nil }
        let time = nextAttemptAt.formatted(date: .omitted, time: .shortened)
        return L10n.string("backup.detail_retry_at \(time)")
    }
}

/// Platform-neutral display projection of `BackupStatus` for the backup status row. Shared mapping
/// keeps iOS and macOS wording and row structure consistent. The row contains an icon, phase headline,
/// subtitle, progress, and an optional attention line; `BackupStatusStabilizer` handles rapid phase changes.
public struct BackupStatusPresentation: Sendable, Equatable {
    /// The single activity treatment for the row's one icon (there is never a second spinner).
    public enum Accessory: String, Sendable, Equatable {
        case idle
        case activity
        case success
        case attention
        case paused
        case waiting
        /// Mobile data is off for backups. Hosts show `BackupStatus.waitingForWiFiSymbolName`, never an offline symbol.
        case waitingForWiFi
        case notice
    }

    /// The headlines of a wait whose cause only the person can fix.
    static let personHeadlineKeys: Set<String> = [
        "backup.phase_waiting_account_storage", "backup.phase_waiting_storage", "backup.phase_photo_access",
    ]

    /// Stable phase-level geometry for compact platform rows. Per-file transfer changes never alter
    /// this value; only entering or leaving an active known-total pass changes the row height.
    public enum DetailLayout: String, Sendable, Equatable {
        case compact
        case progress
    }

    /// Stable phase key, used both for the headline text and by the stabilizer's dwell.
    public var headlineKey: String
    /// True while a run is active - drives the one spinning icon.
    public var isActive: Bool
    public var accessory: Accessory
    /// Known active or paused photo progress uses the durable-item watermark. Other known phases
    /// retain the raw phase mapping; unknown photo totals hide this fraction.
    public var progressFraction: Double?
    /// Nil for unmanaged consumers. The stabilizer lets this change reach the numbers and the bar at once; the
    /// headline still waits for its dwell.
    public var photoTotalIsKnown: Bool?
    /// The person paused the backup. A pause that the system causes (accessory `.paused` too) leaves this false.
    public var isUserPaused = false

    // Subtitle inputs kept raw so the localized strings are compiler-checked, not built from a
    // dynamic key. `backedUp`/`total` render "<n> of <m>"; `attentionCount` drives the review action.
    public var backedUp: Int
    public var total: Int
    /// Rows whose cause only the person can fix. The headline names the cause; the action line opens the list.
    public var attentionCount: Int
    /// Retryable work waiting on external state. It may open details, but is never worded as failure.
    public var waitingCount: Int
    public var nextAttemptAt: Date?
    /// Photos per group while no pass runs. Nil while a pass runs and for surfaces without photo counts.
    public var photoGroups: BackupPhotoGroupCounts?
    /// Final rows that the problem list shows with their reason, so the "Other" line opens the list.
    public var listsFinalRows = false
    /// Rows still to work on (waiting, checking, uploading). See `BackupStatus.remainingCount`.
    public var remainingCount = 0
    /// Smoothed upload speed; only set while the phase checks or uploads.
    public var uploadSpeedBytesPerSecond: Double?
    public var executionOpportunityIssue: BackupExecutionOpportunityIssue?
    /// True while a large first backup runs: the host shows how to make it faster (#275).
    public var showsLargeBackupHint = false
    /// The backup has no Photos access: the host shows its text for denied access and the way to the system settings
    /// (#1731).
    public var asksForPhotoAccess = false

    public var detailLayout: DetailLayout {
        guard total > 0 else { return .compact }
        switch headlineKey {
        case "backup.phase_checking", "backup.phase_checking_photos", "backup.phase_uploading", "backup.phase_paused":
            return .progress
        default:
            return .compact
        }
    }

    /// True for the internal background steps (scanning, checking) that carry no action. A checking step has a
    /// count, but it is a queue count, not the photo count of a resting row. `BackupStatusStabilizer` shows them
    /// only after they ran without a break for a noticeable time, so a short step never replaces the visible
    /// state (#1769).
    public var isBackgroundStep: Bool {
        switch headlineKey {
        case "backup.phase_scanning", "backup.phase_checking", "backup.phase_checking_photos": return true
        default: return false
        }
    }

    /// The scan of the library. It reports no upload speed, although a drain can still upload beside it.
    var isScanning: Bool { headlineKey == "backup.phase_scanning" }

    /// A step that brings work the resting row does not show yet: a checking step with rows left, or a scan that
    /// reports more rows than `current` already knew. Rows that wait for a retry or for the network are in the
    /// remaining count of a resting waiting row and of a re-scan of an unchanged library, so they are no new work.
    /// A resting row gives way to such a step after the entry wait, not after the long delay of a step without
    /// work. A quiet re-check of photos is never known work.
    func hasKnownWork(over current: BackupStatusPresentation) -> Bool {
        if headlineKey == "backup.phase_checking" { return remainingCount > 0 }
        return isScanning && remainingCount > current.remainingCount
    }

    public init(
        headlineKey: String,
        isActive: Bool,
        accessory: Accessory,
        progressFraction: Double?,
        backedUp: Int = 0,
        total: Int = 0,
        attentionCount: Int = 0,
        waitingCount: Int = 0,
        nextAttemptAt: Date? = nil,
        executionOpportunityIssue: BackupExecutionOpportunityIssue? = nil
    ) {
        self.headlineKey = headlineKey
        self.isActive = isActive
        self.accessory = accessory
        self.progressFraction = progressFraction
        self.backedUp = backedUp
        self.total = total
        self.attentionCount = attentionCount
        self.waitingCount = waitingCount
        self.nextAttemptAt = nextAttemptAt
        self.executionOpportunityIssue = executionOpportunityIssue
    }

    // MARK: - Mapping from the shared status

    public init(_ status: BackupStatus) {
        let backupTarget = status.backupTargetCount ?? 0
        switch status.phase {
        case .scanning:
            self.init(
                headlineKey: "backup.phase_scanning", isActive: true, accessory: .activity,
                progressFraction: nil, backedUp: status.backedUp, total: backupTarget)

        case .checking:
            self.init(
                headlineKey: status.titleKey,
                isActive: true, accessory: .activity,
                progressFraction: status.fractionCompleted,
                backedUp: status.backedUp, total: backupTarget)

        case .uploading:
            self.init(
                headlineKey: "backup.phase_uploading",
                isActive: true, accessory: .activity,
                progressFraction: status.fractionCompleted,
                backedUp: status.backedUp, total: backupTarget)

        case .paused:
            self.init(
                headlineKey: "backup.phase_paused", isActive: false, accessory: .paused,
                progressFraction: status.fractionCompleted,
                backedUp: status.backedUp, total: backupTarget)

        case .waitingForWiFi:
            self.init(
                headlineKey: "backup.phase_waiting_wifi", isActive: false, accessory: .waitingForWiFi,
                progressFraction: status.fractionCompleted,
                backedUp: status.backedUp, total: backupTarget,
                attentionCount: status.needsAttentionCount)

        case .waiting:
            // Failed rows that the next launch runs again also wait, and the list shows them.
            let waitingCount = status.waitingCount + status.relaunchRetries
            // Only waits of a week or longer remain: the row names no cause and promises no retry time. A pending
            // Photos recheck and a stored index preparation problem are shorter waits that keep their headline and time.
            let onlyLongWaits =
                status.longWaitingCount > 0 && status.longWaitingCount >= waitingCount
                && status.pendingSourceRechecks == 0 && status.remoteIndexPreparationIssue == nil
            let headlineKey: String
            if status.hasOnlyDismissedSourceRechecks {
                headlineKey = status.titleKey
            } else if onlyLongWaits {
                headlineKey = "backup.phase_waiting"
            } else {
                headlineKey =
                    switch status.outstandingIssue {
                    case .network: "backup.phase_waiting_network"
                    case .remoteService: "backup.phase_waiting_proton"
                    case .deviceStorage: "backup.phase_waiting_storage"
                    case .accountStorage: "backup.phase_waiting_account_storage"
                    case .permission: "backup.phase_photo_access"
                    case .remoteDraft: "backup.phase_waiting_draft"
                    default: "backup.phase_waiting"
                    }
            }
            // A full Proton storage, a full device or missing Photos access is the person's to fix, so its wait asks the
            // person.
            let asksPerson = Self.personHeadlineKeys.contains(headlineKey)
            self.init(
                headlineKey: headlineKey, isActive: false,
                accessory: asksPerson ? .attention : .waiting,
                progressFraction: status.fractionCompleted,
                backedUp: status.backedUp, total: backupTarget,
                waitingCount: waitingCount,
                nextAttemptAt: onlyLongWaits ? nil : status.nextAttemptAt)

        case .completed:
            // A photo on this device whose copy at Proton never became final is not backed up (#1733), and neither is
            // a photo on this device that ended with a final failure: a final row of the "Other" group (#1766). The
            // headline never says that everything is backed up then. The info names the photo; it is no warning,
            // because the person cannot fix it.
            let notAllBackedUp = (status.photoGroups?.incompleteInProton ?? 0) > 0 || status.finalParked > 0
            self.init(
                headlineKey: notAllBackedUp ? "backup.phase_completed_with_omissions" : "backup.phase_completed",
                isActive: false, accessory: .success,
                progressFraction: nil, backedUp: status.backedUp, total: backupTarget)

        case .needsAttention:
            // Only a cause that the person can fix gets here; the headline names it. A queue-wide index or service
            // interruption leaves scheduled work, never this state.
            let headlineKey: String =
                switch status.attentionIssue {
                case .accountStorage: "backup.phase_waiting_account_storage"
                case .deviceStorage: "backup.phase_waiting_storage"
                case .permission: "backup.phase_photo_access"
                default: "backup.section_action_needed"
                }
            self.init(
                headlineKey: headlineKey, isActive: false, accessory: .attention,
                progressFraction: nil, backedUp: status.backedUp, total: backupTarget,
                attentionCount: status.needsAttentionCount,
                nextAttemptAt: status.nextAttemptAt)

        case .idle:
            self.init(
                headlineKey: "backup.phase_idle", isActive: false, accessory: .idle,
                progressFraction: nil)
        }
        executionOpportunityIssue = status.executionOpportunityIssue
        isUserPaused = status.isUserPaused
        asksForPhotoAccess = status.isPhotoAccessDenied
        remainingCount = status.remainingCount
        // A speed belongs to a sending phase only; a stale value never shows while paused or waiting.
        if status.phase == .checking || status.phase == .uploading {
            uploadSpeedBytesPerSecond = status.uploadSpeedBytesPerSecond
        }
        if let photo = status.photoDisplayProgress {
            photoTotalIsKnown = photo.isTotalKnown
            if photo.isTotalKnown {
                if isActive || accessory == .paused {
                    progressFraction = photo.fraction
                }
            } else {
                progressFraction = nil
                total = 0
                if photo.isChecking {
                    headlineKey = status.phase == .scanning ? "backup.phase_scanning" : "backup.phase_checking"
                    isActive = true
                    accessory = .activity
                }
            }
        }
        // A resting status counts photos, never queue rows: each photo once, by its newest revision. "x of y" then
        // compares the backed-up photos with the photos that are backed up or still worked on; photos that the backup
        // leaves out are the info's to explain. This follows the photo progress, which can make the status active.
        // A photo total that no scan has confirmed since launch stays hidden, as above.
        if !isActive && status.phase != .paused && photoTotalIsKnown != false, let groups = status.photoGroups {
            photoGroups = groups
            listsFinalRows = status.finalParked > 0
            backedUp = groups.backedUp
            total = groups.backedUp + groups.waiting + groups.needsPerson
            // Photos that wait for the person (a full storage, Photos access) stay in the waiting line, the one way in.
            if status.phase == .waiting { waitingCount = groups.waiting + groups.needsPerson }
        }
        // The large first backup guide (#275): its hint while it runs, its headline once after a plain completion.
        let guide = status.firstBackupGuide
        // A status that asks the person (for example a full Proton storage) shows no hint about speed.
        showsLargeBackupHint =
            guide == .running && status.phase != .completed && status.phase != .idle && accessory != .attention
        // "All <n> files backed up." claims every file: a backup that left one out keeps the plain completion.
        if guide == .completedUnseen, headlineKey == "backup.phase_completed", !status.hasOmissions {
            headlineKey = "backup.phase_first_completed"
        }
    }

    // MARK: - Localized accessors (finite key sets; no dynamic-key lookups)

    public var localizedHeadline: String {
        switch headlineKey {
        case "backup.phase_scanning": return L10n.string("backup.phase_scanning")
        case "backup.phase_checking": return L10n.string("backup.phase_checking")
        case "backup.phase_checking_photos": return L10n.string("backup.phase_checking_photos")
        case "backup.phase_uploading": return L10n.string("backup.phase_uploading")
        case "backup.phase_paused": return L10n.string("backup.phase_paused")
        case "backup.phase_waiting_wifi": return L10n.string("backup.phase_waiting_wifi")
        case "backup.phase_waiting": return L10n.string("backup.phase_waiting")
        case "backup.phase_waiting_photos": return L10n.string("backup.phase_waiting_photos")
        case "backup.phase_waiting_proton": return L10n.string("backup.phase_waiting_proton")
        case "backup.phase_waiting_network": return L10n.string("backup.phase_waiting_network")
        case "backup.phase_waiting_storage": return L10n.string("backup.phase_waiting_storage")
        case "backup.phase_waiting_account_storage": return L10n.string("backup.phase_waiting_account_storage")
        case "backup.phase_waiting_draft": return L10n.string("backup.phase_waiting_draft")
        case "backup.phase_completed": return L10n.string("backup.phase_completed")
        case "backup.phase_completed_with_omissions": return L10n.string("backup.phase_completed_with_omissions")
        case "backup.phase_first_completed": return L10n.string("backup.phase_first_completed")
        case "backup.phase_photo_access": return L10n.string("backup.phase_photo_access")
        case "backup.section_action_needed": return L10n.string("backup.section_action_needed")
        case "backup.phase_attention": return L10n.string("backup.phase_attention")
        default: return L10n.string("backup.phase_idle")
        }
    }

    /// "<n> of <m> backed up" while work remains, "<n> photos" once all is backed up, or "All <n> files backed up."
    /// after a first backup. A finished backup never compares two numbers: the info explains what the backup left out.
    /// Nil when there is no honest total yet (scanning, idle, a photo total that no scan has confirmed since launch, or
    /// a finished backup whose photos could not be counted).
    public var localizedSubtitle: String? {
        switch headlineKey {
        case "backup.phase_first_completed":
            guard total > 0 else { return nil }
            return L10n.string("backup.detail_first_completed \(backedUp)")
        case "backup.phase_completed", "backup.phase_completed_with_omissions":
            guard photoGroups != nil, backedUp > 0 else { return nil }
            return L10n.string("backup.detail_photos \(backedUp)")
        default:
            guard total > 0 else { return nil }
            return L10n.string("counts.backed_up \(L10n.ofTotal(backedUp, of: total))")
        }
    }

    /// The one action of a status that asks the person: it opens the list with the photos and their cause.
    public var localizedReviewAction: String? {
        attentionCount > 0 ? L10n.string("backup.action_review") : nil
    }

    /// One line of the info beside the count: photos that the backup leaves out, in one group that is neither backed up
    /// nor still worked on.
    public struct InfoLine: Equatable, Sendable, Identifiable {
        public let group: BackupPhotoGroup
        public let text: String
        /// The line opens the problem list: there the person can back the photos up again or read why the backup
        /// ended. The info is the one entry to that list for photos that need nothing from the person.
        public let opensList: Bool
        public var id: BackupPhotoGroup { group }
    }

    /// The photos that a resting status leaves out, each counted once; empty when there are none, so the info shows
    /// only for a gap. The lines add up to all photos that are neither backed up nor still worked on.
    public var infoLines: [InfoLine] {
        guard !isActive, accessory != .paused, let groups = photoGroups else { return [] }
        var lines: [InfoLine] = []
        if groups.notAvailable > 0 {
            lines.append(
                InfoLine(
                    group: .notAvailable, text: L10n.string("backup.info_not_available \(groups.notAvailable)"),
                    opensList: false))
        }
        if groups.deletedInProton > 0 {
            lines.append(
                InfoLine(
                    group: .deletedInProton,
                    text: L10n.string("backup.info_deleted_in_proton \(groups.deletedInProton)"), opensList: true))
        }
        if groups.incompleteInProton > 0 {
            lines.append(
                InfoLine(
                    group: .incompleteInProton,
                    text: L10n.string("backup.info_incomplete_in_proton \(groups.incompleteInProton)"),
                    opensList: true))
        }
        if groups.other > 0 {
            lines.append(
                InfoLine(
                    group: .other, text: L10n.string("backup.info_other \(groups.other)"), opensList: listsFinalRows))
        }
        return lines
    }

    public static var localizedInfoTitle: String { L10n.string("backup.info_title") }

    /// Why the backup waits, where the row has room for a second line.
    public var localizedWaitingForWiFiDetail: String? {
        accessory == .waitingForWiFi ? L10n.string("backup.detail_waiting_wifi") : nil
    }

    /// Names Proton only while the rows wait for a temporary Proton failure to end.
    public var localizedWaitingDetail: String? {
        guard waitingCount > 0 else { return nil }
        guard headlineKey == "backup.phase_waiting_proton" else {
            return L10n.string("backup.detail_waiting \(waitingCount)")
        }
        return L10n.string("backup.progress_waiting \(waitingCount)")
    }

    /// The one line under the backup status that the person can act on: the two permission cases share one text, and a
    /// failed task registration keeps its restart text. A failed index preparation and the scheduling problems that
    /// iOS and the app retry on their own show no line. The index failure names no cause of its own: a waiting status
    /// and a needs-attention status show its stored retry date, and only a waiting status takes the headline of its
    /// stored kind, when that kind has one. A scheduler issue sets neither; the app submits the work again on the next
    /// background entry, at the end of a task and in the next refresh window.
    public var localizedSystemIssue: String? {
        switch executionOpportunityIssue {
        case .backgroundRefreshUnavailable, .backgroundLaunchNotPermitted:
            return L10n.string("backup.background_unavailable_action")
        case .registrationFailed:
            return L10n.string("backup.error_background_registration")
        case .schedulerCapacity, .immediateRunIneligible, .unknown, nil:
            return nil
        }
    }

    /// "3,766 left · 3.2 MB/s", or "3,766 left" without a speed. Only in the progress layout, so the row reserves
    /// its slot; nil when nothing is left.
    public var localizedLeftLine: String? {
        guard detailLayout == .progress, remainingCount > 0 else { return nil }
        guard let speedText else { return L10n.string("backup.detail_left \(remainingCount)") }
        return L10n.string("backup.detail_left_speed \(remainingCount) \(speedText)")
    }

    /// The same two values as one sentence for VoiceOver: "3,766 left, 3.2 MB per second".
    public var localizedLeftAccessibilityLabel: String? {
        guard detailLayout == .progress, remainingCount > 0 else { return nil }
        guard let speedText else { return L10n.string("backup.detail_left \(remainingCount)") }
        return L10n.string("backup.detail_left_speed_spoken \(remainingCount) \(speedText)")
    }

    /// A line under the headline that keeps its height while its text comes and goes, so a changing count or speed
    /// cannot move the bar below it.
    public struct ReservedLine: Equatable, Sendable {
        /// Stands in for a missing text, so an empty line is as tall as a filled one.
        public static let placeholder = "\u{00a0}"

        public let text: String?
        public var displayText: String { text ?? Self.placeholder }
        /// An empty line is invisible and hidden from VoiceOver.
        public var isEmpty: Bool { text == nil }
    }

    /// The count line of the progress layout: always present there, empty until the first count.
    public var reservedSubtitle: ReservedLine { ReservedLine(text: localizedSubtitle) }

    /// The items-left line of the progress layout: always present there, empty when nothing is left.
    public var reservedLeftLine: ReservedLine { ReservedLine(text: localizedLeftLine) }

    /// The fraction of the bar while a pass is active or paused. Nil hides the bar.
    public var progressBarFraction: Double? {
        guard let progressFraction, isActive || accessory == .paused else { return nil }
        return progressFraction
    }

    private var speedText: String? {
        guard let speed = uploadSpeedBytesPerSecond, speed >= 1 else { return nil }
        return L10n.fileSize(Int64(speed.rounded()))
    }
}

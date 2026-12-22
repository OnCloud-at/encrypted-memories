import Foundation
import PhotosCore

/// Per-source events of the backup runner for the pending grid. Upload decisions and handoffs are durable:
/// the runner makes them before it moves a row on or clears a commit receipt, so a crash cannot lose the
/// fact that a source has a Proton photo.
public protocol BackupItemEventSink: Sendable {
    /// The duplicate check decided that this revision needs an upload.
    func recordUploadEvidence(source: UploadSourceIdentity, revision: UploadBackupRevision, replaces: [PhotoUID])
    /// Narrows this revision's in-memory mains to those actually retired after replacement settled.
    func settleUploadEvidence(
        source: UploadSourceIdentity, revision: UploadBackupRevision, retired: Set<String>
    )
    /// The source has a Proton photo: its primary committed, or the check mapped it to an existing photo.
    /// An empty `remote.volumeID` means the account's photos volume.
    @discardableResult
    func recordHandoff(
        source: UploadSourceIdentity,
        revision: UploadBackupRevision,
        remote: PhotoUID,
        kind: PendingHandoffKind
    ) -> PendingHandoffOutcome
    /// The backup found the source's Proton photo before it queued the row. Unlike `recordHandoff`, this record never
    /// schedules a Proton trash: while the person excludes the source, or when that is unknown, it records nothing and
    /// answers `.failed`. An empty `remote.volumeID` means the account's photos volume.
    func recordFoundHandoff(
        source: UploadSourceIdentity, revision: UploadBackupRevision, remote: PhotoUID
    ) -> PendingHandoffOutcome
    /// Records a found handoff without losing whether this device uploaded the photo.
    func recordFoundHandoff(
        source: UploadSourceIdentity,
        revision: UploadBackupRevision,
        remote: PhotoUID,
        kind: PendingHandoffKind
    ) -> PendingHandoffOutcome
    /// `recordFoundHandoff` with the kind of each entry, for several sources of one batch. The answers follow the order
    /// of `found`, and a refused source changes no other. A sink that can write the batch at once does so; the default
    /// records one by one.
    func recordFoundHandoffs(_ found: [BackupFoundHandoff]) -> [PendingHandoffOutcome]
    /// Carries an open handoff forward only when every settled revision still proves the same remote photo.
    func recordFoundHandoffs(
        _ found: [BackupFoundHandoff], inheriting priorRevisions: [PendingSourceKey: Set<UploadBackupRevision>]
    ) -> [PendingHandoffOutcome]
    /// Whether the person excluded the source, or nil when that is unknown. The runner removes excluded work
    /// before bytes move, lets only an unreadable source wait, and pauses without removing anything when the
    /// answer is unknown.
    func exclusion(of source: UploadSourceIdentity) -> BackupSourceExclusion?
    /// Progress of an active source in 5 % steps (0...20), or nil when its work ended.
    func reportProgress(source: UploadSourceIdentity, revision: UploadBackupRevision, step: Int?)
    /// The latest handoff of each source while it is unacknowledged. An unreadable row fails the read.
    func latestUnacknowledgedHandoffs(
        of sources: [UploadSourceIdentity]
    ) throws -> [UploadSourceIdentity: PendingHandoff]
    /// Whether all required predecessor rows still name the same unlisted photo.
    func canInheritHandoff(_ handoff: PendingHandoff, revisions: Set<UploadBackupRevision>) throws -> Bool
}

/// The Proton photo that the backup found for one source before it queued the row.
public struct BackupFoundHandoff: Sendable, Equatable {
    public let source: UploadSourceIdentity
    public let revision: UploadBackupRevision
    /// An empty `remote.volumeID` means the account's photos volume.
    public let remote: PhotoUID
    /// Whether this device uploaded the photo, or found it already in Proton.
    public let kind: PendingHandoffKind

    public init(
        source: UploadSourceIdentity, revision: UploadBackupRevision, remote: PhotoUID,
        kind: PendingHandoffKind = .deduplicated
    ) {
        self.source = source
        self.revision = revision
        self.remote = remote
        self.kind = kind
    }
}

public extension BackupItemEventSink {
    func recordFoundHandoffs(_ found: [BackupFoundHandoff]) -> [PendingHandoffOutcome] {
        found.map {
            recordFoundHandoff(source: $0.source, revision: $0.revision, remote: $0.remote, kind: $0.kind)
        }
    }

    func recordFoundHandoffs(
        _ found: [BackupFoundHandoff], inheriting priorRevisions: [PendingSourceKey: Set<UploadBackupRevision>]
    ) -> [PendingHandoffOutcome] {
        Array(repeating: .failed, count: found.count)
    }

    /// A sink without stored handoffs knows none.
    func latestUnacknowledgedHandoffs(
        of sources: [UploadSourceIdentity]
    ) throws -> [UploadSourceIdentity: PendingHandoff] {
        [:]
    }

    func canInheritHandoff(_ handoff: PendingHandoff, revisions: Set<UploadBackupRevision>) throws -> Bool { false }

    /// A sink that cannot refuse an excluded source in the same write records nothing.
    func recordFoundHandoff(
        source: UploadSourceIdentity, revision: UploadBackupRevision, remote: PhotoUID
    ) -> PendingHandoffOutcome {
        .failed
    }

    /// A sink without the kind-aware record keeps its original deduplicated behavior.
    func recordFoundHandoff(
        source: UploadSourceIdentity,
        revision: UploadBackupRevision,
        remote: PhotoUID,
        kind: PendingHandoffKind
    ) -> PendingHandoffOutcome {
        recordFoundHandoff(source: source, revision: revision, remote: remote)
    }

    /// The duplicate check found the source's Proton photo. A link-only reference resolves to the
    /// account's photos volume.
    @discardableResult
    func recordDeduplicatedHandoff(
        source: UploadSourceIdentity, revision: UploadBackupRevision, remoteLinkID: String
    ) -> PendingHandoffOutcome {
        recordHandoff(
            source: source, revision: revision, remote: PhotoUID(volumeID: "", nodeID: remoteLinkID),
            kind: .deduplicated)
    }
}

/// What the pending store says about a source right before its bytes move.
public enum BackupSourceExclusion: Sendable, Equatable {
    case included
    /// The person excluded the source.
    case excluded
    /// A row of the source that this build cannot read, for example one that a newer build wrote. A newer build may
    /// have excluded the source, so it waits; its rows stay (#982).
    case unreadable
}

/// Drops candidates of excluded sources before the backup engine writes queue rows.
public protocol UploadBackupExclusionFiltering: Sendable {
    /// The excluded and unreadable identifiers among `identifiers`; a missing identifier is included. Nil when the
    /// answer is unknown. The engine then refuses to enqueue, because uploading a photo the person deleted would
    /// break their decision.
    func exclusions(kind: UploadSourceIdentity.Kind, among identifiers: [String]) -> [String: BackupSourceExclusion]?
}

extension UploadBackupExclusionFiltering {
    /// The answer for one source, or nil when it is unknown.
    func exclusion(of source: UploadSourceIdentity) -> BackupSourceExclusion? {
        exclusions(kind: source.kind, among: [source.identifier]).map { $0[source.identifier] ?? .included }
    }
}

extension PendingBackupManifestStore: UploadBackupExclusionFiltering {}

/// Quantizes a compound fraction to the 5 % steps of the upload ring.
public enum BackupProgressStep {
    public static let count = 20

    public static func step(for fraction: Double) -> Int {
        guard fraction.isFinite else { return 0 }
        return Int((min(1, max(0, fraction)) * Double(count)).rounded(.down))
    }
}

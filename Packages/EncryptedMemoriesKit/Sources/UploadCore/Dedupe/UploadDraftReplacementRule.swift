import Foundation
import PhotosCore

/// When an upload may replace an unfinished remote draft of the same name that an earlier sign-in of this
/// installation left behind. A draft holds no committed photo. The rule replaces it only when the ledger proves that
/// this installation created it, a fresh state read proves that it is still a draft, and its bytes equal the local
/// file; every other draft stays protected. A draft of the current sign-in replaces through the existing path of
/// `UploadDuplicateDecisionPolicy`, without this rule.
public enum UploadDraftReplacementRule {
    /// What the duplicate check knows about one same-name draft. Every fact must hold for a replacement.
    public struct Facts: Sendable, Equatable {
        /// The duplicates row lists the link as a draft (LinkState 0), or leaves its LinkState out.
        public var rowIsDraftOrOmitted: Bool
        /// A state read of this check answered for the link, at most `UploadDedupePipeline.primedStateLifetime` ago.
        public var stateReadIsFresh: Bool
        /// The read answers an explicit State 0 (draft).
        public var stateIsExplicitDraft: Bool
        /// The read through the photos share answered for the link, so the draft is in the photos share and volume.
        public var answeredInPhotosShare: Bool
        /// The draft's ClientUID is in this installation's ledger for the account.
        public var clientUIDInLedger: Bool
        /// The draft's ClientUID is the current one, which replaces through the existing path instead.
        public var clientUIDIsCurrent: Bool
        public var nameHashMatches: Bool
        public var contentHashMatches: Bool
        /// Every other row of the same name has an explicit state that is not a draft, so the replacement cannot
        /// reach another unfinished upload.
        public var otherSameNameRowsAreFinal: Bool
        /// This process holds the name claim of the upload.
        public var holdsNameClaim: Bool
        /// The check runs in a live upload attempt.
        public var admittedNow: Bool
        /// The local file can be read now.
        public var localFileReadable: Bool

        public init(
            rowIsDraftOrOmitted: Bool, stateReadIsFresh: Bool, stateIsExplicitDraft: Bool,
            answeredInPhotosShare: Bool, clientUIDInLedger: Bool, clientUIDIsCurrent: Bool, nameHashMatches: Bool,
            contentHashMatches: Bool, otherSameNameRowsAreFinal: Bool, holdsNameClaim: Bool, admittedNow: Bool,
            localFileReadable: Bool
        ) {
            self.rowIsDraftOrOmitted = rowIsDraftOrOmitted
            self.stateReadIsFresh = stateReadIsFresh
            self.stateIsExplicitDraft = stateIsExplicitDraft
            self.answeredInPhotosShare = answeredInPhotosShare
            self.clientUIDInLedger = clientUIDInLedger
            self.clientUIDIsCurrent = clientUIDIsCurrent
            self.nameHashMatches = nameHashMatches
            self.contentHashMatches = contentHashMatches
            self.otherSameNameRowsAreFinal = otherSameNameRowsAreFinal
            self.holdsNameClaim = holdsNameClaim
            self.admittedNow = admittedNow
            self.localFileReadable = localFileReadable
        }

        /// The facts as diagnostic booleans, without any identifier.
        var fields: [String: String] {
            [
                "rowDraftOrOmitted": Self.flag(rowIsDraftOrOmitted),
                "stateFresh": Self.flag(stateReadIsFresh),
                "stateDraft": Self.flag(stateIsExplicitDraft),
                "photosShare": Self.flag(answeredInPhotosShare),
                "inLedger": Self.flag(clientUIDInLedger),
                "current": Self.flag(clientUIDIsCurrent),
                "nameMatch": Self.flag(nameHashMatches),
                "contentMatch": Self.flag(contentHashMatches),
                "othersFinal": Self.flag(otherSameNameRowsAreFinal),
                "nameClaim": Self.flag(holdsNameClaim),
                "admitted": Self.flag(admittedNow),
                "readable": Self.flag(localFileReadable),
            ]
        }

        private static func flag(_ value: Bool) -> String { value ? "1" : "0" }
    }

    public enum Verdict: String, Sendable, Equatable {
        /// Upload with the replacement of the draft.
        case replaced
        /// The draft is not this installation's work and keeps waiting.
        case keptForeign
        /// The draft is this installation's work, but a condition is missing; it keeps waiting.
        case keptMissingCondition
    }

    public static func verdict(_ facts: Facts) -> Verdict {
        guard facts.clientUIDInLedger, !facts.clientUIDIsCurrent else {
            return facts.clientUIDInLedger ? .keptMissingCondition : .keptForeign
        }
        let holds =
            facts.rowIsDraftOrOmitted && facts.stateReadIsFresh && facts.stateIsExplicitDraft
            && facts.answeredInPhotosShare && facts.nameHashMatches && facts.contentHashMatches
            && facts.otherSameNameRowsAreFinal && facts.holdsNameClaim && facts.admittedNow
            && facts.localFileReadable
        return holds ? .replaced : .keptMissingCondition
    }

    /// Decides and writes one diagnostic line with booleans and the ClientUID's platform prefix only.
    static func decide(_ facts: Facts, clientUID: String?) -> Verdict {
        let verdict = verdict(facts)
        PhotoDiagnostics.shared.increment("upload.draftReplacement.\(verdict.rawValue)")
        var fields = facts.fields
        fields["decision"] = verdict.rawValue
        fields["client"] = UploadClientUIDPrefix.label(of: clientUID)
        PhotoDiagnostics.shared.emitDebug("UploadDraftReplacement", fields)
        return verdict
    }
}

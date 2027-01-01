import Foundation
import PhotosCore

/// The source of a burst favorite or a restored original is already on the server. It cannot count as a
/// separate copy of itself.
///
/// Rule. Proton's duplicate rows for the upload name are read, and every row that belongs to the source
/// compound is ignored, because the compound is the source and not a copy. The source's own row is ignored
/// even when a stale membership list misses it. Then:
/// 1. An active row with the same content can be an earlier copy. The copier checks its current role
///    before adoption because the duplicate row does not say whether another photo owns it.
/// 2. A draft of this installation is an interrupted copy attempt. The upload replaces it.
/// 3. A draft of another client blocks the name. The operation stops and stays resumable.
/// 4. A trashed or deleted row with the same content does not block. The person chose to keep this copy
///    now, so an older deletion of an identical file must not remove it from the result.
/// 5. A row with the same name and other content is another photo. The copy uploads under the same name.
///
/// A row with an empty link ID cannot be adopted itself, but it does not stop the search for a valid copy behind it.
public enum RelatedPhotoCopyPolicy {
    public enum Decision: Sendable, Equatable {
        case adopt(remoteLinkID: String)
        case upload(replacingDraft: Bool)
        case blockedByForeignDraft
    }

    /// What current server evidence says about one possible copy.
    enum Standing: Equatable {
        /// An active photo of its own.
        case independent
        /// A file of another photo, or a burst.
        case dependent
        case gone, unknown
    }

    static func standing(of link: String, role: RemoteLinkVisibility?, tags: Set<Int>?) -> Standing {
        switch role?.rootCopyAnswer {
        case .activeMain:
            guard let tags else { return .unknown }
            return tags.contains(PhotoTag.bursts.rawValue) ? .dependent : .independent
        case .elsewhere:
            guard let parent = role?.mainPhotoLinkID, !parent.isEmpty, parent != link else { return .unknown }
            return .dependent
        case .trashed, nil: return .gone
        case .notFinal: return .unknown
        }
    }

    /// The links of active rows with the same name and bytes outside `excluded`, each once, in the order of the rows.
    static func matches(
        in items: [RemotePhotoDuplicate], nameHash: String, contentHash: String, excluding excluded: Set<String>
    ) -> [String] {
        var seen = excluded
        return items.compactMap { item in
            guard item.nameHash == nameHash, item.linkState == .active, item.contentHash == contentHash,
                let link = item.linkID, !link.isEmpty, seen.insert(link).inserted
            else { return nil }
            return link
        }
    }

    /// Decides how one related photo becomes a standalone copy.
    ///
    /// - Parameters:
    ///   - adopted: The match that the caller accepted as a copy.
    ///   - items: Duplicate rows for the name hash from the backend.
    ///   - nameHash: The remote name hash of the photo to copy.
    ///   - excluded: The links of the source and its compound, as for `matches`.
    ///   - currentClientUID: The uploading client's self-chosen identifier.
    static func decide(
        adopting adopted: String?, in items: [RemotePhotoDuplicate], nameHash: String, excluding excluded: Set<String>,
        currentClientUID: String?
    ) -> Decision {
        if let adopted { return .adopt(remoteLinkID: adopted) }
        let drafts = items.filter {
            $0.nameHash == nameHash && $0.linkState == .draft && !($0.linkID.map(excluded.contains) ?? false)
        }
        guard !drafts.isEmpty else { return .upload(replacingDraft: false) }
        if let currentClientUID, drafts.allSatisfy({ $0.clientUID == currentClientUID }) {
            return .upload(replacingDraft: true)
        }
        return .blockedByForeignDraft
    }
}

import Foundation
import UploadCore

struct DedupeXAttr: Decodable {
    let common: Common?
    let iOSPhotos: IOSPhotos?
    let lineage: Lineage?
    let unreadableLineageMarker: Bool

    enum CodingKeys: String, CodingKey {
        case common = "Common"
        case iOSPhotos = "iOS.photos"
        case lineage = "EncryptedMemories.lineage"
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        common = try values.decodeIfPresent(Common.self, forKey: .common)
        iOSPhotos = try values.decodeIfPresent(IOSPhotos.self, forKey: .iOSPhotos)
        if values.contains(.lineage) {
            let decoded = try? values.decode(Lineage.self, forKey: .lineage)
            let readable = decoded?.version == 1 && decoded?.replaces.allSatisfy { !$0.isEmpty } == true
            lineage = readable ? decoded : nil
            unreadableLineageMarker = !readable
        } else {
            lineage = nil
            unreadableLineageMarker = false
        }
    }

    struct Lineage: Decodable {
        let version: Int
        let replaces: [String]

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            version = try values.decode(Int.self, forKey: .version)
            replaces = try values.decode([String].self, forKey: .replaces)
        }

        enum CodingKeys: String, CodingKey {
            case version = "V"
            case replaces = "Replaces"
        }
    }

    struct Common: Decodable {
        let digests: Digests?
        enum CodingKeys: String, CodingKey { case digests = "Digests" }

        struct Digests: Decodable {
            let sha1: String?
            enum CodingKeys: String, CodingKey { case sha1 = "SHA1" }
        }
    }

    struct IOSPhotos: Decodable {
        private let rawID: String?
        var iCloudID: String? { rawID.flatMap { $0.contains("\0") ? nil : $0 } }
        let modificationTime: String?
        enum CodingKeys: String, CodingKey {
            case rawID = "ICloudID"
            case modificationTime = "ModificationTime"
        }
    }
}

enum RemotePhotoAssetProofBuilder {
    struct Accumulator {
        private let hashKeyEpoch: String
        private var result: [UploadRemoteAssetIndexRecord] = []
        private var seen: Set<UploadBackupExternalIdentity> = []
        private var ambiguous: Set<UploadBackupExternalIdentity> = []

        init(hashKeyEpoch: String) {
            self.hashKeyEpoch = hashKeyEpoch
        }

        mutating func append(
            photos: [PhotosListEntry],
            externalIdentitiesByLinkID: [String: UploadBackupExternalIdentity]
        ) {
            for photo in photos {
                append(
                    linkIDs: [photo.linkID] + photo.relatedPhotos.map(\.linkID),
                    externalIdentitiesByLinkID: externalIdentitiesByLinkID)
            }
        }

        mutating func append(
            groups: RemotePhotoRelationshipGroups,
            externalIdentitiesByLinkID: [String: UploadBackupExternalIdentity]
        ) throws {
            try groups.forEachGroup { linkIDs in
                try Task.checkCancellation()
                append(linkIDs: linkIDs, externalIdentitiesByLinkID: externalIdentitiesByLinkID)
            }
        }

        /// One photo: its link ID first, then the link IDs of its related files.
        private mutating func append(
            linkIDs: [String],
            externalIdentitiesByLinkID: [String: UploadBackupExternalIdentity]
        ) {
            guard Set(linkIDs).count == linkIDs.count,
                let identity = externalIdentitiesByLinkID[linkIDs[0]]
            else {
                return
            }
            let allResourcesMatch = linkIDs.allSatisfy { linkID in
                externalIdentitiesByLinkID[linkID] == identity
            }
            guard allResourcesMatch else { return }
            guard seen.insert(identity).inserted else {
                ambiguous.insert(identity)
                return
            }
            result.append(
                UploadRemoteAssetIndexRecord(
                    externalIdentity: identity,
                    resourceCount: linkIDs.count,
                    remoteLinkIDs: linkIDs,
                    hashKeyEpoch: hashKeyEpoch
                ))
        }

        func finish() throws -> [UploadRemoteAssetIndexRecord] {
            let proofs = ambiguous.isEmpty ? result : result.filter { !ambiguous.contains($0.externalIdentity) }
            try Task.checkCancellation()
            return proofs
        }
    }

    static func records(
        photos: [PhotosListEntry],
        externalIdentitiesByLinkID: [String: UploadBackupExternalIdentity],
        hashKeyEpoch: String
    ) throws -> [UploadRemoteAssetIndexRecord] {
        var accumulator = Accumulator(hashKeyEpoch: hashKeyEpoch)
        accumulator.append(
            photos: photos,
            externalIdentitiesByLinkID: externalIdentitiesByLinkID
        )
        return try accumulator.finish()
    }
}

import Foundation

/// PhotoKit-free description of one photo of a burst (series). The mapper translates the `PHAsset`
/// burst properties into this; choosing the main photo and ordering the members is pure logic.
public struct PhotoBurstAssetDescriptor: Sendable, Equatable {
    public var info: PhotoBackupAssetInfo
    /// `PHAsset.burstIdentifier` of this photo itself. The series fetch also returns photos whose own identifier
    /// is nil (burst pick type 0); Photos shows such a photo on its own.
    public var burstIdentifier: String?
    /// `PHAssetBurstSelectionType.userPick`: the user marked this photo as a favorite of the series.
    public var isUserPick: Bool
    /// `PHAsset.representsBurst`: the photo PhotoKit shows for the collapsed series.
    public var representsBurst: Bool
    /// PhotoKit's by-identifier fetch without options returns this photo: it is not a frame of a collapsed series. That
    /// fetch also returns a photo that the person put in the Hidden album, which therefore counts as shown here; the
    /// library scan leaves such a photo out. The mapper reads this only for a photo whose own identifier is not the
    /// series identifier; every other photo carries false.
    public var isShownOnItsOwn: Bool

    public init(
        info: PhotoBackupAssetInfo, burstIdentifier: String?, isUserPick: Bool, representsBurst: Bool,
        isShownOnItsOwn: Bool
    ) {
        self.info = info
        self.burstIdentifier = burstIdentifier
        self.isUserPick = isUserPick
        self.representsBurst = representsBurst
        self.isShownOnItsOwn = isShownOnItsOwn
    }
}

/// How one series uploads: one main photo plus its members as related photos of that main photo.
public struct PhotoBurstUploadPlan: Sendable, Equatable {
    public struct Member: Sendable, Equatable {
        public var localIdentifier: String
        /// The role of the member's own resource that carries its current user-visible bytes.
        public var exportedRole: PhotoBackupAssetInfo.Resource.Role
        public var uploadFilename: String
        public var mimeType: String?
    }

    public var mainLocalIdentifier: String
    /// Ordered like the main photo's `.burstMember` resources: `members[n]` is ordinal `n`.
    public var members: [Member]
}

/// Pure series planning. No PhotoKit, no I/O.
///
/// PhotoKit's default fetch returns the representative photo and every user pick of a series, so one series
/// can surface as several assets. Exactly one of them owns the upload compound; the others carry
/// `.burstMainReference` and never upload on their own.
public enum PhotoBurstUploadPlanner {
    /// The plan of series `burstIdentifier` over the photos that its series fetch returned. Nil when the series has
    /// fewer than two exportable photos; such an asset uploads as a plain photo.
    ///
    /// The series fetch also returns photos whose own identifier is nil (burst pick type 0) and that Photos shows on
    /// their own. The mapper backs such a photo up on its own, so as a member it would upload twice, and as the main
    /// it would leave the frames that name it without a backup (#1625). It is left out. A photo that Photos hides
    /// (a frame of the collapsed series) always stays in the series, whatever its own identifier says.
    ///
    /// Only a photo that names the series can be the main: the mapper applies a plan only to a photo whose own
    /// identifier names it, so a main without that identifier would be backed up as a plain photo while the frames
    /// that name the series wait for it. Nil when no exportable photo names the series.
    public static func plan(
        forSeries burstIdentifier: String, fetched: [PhotoBurstAssetDescriptor]
    ) -> PhotoBurstUploadPlan? {
        plan(
            ofSeriesPhotos: fetched.filter { $0.burstIdentifier == burstIdentifier || !$0.isShownOnItsOwn },
            canBeMain: { $0.burstIdentifier == burstIdentifier })
    }

    private static func plan(
        ofSeriesPhotos assets: [PhotoBurstAssetDescriptor], canBeMain: (PhotoBurstAssetDescriptor) -> Bool
    ) -> PhotoBurstUploadPlan? {
        let exportable = assets.compactMap { asset -> (PhotoBurstAssetDescriptor, PhotoBackupExportPlan.Item)? in
            guard let primary = PhotoBackupAssetPlanner.exportPlan(for: asset.info)?.primary else { return nil }
            return (asset, primary)
        }
        .sorted { lhs, rhs in captureOrder(lhs.0.info, rhs.0.info) }
        guard exportable.count > 1 else { return nil }

        // The user's pick is the main photo, as in Apple Photos; the representative is the fallback.
        let candidates = exportable.filter { canBeMain($0.0) }
        guard
            let main = candidates.first(where: { $0.0.isUserPick })
                ?? candidates.first(where: { $0.0.representsBurst })
                ?? candidates.first
        else { return nil }
        let mainIdentifier = main.0.info.localIdentifier

        var seenNames: Set<String> = []
        let members =
            exportable
            .filter { $0.0.info.localIdentifier != mainIdentifier }
            .map { asset, primary in
                PhotoBurstUploadPlan.Member(
                    localIdentifier: asset.info.localIdentifier,
                    exportedRole: primary.role,
                    uploadFilename: uniqueFilename(primary.uploadFilename, seen: &seenNames),
                    mimeType: primary.mimeType
                )
            }
            .sorted { lhs, rhs in
                // The same order `PhotoBackupAssetPlanner` assigns resource ordinals in. Unique filenames make
                // it total, so an ordinal always names the same member.
                lhs.uploadFilename.localizedStandardCompare(rhs.uploadFilename) == .orderedAscending
            }
        return PhotoBurstUploadPlan(mainLocalIdentifier: mainIdentifier, members: members)
    }

    /// Projects the plan onto one asset of the series. The main photo gains one `.burstMember` resource per
    /// member; every other photo gains a `.burstMainReference`, which removes it from standalone backup.
    public static func applying(
        _ plan: PhotoBurstUploadPlan,
        to info: PhotoBackupAssetInfo
    ) -> PhotoBackupAssetInfo {
        var copy = info
        if info.localIdentifier == plan.mainLocalIdentifier {
            copy.resources += plan.members.map {
                PhotoBackupAssetInfo.Resource(
                    role: .burstMember,
                    originalFilename: $0.uploadFilename,
                    mimeType: $0.mimeType
                )
            }
        } else {
            copy.resources.append(
                PhotoBackupAssetInfo.Resource(role: .burstMainReference, originalFilename: plan.mainLocalIdentifier)
            )
        }
        return copy
    }

    /// Whether `applying` made this photo the main of its series.
    public static func isMain(_ info: PhotoBackupAssetInfo) -> Bool {
        info.resources.contains { $0.role == .burstMember }
    }

    /// The main photo that `applying` named on a series photo; nil for the main photo and for a photo outside a series.
    public static func mainLocalIdentifier(referencedBy info: PhotoBackupAssetInfo) -> String? {
        info.resources.first { $0.role == .burstMainReference }?.originalFilename
    }

    private static func captureOrder(_ lhs: PhotoBackupAssetInfo, _ rhs: PhotoBackupAssetInfo) -> Bool {
        let left = lhs.creationDate ?? .distantPast
        let right = rhs.creationDate ?? .distantPast
        if left != right { return left < right }
        return lhs.localIdentifier < rhs.localIdentifier
    }

    private static func uniqueFilename(_ filename: String, seen: inout Set<String>) -> String {
        if seen.insert(filename.lowercased()).inserted { return filename }
        let name = filename as NSString
        let base = name.deletingPathExtension
        let ext = name.pathExtension
        var suffix = 1
        while true {
            let candidate = ext.isEmpty ? "\(base)-\(suffix)" : "\(base)-\(suffix).\(ext)"
            if seen.insert(candidate.lowercased()).inserted { return candidate }
            suffix += 1
        }
    }
}

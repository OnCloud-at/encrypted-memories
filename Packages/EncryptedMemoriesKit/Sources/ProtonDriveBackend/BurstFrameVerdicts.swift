import Foundation
import UniformTypeIdentifiers

/// Which related files of a series can be frames. The bursts listing names every related file of a series photo,
/// also the adjustment data (.AAE) of an edit, which the series viewer must not show as a frame that cannot load.
/// The file type of a link does not change, so a verdict stays valid for the whole session.
struct BurstFrameVerdicts: Sendable {
    /// What the metadata of a related file tells about its type. `name` is nil when it does not decrypt.
    struct RelatedFile: Sendable, Equatable {
        var mimeType: String?
        var name: String?
    }

    enum Kind { case image, nonFrame, unknown }
    private(set) var checked: [String: Kind] = [:]

    /// The members without the related files that are known to be no frames. Only members that the bursts listing
    /// does not list are checked, each once, through `readFiles`. A member stays when its type is unknown or the
    /// read fails: a frame of another Proton client can be missing from the bursts listing.
    static func frames(
        of memberIDs: [String],
        listed: Set<String>,
        verdicts: BurstFrameVerdicts,
        readFiles: ([String]) async throws -> [String: RelatedFile]
    ) async -> (frames: [String], verdicts: BurstFrameVerdicts) {
        var verdicts = verdicts
        let unchecked = memberIDs.filter { !listed.contains($0) && verdicts.checked[$0] == nil }
        if !unchecked.isEmpty {
            do {
                let files = try await readFiles(unchecked)
                for id in unchecked { verdicts.checked[id] = files[id].map(kind) ?? .unknown }
            } catch {
                DebugLog.log("burst: type of \(unchecked.count) related files unread; the viewer shows them - \(error)")
            }
        }
        return (memberIDs.filter { verdicts.checked[$0] != .nonFrame }, verdicts)
    }

    /// Adds the verdicts of another series open, which can finish while this one waits for its read.
    mutating func merge(_ other: BurstFrameVerdicts) {
        checked.merge(other.checked) { old, new in old == .unknown ? new : old }
    }

    /// Name extensions of files that are certainly no frame, such as the adjustment data (.AAE) of an edit.
    static let nonFrameExtensions: Set<String> = ["aae", "plist", "xmp", "json", "xml"]

    /// The name decides first, because the backup uploads an .AAE as `application/octet-stream`. An image or video
    /// name keeps the file; without a name or with another extension, only a non-frame MIME type hides it.
    static func kind(_ file: RelatedFile) -> Kind {
        let fileExtension = file.name.map { ($0 as NSString).pathExtension.lowercased() } ?? ""
        if nonFrameExtensions.contains(fileExtension) { return .nonFrame }
        if !fileExtension.isEmpty, let type = UTType(filenameExtension: fileExtension) {
            if type.conforms(to: .image) { return .image }
            if type.conforms(to: .movie) { return .unknown }
        }
        let mime =
            (file.mimeType ?? "").split(separator: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        if mime.hasPrefix("audio/") || nonFrameMimeTypes.contains(mime) { return .nonFrame }
        return UTType(mimeType: mime)?.conforms(to: .image) == true ? .image : .unknown
    }

    /// Types that name a file that is certainly no frame, such as the property list of an adjustment.
    static let nonFrameMimeTypes: Set<String> = [
        "application/xml", "text/xml", "application/x-plist", "application/json",
    ]
}

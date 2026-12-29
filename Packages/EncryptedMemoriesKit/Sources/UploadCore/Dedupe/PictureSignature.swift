import ImageIO
import PhotosCore

/// A small gray picture of a photo's thumbnail. Two signatures tell whether two files show the same picture in another
/// size or quality. Brightness and contrast do not count. Every signature needs a thumbnail of the same decode size.
public struct PictureSignature: Sendable {
    /// The longer side of the decoded thumbnail, in pixels.
    public static let decodePixels: CGFloat = 64
    private static let side = 32
    /// The smallest similarity of the same picture, where 1 is equal. Copies down to 240 pixels stay above it, and
    /// repeated shots of one object stay below it. A second shot from a camera that hardly moved can pass.
    private static let sameSimilarity: Float = 0.97

    private let values: [Float]

    /// Nil for a picture without any contrast: it has nothing to compare.
    public init?(_ image: CGImage) {
        let side = Self.side
        var gray = [UInt8](repeating: 0, count: side * side)
        let isDrawn = gray.withUnsafeMutableBytes { bytes in
            guard
                let context = CGContext(
                    data: bytes.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard isDrawn else { return nil }
        let mean = Float(gray.reduce(0) { $0 + Int($1) }) / Float(gray.count)
        let centered = gray.map { Float($0) - mean }
        let length = centered.reduce(0) { $0 + $1 * $1 }.squareRoot()
        guard length > 0 else { return nil }
        values = centered.map { $0 / length }
    }

    func isSamePicture(as other: PictureSignature) -> Bool {
        var similarity: Float = 0
        for index in values.indices { similarity += values[index] * other.values[index] }
        return similarity >= Self.sameSimilarity
    }
}

extension LibraryRuntimeState {
    func waitForDuplicateCheck(
        until allowed: @Sendable (LibraryRuntimeSnapshot) -> Bool = { $0.allowsDuplicateCheck },
        log: (@Sendable (String) -> Void)? = nil
    ) async {
        guard !allowed(snapshot()) else { return }
        log?("[Duplicates] waiting for heat or memory pressure to ease")
        for await state in updates() where allowed(state) { break }
    }
}

extension PossibleDuplicatePolicy {
    /// The photos of one group whose pictures are compared. A camera with a stopped clock can give thousands of photos
    /// one second; the later ones are not listed.
    static let maximumComparedPhotos = 2_000

    /// The groups of `scan` whose photos show the same picture. A photo without a picture is left out until a later
    /// check finds one. Videos keep their groups, because two apps can take their thumbnail at different times.
    ///
    /// The check reads one picture after the other and waits while the device is hot or short of memory.
    func groupsOfSamePictures(
        in scan: PossibleDuplicateScan, runtime: LibraryRuntimeState = .shared,
        picture: @Sendable (PhotoUID) async -> PictureSignature?
    ) async -> [PossibleDuplicateGroup] {
        var groups: [PossibleDuplicateGroup] = []
        for group in scan.groups {
            guard group.members.first.flatMap({ scan.fingerprints[$0] }).flatMap(Self.isVideo) == false else {
                groups.append(group)
                continue
            }
            var pictures: [PhotoUID: PictureSignature] = [:]
            for member in group.members.prefix(Self.maximumComparedPhotos) {
                await runtime.waitForDuplicateCheck()
                guard !Task.isCancelled else { return [] }
                pictures[member] = await picture(member)
            }
            guard pictures.count > 1 else { continue }
            let members = group.members.prefix(Self.maximumComparedPhotos).filter { pictures[$0] != nil }
            while !Task.isCancelled {
                let compared = comparedGroups(of: [members], fingerprints: scan.fingerprints, pictures: pictures) {
                    runtime.snapshot().allowsDuplicateCheck
                }
                if let compared {
                    groups += compared
                    break
                }
                await runtime.waitForDuplicateCheck()
            }
            guard !Task.isCancelled else { return [] }
        }
        return groups
    }
}

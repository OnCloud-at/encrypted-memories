import MLSearchCore
import PhotosCore
import SwiftUI

/// The host supplies only thumbnails already in the local cache.
public typealias PeopleThumbnail = @MainActor (PhotoUID) async -> CGImage?

public struct PeoplePortrait: View {
    private let face: StoredFace?
    private let name: String?
    private let thumbnail: PeopleThumbnail
    @State private var loaded: (id: FaceID, image: CGImage)?

    public init(face: StoredFace?, name: String?, thumbnail: @escaping PeopleThumbnail) {
        self.face = face
        self.name = name
        self.thumbnail = thumbnail
    }

    public var body: some View {
        Circle().fill(.quaternary)
            .overlay {
                if let loaded, loaded.id == face?.id {
                    Image(decorative: loaded.image, scale: 1).resizable().scaledToFill()
                } else if let name, let letter = name.first {
                    Text(String(letter)).font(.title2)
                } else {
                    Image(systemName: "person.fill").foregroundStyle(.secondary)
                }
            }
            .clipShape(Circle())
            .aspectRatio(1, contentMode: .fit)
            .accessibilityHidden(true)
            .onDisappear { loaded = nil }
            .task(id: face) {
                loaded = nil
                guard let face, let image = await Self.image(of: face, thumbnail: thumbnail) else { return }
                loaded = (face.id, image)
            }
    }

    /// Bind the reader to the session that showed the face, even across a quick off and on.
    @MainActor public static func reader(
        for search: MLSmartSearchController?,
        load: @escaping @MainActor (PhotoUID, @escaping @Sendable () -> Bool) async -> CGImage?
    ) -> PeopleThumbnail {
        let permission = search?.portraitAccess
        return { [weak search] uid in
            guard let permission, permission === search?.portraitAccess, !Task.isCancelled else { return nil }
            let image = await load(uid, { permission.valid })
            return permission === search?.portraitAccess ? image : nil
        }
    }

    @MainActor public static func image(of face: StoredFace, thumbnail: PeopleThumbnail) async -> CGImage? {
        guard let image = await thumbnail(face.uid), !Task.isCancelled else { return nil }
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let box = face.box
        let side = min(width, height, max(box.width * width, box.height * height) * 1.65)
        let x = (box.x + box.width / 2) * width - side / 2
        let y = (1 - box.y - box.height / 2) * height - side / 2
        let crop = CGRect(
            x: min(max(0, x), width - side), y: min(max(0, y), height - side), width: side, height: side)
        return image.cropping(to: crop.integral)
    }
}

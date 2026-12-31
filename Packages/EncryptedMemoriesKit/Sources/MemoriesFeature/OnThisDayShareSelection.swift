import PhotosCore
import TimelineCore

#if os(macOS)
    import AppKit

    public typealias OnThisDayCardShare = @MainActor (OnThisDayShareSelection, NSView) -> (@MainActor () -> Void)?
#else
    public typealias OnThisDayCardShare = @MainActor (OnThisDayShareSelection) -> (@MainActor () -> Void)?
#endif

/// The exact photo shown when the menu opened. A replacement or another card never inherits its share action.
@MainActor
public struct OnThisDayShareSelection {
    public let item: PhotoItem
    private let stackID: String
    private weak var model: OnThisDayModel?
    private var admission: OnThisDayModel.CardShareAdmission?

    init(item: PhotoItem, stackID: String, model: OnThisDayModel) {
        self.item = item
        self.stackID = stackID
        self.model = model
    }

    func admitted() -> Self? {
        guard let admission = model?.beginCardShare(item.uid, in: stackID) else { return nil }
        var copy = self
        copy.admission = admission
        return copy
    }

    public var missingComponents: Int {
        item.isLivePhoto && OutboundMedia.livePhotoMotion(of: item) == nil ? 1 : 0
    }

    public var isCurrent: Bool {
        admission?.isValid == true && model?.canShareShownItem(item.uid, in: stackID) == true
    }

    public var isRevoked: Bool { admission?.isValid == false }
}

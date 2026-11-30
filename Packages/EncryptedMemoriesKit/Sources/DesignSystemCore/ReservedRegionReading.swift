import GridCore
import SwiftUI

extension GeometryProxy {
    /// The active divisions inside this view, such as the fold of iPhone Duo, in its own coordinates: Apple's reserved
    /// region frames use the coordinates of the view that reads them, with (0, 0) at its top-leading corner. Empty on a
    /// platform or an SDK without reserved regions.
    public var activeDivisions: ReservedRegionLayout {
        #if os(iOS) && canImport(SwiftUI, _version: 8.0.85)
            if #available(iOS 27.1, *) {
                return ReservedRegionLayout(
                    areas: reservedRegions(kind: .division).map {
                        ReservedRegionArea(frame: $0.frame, isActive: $0.isActive, isDivision: true)
                    }, bounds: CGRect(origin: .zero, size: size))
            }
        #endif
        return .none
    }
}

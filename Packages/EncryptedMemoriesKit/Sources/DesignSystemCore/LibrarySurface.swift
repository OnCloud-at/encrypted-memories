import MetalRenderingCore
import SwiftUI

#if os(iOS)
    import UIKit
#endif

extension ProtonColor {
    /// The surface behind the library's photos, and behind every view that sits on the library, such as the On This
    /// Day area. The Mac keeps its dark grid in both appearances. Mobile grids use the system background in
    /// light mode and black in dark mode.
    #if os(macOS)
        public static let librarySurface = Color(
            .sRGB, red: MetalGridRenderPalette.backgroundRGBA.r, green: MetalGridRenderPalette.backgroundRGBA.g,
            blue: MetalGridRenderPalette.backgroundRGBA.b, opacity: MetalGridRenderPalette.backgroundRGBA.a)
        /// The appearance whose text reads on `librarySurface`, or nil when it follows the system.
        public static let librarySurfaceScheme: ColorScheme? = .dark
    #else
        // Dark grids stay black even in a sheet, where the system background is elevated.
        package static let librarySurfaceColor = UIColor { traits in
            traits.userInterfaceStyle == .dark ? .black : .systemBackground.resolvedColor(with: traits)
        }
        public static let librarySurface = Color(uiColor: librarySurfaceColor)
        public static let librarySurfaceScheme: ColorScheme? = nil
    #endif
}

extension View {
    /// Draws the library's surface behind this view, with text and controls in the appearance that reads on it.
    public func librarySurfaceBackground() -> some View {
        modifier(LibrarySurfaceBackground(scheme: ProtonColor.librarySurfaceScheme))
    }
}

private struct LibrarySurfaceBackground: ViewModifier {
    let scheme: ColorScheme?

    func body(content: Content) -> some View {
        if let scheme {
            content.background(ProtonColor.librarySurface).environment(\.colorScheme, scheme)
        } else {
            content.background(ProtonColor.librarySurface)
        }
    }
}

import MetalRenderingCore
import SwiftUI

extension ProtonColor {
    /// The surface behind the library's photos, and behind every view that sits on the library, such as the On This
    /// Day area. On the Mac it is the grid's dark surface in both appearances; on iPhone and iPad the system
    /// background.
    #if os(macOS)
        public static let librarySurface = Color(
            .sRGB, red: MetalGridRenderPalette.backgroundRGBA.r, green: MetalGridRenderPalette.backgroundRGBA.g,
            blue: MetalGridRenderPalette.backgroundRGBA.b, opacity: MetalGridRenderPalette.backgroundRGBA.a)
        /// The appearance whose text reads on `librarySurface`, or nil when it follows the system.
        public static let librarySurfaceScheme: ColorScheme? = .dark
    #else
        public static let librarySurface = backgroundNorm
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

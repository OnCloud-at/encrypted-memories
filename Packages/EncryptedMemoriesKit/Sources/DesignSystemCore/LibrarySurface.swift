import MetalRenderingCore
import SwiftUI

#if os(macOS)
    import AppKit
#elseif os(iOS)
    import UIKit
#endif

extension ProtonColor {
    #if os(macOS)
        private static let libraryDarkSurface: NSColor = {
            let rgba = MetalGridRenderPalette.backgroundRGBA
            return NSColor(srgbRed: rgba.r, green: rgba.g, blue: rgba.b, alpha: rgba.a)
        }()

        package static func libraryAppearance(_ appearance: NSAppearance) -> (surface: NSColor, dark: Bool) {
            let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return (dark ? libraryDarkSurface : .white, dark)
        }

        public static let librarySurface = Color(
            nsColor: NSColor(name: nil) { appearance in
                libraryAppearance(appearance).surface
            })
        public static let libraryViewerSurface = Color(nsColor: libraryDarkSurface)
    #elseif os(iOS)
        // Dark grids stay black even in a sheet, where the system background is elevated.
        package static let librarySurfaceColor = UIColor { traits in
            traits.userInterfaceStyle == .dark ? .black : .systemBackground.resolvedColor(with: traits)
        }
        public static let librarySurface = Color(uiColor: librarySurfaceColor)
    #endif
}

extension View {
    /// Draws the same surface as the photo grid behind this view.
    public func librarySurfaceBackground() -> some View {
        background(ProtonColor.librarySurface)
    }
}

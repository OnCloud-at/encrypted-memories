import CoreGraphics

/// How many album covers fit side by side. The width alone decides, never the device.
public struct AlbumCoverGrid: Equatable, Sendable {
    /// An even count, so that a narrow window shows two covers and a wide one four or six.
    public let columns: Int

    private static let narrowestCover: CGFloat = 150

    public init(width: CGFloat) {
        let fitting = Int(max(0, width) / Self.narrowestCover)
        columns = min(max(fitting / 2 * 2, 2), 6)
    }

    /// Collections shows two rows of two covers, or one row of a wide grid. The Albums screen shows the rest.
    public var coversInCollections: Int { max(columns, 4) }
}

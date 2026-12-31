#if DEBUG
    import UIKit

    @MainActor
    enum FixturePortrait {
        static let argument = "-EncryptedMemoriesPeopleFixture"
        static let count = 9

        /// A synthetic subject has the same face on different backgrounds.
        static func draw(_ subject: Int, in context: UIGraphicsImageRendererContext) {
            let c = context.cgContext
            let hair = UIColor(
                hue: CGFloat(subject % 4) * 0.023, saturation: 0.58,
                brightness: 0.18 + CGFloat(subject % 3) * 0.16, alpha: 1)
            let skin = UIColor(
                hue: 0.067, saturation: 0.27 + CGFloat(subject % 3) * 0.15,
                brightness: 0.98 - CGFloat(subject % 3) * 0.12, alpha: 1)
            let shirt = UIColor(hue: CGFloat(subject) / CGFloat(count), saturation: 0.58, brightness: 0.83, alpha: 1)
            func oval(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ color: UIColor) {
                c.setFillColor(color.cgColor)
                c.fillEllipse(in: CGRect(x: x, y: y, width: w, height: h))
            }
            let ink = UIColor(white: 0.12, alpha: 1)
            oval(30, 18, 100, subject.isMultiple(of: 2) ? 128 : 92, hair)
            oval(20, 118, 120, 92, shirt)
            oval(64, 99, 32, 34, skin)
            oval(30, 73, 100, 24, skin)
            oval(38, 29, 84, 92, skin)
            oval(37, 19, 70, 32, hair)
            if subject % 3 == 1 { oval(85, 23, 38, 38, hair) }
            if subject % 3 == 2 { oval(55, 6, 50, 35, hair) }
            c.setStrokeColor(ink.cgColor)
            c.setLineCap(.round)
            c.setLineWidth(3)
            for x: CGFloat in [61, 99] {
                oval(x - 4, 69, 8, 10, ink)
                oval(x - 2, 70, 3, 3, .white)
                if subject % 4 == 0 { c.strokeEllipse(in: CGRect(x: x - 15, y: 59, width: 30, height: 30)) }
            }
            c.move(to: CGPoint(x: 67, y: 96))
            c.addQuadCurve(to: CGPoint(x: 93, y: 96), control: CGPoint(x: 80, y: 109))
            c.strokePath()
        }
    }
#endif

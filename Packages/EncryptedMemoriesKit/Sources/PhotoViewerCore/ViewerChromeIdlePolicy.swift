/// The controls of the viewer leave a running video by themselves. A photo keeps them until a tap.
public enum ViewerChromeIdlePolicy {
    public static let delay: Duration = .seconds(3)

    /// The wait starts again whenever the answer turns true, such as when a finger leaves the screen.
    public static func hidesControls(
        isVideoRunning: Bool, isTouching: Bool, showsInfo: Bool, usesAssistiveNavigation: Bool
    ) -> Bool {
        isVideoRunning && !isTouching && !showsInfo && !usesAssistiveNavigation
    }
}

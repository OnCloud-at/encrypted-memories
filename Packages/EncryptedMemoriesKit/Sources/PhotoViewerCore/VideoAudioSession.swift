/// A video plays its sound also when the Ring/Silent switch is set to silent, and the volume
/// buttons control it. Only a playing video takes the audio session. When the last video player goes away, the
/// default category returns, so browsing and Live Photos follow the switch again.
/// The iOS app installs the audio-session calls at launch; without them, begin and end only count players.
@MainActor
public enum VideoAudioSession {
    public static var activate: () -> Void = {}
    public static var deactivate: () -> Void = {}
    private static var players = 0

    public static func begin() {
        players += 1
        guard players == 1 else { return }
        activate()
    }

    public static func end() {
        guard players > 0 else { return }
        players -= 1
        guard players == 0 else { return }
        deactivate()
    }
}

#if os(iOS)
    import AVFoundation
    import PhotoViewerCore

    @MainActor
    public enum VideoAudioSessionAdapter {
        public static func install() {
            let session = AVAudioSession.sharedInstance()
            VideoAudioSession.activate = {
                // A failure keeps the default category: the video plays, and its sound follows the switch as before.
                guard (try? session.setCategory(.playback, mode: .moviePlayback)) != nil else { return }
                try? session.setActive(true)
            }
            VideoAudioSession.deactivate = {
                // Other apps may resume their audio. A failure keeps the session active until the next video ends.
                try? session.setActive(false, options: .notifyOthersOnDeactivation)
                try? session.setCategory(.soloAmbient)
            }
        }
    }
#endif

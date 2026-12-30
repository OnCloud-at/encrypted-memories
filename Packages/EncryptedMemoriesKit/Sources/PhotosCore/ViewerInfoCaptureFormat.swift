import Foundation

/// The viewer's capture date and time formats shared by Info and the title.
public enum ViewerInfoCaptureFormat {
    public static let date = Date.FormatStyle.dateTime.weekday(.wide).day().month(.wide).year()
    public static let time = Date.FormatStyle.dateTime.hour().minute()
}

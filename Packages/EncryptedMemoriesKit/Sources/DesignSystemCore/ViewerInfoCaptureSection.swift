import PhotosCore
import SwiftUI

/// The date, time and camera shown in the photo info.
public struct ViewerInfoCaptureSection: View {
    private let captureTime: Date
    private let device: String?

    public init(_ item: PhotoItem, metadata: PhotoMetadata?) {
        captureTime = item.captureTime
        device = metadata?.device
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(captureTime, format: ViewerInfoCaptureFormat.date)
                .font(.headline)
            Text(captureTime, format: ViewerInfoCaptureFormat.time)
                .font(.subheadline)
                .foregroundStyle(.secondary)

            if let device, !device.isEmpty {
                Label(device, systemImage: "camera")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                    .accessibilityLabel(device)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// The capture date and time formats of the viewer's Info on every platform.
public enum ViewerInfoCaptureFormat {
    public static let date = Date.FormatStyle.dateTime.weekday(.wide).day().month(.wide).year()
    public static let time = Date.FormatStyle.dateTime.hour().minute()
}

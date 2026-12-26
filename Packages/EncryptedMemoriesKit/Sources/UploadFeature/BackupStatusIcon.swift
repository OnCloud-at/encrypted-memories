import DesignSystemCore
import SwiftUI
import UploadCore

public struct BackupWaitExplanation: View {
    private let display: BackupStatusPresentation

    public init(_ display: BackupStatusPresentation) { self.display = display }

    public var body: some View {
        if let reason = display.localizedWaitExplanation {
            Text(reason)
                .font(.caption)
                .foregroundStyle(ProtonColor.textWeak)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }
}

/// The one icon of the backup status row on macOS, iOS and iPadOS. Only `.activity` spins, so the row never shows a
/// second activity indicator. Each symbol is its own view: a running spin ends with its symbol and never turns the
/// symbol that replaces it.
public struct BackupStatusIcon: View {
    private let accessory: BackupStatusPresentation.Accessory

    public init(_ accessory: BackupStatusPresentation.Accessory) {
        self.accessory = accessory
    }

    public var body: some View {
        Image(systemName: Self.symbolName(for: accessory))
            .foregroundStyle(Self.color(for: accessory))
            .spinsWhileActive(Self.spins(accessory))
            .id(Self.symbolName(for: accessory))
    }

    static func spins(_ accessory: BackupStatusPresentation.Accessory) -> Bool { accessory == .activity }

    static func symbolName(for accessory: BackupStatusPresentation.Accessory) -> String {
        switch accessory {
        case .activity: "arrow.trianglehead.2.clockwise"
        case .attention: "exclamationmark.triangle.fill"
        case .paused: "pause.circle"
        case .waiting: "clock.arrow.circlepath"
        case .waitingForWiFi: BackupStatus.waitingForWiFiSymbolName
        case .notice: "info.circle"
        case .success: "checkmark.shield.fill"
        case .idle: "checkmark.shield"
        }
    }

    static func color(for accessory: BackupStatusPresentation.Accessory) -> Color {
        switch accessory {
        case .activity, .success: ProtonColor.primary
        case .attention: ProtonColor.warning
        case .paused, .waiting, .waitingForWiFi, .notice, .idle: ProtonColor.textWeak
        }
    }
}

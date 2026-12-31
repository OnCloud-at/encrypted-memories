import PhotosCore
import SwiftUI

/// The order and names of the native settings areas on every device.
public enum SettingsArea: String, CaseIterable {
    case account, support, backup, library, smartSearch, privacy, about

    public var title: String {
        switch self {
        case .account: L10n.string("settings.account_tab")
        case .support: L10n.string("settings.support_tab")
        case .backup: L10n.string("settings.backup_tab")
        case .library: L10n.string("library.title")
        case .smartSearch: ProductBrand.smartSearchName
        case .privacy: L10n.string("settings.privacy_tab")
        case .about: L10n.string("settings.about")
        }
    }

    public var symbol: String {
        switch self {
        case .account: "person.crop.circle"
        case .support: "heart"
        case .backup: "arrow.triangle.2.circlepath.icloud"
        case .library: "photo.on.rectangle.angled"
        case .smartSearch: "sparkle.magnifyingglass"
        case .privacy: "hand.raised"
        case .about: "info.circle"
        }
    }
}

public struct SettingsAccountSection: View {
    private let email: String?
    private let used: Int64?
    private let maximum: Int64?

    public init(email: String?, used: Int64?, maximum: Int64?) {
        self.email = email
        self.used = used
        self.maximum = maximum
    }

    public var body: some View {
        let storage = L10n.string("settings.storage")
        let usage = used.flatMap { value in maximum.flatMap { $0 > 0 ? (value, $0) : nil } }
        let fraction = usage.map { Double(min($0.0, $0.1)) / Double($0.1) }
        Section {
            LabeledContent(L10n.string("settings.account_email"), value: email ?? "—")
            VStack(alignment: .leading, spacing: 6) {
                LabeledContent(storage) {
                    if let (used, maximum) = usage {
                        let quota = ProtonStorageQuotaFormatter.presentation(usedBytes: used, maximumBytes: maximum)
                        Text(L10n.string("settings.storage_usage \(quota.used) \(quota.maximum)")).monospacedDigit()
                    } else {
                        Text(L10n.string("settings.storage_unavailable"))
                    }
                }
                ActivityProgressBar(fraction: fraction ?? 0, accessibilityLabel: storage)
                    .opacity(fraction == nil ? 0 : 1)
                    .accessibilityHidden(fraction == nil)
            }
        }
    }
}

public struct SettingsAboutSections: View {
    private let icon: Image?
    private let deliver: @MainActor (Data) async throws -> SupportReportPreparation.Delivery

    public init(
        icon: Image? = nil, deliver: @escaping @MainActor (Data) async throws -> SupportReportPreparation.Delivery
    ) {
        self.icon = icon
        self.deliver = deliver
    }

    public var body: some View {
        Section {
            HStack(spacing: 12) {
                if let icon {
                    icon.resizable()
                        .scaledToFit()
                        .frame(width: 56, height: 56)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading) {
                    Text(ProductBrand.displayName).font(.headline)
                    AppBuildInfoLabel()
                }
            }
        }
        Section {
            Link(L10n.string("settings.release_notes"), destination: AppBuildInfo().releaseURL)
            Link(
                L10n.string("settings.privacy_policy"),
                destination: URL(string: "https://memories.oncloud.at/privacy.html")!)
        }
        BugReportSection(deliver: deliver)
        LabsSettingsSection()
    }
}

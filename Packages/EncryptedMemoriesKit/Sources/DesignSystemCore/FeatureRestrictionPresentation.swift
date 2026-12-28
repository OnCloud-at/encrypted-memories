import PhotosCore
import StoreKit
import SwiftUI

/// StoreKit can need the network. The notice only reads the result already available in this process.
@MainActor @Observable final class FeatureUpdate {
    static let shared = FeatureUpdate()
    private var requested = false
    private var isProduction = false

    func prepare(
        environment: @MainActor () async throws -> AppStore.Environment = {
            try await AppTransaction.shared.payloadValue.environment
        }
    ) async {
        guard !requested else { return }
        requested = true
        isProduction = (try? await environment()) == .production
    }

    func url(for restriction: AppFeatureRestriction?) -> URL? {
        guard restriction == .updateRequired, isProduction else { return nil }
        return URL(string: "https://apps.apple.com/app/id6805117080")
    }
}

/// Explains a feature that the project restricts, inside a screen that stays useful without it.
public struct FeatureRestrictionNotice: View {
    private let restriction: AppFeatureRestriction

    public nonisolated static func prepareUpdate() { Task { await FeatureUpdate.shared.prepare() } }

    public init(_ restriction: AppFeatureRestriction) { self.restriction = restriction }

    public var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(restriction.title).font(.subheadline.weight(.semibold))
            Text(restriction.message).font(.footnote).foregroundStyle(.secondary)
            if let updateURL = FeatureUpdate.shared.url(for: restriction) {
                Link(L10n.string("action.update"), destination: updateURL)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("feature.restriction")
    }
}

extension View {
    /// Explains a command that the project restricts, in place of the command.
    public func featureRestrictionAlert(_ restriction: Binding<AppFeatureRestriction?>) -> some View {
        modifier(FeatureRestrictionAlert(restriction: restriction))
    }
}

private struct FeatureRestrictionAlert: ViewModifier {
    @Binding var restriction: AppFeatureRestriction?
    @Environment(\.openURL) private var openURL

    func body(content: Content) -> some View {
        content.alert(
            restriction?.title ?? "",
            isPresented: Binding(get: { restriction != nil }, set: { if !$0 { restriction = nil } })
        ) {
            if let updateURL = FeatureUpdate.shared.url(for: restriction) {
                Button(L10n.string("action.update")) { openURL(updateURL) }
                Button(L10n.string("action.not_now"), role: .cancel) {}
            } else {
                Button(L10n.string("action.ok"), role: .cancel) {}
            }
        } message: {
            Text(restriction?.message ?? "")
        }
    }
}

extension Binding where Value == AppFeatureRestriction? {
    /// True when the command may go on. Ask before a confirmation, so nobody confirms what is then refused.
    @MainActor public func admits(_ feature: AppFeatureID) -> Bool {
        wrappedValue = AppFeaturePolicy.restriction(of: feature)
        return wrappedValue == nil
    }
}

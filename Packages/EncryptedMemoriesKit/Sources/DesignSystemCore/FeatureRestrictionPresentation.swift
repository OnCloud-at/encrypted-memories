import PhotosCore
import SwiftUI

/// Explains a feature that the project restricts, inside a screen that stays useful without it.
public struct FeatureRestrictionNotice: View {
    private let restriction: AppFeatureRestriction

    public init(_ restriction: AppFeatureRestriction) { self.restriction = restriction }

    public var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(restriction.title).font(.subheadline.weight(.semibold))
            Text(restriction.message).font(.footnote).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("feature.restriction")
    }
}

extension View {
    /// Explains a command that the project restricts, in place of the command.
    public func featureRestrictionAlert(_ restriction: Binding<AppFeatureRestriction?>) -> some View {
        alert(
            restriction.wrappedValue?.title ?? "",
            isPresented: Binding(
                get: { restriction.wrappedValue != nil }, set: { if !$0 { restriction.wrappedValue = nil } })
        ) {
            Button(L10n.string("action.ok"), role: .cancel) {}
        } message: {
            Text(restriction.wrappedValue?.message ?? "")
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

import SwiftUI

public extension View {
    /// Runs async work under its own view identity, so a new ID replaces the task and keeps the caller's view.
    /// `.task(id:)` can drop a change when several updates share one frame; a new identity cannot.
    func taskForIdentity<ID: Hashable & Sendable>(
        _ id: ID?, perform: @escaping @MainActor (ID) async -> Void
    ) -> some View {
        background {
            if let id {
                Color.clear
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .task { await perform(id) }
                    .id(id)
                    .transition(.identity)
            }
        }
    }
}

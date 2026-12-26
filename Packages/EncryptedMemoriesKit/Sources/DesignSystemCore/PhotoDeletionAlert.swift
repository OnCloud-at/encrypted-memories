import PhotosCore
import SwiftUI

/// The title and warning belong to the same selection as the pending deletion.
@MainActor public protocol PhotoDeletionRequest {
    var title: String { get }
    var count: Int { get }
    var burstMessage: String? { get }
}

public extension View {
    @MainActor func photoDeletionAlert<Request: PhotoDeletionRequest>(
        _ request: Binding<Request?>, confirm: @escaping (Request) -> Void
    ) -> some View {
        alert(
            request.wrappedValue?.title ?? "",
            isPresented: Binding(get: { request.wrappedValue != nil }, set: { if !$0 { request.wrappedValue = nil } }),
            presenting: request.wrappedValue
        ) { target in
            Button(L10n.string("action.delete"), role: .destructive) { confirm(target) }
                .accessibilityIdentifier("trash.confirmDelete")
            Button(L10n.string("action.cancel"), role: .cancel) {}
        } message: { target in
            Text(target.burstMessage ?? L10n.deleteMessage(count: target.count))
        }
    }
}

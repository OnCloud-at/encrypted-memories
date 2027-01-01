import PhotosCore
import SwiftUI

/// The title and warning belong to the same selection as the pending deletion.
@MainActor public protocol PhotoDeletionRequest {
    var uids: Set<PhotoUID> { get }
    var title: String { get }
    var burstMessage: String? { get }
}

public extension View {
    @MainActor func photoDeletionAlert<Request: PhotoDeletionRequest>(
        _ request: Binding<Request?>, shown: @escaping (Request) -> ((PhotoUID) -> Bool)?,
        onRefused: @escaping @MainActor (String) -> Void, confirm: @escaping (Request) -> Void
    ) -> some View {
        alert(
            request.wrappedValue?.title ?? "",
            isPresented: Binding(get: { request.wrappedValue != nil }, set: { if !$0 { request.wrappedValue = nil } }),
            presenting: request.wrappedValue
        ) { target in
            let localOnly = target.uids.allSatisfy(\.isLocalPending)
            Button(L10n.string(localOnly ? "pending.remove_from_backup" : "action.delete"), role: .destructive) {
                guard let contains = shown(target), PhotoDeletionPolicy.allows(target.uids, shown: contains) else {
                    Task { @MainActor in onRefused(L10n.string("trash.delete_failed")) }
                    return
                }
                confirm(target)
            }
            .accessibilityIdentifier("trash.confirmDelete")
            Button(L10n.string("action.cancel"), role: .cancel) {}
        } message: { target in
            if let message = target.burstMessage ?? L10n.deleteMessage(LocalPendingSplit(target.uids)) { Text(message) }
        }
    }
}

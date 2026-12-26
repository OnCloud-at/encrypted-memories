import PhotosCore
import SwiftUI

/// Shown when the library could not be loaded; offers a retry when the failure is retryable. The library and the
/// album photo picker use this one view on macOS, iOS and iPadOS. Each platform keeps its symbol, and the Mac lets
/// people select and copy the message.
public struct LibraryLoadErrorView: View {
    private let title: String
    private let symbol: String
    private let message: String
    private let retryable: Bool
    private let onRetry: () -> Void

    public init(
        title: String = L10n.string("error.load_library_title"), systemImage: String = Self.systemImage,
        message: String, retryable: Bool,
        onRetry: @escaping () -> Void
    ) {
        self.title = title
        symbol = systemImage
        self.message = message
        self.retryable = retryable
        self.onRetry = onRetry
    }

    public var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: symbol)
        } description: {
            if !message.isEmpty {
                #if os(macOS)
                    Text(message).textSelection(.enabled)
                #else
                    Text(message)
                #endif
            }
        } actions: {
            if retryable {
                RetryButton(.prominent, action: onRetry)
            }
        }
    }

    #if os(macOS)
        public static let systemImage = "exclamationmark.triangle"
    #else
        public static let systemImage = "exclamationmark.icloud"
    #endif
}

public extension LibraryLoadErrorView {
    /// A smart collection that could not be read, while the library itself is fine.
    init(retryCollection: @escaping () -> Void) {
        self.init(
            title: L10n.string("backup.failed_sheet_unavailable"), systemImage: "exclamationmark.triangle", message: "",
            retryable: true, onRetry: retryCollection)
    }
}

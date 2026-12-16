#if os(iOS)
    import XCTest

    /// A SpringBoard notification can briefly cover the target of an offline UI test.
    /// The public element types have no banner case. Match only the observed short look.
    enum TransientBanner {
        static func cleared(_ element: XCUIElement) -> Bool {
            cleared(identifier: element.identifier, type: element.elementType) { timeout in
                print("Waiting for the notification banner to disappear without interacting with it")
                return element.waitForNonExistence(timeout: timeout)
            }
        }

        static func cleared(
            identifier: String, type: XCUIElement.ElementType, wait: (TimeInterval) -> Bool
        ) -> Bool {
            guard identifier == "NotificationShortLookView",
                type != .alert, type != .dialog, type != .sheet
            else { return false }
            return wait(10)
        }
    }
#endif

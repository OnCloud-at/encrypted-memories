import XCTest

enum ConfirmationDialogTestError: Error, Equatable {
    case notHittable(String)
    case notAcknowledged(String)
}

func requireDialogAcknowledgement(
    _ identifier: String, isGone: () -> Bool, tapAndCheckForDisappearance: () throws -> Bool
) throws {
    for attempt in 0..<2 {
        if attempt > 0, isGone() { return }
        if try tapAndCheckForDisappearance(), isGone() { return }
    }
    throw ConfirmationDialogTestError.notAcknowledged(identifier)
}

extension XCUIApplication {
    /// Hosted snapshot stalls reached 19.3 s; allow several cycles for each dialog wait.
    static let dialogWaitTimeout: TimeInterval = 45

    /// The system dialog can list an action twice; wait for a hittable copy instead of using a hidden fallback.
    func hittableDialogButton(_ identifier: String, waitForPresentation: Bool = true) throws -> XCUIElement {
        let matches = buttons.matching(identifier: identifier)
        if let button = matches.allElementsBoundByIndex.first(where: { $0.isHittable }) { return button }
        if waitForPresentation, let button = waitForHittableButton(in: matches) { return button }
        throw ConfirmationDialogTestError.notHittable(identifier)
    }

    private func waitForHittableButton(in matches: XCUIElementQuery) -> XCUIElement? {
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in matches.allElementsBoundByIndex.contains { $0.isHittable } },
            object: nil
        )
        guard XCTWaiter.wait(for: [ready], timeout: Self.dialogWaitTimeout) == .completed,
            let button = matches.allElementsBoundByIndex.first(where: { $0.isHittable })
        else { return nil }
        return button
    }

    /// One accessibility snapshot can lose presented sheets while the dialog stays visible (merge-queue run 38441899952).
    /// Only consecutive misses prove that the button is gone; the first sighting ends the check at once.
    /// The loop runs `checks` times at most, so it cannot wait without a limit.
    static func isConfirmedGone(
        exists: () -> Bool, checks: Int = 5, interval: TimeInterval = 1
    ) -> Bool {
        precondition(checks > 0, "At least one check must decide")
        for check in 0..<checks {
            if check > 0 { Thread.sleep(forTimeInterval: interval) }
            if exists() { return false }
        }
        return true
    }

    /// Real input gets the full acknowledgement window. A control that drops input can expire only that window.
    static func sendDialogTap(_ button: XCUIElement) -> TimeInterval {
        button.tap()
        return dialogWaitTimeout
    }

    /// Closing the dialog acknowledges the decision. Repeat only a tap that the dialog did not acknowledge.
    func tapDialogButton(
        _ identifier: String, tap: (XCUIElement) -> TimeInterval = XCUIApplication.sendDialogTap
    ) throws {
        let isGone = { Self.isConfirmedGone(exists: { self.buttons[identifier].firstMatch.exists }) }
        try requireDialogAcknowledgement(identifier, isGone: isGone) {
            let timeout = tap(try hittableDialogButton(identifier))
            return buttons[identifier].firstMatch.waitForNonExistence(timeout: timeout)
        }
    }
}

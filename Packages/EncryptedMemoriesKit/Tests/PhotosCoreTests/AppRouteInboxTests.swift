import Foundation
import PhotosCore
import XCTest

final class AppRouteGateTests: XCTestCase {
    func testOnlyAUsableAccountWithAReadyLibraryAndNoModalOpensARoute() {
        // session, libraryReady, presentationBlocked, opens
        let rows: [(AppRouteSessionState, Bool, Bool, Bool)] = [
            (.restoring, false, false, false), (.restoring, false, true, false),
            (.restoring, true, false, false), (.restoring, true, true, false),
            (.signedOut, false, false, false), (.signedOut, false, true, false),
            (.signedOut, true, false, false), (.signedOut, true, true, false),
            (.usable, false, false, false), (.usable, false, true, false),
            (.usable, true, false, true), (.usable, true, true, false),
        ]
        for (session, libraryReady, presentationBlocked, opens) in rows {
            XCTAssertEqual(
                AppRouteGate.opens(
                    session: session, libraryReady: libraryReady, presentationBlocked: presentationBlocked),
                opens, "\(session) \(libraryReady) \(presentationBlocked)")
        }
    }
}

@MainActor
final class AppRouteInboxTests: XCTestCase {
    private let window = UUID()
    private let otherWindow = UUID()

    private func open(
        _ inbox: AppRouteInbox,
        window: UUID? = nil,
        isActiveWindow: Bool = true,
        libraryReady: Bool = true,
        presentationBlocked: Bool = false
    ) -> AppRoute? {
        inbox.open(
            window: window ?? self.window,
            isActiveWindow: isActiveWindow,
            libraryReady: libraryReady,
            presentationBlocked: presentationBlocked
        )
    }

    /// A widget link that arrives while the app is locked waits; it opens only after the unlock.
    func testAWidgetLinkWaitsBehindTheAppLock() {
        let inbox = AppRouteInbox()
        inbox.update(session: .usable)
        let route = AppRoute.onThisDayPhoto(token: "Aa0-_Aa0-_Aa0-_Aa0-_Aa")
        inbox.receive(route, for: .activeWindow)
        XCTAssertNil(open(inbox, presentationBlocked: true))
        XCTAssertEqual(inbox.pending?.route, route)
        XCTAssertEqual(open(inbox), route)
    }

    /// The privacy settings link of a widget that is off, received at a cold start: it waits for the saved session,
    /// then behind the App Lock, and opens once after the unlock.
    func testThePrivacySettingsLinkWaitsForTheSessionAndTheUnlockThenOpensOnce() {
        let inbox = AppRouteInbox()
        let window = UUID()
        inbox.receive(.privacySettings, for: .window(window))
        XCTAssertNil(open(inbox, window: window), "the saved session is restored first")
        inbox.update(session: .usable)
        XCTAssertNil(open(inbox, window: window, presentationBlocked: true), "the App Lock covers the app")
        XCTAssertNil(open(inbox, window: window, presentationBlocked: true))
        XCTAssertEqual(inbox.pending?.route, .privacySettings, "the link is not lost behind the App Lock")
        XCTAssertEqual(open(inbox, window: window), .privacySettings)
        XCTAssertNil(open(inbox, window: window), "the link opens once")
        XCTAssertNil(inbox.pending)
        XCTAssertTrue(inbox.hasExternalArrival)
        inbox.foregroundVisitEnded()
        XCTAssertFalse(inbox.hasExternalArrival)
        inbox.noteArrival()
        XCTAssertTrue(inbox.hasExternalArrival)
    }

    /// Without a signed-in account the privacy settings link opens nothing: the app shows its sign-in, and the link
    /// does not open Settings after a later sign-in.
    func testThePrivacySettingsLinkOpensNothingWithoutAnAccount() {
        let signedOut = AppRouteInbox()
        signedOut.update(session: .signedOut)
        signedOut.receive(.privacySettings, for: .activeWindow)
        XCTAssertNil(signedOut.pending)
        signedOut.update(session: .usable)
        XCTAssertNil(open(signedOut))

        let restoredSignedOut = AppRouteInbox()
        restoredSignedOut.receive(.privacySettings, for: .activeWindow)
        restoredSignedOut.update(session: .signedOut)
        XCTAssertNil(restoredSignedOut.pending, "a restore that ends signed out drops the link")
        restoredSignedOut.update(session: .usable)
        XCTAssertNil(open(restoredSignedOut))
    }

    func testRouteDuringSessionRestoreThatEndsSignedInOpensOnce() {
        let inbox = AppRouteInbox()
        XCTAssertEqual(inbox.session, .restoring)
        inbox.receive(.collection(.favorites), for: .activeWindow)
        XCTAssertNil(open(inbox))

        inbox.update(session: .usable)
        XCTAssertEqual(open(inbox), .collection(.favorites))
        XCTAssertNil(inbox.pending)
        XCTAssertNil(open(inbox))
    }

    func testRouteDuringSessionRestoreThatEndsSignedOutIsDropped() {
        let inbox = AppRouteInbox()
        inbox.receive(.library, for: .window(window))
        inbox.update(session: .signedOut)
        XCTAssertNil(inbox.pending)

        inbox.update(session: .usable)
        XCTAssertNil(open(inbox))
    }

    func testRouteWhileSignedOutOrSigningInIsDropped() {
        let inbox = AppRouteInbox()
        inbox.update(session: .signedOut)
        inbox.receive(.collection(.videos), for: .activeWindow)
        XCTAssertNil(inbox.pending)

        inbox.update(session: .usable)
        XCTAssertNil(open(inbox))
    }

    func testSignOutDropsAPendingRoute() {
        let inbox = AppRouteInbox()
        inbox.update(session: .usable)
        inbox.receive(.library, for: .activeWindow)
        inbox.update(session: .signedOut)
        XCTAssertNil(inbox.pending)

        inbox.update(session: .restoring)
        inbox.update(session: .usable)
        XCTAssertNil(open(inbox))
    }

    func testRouteWaitsWhileTheLibraryLoadsOrIsRebuilt() {
        let inbox = AppRouteInbox()
        inbox.update(session: .usable)
        inbox.receive(.collection(.raw), for: .activeWindow)
        XCTAssertNil(open(inbox, libraryReady: false))
        XCTAssertEqual(inbox.pending?.route, .collection(.raw))
        XCTAssertEqual(open(inbox, libraryReady: true), .collection(.raw))
    }

    func testRouteWaitsWhileAViewerOrSheetIsOpenThenOpensOnceAfterItCloses() {
        let inbox = AppRouteInbox()
        inbox.update(session: .usable)
        inbox.receive(.library, for: .window(window))
        XCTAssertNil(open(inbox, presentationBlocked: true))
        XCTAssertEqual(inbox.pending?.route, .library)
        XCTAssertEqual(open(inbox, presentationBlocked: false), .library)
        XCTAssertNil(open(inbox, presentationBlocked: false))
    }

    func testNewerRouteReplacesAnOlderPendingRoute() {
        let inbox = AppRouteInbox()
        inbox.receive(.collection(.videos), for: .activeWindow)
        inbox.receive(.library, for: .window(otherWindow))
        inbox.receive(.collection(.raw), for: .window(window))
        inbox.update(session: .usable)
        XCTAssertNil(open(inbox, window: otherWindow))
        XCTAssertEqual(open(inbox, window: window), .collection(.raw))
        XCTAssertNil(open(inbox, window: window))
    }

    func testALinkOpensOnlyInTheWindowThatReceivedIt() {
        let inbox = AppRouteInbox()
        inbox.update(session: .usable)
        inbox.receive(.library, for: .window(window))
        XCTAssertNil(open(inbox, window: otherWindow, isActiveWindow: true))
        XCTAssertEqual(open(inbox, window: window, isActiveWindow: false), .library)
    }

    func testAnActionOpensOnlyInTheActiveWindowAndOnlyOnce() {
        let inbox = AppRouteInbox()
        inbox.update(session: .usable)
        inbox.receive(.library, for: .activeWindow)
        XCTAssertNil(open(inbox, window: otherWindow, isActiveWindow: false))
        let first = open(inbox, window: window, isActiveWindow: true)
        let second = open(inbox, window: otherWindow, isActiveWindow: true)
        XCTAssertEqual([first, second].compactMap { $0 }, [.library])
    }

    func testEveryArrivalIsCountedAlsoWhenTheRouteIsDropped() {
        let inbox = AppRouteInbox()
        XCTAssertEqual(inbox.arrivals, 0)
        inbox.receive(.library, for: .activeWindow)
        inbox.update(session: .signedOut)
        inbox.receive(.collection(.videos), for: .activeWindow)
        inbox.noteArrival()
        XCTAssertEqual(inbox.arrivals, 3)
        XCTAssertNil(inbox.pending)
    }

    /// A link that launches the app arrives before the platform watches: the watch shows the window for it once, and
    /// for every later arrival.
    func testTheWatchShowsTheWindowForAnEarlierArrivalAndEveryLaterOne() async {
        let inbox = AppRouteInbox()
        inbox.receive(.library, for: .activeWindow)
        let shown = ShowCounter()
        inbox.onEveryArrival { shown.count += 1 }
        XCTAssertEqual(shown.count, 1, "the link that arrived before the watch")
        inbox.noteArrival()
        for _ in 0..<50 where shown.count < 2 { await Task.yield() }
        XCTAssertEqual(shown.count, 2)
    }

    /// The watch stays after each arrival: a second and a third later arrival show the window each time.
    func testTheWatchShowsTheWindowForEachOfSeveralLaterArrivals() async {
        let inbox = AppRouteInbox()
        let shown = ShowCounter()
        inbox.onEveryArrival { shown.count += 1 }
        for expected in 1...3 {
            inbox.noteArrival()
            for _ in 0..<50 where shown.count < expected { await Task.yield() }
            XCTAssertEqual(shown.count, expected, "arrival \(expected)")
        }
    }

    func testWithoutAnEarlierArrivalTheWatchShowsNothingAtItsStart() async {
        let inbox = AppRouteInbox()
        let shown = ShowCounter()
        inbox.onEveryArrival { shown.count += 1 }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(shown.count, 0)
    }

    func testClosingTheTargetWindowDropsItsLink() {
        let inbox = AppRouteInbox()
        inbox.receive(.library, for: .window(window))
        inbox.windowClosed(otherWindow)
        XCTAssertNotNil(inbox.pending)
        inbox.windowClosed(window)
        XCTAssertNil(inbox.pending)

        inbox.receive(.library, for: .activeWindow)
        inbox.windowClosed(window)
        XCTAssertNotNil(inbox.pending)
    }
}

@MainActor
private final class ShowCounter {
    var count = 0
}

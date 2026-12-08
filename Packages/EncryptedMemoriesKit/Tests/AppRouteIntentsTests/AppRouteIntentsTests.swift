import AppIntents
import AppRouteIntents
import Foundation
import PhotosCore
import XCTest

@MainActor
final class AppRouteIntentsTests: XCTestCase {
    private static var inbox: AppRouteInbox { AppRoutes.inbox }

    override func setUp() async throws {
        Self.inbox.update(session: .signedOut)
        Self.inbox.update(session: .usable)
    }

    func testOpenLibraryPostsOnlyTheLibraryRouteForTheActiveWindow() async throws {
        _ = try await OpenLibraryIntent().perform()
        XCTAssertEqual(Self.inbox.pending?.route, .library)
        XCTAssertEqual(Self.inbox.pending?.target, .activeWindow)
    }

    func testShowOnThisDayPostsOnlyTheOnThisDayRouteForTheActiveWindow() async throws {
        _ = try await ShowOnThisDayIntent().perform()
        XCTAssertEqual(Self.inbox.pending?.route, .onThisDay)
        XCTAssertEqual(Self.inbox.pending?.target, .activeWindow)
    }

    func testOpenCollectionPostsTheMatchingCollectionRoute() async throws {
        for collection in AppRouteCollection.allCases {
            _ = try await OpenCollectionIntent(target: collection).perform()
            XCTAssertEqual(Self.inbox.pending?.route, .collection(collection.tag))
            XCTAssertEqual(Self.inbox.pending?.target, .activeWindow)
        }
    }

    func testAnIntentWhileSignedOutPostsNothing() async throws {
        Self.inbox.update(session: .signedOut)
        _ = try await OpenLibraryIntent().perform()
        _ = try await OpenCollectionIntent(target: .favorites).perform()
        _ = try await ShowOnThisDayIntent().perform()
        XCTAssertNil(Self.inbox.pending)
    }

    func testALinkPostsItsRouteForTheReceivingWindowAndAnUnknownLinkPostsNothing() throws {
        let window = UUID()
        AppRoutes.receive(try XCTUnwrap(URL(string: "encryptedmemories://collection/raw")), for: .window(window))
        XCTAssertEqual(Self.inbox.pending?.route, .collection(.raw))
        XCTAssertEqual(Self.inbox.pending?.target, .window(window))

        Self.inbox.update(session: .signedOut)
        Self.inbox.update(session: .usable)
        let arrivals = Self.inbox.arrivals
        AppRoutes.receive(try XCTUnwrap(URL(string: "encryptedmemories://album/x")), for: .window(window))
        AppRoutes.receive(try XCTUnwrap(URL(string: "encryptedmemories://settings")), for: .activeWindow)
        XCTAssertNil(Self.inbox.pending)
        XCTAssertEqual(Self.inbox.arrivals, arrivals + 2, "an ignored link still brings the app forward")
    }

    func testEveryCollectionMapsToOneSmartCollectionAndItsLinkSlug() {
        XCTAssertEqual(AppRouteCollection.allCases.map(\.tag), PhotoTag.allCases)
        for collection in AppRouteCollection.allCases {
            XCTAssertEqual(collection.rawValue, AppRouteURL.slug(for: collection.tag))
        }
    }
}

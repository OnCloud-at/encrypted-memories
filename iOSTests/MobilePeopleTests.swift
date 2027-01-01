import PhotosCore
import SwiftUI
import Testing
import UIKit

@testable import EncryptedMemoriesMobile
@testable import MLSearchCore
@testable import MLSearchFeature

#if DEBUG
    @Suite(.hostedTimeLimit) @MainActor struct MobilePeopleTests {
        private final class Overview: UIHostingController<PeopleScreen> {
            var appeared = false
            override func viewDidAppear(_ animated: Bool) {
                super.viewDidAppear(animated)
                appeared = true
            }
        }

        @Test func peopleAnnouncesASearchOnlyWhileItCanGoOn() async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let portraits = (0...2 * FixturePortrait.count).map { PhotoUID(volumeID: "v", nodeID: "portrait-\($0)") }
            let controller = MobileFixtureSmartSearch.makeController(directory: root, pets: [], portraits: portraits)
            try #require(await yieldUntil { controller.allowsPeople })
            let model = PeopleModel()
            let hosted = HostedTestWindow(scene: try #require(UIApplication.shared.foregroundWindowScene))
            defer { hosted.close() }
            let screen = PeopleScreen(
                model: model, search: controller, thumbnail: { _ in nil }, openSettings: {}, open: { _ in })
            let host = Overview(rootView: screen)
            hosted.window.rootViewController = host
            hosted.window.makeKeyAndVisible()
            func labels() -> String {
                host.view.layoutIfNeeded()
                return visibleAccessibilityElements(in: host.view).compactMap(\.accessibilityLabel).joined(
                    separator: " ")
            }
            try #require(await yieldUntil { host.appeared })
            let finding = L10n.string("people.finding")
            #expect(!labels().contains(finding))
            let detail = L10n.string("people.finding_detail")
            let empty = L10n.string("people.empty")
            let idle = L10n.string("people.empty_detail")
            var directory = PeopleDirectory([], progress: 0.4)
            model.present(directory)
            try #require(await yieldUntil { labels().contains(finding) && labels().contains(detail) })
            // Only photos that wait are left: the search rests and the library is not complete.
            directory.searching = false
            model.present(directory)
            try #require(await yieldUntil { labels().contains(idle) && !labels().contains(finding) })
            #expect(!labels().contains(detail) && !labels().contains(empty))
            model.present(PeopleDirectory([], progress: 1))
            try #require(await yieldUntil { labels().contains(empty) })
            #expect(!labels().contains(finding))
            model.present(PeopleDirectory([], progress: nil, isAuthoritative: false))
            try #require(await yieldUntil { labels().contains(idle) && !labels().contains(empty) })
            let people = try await controller.lifecycleActor.peopleDirectory().visible
            let person = L10n.string("people.unnamed")
            model.present(PeopleDirectory(people, progress: 0.5))
            try #require(await yieldUntil { labels().contains(person) && labels().contains(finding) })
            // A retained overview claims nothing once the library can no longer be confirmed.
            model.present(PeopleDirectory([], progress: nil, isAuthoritative: false))
            try #require(await yieldUntil { labels().contains(person) && !labels().contains(finding) })
            await controller.lifecycleActor.shutdown()
        }
    }
#endif

import Foundation
import MediaLocationCore
import PhotosCore
import Testing
import TimelineCore

@testable import EncryptedMemoriesMobile

/// A trash or a restore drops the saved places of photos that left the library, but only for a confirmed library. A
/// library that is shown before its listing is proven can lack photos that still exist.
#if DEBUG
    @MainActor @Suite struct MobileSavedPlacesPruneTests {
        @Test(.hostedTimeLimit) func aTrashPrunesSavedPlacesOfAConfirmedLibrary() async throws {
            try await checkTrash(authority: .authoritative)
        }

        @Test(.hostedTimeLimit) func aTrashPrunesNoSavedPlaceOfALibraryThatIsNotConfirmed() async throws {
            try await checkTrash(authority: .cached)
        }

        @Test(.hostedTimeLimit) func aRestorePrunesSavedPlacesOfAConfirmedLibrary() async throws {
            try await checkRestore(authority: .authoritative)
        }

        @Test(.hostedTimeLimit) func aRestorePrunesNoSavedPlaceOfALibraryThatIsNotConfirmed() async throws {
            try await checkRestore(authority: .cached)
        }

        private func checkTrash(authority: SourceInventoryAuthority) async throws {
            let fixture = try await MobileSignedInFixture(itemsPerSection: 2)
            defer { fixture.removeCache() }
            let model = MobileLibraryModel()
            fixture.install(into: model)
            let uids = fixture.items.map(\.uid)
            model.locationIndex.replaceAll(uids.map(Self.coordinate))
            model.timeline?.setIsolatedWholeLibraryAuthorityForTesting(authority)

            try await model.trashItems(model.prepareTrash([uids[0]]))

            let kept = Set(model.locationIndex.coordinates.map(\.uid))
            #expect(kept == (authority == .authoritative ? Set(uids.dropFirst()) : Set(uids)))
        }

        private func checkRestore(authority: SourceInventoryAuthority) async throws {
            let fixture = try await MobileSignedInFixture(itemsPerSection: 1)
            defer { fixture.removeCache() }
            let model = MobileLibraryModel()
            fixture.install(into: model)
            let uids = fixture.items.map(\.uid)
            // A place of a photo that the library does not hold.
            let gone = PhotoUID(volumeID: "fixture", nodeID: "left-the-library")
            model.locationIndex.replaceAll((uids + [gone]).map(Self.coordinate))
            model.timeline?.setIsolatedWholeLibraryAuthorityForTesting(authority)
            let restored = PhotoItem(
                uid: PhotoUID(volumeID: "fixture", nodeID: "restored"), captureTime: .distantPast,
                mediaType: "image/jpeg")

            try await model.restoreItems([restored])

            let kept = Set(model.locationIndex.coordinates.map(\.uid))
            #expect(kept == (authority == .authoritative ? Set(uids) : Set(uids + [gone])))
        }

        private static func coordinate(_ uid: PhotoUID) -> PhotoCoordinate {
            PhotoCoordinate(uid: uid, latitude: 0, longitude: 0, date: .distantPast)
        }
    }
#endif

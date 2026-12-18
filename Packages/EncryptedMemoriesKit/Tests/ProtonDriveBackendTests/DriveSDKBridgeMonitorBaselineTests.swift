import Foundation
import PhotosCore
import ProtonAuth
import Testing

@testable import ProtonDriveBackend

/// The baseline of a validated launch comes from the validated cursor and the local revisions. Every request of the
/// bridge fails in this suite, so a baseline that is returned proves that none was sent.
@Suite("Drive SDK bridge monitor baseline", .serialized)
struct DriveSDKBridgeMonitorBaselineTests {
    @Test func aValidatedCursorGetsTheLocalRevisionsWithoutARequest() async throws {
        try await withBridge { bridge, store in
            let first = try await bridge.monitorBaseline(for: InventoryValidationEnvelope.token(for: "cursor-9"))
            #expect(first == "cursor-9#media=0#order=0")

            store.recordMediaTypeEvidence(
                [PhotoUID(volumeID: "vol", nodeID: "a"): "video/quicktime"], publishRevision: false)
            #expect(store.publishMediaTypeEvidenceRevision())

            let second = try await bridge.monitorBaseline(for: InventoryValidationEnvelope.token(for: "cursor-9"))
            #expect(second == "cursor-9#media=1#order=0", "a local revision that moved after the probe reaches it")
        }
    }

    @Test func aTokenOutsideTheInventoryEnvelopeStaysAsItIs() async throws {
        try await withBridge { bridge, _ in
            let baseline = try await bridge.monitorBaseline(for: "event-5")
            #expect(baseline == "event-5")
        }
    }

    @Test func aBridgeThatShutDownRefusesTheBaseline() async throws {
        try await withBridge { bridge, _ in
            await bridge.shutdown()

            await #expect(throws: (any Error).self) {
                _ = try await bridge.monitorBaseline(for: InventoryValidationEnvelope.token(for: "cursor-9"))
            }
        }
    }

    private func withBridge(_ body: (DriveSDKBridge, TimelineMetadataStore) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let governor = ProtonRequestGovernor()
        let store = try #require(TimelineMetadataStore(url: directory.appendingPathComponent("library.sqlite")))
        let session = DriveSession(
            session: ProtonSession(uid: "baseline-fixture", accessToken: "", refreshToken: "", keyPassword: ""),
            store: SessionKeychainStore(
                service: "baseline-fixture", account: "fixture", keychain: DenyingKeychainStore()),
            accountCacheDirectory: directory, requestGovernor: governor, urlProtocolClasses: [ScopeDenyHTTP.self])
        let bridge = try await DriveSDKBridge.testBridge(
            directory: directory, session: session, governor: governor, protocols: [ScopeDenyHTTP.self],
            timelineStore: store)
        try await body(bridge, store)
    }
}

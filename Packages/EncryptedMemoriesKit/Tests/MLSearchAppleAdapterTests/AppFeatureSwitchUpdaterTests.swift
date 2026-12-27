import CryptoKit
import Foundation
import PhotosCore
import Testing
import os

@testable import MLSearchAppleAdapter

@Suite(.serialized) struct AppFeatureSwitchUpdaterTests {
    private final class StubProtocol: CatalogStubProtocol, @unchecked Sendable {}

    private static let url = URL(string: "https://catalog.test/feature-switches-v1.json")!

    /// One installation: its folder, its trusted key, its clock and the switches in effect.
    private final class Installation: Sendable {
        let directory = FileManager.default.temporaryDirectory.appending(path: "switches-\(UUID().uuidString)")
        let trusted: MLDSA87.PrivateKey
        let time = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))
        private let applied = OSAllocatedUnfairLock(initialState: AppFeatureSwitches.none)

        init() throws { trusted = try MLDSA87.PrivateKey() }
        deinit { try? FileManager.default.removeItem(at: directory) }

        var isEmptyTrashOff: Bool {
            let applied = applied
            let policy = AppFeaturePolicy(requirements: [:], switches: { applied.withLock { $0 } })
            return policy.switchAvailability(of: .emptyTrash) == .switchedOff
        }

        /// A new process of the app starts with every feature on.
        func launch() -> AppFeatureSwitchUpdater {
            let (applied, time) = (applied, time)
            applied.withLock { $0 = .none }
            return AppFeatureSwitchUpdater(
                directory: directory, url: url, session: catalogStubSession(for: StubProtocol.self),
                keys: MLCatalogTrustedKeys(keys: [
                    .init(algorithm: .mlDSA87, publicKey: trusted.publicKey.rawRepresentation, documents: nil)
                ]),
                now: { time.withLock { $0 } }, apply: { switches in applied.withLock { $0 = switches } })
        }

        func publish(
            sequence: Int, off: Bool, signedBy signer: MLDSA87.PrivateKey? = nil, headers: [String: String] = [:]
        ) throws {
            let platforms = off ? #"{"iOS":"off","macOS":"off"}"# : "{}"
            let document = Data(
                #"{"kind":"feature-switches","schemaVersion":1,"sequence":\#(sequence),"features":{"emptyTrash":\#(platforms)}}"#
                    .utf8)
            let envelope = try JSONSerialization.data(withJSONObject: [
                "algorithm": "ml-dsa-87", "document": document.base64EncodedString(),
                "signature": try (signer ?? trusted).signature(for: document).base64EncodedString(),
            ])
            StubProtocol.configure(responses: [url: envelope], headers: headers)
        }
    }

    @Test func theLastValidFileStaysInEffectAfterARestartAndWithoutAnAnswer() async throws {
        let app = try Installation()
        try app.publish(sequence: 1, off: true)
        await app.launch().refreshIfDue()
        #expect(app.isEmptyTrashOff)

        StubProtocol.configure(responses: [:])
        let restarted = app.launch()
        #expect(app.isEmptyTrashOff, "in effect before any request")
        await restarted.refreshIfDue()
        #expect(app.isEmptyTrashOff)

        try app.publish(sequence: 2, off: false)
        await restarted.refreshIfDue()
        #expect(!app.isEmptyTrashOff, "a request without an answer does not delay the next one")
    }

    @Test func aForeignAnOlderAndAReusedFileChangeNothing() async throws {
        let app = try Installation()
        try app.publish(sequence: 5, off: true)
        await app.launch().refreshIfDue()

        try app.publish(sequence: 6, off: false, signedBy: MLDSA87.PrivateKey())
        await app.launch().refreshIfDue()
        #expect(app.isEmptyTrashOff, "a key that the app does not trust")
        for sequence in [4, 5] {
            try app.publish(sequence: sequence, off: false)
            await app.launch().refreshIfDue()
            #expect(app.isEmptyTrashOff, "sequence \(sequence)")
        }
    }

    @Test func aStoredFileThatWasChangedOnDiskHasNoEffect() async throws {
        StubProtocol.configure(responses: [Self.url: Data(count: 65_537)])
        let session = catalogStubSession(for: StubProtocol.self)
        await #expect(throws: MLRemoteCatalogTransportError.responseTooLarge) {
            try await SignedFileRequest.data(from: Self.url, session: session, maximumBytes: 65_536) { _ in }
        }

        let app = try Installation()
        try app.publish(sequence: 1, off: true)
        await app.launch().refreshIfDue()
        let file = app.directory.appending(path: "state.json")
        let link = app.directory.appending(path: "original")
        try FileManager.default.linkItem(at: file, to: link)
        await app.launch().refreshIfDue()
        let attributes = try FileManager.default.attributesOfItem(atPath: link.path)
        #expect(attributes[.referenceCount] as? Int == 2, "an identical 200 preserves the file")
        let valid = try Data(contentsOf: file)
        try (valid + Data(repeating: 32, count: 131_073)).write(to: file)
        _ = app.launch()
        #expect(!app.isEmptyTrashOff)
        try valid.write(to: file)
        var stored = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var envelope = try #require(stored["envelope"] as? [String: Any])
        envelope["signature"] = Data(count: 4_627).base64EncodedString()
        stored["envelope"] = envelope
        try JSONSerialization.data(withJSONObject: stored).write(to: file)

        _ = app.launch()
        #expect(!app.isEmptyTrashOff)
    }

    @Test func theAppAsksAtMostOncePerIntervalAndSendsTheKnownVersion() async throws {
        #expect(AppFeatureSwitchUpdater.interval(cacheControl: nil) == 300)
        #expect(AppFeatureSwitchUpdater.interval(cacheControl: "no-cache, max-age=0") == 300)
        #expect(AppFeatureSwitchUpdater.interval(cacheControl: "public, max-age=900") == 900)
        #expect(AppFeatureSwitchUpdater.interval(cacheControl: "max-age=31536000") == 86_400)
        #expect(AppFeatureSwitchUpdater.interval(cacheControl: "max-age=nan") == 300)

        let app = try Installation()
        try app.publish(sequence: 1, off: true, headers: ["ETag": "\"one\"", "Cache-Control": "public, max-age=600"])
        let updater = app.launch()
        await updater.refreshIfDue()
        app.time.withLock { $0 += 599 }
        await updater.refreshIfDue()
        #expect(StubProtocol.recordedRequests.count == 1)
        #expect(StubProtocol.recordedRequests.first?.httpShouldHandleCookies == false)

        app.time.withLock { $0 += 1 }
        await updater.refreshIfDue()
        #expect(
            StubProtocol.recordedRequests.map { $0.value(forHTTPHeaderField: "If-None-Match") } == [nil, "\"one\""])
        #expect(app.isEmptyTrashOff, "an unchanged file stays in effect")
        app.time.withLock { $0 -= 30 * 86_400 }
        await updater.refreshIfDue()
        #expect(StubProtocol.recordedRequests.count == 3, "a clock that moved back delays nothing")
        #expect(
            StubProtocol.recordedRequests.allSatisfy {
                $0.value(forHTTPHeaderField: MLModelRequestIdentity.headerName) == nil
            })
    }

    @Test func aFailedSaveKeepsThePreviousSwitchAndValidator() async throws {
        let app = try Installation()
        let updater = app.launch()
        try app.publish(sequence: 1, off: true, headers: ["ETag": "first"])
        await updater.refreshIfDue()
        let file = app.directory.appending(path: "state.json")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        try app.publish(sequence: 2, off: false, headers: ["ETag": "second"])
        app.time.withLock { $0 += 300 }
        await updater.refreshIfDue()
        #expect(app.isEmptyTrashOff)
        try FileManager.default.removeItem(at: file)
        app.time.withLock { $0 += 300 }
        await updater.refreshIfDue()
        #expect(StubProtocol.recordedRequests.last?.value(forHTTPHeaderField: "If-None-Match") == "first")
        #expect(!app.isEmptyTrashOff)
    }
}

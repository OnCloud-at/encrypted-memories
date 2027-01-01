import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import MLSearchCore

/// Installs verified model artifacts atomically and keeps unverified files hidden.
@Suite struct MLModelInstallerTests {
    private final class ScriptedTransport: MLModelArtifactTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var payloads: [URL: Data]
        private var failures: [URL: Int]
        private(set) var downloadCounts: [URL: Int] = [:]
        var progressSteps = 1

        init(payloads: [URL: Data], failFirst failures: [URL: Int] = [:]) {
            self.payloads = payloads
            self.failures = failures
        }

        func download(
            from url: URL,
            to destination: URL,
            expectedByteCount: Int64,
            progress: @escaping @Sendable (Int64, Int64?) async -> Void
        ) async throws {
            let payload: Data = try lock.withLock {
                downloadCounts[url, default: 0] += 1
                if let remaining = failures[url], remaining > 0 {
                    failures[url] = remaining - 1
                    throw URLError(.networkConnectionLost)
                }
                guard let data = payloads[url] else { throw URLError(.fileDoesNotExist) }
                return data
            }
            let steps = max(1, progressSteps)
            for step in 1...steps {
                await progress(Int64(payload.count * step / steps), Int64(payload.count))
            }
            try payload.write(to: destination)
        }

        func downloadCount(_ url: URL) -> Int {
            lock.withLock { downloadCounts[url, default: 0] }
        }
    }

    private actor DownloadGate {
        private var started = 0
        private var active = 0
        private var firstRelease: CheckedContinuation<Void, Never>?
        private var firstStart: CheckedContinuation<Void, Never>?
        private(set) var maxActive = 0

        func begin() async {
            started += 1
            active += 1
            maxActive = max(maxActive, active)
            if started == 1 {
                firstStart?.resume()
                firstStart = nil
                await withCheckedContinuation { firstRelease = $0 }
            }
        }

        func waitForFirstStart() async {
            if started > 0 { return }
            await withCheckedContinuation { firstStart = $0 }
        }

        func releaseFirst() {
            firstRelease?.resume()
            firstRelease = nil
        }

        func finish() {
            active -= 1
        }
    }

    private final class GatedTransport: MLModelArtifactTransport, @unchecked Sendable {
        let gate = DownloadGate()
        private let payloads: [URL: Data]
        private let lock = NSLock()
        private var downloadCounts: [URL: Int] = [:]

        init(payloads: [URL: Data]) { self.payloads = payloads }

        func download(
            from url: URL,
            to destination: URL,
            expectedByteCount: Int64,
            progress: @escaping @Sendable (Int64, Int64?) async -> Void
        ) async throws {
            await gate.begin()
            lock.withLock { downloadCounts[url, default: 0] += 1 }
            do {
                try Task.checkCancellation()
                guard let payload = payloads[url] else { throw URLError(.fileDoesNotExist) }
                try payload.write(to: destination)
                await progress(Int64(payload.count), expectedByteCount)
            } catch {
                await gate.finish()
                throw error
            }
            await gate.finish()
        }

        func downloadCount(_ url: URL) -> Int {
            lock.withLock { downloadCounts[url, default: 0] }
        }
    }

    /// Holds the first two downloads until the test releases them. Later downloads run at once, so an extra download
    /// fails an assertion and never hangs the run. Each held download waits on a hold of its own, so a cancelled
    /// download stops waiting at once and the next download is held again.
    private final class HeldTransport: MLModelArtifactTransport, @unchecked Sendable {
        private static let heldDownloads = 2
        private let payloads: [URL: Data]
        private let lock = NSLock()
        private var downloads = 0
        private var isReleased = false
        private var holds: [(URL, AsyncStream<Void>.Continuation)] = []
        private let startedContinuation: AsyncStream<Void>.Continuation
        private var starts: AsyncStream<Void>.Iterator

        init(payloads: [URL: Data]) {
            self.payloads = payloads
            let (started, continuation) = AsyncStream<Void>.makeStream()
            startedContinuation = continuation
            starts = started.makeAsyncIterator()
        }

        /// Waits until the next download starts. Returns false when the waiting task is cancelled.
        func waitForNextStart() async -> Bool { await starts.next() != nil }

        func release(only url: URL? = nil) {
            let pending = lock.withLock { () -> [AsyncStream<Void>.Continuation] in
                if url == nil { isReleased = true }
                let pending = holds.filter { url == nil || $0.0 == url }.map(\.1)
                holds.removeAll { url == nil || $0.0 == url }
                return pending
            }
            for hold in pending { hold.finish() }
        }

        func download(
            from url: URL,
            to destination: URL,
            expectedByteCount: Int64,
            progress: @escaping @Sendable (Int64, Int64?) async -> Void
        ) async throws {
            let (hold, holdContinuation) = AsyncStream<Void>.makeStream()
            let isHeld = lock.withLock {
                downloads += 1
                guard !isReleased, downloads <= Self.heldDownloads else { return false }
                holds.append((url, holdContinuation))
                return true
            }
            startedContinuation.yield()
            if isHeld { for await _ in hold {} }
            try Task.checkCancellation()
            guard let payload = payloads[url] else { throw URLError(.fileDoesNotExist) }
            try payload.write(to: destination)
        }
    }

    /// Starts the install of `entry` on a task. `ended` finishes when that task ends, so a wait for the download can
    /// stop when the install fails before its download starts.
    private func startInstall(
        _ installer: MLModelInstaller, _ entry: MLModelCatalogEntry
    ) -> (task: Task<MLModelInstallRecord, Error>, ended: AsyncStream<Void>) {
        let (ended, endedContinuation) = AsyncStream<Void>.makeStream()
        let task = Task {
            defer { endedContinuation.finish() }
            return try await installer.install(entry) { _ in }
        }
        return (task, ended)
    }

    /// Waits until the transport starts a download. Returns false when the install ends first, so an install that
    /// fails early fails the test and never hangs it.
    private func downloadStarted(_ transport: HeldTransport, installEnded ended: AsyncStream<Void>) async -> Bool {
        await startedBeforeInstallEnded(ended) { await transport.waitForNextStart() }
    }

    private func startedBeforeInstallEnded(
        _ ended: AsyncStream<Void>, start: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { await start() }
            group.addTask {
                for await _ in ended {}
                return false
            }
            let started = await group.next() ?? false
            group.cancelAll()
            return started
        }
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ml-installer-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).compactMap { String(format: "%02x", $0) }.joined()
    }

    private func entry(
        id: String,
        plan: MLModelDownloadPlan?,
        runtimeResourcePaths: [String] = [],
        track: MLModelReleaseTrack = .production,
        license: MLModelLicense = .mit,
        qualification: MLModelReleaseQualification? = nil
    ) -> MLModelCatalogEntry {
        MLModelCatalogEntry(
            id: MLModelID(id),
            displayName: id,
            family: "Test",
            descriptor: MLModelDescriptor(identifier: id, version: 1, embeddingDimension: 4),
            tokenizerID: "test-tokenizer",
            preprocessingID: "test-preprocessing",
            runtimeResourcePaths: runtimeResourcePaths,
            license: license,
            releaseTrack: track,
            estimatedInstalledBytes: 100,
            downloadPlan: plan,
            releaseQualification: qualification
        )
    }

    private func plan(revision: String = "rev1", files: [(String, Data, URL)]) -> MLModelDownloadPlan {
        MLModelDownloadPlan(
            revision: revision,
            items: files.map { name, data, url in
                let path =
                    name.hasPrefix("../") || name.hasPrefix("/")
                        || name.contains(".mlmodelc/") || name.contains(".mlpackage/")
                    ? name
                    : "Model.mlmodelc/\(name)"
                return MLModelDownloadPlan.Item(
                    url: url,
                    artifact: MLModelArtifactSpec(
                        relativePath: path,
                        sha256: sha256(data),
                        byteCount: Int64(data.count)
                    )
                )
            })
    }

    @Test func verifiedDownloadInstallsAtomicallyAndIsIdempotent() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MLModelInstallLayout(rootDirectory: root)
        let payload = Data("model-bytes".utf8)
        let url = URL(string: "https://example.test/model.mlmodelc/weights.bin")!
        let testEntry = entry(id: "model-a", plan: plan(files: [("weights.bin", payload, url)]))
        let transport = ScriptedTransport(payloads: [url: payload])
        let installer = MLModelInstaller(layout: layout, transport: transport)

        let record = try await installer.install(testEntry) { _ in }
        #expect(record.revision == "rev1")
        #expect(record.installedByteCount == Int64(payload.count))

        let installedFile = layout.installDirectory(for: testEntry.id, revision: "rev1")
            .appendingPathComponent("Model.mlmodelc/weights.bin")
        #expect(try Data(contentsOf: installedFile) == payload)
        #expect(installer.installedRecord(for: testEntry, revision: "rev1") != nil)
        // Second install: already installed, no new download.
        _ = try await installer.install(testEntry) { _ in }
        #expect(transport.downloadCount(url) == 1)
    }

    @Test func interruptedRecordWritePromotesVerifiedStagingWithoutDownloading() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MLModelInstallLayout(rootDirectory: root)
        let payload = Data("verified-staging".utf8)
        let url = URL(string: "https://example.test/staging.bin")!
        let testEntry = entry(id: "model-staging", plan: plan(files: [("weights.bin", payload, url)]))
        let original = try MLInterruptedInstallFixture.write(
            entry: testEntry, layout: layout, payloads: [url: payload])
        let staging = layout.stagingDirectory(for: testEntry.id, revision: "rev1")
        let recordData = try Data(contentsOf: staging.appendingPathComponent("install.json"))
        let transport = ScriptedTransport(payloads: [:])
        let installer = MLModelInstaller(layout: layout, transport: transport, availableCapacity: { _ in 0 })
        #expect(installer.installedRecord(for: testEntry, revision: "rev1") == nil)

        let recovered = try await installer.install(testEntry) { _ in }

        #expect(recovered == original)
        #expect(installer.installedRecord(for: testEntry, revision: "rev1") == original)
        #expect(try Data(contentsOf: layout.installRecordURL(for: testEntry.id, revision: "rev1")) == recordData)
        #expect(!FileManager.default.fileExists(atPath: staging.path))
        #expect(transport.downloadCount(url) == 0)
    }

    @Test func currentInstallRecordRecoversAfterDirectoryPromotionWasInterrupted() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MLModelInstallLayout(rootDirectory: root)
        let payload = Data("current-staging".utf8)
        let url = URL(string: "https://example.test/current-staging.bin")!
        let testEntry = entry(id: "model-current", plan: plan(files: [("weights.bin", payload, url)]))
        let first = MLModelInstaller(layout: layout, transport: ScriptedTransport(payloads: [url: payload]))
        let original = try await first.install(testEntry) { _ in }
        let staging = layout.stagingDirectory(for: testEntry.id, revision: "rev1")
        try FileManager.default.moveItem(
            at: layout.installDirectory(for: testEntry.id, revision: "rev1"), to: staging)
        let transport = ScriptedTransport(payloads: [:])
        let restarted = MLModelInstaller(layout: layout, transport: transport)
        #expect(restarted.installedRecord(for: testEntry, revision: "rev1") == nil)

        let recovered = try await restarted.install(testEntry) { _ in }

        #expect(recovered == original)
        #expect(restarted.installedRecord(for: testEntry, revision: "rev1") == original)
        #expect(!FileManager.default.fileExists(atPath: staging.path))
        #expect(transport.downloadCount(url) == 0)
    }

    @Test(arguments: [
        "missing", "checksum", "record", "record-directory", "record-symlink", "revision", "compatibility", "extra",
        "symlink", "root",
    ])
    func interruptedUnverifiableRecordDiscardsStagingAndDownloadsEveryArtifact(damage: String) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MLModelInstallLayout(rootDirectory: root)
        let payload = Data("good-weights".utf8)
        let metadata = Data("metadata".utf8)
        let url = URL(string: "https://example.test/recover-weights.bin")!
        let metadataURL = URL(string: "https://example.test/recover-metadata.bin")!
        let testEntry = entry(
            id: "model-damaged",
            plan: plan(files: [("weights.bin", payload, url), ("metadata.bin", metadata, metadataURL)]))
        let payloads = [url: payload, metadataURL: metadata]
        _ = try MLInterruptedInstallFixture.write(entry: testEntry, layout: layout, payloads: payloads)
        let staging = layout.stagingDirectory(for: testEntry.id, revision: "rev1")
        let weights = staging.appendingPathComponent("Model.mlmodelc/weights.bin")
        let recordURL = staging.appendingPathComponent("install.json")
        switch damage {
        case "missing":
            try FileManager.default.removeItem(at: weights)
        case "checksum":
            try Data(repeating: 0, count: payload.count).write(to: weights)
        case "record":
            try Data("{interrupted".utf8).write(to: recordURL)
        case "record-directory":
            try FileManager.default.removeItem(at: recordURL)
            try FileManager.default.createDirectory(at: recordURL, withIntermediateDirectories: false)
        case "record-symlink":
            try FileManager.default.removeItem(at: recordURL)
            try FileManager.default.createSymbolicLink(
                at: recordURL, withDestinationURL: root.appendingPathComponent("absent-record.json"))
        case "revision", "compatibility", "root":
            var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: recordURL)) as? [String: Any])
            if damage == "revision" {
                json["revision"] = "another-revision"
            } else if damage == "root" {
                json["modelRootPath"] = "Other.mlmodelc"
            } else {
                var compatibility = try #require(json["compatibility"] as? [String: Any])
                compatibility["tokenizerID"] = "another-tokenizer"
                json["compatibility"] = compatibility
            }
            try JSONSerialization.data(withJSONObject: json).write(to: recordURL, options: .atomic)
        case "extra":
            try Data("unlisted".utf8).write(to: staging.appendingPathComponent("extra.bin"))
        case "symlink":
            let outside = root.appendingPathComponent("outside.bin")
            try payload.write(to: outside)
            try FileManager.default.removeItem(at: weights)
            try FileManager.default.createSymbolicLink(at: weights, withDestinationURL: outside)
        default:
            Issue.record("unknown damage")
        }
        let transport = ScriptedTransport(payloads: payloads)
        let installer = MLModelInstaller(layout: layout, transport: transport)
        #expect(installer.installedRecord(for: testEntry, revision: "rev1") == nil)

        let recovered = try await installer.install(testEntry) { _ in }

        #expect(installer.installedRecord(for: testEntry, revision: "rev1") == recovered)
        #expect(transport.downloadCount(url) == 1)
        #expect(transport.downloadCount(metadataURL) == 1, "discard the complete invalid tree, including valid files")
        #expect(!FileManager.default.fileExists(atPath: staging.path))
        if damage == "symlink" {
            #expect(try Data(contentsOf: root.appendingPathComponent("outside.bin")) == payload)
        }
    }

    @Test func checksumMismatchNeverBecomesInstalled() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MLModelInstallLayout(rootDirectory: root)
        let goodPayload = Data("expected-bytes".utf8)
        let corruptPayload = Data("corrupted-bytes".utf8)
        let url = URL(string: "https://example.test/corrupt.bin")!
        // Plan pins the hash of goodPayload, transport serves corruptPayload (same length
        // would also fail; use different length to exercise the size check first).
        let testEntry = entry(id: "model-corrupt", plan: plan(files: [("weights.bin", goodPayload, url)]))
        let transport = ScriptedTransport(payloads: [url: corruptPayload])
        let installer = MLModelInstaller(layout: layout, transport: transport)

        await #expect(throws: MLModelInstallError.self) {
            _ = try await installer.install(testEntry) { _ in }
        }
        #expect(installer.installedRecord(for: testEntry, revision: "rev1") == nil)
        #expect(
            !FileManager.default.fileExists(atPath: layout.installDirectory(for: testEntry.id, revision: "rev1").path))
    }

    @Test func equalLengthCorruptionFailsChecksum() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MLModelInstallLayout(rootDirectory: root)
        let goodPayload = Data("aaaaaaaa".utf8)
        let corruptPayload = Data("bbbbbbbb".utf8)
        let url = URL(string: "https://example.test/samesize.bin")!
        let testEntry = entry(id: "model-samesize", plan: plan(files: [("weights.bin", goodPayload, url)]))
        let installer = MLModelInstaller(layout: layout, transport: ScriptedTransport(payloads: [url: corruptPayload]))

        do {
            _ = try await installer.install(testEntry) { _ in }
            Issue.record("install must fail")
        } catch let error as MLModelInstallError {
            #expect(error == .checksumMismatch(artifact: "Model.mlmodelc/weights.bin"))
        }
    }

    @Test func pathTraversalInManifestIsRejected() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MLModelInstallLayout(rootDirectory: root)
        let payload = Data("x".utf8)
        let url = URL(string: "https://example.test/evil.bin")!
        let testEntry = entry(id: "model-evil", plan: plan(files: [("../../evil.bin", payload, url)]))
        let installer = MLModelInstaller(layout: layout, transport: ScriptedTransport(payloads: [url: payload]))

        do {
            _ = try await installer.install(testEntry) { _ in }
            Issue.record("install must fail")
        } catch let error as MLModelInstallError {
            #expect(error == .unsafeArtifactPath("../../evil.bin"))
        }
        #expect(
            !FileManager.default.fileExists(
                atPath: root.deletingLastPathComponent().appendingPathComponent("evil.bin").path))
    }

    @Test func modelPackageRootMustContainAFile() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = Data("not-a-model-package".utf8)
        let url = URL(string: "https://example.test/Model.mlmodelc")!
        let installPlan = MLModelDownloadPlan(
            revision: "rev1",
            items: [
                .init(
                    url: url,
                    artifact: .init(
                        relativePath: "Model.mlmodelc",
                        sha256: sha256(payload),
                        byteCount: Int64(payload.count)
                    )
                )
            ]
        )
        let testEntry = entry(id: "model-file-root", plan: installPlan)
        let installer = MLModelInstaller(
            layout: MLModelInstallLayout(rootDirectory: root),
            transport: ScriptedTransport(payloads: [url: payload])
        )

        await #expect(throws: MLModelInstallError.ambiguousModelArtifact) {
            _ = try await installer.install(testEntry) { _ in }
        }
    }

    @Test(arguments: [
        ["loose.bin"],
        ["NotModel/weights.bin"],
        ["First.mlmodelc/a", "Second.mlpackage/b"],
        ["Model.mlmodelc/a", "unexpected.json"],
        ["Model.mlmodelc/a", "Model.mlmodelc-extra/b"],
        ["Model.MLMODELC/a", "tokenizer.json"],
    ])
    func downloadedInstallChecksModelLayout(paths: [String]) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = Data("model".utf8)
        let urls = paths.indices.map { URL(string: "https://example.test/\($0)")! }
        let items = zip(paths, urls).map { path, url in
            MLModelDownloadPlan.Item(
                url: url, artifact: .init(relativePath: path, sha256: sha256(payload), byteCount: Int64(payload.count))
            )
        }
        let installer = MLModelInstaller(
            layout: MLModelInstallLayout(rootDirectory: root),
            transport: ScriptedTransport(payloads: Dictionary(uniqueKeysWithValues: urls.map { ($0, payload) }))
        )
        // Declare both paths as sidecars in the two-root case so only root uniqueness rejects it.
        let sidecars: [String]
        if paths.first == "First.mlmodelc/a" {
            sidecars = paths
        } else {
            sidecars = paths.contains("tokenizer.json") ? ["tokenizer.json"] : []
        }
        let testEntry = entry(
            id: "layout-model", plan: .init(revision: "r1", items: items), runtimeResourcePaths: sidecars)
        if paths.contains("tokenizer.json") {
            let record = try await installer.install(testEntry) { _ in }
            #expect(record.modelRootPath == "Model.MLMODELC")
        } else {
            await #expect(throws: MLModelInstallError.ambiguousModelArtifact) {
                _ = try await installer.install(testEntry) { _ in }
            }
        }
    }

    @Test func downloadedInstallRequiresDeclaredSidecar() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = Data("model".utf8)
        let url = URL(string: "https://example.test/model")!
        let installer = MLModelInstaller(
            layout: MLModelInstallLayout(rootDirectory: root),
            transport: ScriptedTransport(payloads: [url: payload])
        )
        let testEntry = entry(
            id: "missing-sidecar", plan: plan(files: [("weights.bin", payload, url)]),
            runtimeResourcePaths: ["tokenizer.json"]
        )
        await #expect(throws: MLModelInstallError.ambiguousModelArtifact) {
            _ = try await installer.install(testEntry) { _ in }
        }
    }

    @Test(arguments: [
        "file-root", "wrong-extension-root", "symlink-root", "symlink-child", "sidecar-directory", "sidecar-symlink",
        "sidecar-unsafe",
    ])
    func localInstallRejectsUnsafeRootsAndSidecars(kind: String) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        let model = source.appendingPathComponent(kind == "wrong-extension-root" ? "Model.txt" : "Model.mlmodelc")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let sidecar = source.appendingPathComponent("tokenizer.json")
        if kind == "file-root" {
            try Data("model".utf8).write(to: model)
        } else if kind == "symlink-root" {
            let target = root.appendingPathComponent("target", isDirectory: true)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: model, withDestinationURL: target)
        } else {
            try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
            let weights = model.appendingPathComponent("weights.bin")
            try Data("model".utf8).write(to: weights)
            if kind == "symlink-child" {
                try FileManager.default.createSymbolicLink(
                    at: model.appendingPathComponent("link"), withDestinationURL: weights)
            } else if kind == "sidecar-directory" {
                try FileManager.default.createDirectory(at: sidecar, withIntermediateDirectories: true)
            } else if kind == "sidecar-symlink" {
                try FileManager.default.createSymbolicLink(at: sidecar, withDestinationURL: weights)
            }
        }
        let installer = MLModelInstaller(
            layout: MLModelInstallLayout(rootDirectory: root.appendingPathComponent("install")),
            transport: ScriptedTransport(payloads: [:])
        )
        let required =
            kind == "sidecar-unsafe" ? ["../tokenizer.json"] : (kind.hasPrefix("sidecar-") ? ["tokenizer.json"] : [])
        let expected: MLModelInstallError =
            switch kind {
            case "file-root", "wrong-extension-root", "symlink-root": .artifactMissing("*.mlmodelc or *.mlpackage")
            case "symlink-child": .unsafeArtifactPath("link")
            case "sidecar-unsafe": .unsafeArtifactPath("../tokenizer.json")
            default: .artifactMissing("tokenizer.json")
            }
        await #expect(throws: expected) {
            _ = try await installer.installFromLocalArtifact(
                entry(id: "local-layout", plan: nil, runtimeResourcePaths: required, track: .developerOnly),
                artifactDirectory: source
            )
        }
    }

    @Test func unsafeRelativePathRules() {
        #expect(MLModelInstallLayout.isSafeRelativePath("weights.bin"))
        #expect(MLModelInstallLayout.isSafeRelativePath("nested/dir/weights.bin"))
        #expect(!MLModelInstallLayout.isSafeRelativePath("/absolute"))
        #expect(!MLModelInstallLayout.isSafeRelativePath("../up"))
        #expect(!MLModelInstallLayout.isSafeRelativePath("a/../b"))
        #expect(!MLModelInstallLayout.isSafeRelativePath("a//b"))
        #expect(!MLModelInstallLayout.isSafeRelativePath("."))
        #expect(!MLModelInstallLayout.isSafeRelativePath(""))
    }

    @Test func failedDownloadRetriesCleanly() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MLModelInstallLayout(rootDirectory: root)
        let payload = Data("retry-bytes".utf8)
        let url = URL(string: "https://example.test/retry.bin")!
        let testEntry = entry(id: "model-retry", plan: plan(files: [("weights.bin", payload, url)]))
        let transport = ScriptedTransport(payloads: [url: payload], failFirst: [url: 1])
        let installer = MLModelInstaller(layout: layout, transport: transport)

        await #expect(throws: Error.self) {
            _ = try await installer.install(testEntry) { _ in }
        }
        #expect(installer.installedRecord(for: testEntry, revision: "rev1") == nil)

        let record = try await installer.install(testEntry) { _ in }
        #expect(record.revision == "rev1")
        #expect(transport.downloadCount(url) == 2)
    }

    @Test func interruptedDownloadResumesFromStagingWithoutASecondModelCopy() async throws {
        final class ResumingTransport: MLModelArtifactTransport, @unchecked Sendable {
            let payload: Data
            private(set) var starts: [Int] = []

            init(payload: Data) { self.payload = payload }

            func download(
                from url: URL,
                to destination: URL,
                expectedByteCount: Int64,
                progress: @escaping @Sendable (Int64, Int64?) async -> Void
            ) async throws {
                let existing = (try? Data(contentsOf: destination)) ?? Data()
                starts.append(existing.count)
                let split = payload.count / 2
                if existing.isEmpty {
                    try payload.prefix(split).write(to: destination)
                    await progress(Int64(split), expectedByteCount)
                    throw URLError(.networkConnectionLost)
                }
                var resumed = existing
                resumed.append(payload.dropFirst(existing.count))
                try resumed.write(to: destination)
                await progress(Int64(resumed.count), expectedByteCount)
            }
        }

        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MLModelInstallLayout(rootDirectory: root)
        let payload = Data(repeating: 0xA5, count: 4 << 20)
        let url = URL(string: "https://example.test/resume.bin")!
        let testEntry = entry(id: "model-resume", plan: plan(files: [("Model.mlmodelc/weights.bin", payload, url)]))
        let transport = ResumingTransport(payload: payload)
        let installer = MLModelInstaller(layout: layout, transport: transport)

        await #expect(throws: Error.self) {
            _ = try await installer.install(testEntry) { _ in }
        }
        let partial = layout.stagingDirectory(for: testEntry.id, revision: "rev1")
            .appendingPathComponent("Model.mlmodelc/weights.bin.partial")
        #expect(FileManager.default.fileExists(atPath: partial.path))
        #expect((try Data(contentsOf: partial)).count == payload.count / 2)

        let record = try await installer.install(testEntry) { _ in }
        #expect(record.installedByteCount == Int64(payload.count))
        #expect(transport.starts == [0, payload.count / 2])
    }

    private final class ScriptedCapacity: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Int64]

        /// Returns the values in order and then repeats the last one.
        init(_ values: [Int64]) { self.values = values }

        func next(_ url: URL) -> Int64? {
            lock.withLock { values.count > 1 ? values.removeFirst() : values.first }
        }
    }

    @Test func downloadThatDoesNotFitFailsBeforeAnyTransfer() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MLModelInstallLayout(rootDirectory: root)
        let payload = Data(repeating: 1, count: 1_000)
        let url = URL(string: "https://example.test/space.bin")!
        let testEntry = entry(id: "model-space", plan: plan(files: [("weights.bin", payload, url)]))
        let transport = ScriptedTransport(payloads: [url: payload])
        let required = Int64(payload.count) + MLModelInstaller.storageReserveBytes
        let installer = MLModelInstaller(
            layout: layout, transport: transport, availableCapacity: { _ in required - 1 })

        await #expect(
            throws: MLModelInstallError.insufficientStorage(requiredBytes: required, availableBytes: required - 1)
        ) {
            _ = try await installer.install(testEntry) { _ in }
        }
        #expect(transport.downloadCount(url) == 0)

        // The same download runs once the space is there.
        let roomy = MLModelInstaller(layout: layout, transport: transport, availableCapacity: { _ in required })
        _ = try await roomy.install(testEntry) { _ in }
        #expect(transport.downloadCount(url) == 1)
    }

    @Test(arguments: [false, true])
    func fullDiskDuringTransferReportsInsufficientStorage(corruptStagingFile: Bool) async throws {
        final class FullDiskTransport: MLModelArtifactTransport, @unchecked Sendable {
            func download(
                from url: URL,
                to destination: URL,
                expectedByteCount: Int64,
                progress: @escaping @Sendable (Int64, Int64?) async -> Void
            ) async throws {
                try Data(repeating: 1, count: Int(expectedByteCount / 2)).write(to: destination)
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MLModelInstallLayout(rootDirectory: root)
        let payload = Data(repeating: 1, count: 1_000)
        let url = URL(string: "https://example.test/full.bin")!
        let testEntry = entry(id: "model-full", plan: plan(files: [("weights.bin", payload, url)]))
        let required = Int64(payload.count) + MLModelInstaller.storageReserveBytes
        if corruptStagingFile {
            let staged = layout.stagingDirectory(for: testEntry.id, revision: "rev1")
                .appendingPathComponent("Model.mlmodelc/weights.bin")
            try FileManager.default.createDirectory(
                at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 2, count: payload.count).write(to: staged)
        }
        // Preflight can skip a full-size file; a failed replacement still checks capacity.
        let capacity = ScriptedCapacity(corruptStagingFile ? [10] : [required, 10])
        let installer = MLModelInstaller(
            layout: layout, transport: FullDiskTransport(), availableCapacity: { capacity.next($0) })

        let stillRequired = Int64(payload.count / 2) + MLModelInstaller.storageReserveBytes
        await #expect(
            throws: MLModelInstallError.insufficientStorage(requiredBytes: stillRequired, availableBytes: 10)
        ) {
            _ = try await installer.install(testEntry) { _ in }
        }
    }

    @Test func transferFailureWithFreeSpaceKeepsItsOwnError() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MLModelInstallLayout(rootDirectory: root)
        let payload = Data("bytes".utf8)
        let url = URL(string: "https://example.test/network.bin")!
        let testEntry = entry(id: "model-network", plan: plan(files: [("weights.bin", payload, url)]))
        let transport = ScriptedTransport(payloads: [url: payload], failFirst: [url: 1])
        let installer = MLModelInstaller(layout: layout, transport: transport, availableCapacity: { _ in .max })

        await #expect(throws: URLError.self) {
            _ = try await installer.install(testEntry) { _ in }
        }
    }

    @Test func resumedBytesNeedNoNewSpace() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MLModelInstallLayout(rootDirectory: root)
        let payload = Data(repeating: 7, count: 1_000)
        let url = URL(string: "https://example.test/resumed.bin")!
        let testEntry = entry(id: "model-resumed", plan: plan(files: [("weights.bin", payload, url)]))
        let partial = layout.stagingDirectory(for: testEntry.id, revision: "rev1")
            .appendingPathComponent("Model.mlmodelc/weights.bin.partial")
        try FileManager.default.createDirectory(
            at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
        try payload.prefix(600).write(to: partial)
        let required = Int64(400) + MLModelInstaller.storageReserveBytes
        let installer = MLModelInstaller(
            layout: layout, transport: ScriptedTransport(payloads: [url: payload]),
            availableCapacity: { _ in required })

        let record = try await installer.install(testEntry) { _ in }
        #expect(record.installedByteCount == Int64(payload.count))
    }

    @Test func concurrentInstallsShareOneDownload() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MLModelInstallLayout(rootDirectory: root)
        let payload = Data("shared-bytes".utf8)
        let url = URL(string: "https://example.test/shared.bin")!
        let testEntry = entry(id: "model-shared", plan: plan(files: [("weights.bin", payload, url)]))
        let transport = ScriptedTransport(payloads: [url: payload])
        let installer = MLModelInstaller(layout: layout, transport: transport)

        async let first = installer.install(testEntry) { _ in }
        async let second = installer.install(testEntry) { _ in }
        _ = try await (first, second)
        #expect(transport.downloadCount(url) == 1)
    }

    #if DEBUG
        private func cancelInstall(
            _ installer: MLModelInstaller, model: MLModelCatalogEntry, release: @escaping @Sendable () -> Void
        ) async {
            defer { release() }
            await MLModelInstaller.$beforeWaitingForInstalls.withValue(release) {
                await installer.cancelInstall(of: model.id)
            }
        }

        @Test func cancellingTheInstallOfOneModelKeepsTheInstallOfAnotherModel() async throws {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let layout = MLModelInstallLayout(rootDirectory: root)
            let payload = Data("kept-model".utf8)
            let url = URL(string: "https://example.test/kept.bin")!
            let kept = entry(id: "model-kept", plan: plan(files: [("weights.bin", payload, url)]))
            let otherURL = URL(string: "https://example.test/cancelled.bin")!
            let other = entry(id: "model-cancelled", plan: plan(files: [("weights.bin", payload, otherURL)]))
            let transport = HeldTransport(payloads: [url: payload, otherURL: payload])
            defer { transport.release() }
            let installer = MLModelInstaller(layout: layout, transport: transport, availableCapacity: { _ in .max })

            let (install, ended) = startInstall(installer, kept)
            try #require(await downloadStarted(transport, installEnded: ended))
            let (cancelledInstall, cancelledEnded) = startInstall(installer, other)
            try #require(await downloadStarted(transport, installEnded: cancelledEnded))

            await cancelInstall(installer, model: other) { transport.release(only: otherURL) }
            await #expect(throws: MLModelInstallError.cancelled) { _ = try await cancelledInstall.value }

            let releaseKeptDownload: @Sendable () -> Void = { transport.release() }
            let shared = try await MLModelInstaller.$beforeWaitingForInstalls.withValue(releaseKeptDownload) {
                try await installer.install(kept) { _ in
                    Issue.record("The second request did not share the running install")
                }
            }
            transport.release()

            let record = try await install.value
            #expect(shared == record)
            #expect(installer.installedRecord(for: kept, revision: "rev1") == record)
        }

        @Test func aFinishedInstallRetiresOnceAndLeavesItsRetryCancellable() async throws {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let layout = MLModelInstallLayout(rootDirectory: root)
            let payload = Data("cancelled-then-installed".utf8)
            let url = URL(string: "https://example.test/cancelled-then-installed.bin")!
            let testEntry = entry(id: "model-recancel", plan: plan(files: [("weights.bin", payload, url)]))
            let transport = HeldTransport(payloads: [url: payload])
            defer { transport.release() }
            let capacity = ScriptedCapacity([0, .max])
            let installer = MLModelInstaller(layout: layout, transport: transport, availableCapacity: capacity.next)

            // Delay the caller after its worker fails. A retry must already be able to start.
            let caller = DownloadGate()
            let holdCaller: @Sendable () async -> Void = { await caller.begin() }
            let (failed, _) = MLModelInstaller.$afterWaitingForInstall.withValue(holdCaller) {
                startInstall(installer, testEntry)
            }
            await caller.waitForFirstStart()
            let (first, firstEnded) = startInstall(installer, testEntry)
            let started = await downloadStarted(transport, installEnded: firstEnded)
            await caller.releaseFirst()
            await #expect(throws: MLModelInstallError.self) { _ = try await failed.value }
            try #require(started)

            // Returning from the failed call must not remove the running retry.
            let releaseDownload: @Sendable () -> Void = { transport.release(only: url) }
            await MLModelInstaller.$beforeWaitingForInstalls.withValue(releaseDownload) {
                await installer.cancelAllInstalls()
            }
            await #expect(throws: MLModelInstallError.cancelled) { _ = try await first.value }

            // The install after the cancel registers its own entry, so a second cancel finds it and stops it.
            let (second, secondEnded) = startInstall(installer, testEntry)
            try #require(await downloadStarted(transport, installEnded: secondEnded))
            await cancelInstall(installer, model: testEntry, release: releaseDownload)
            await #expect(throws: MLModelInstallError.cancelled) { _ = try await second.value }

            // Both entries are gone: a third install runs its own download and completes.
            let record = try await installer.install(testEntry) { _ in }
            #expect(installer.installedRecord(for: testEntry, revision: "rev1") == record)
        }
    #endif

    @Test func cancelledFileVerificationStopsReadingArtifacts() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("weights.bin")
        try Data("model-weights".utf8).write(to: file)

        let digest = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try MLModelInstaller.sha256Hex(of: file)
        }
        await #expect(throws: CancellationError.self) { _ = try await digest.value }
    }

    @Test func cancellationAfterVerificationDoesNotPromoteStaging() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MLModelInstallLayout(rootDirectory: root)
        let payload = Data("verified-model".utf8)
        let url = URL(string: "https://example.test/verified.bin")!
        let model = entry(id: "verified-model", plan: plan(files: [("weights.bin", payload, url)]))
        let transport = ScriptedTransport(payloads: [url: payload])
        let installer = MLModelInstaller(
            layout: layout,
            transport: transport,
            now: {
                withUnsafeCurrentTask { $0?.cancel() }
                return Date(timeIntervalSince1970: 0)
            },
            availableCapacity: { _ in .max }
        )

        await #expect(throws: MLModelInstallError.cancelled) { _ = try await installer.install(model) { _ in } }
        #expect(!FileManager.default.fileExists(atPath: layout.installDirectory(for: model.id, revision: "rev1").path))
    }

    #if DEBUG
        @Test(arguments: [false, true])
        func explicitCancellationRespectsThePublicationBoundary(cancelAfterPublish: Bool) async throws {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let layout = MLModelInstallLayout(rootDirectory: root)
            let oldURL = URL(string: "https://example.test/old.bin")!
            let newURL = URL(string: "https://example.test/new.bin")!
            let oldPayload = Data("previous weights".utf8)
            let newPayload = Data("replacement weights".utf8)
            let original = entry(id: "replacement-model", plan: plan(files: [("weights.bin", oldPayload, oldURL)]))
            let replacement = entry(id: "replacement-model", plan: plan(files: [("weights.bin", newPayload, newURL)]))
            let transport = ScriptedTransport(payloads: [oldURL: oldPayload, newURL: newPayload])
            let installer = MLModelInstaller(layout: layout, transport: transport)
            let previousRecord = try await installer.install(original) { _ in }
            let (started, announceStart) = AsyncStream<Void>.makeStream()
            let (hold, release) = AsyncStream<Void>.makeStream()
            defer { release.finish() }

            let holdPublication: @Sendable () async -> Void = {
                announceStart.yield()
                for await _ in hold {}
                #expect(Task.isCancelled != cancelAfterPublish)
            }
            let boundary = cancelAfterPublish ? MLModelInstaller.$afterPublishing : MLModelInstaller.$beforePublishing
            let (replacementTask, ended) = boundary.withValue(holdPublication) { startInstall(installer, replacement) }
            try #require(
                await startedBeforeInstallEnded(ended) {
                    var iterator = started.makeAsyncIterator()
                    return await iterator.next() != nil
                })
            await cancelInstall(installer, model: replacement) { release.finish() }

            if cancelAfterPublish {
                let record = try await replacementTask.value
                #expect(installer.installedRecord(for: replacement, revision: "rev1") == record)
            } else {
                await #expect(throws: MLModelInstallError.cancelled) { _ = try await replacementTask.value }
                #expect(installer.installedRecord(for: original, revision: "rev1") == previousRecord)
                #expect(installer.installedRecord(for: replacement, revision: "rev1") == nil)
                let stagedArtifact = layout.stagingDirectory(for: replacement.id, revision: "rev1")
                    .appendingPathComponent("Model.mlmodelc/weights.bin")
                #expect((try? Data(contentsOf: stagedArtifact)) == newPayload)
            }
        }

        @Test(arguments: ["only", "first", "joined"])
        func cancellingAnInstallWaiterDoesNotReturnARecord(waiter: String) async throws {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let layout = MLModelInstallLayout(rootDirectory: root)
            let payload = Data("shared weights".utf8)
            let url = URL(string: "https://example.test/shared.bin")!
            let model = entry(id: "shared-weights", plan: plan(files: [("weights.bin", payload, url)]))
            let transport = HeldTransport(payloads: [url: payload])
            defer { transport.release() }
            let installer = MLModelInstaller(layout: layout, transport: transport)
            let (first, firstEnded) = startInstall(installer, model)
            try #require(await downloadStarted(transport, installEnded: firstEnded))

            if waiter == "only" {
                first.cancel()
                transport.release()
                await #expect(throws: CancellationError.self) { _ = try await first.value }
                #expect(installer.installedRecord(for: model, revision: "rev1") == nil)
                let stagedArtifact = layout.stagingDirectory(for: model.id, revision: "rev1")
                    .appendingPathComponent("Model.mlmodelc/weights.bin")
                #expect(!FileManager.default.fileExists(atPath: stagedArtifact.path))
            } else {
                let (waiting, announceWait) = AsyncStream<Void>.makeStream()
                let announceJoining: @Sendable () -> Void = {
                    announceWait.yield()
                }
                let (joined, joinedEnded) = MLModelInstaller.$beforeWaitingForInstalls.withValue(announceJoining) {
                    startInstall(installer, model)
                }
                try #require(
                    await startedBeforeInstallEnded(joinedEnded) {
                        var iterator = waiting.makeAsyncIterator()
                        return await iterator.next() != nil
                    })
                let cancelled = waiter == "first" ? first : joined
                let surviving = waiter == "first" ? joined : first
                cancelled.cancel()
                transport.release()

                await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
                let record = try await surviving.value
                #expect(installer.installedRecord(for: model, revision: "rev1") == record)
            }
        }

        @Test func cancellationDuringInstalledRecordReadDoesNotReturnARecord() async throws {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let layout = MLModelInstallLayout(rootDirectory: root)
            let payload = Data("installed weights".utf8)
            let url = URL(string: "https://example.test/installed.bin")!
            let model = entry(id: "installed-weights", plan: plan(files: [("weights.bin", payload, url)]))
            let installer = MLModelInstaller(layout: layout, transport: ScriptedTransport(payloads: [url: payload]))
            let original = try await installer.install(model) { _ in }
            let existing = Task {
                try await MLModelInstaller.$didReadArtifactChunk.withValue({ _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                }) {
                    try await installer.install(model) { _ in }
                }
            }

            await #expect(throws: CancellationError.self) { _ = try await existing.value }
            #expect(installer.installedRecord(for: model, revision: "rev1") == original)
        }

        @Test(arguments: [false, true])
        func aNewOwnerRetriesAfterTheCancelledWorkerRetires(changedPlan: Bool) async throws {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let layout = MLModelInstallLayout(rootDirectory: root)
            let payload = Data("retry weights".utf8)
            let url = URL(string: "https://example.test/retry.bin")!
            let model = entry(id: "retry-weights", plan: plan(files: [("weights.bin", payload, url)]))
            let newPayload = Data("new retry weights".utf8)
            let newURL = URL(string: "https://example.test/changed-retry.bin")!
            let successorModel =
                changedPlan
                ? entry(id: "retry-weights", plan: plan(files: [("weights.bin", newPayload, newURL)]))
                : model
            let transport = GatedTransport(payloads: [url: payload, newURL: newPayload])
            let installer = MLModelInstaller(layout: layout, transport: transport)
            let (first, _) = startInstall(installer, model)
            await transport.gate.waitForFirstStart()
            first.cancel()

            let (waiting, announceWait) = AsyncStream<Void>.makeStream()
            let announce: @Sendable () -> Void = { announceWait.yield() }
            let (successor, successorEnded) = MLModelInstaller.$beforeWaitingForInstalls.withValue(announce) {
                startInstall(installer, successorModel)
            }
            let waitedForRetirement = await startedBeforeInstallEnded(successorEnded) {
                var iterator = waiting.makeAsyncIterator()
                return await iterator.next() != nil
            }
            await transport.gate.releaseFirst()

            #expect(waitedForRetirement)
            await #expect(throws: CancellationError.self) { _ = try await first.value }
            let record = try await successor.value
            #expect(installer.installedRecord(for: successorModel, revision: "rev1") == record)
            #expect(transport.downloadCount(changedPlan ? newURL : url) == (changedPlan ? 1 : 2))
            #expect(await transport.gate.maxActive == 1)
        }

        @Test func cancellationDuringCachedLocalRecordReadDoesNotReturnARecord() async throws {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let layout = MLModelInstallLayout(rootDirectory: root)
            let source = root.appendingPathComponent("import", isDirectory: true)
            let artifact = source.appendingPathComponent("Model.mlmodelc", isDirectory: true)
            try FileManager.default.createDirectory(at: artifact, withIntermediateDirectories: true)
            try Data("weights".utf8).write(to: artifact.appendingPathComponent("weights.bin"))
            let model = entry(id: "local-weights", plan: nil, track: .developerOnly)
            let installer = MLModelInstaller(layout: layout, transport: ScriptedTransport(payloads: [:]))
            let original = try await installer.installFromLocalArtifact(model, artifactDirectory: source)
            let endReads = Mutex(0)
            let cached = Task {
                try await MLModelInstaller.$didReadArtifactChunk.withValue({ reachedEnd in
                    guard reachedEnd else { return }
                    let readCount = endReads.withLock { count in
                        count += 1
                        return count
                    }
                    if readCount == 2 { withUnsafeCurrentTask { $0?.cancel() } }
                }) {
                    try await installer.installFromLocalArtifact(model, artifactDirectory: source)
                }
            }

            await #expect(throws: CancellationError.self) { _ = try await cached.value }
            #expect(endReads.withLock { $0 } == 2)
            #expect(installer.installedRecord(for: model, revision: original.revision) == original)
        }

        @Test(arguments: [false, true])
        func cancellationDuringAReadStopsVerification(cancelAtEnd: Bool) async throws {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appendingPathComponent("weights.bin")
            try Data("model-weights".utf8).write(to: file)

            let digest = Task {
                try MLModelInstaller.$didReadArtifactChunk.withValue({ reachedEnd in
                    if reachedEnd == cancelAtEnd {
                        withUnsafeCurrentTask { $0?.cancel() }
                    } else if reachedEnd {
                        Issue.record("Verification read again after cancellation.")
                    }
                }) {
                    try MLModelInstaller.sha256Hex(of: file)
                }
            }
            await #expect(throws: CancellationError.self) { _ = try await digest.value }
        }

        @Test func cancellingDuringFinalVerificationKeepsStagingUninstalled() async throws {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let layout = MLModelInstallLayout(rootDirectory: root)
            let payload = Data("held-model".utf8)
            let url = URL(string: "https://example.test/held.bin")!
            let model = entry(id: "held-model", plan: plan(files: [("weights.bin", payload, url)]))
            let transport = ScriptedTransport(payloads: [url: payload])
            let installer = MLModelInstaller(layout: layout, transport: transport, availableCapacity: { _ in .max })
            let (started, announceStart) = AsyncStream<Void>.makeStream()
            let (hold, release) = AsyncStream<Void>.makeStream()
            defer { release.finish() }

            let holdVerification: @Sendable () async -> Void = {
                announceStart.yield()
                for await _ in hold {}
            }
            let (install, ended) = MLModelInstaller.$beforeFinalVerification.withValue(holdVerification) {
                startInstall(installer, model)
            }
            try #require(
                await startedBeforeInstallEnded(ended) {
                    var iterator = started.makeAsyncIterator()
                    return await iterator.next() != nil
                })
            await cancelInstall(installer, model: model) { release.finish() }

            await #expect(throws: MLModelInstallError.cancelled) { _ = try await install.value }
            #expect(installer.installedRecord(for: model, revision: "rev1") == nil)
            let stagedArtifact = layout.stagingDirectory(for: model.id, revision: "rev1")
                .appendingPathComponent("Model.mlmodelc/weights.bin")
            #expect(try Data(contentsOf: stagedArtifact) == payload)
        }

        @Test func threeDifferentRequestsForOneDestinationNeverOverlap() async throws {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let layout = MLModelInstallLayout(rootDirectory: root)
            let payload = Data("shared-destination".utf8)
            let urls = ["a", "b", "c"].map { URL(string: "https://example.test/\($0).bin")! }
            let transport = GatedTransport(payloads: Dictionary(uniqueKeysWithValues: urls.map { ($0, payload) }))
            let installer = MLModelInstaller(layout: layout, transport: transport)
            let entries = urls.enumerated().map { index, url in
                entry(
                    id: "model-three-way",
                    plan: plan(revision: "shared-revision", files: [("weights-\(index).bin", payload, url)])
                )
            }

            let first = Task { try await installer.install(entries[0]) { _ in } }
            await transport.gate.waitForFirstStart()
            let second = Task { try await installer.install(entries[1]) { _ in } }
            let third = Task { try await installer.install(entries[2]) { _ in } }
            await installer.waitForInstallWaiters(2)
            await transport.gate.releaseFirst()

            let firstRecord = try await first.value
            let secondRecord = try await second.value
            let thirdRecord = try await third.value
            #expect(await transport.gate.maxActive == 1)
            #expect(transport.downloadCount(urls[0]) == 1)
            #expect(transport.downloadCount(urls[1]) == 1)
            #expect(transport.downloadCount(urls[2]) == 1)
            #expect(firstRecord.artifacts.map(\.relativePath) == ["Model.mlmodelc/weights-0.bin"])
            #expect(secondRecord.artifacts.map(\.relativePath) == ["Model.mlmodelc/weights-1.bin"])
            #expect(thirdRecord.artifacts.map(\.relativePath) == ["Model.mlmodelc/weights-2.bin"])
        }

        @Test func overlappingCancelInstallAndUninstallKeepModelFencedUntilBothRelease() async throws {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let layout = MLModelInstallLayout(rootDirectory: root)
            let payload = Data("overlap-model-fence".utf8)
            let url = URL(string: "https://example.test/overlap-model.bin")!
            let testEntry = entry(id: "model-overlap", plan: plan(files: [("weights.bin", payload, url)]))
            let transport = GatedTransport(payloads: [url: payload])
            let installer = MLModelInstaller(layout: layout, transport: transport)

            let first = Task { try await installer.install(testEntry) { _ in } }
            await transport.gate.waitForFirstStart()
            let cancellation = Task { await installer.cancelInstall(of: testEntry.id) }
            let removal = Task { await installer.uninstall(testEntry) }
            await installer.waitForFenceOwners(modelID: testEntry.id, minimum: 2)

            await #expect(throws: MLModelInstallError.cancelled) {
                _ = try await installer.install(testEntry) { _ in }
            }
            await transport.gate.releaseFirst()
            await cancellation.value
            await removal.value

            await #expect(throws: MLModelInstallError.cancelled) { _ = try await first.value }
            #expect(transport.downloadCount(url) == 1)
            #expect(!FileManager.default.fileExists(atPath: layout.modelDirectory(for: testEntry.id).path))
            #expect(
                !FileManager.default.fileExists(atPath: layout.runtimeCacheModelDirectory(for: testEntry.id).path))
            #expect(layout.stagingDirectories(for: testEntry.id).isEmpty)
        }

        @Test func concurrentCancelAllOwnersKeepEveryModelFencedUntilBothRelease() async throws {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let layout = MLModelInstallLayout(rootDirectory: root)
            let payload = Data("overlap-all-fence".utf8)
            let url = URL(string: "https://example.test/overlap-all.bin")!
            let testEntry = entry(id: "model-overlap-all", plan: plan(files: [("weights.bin", payload, url)]))
            let transport = GatedTransport(payloads: [url: payload])
            let installer = MLModelInstaller(layout: layout, transport: transport)

            let first = Task { try await installer.install(testEntry) { _ in } }
            await transport.gate.waitForFirstStart()
            let firstCancellation = Task { await installer.cancelAllInstalls() }
            let secondCancellation = Task { await installer.cancelAllInstalls() }
            await installer.waitForFenceOwners(minimum: 2)

            await #expect(throws: MLModelInstallError.cancelled) {
                _ = try await installer.install(testEntry) { _ in }
            }
            await transport.gate.releaseFirst()
            await firstCancellation.value
            await secondCancellation.value

            await #expect(throws: MLModelInstallError.cancelled) { _ = try await first.value }
            #expect(transport.downloadCount(url) == 1)
            #expect(!FileManager.default.fileExists(atPath: layout.modelDirectory(for: testEntry.id).path))
            // Cancellation preserves resumable partials; only uninstall removes staging.
            #expect(layout.stagingDirectories(for: testEntry.id).count == 1)
        }

        @Test func cancelAllFencesWaitingSuccessor() async throws {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let layout = MLModelInstallLayout(rootDirectory: root)
            let payload = Data("cancelled".utf8)
            let urls = [
                URL(string: "https://example.test/cancel-a.bin")!,
                URL(string: "https://example.test/cancel-b.bin")!,
            ]
            let transport = GatedTransport(payloads: Dictionary(uniqueKeysWithValues: urls.map { ($0, payload) }))
            let installer = MLModelInstaller(layout: layout, transport: transport)
            let entries = urls.enumerated().map { index, url in
                entry(
                    id: "model-cancel",
                    plan: plan(revision: "cancel-revision", files: [("weights-\(index).bin", payload, url)]))
            }

            let first = Task { try await installer.install(entries[0]) { _ in } }
            await transport.gate.waitForFirstStart()
            let successor = Task { try await installer.install(entries[1]) { _ in } }
            await installer.waitForInstallWaiters(1)
            let cancellation = Task { await installer.cancelAllInstalls() }
            await installer.waitForFenceOwners(minimum: 1)
            await transport.gate.releaseFirst()
            await cancellation.value

            await #expect(throws: MLModelInstallError.cancelled) { _ = try await first.value }
            await #expect(throws: MLModelInstallError.cancelled) { _ = try await successor.value }
            #expect(transport.downloadCount(urls[0]) == 1)
            #expect(transport.downloadCount(urls[1]) == 0)
            #expect(installer.installedRecord(for: entries[0], revision: "cancel-revision") == nil)
        }

        @Test(arguments: [
            "uninstallDuringDownload", "uninstall", "cancelInstall", "cancelAllInstalls", "freshAfterCancel",
        ])
        func aWaitingSuccessorCannotCrossACompletedFence(operation: String) async throws {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let layout = MLModelInstallLayout(rootDirectory: root)
            let payload = Data("uninstalled".utf8)
            let urls = [
                URL(string: "https://example.test/uninstall-a.bin")!,
                URL(string: "https://example.test/uninstall-b.bin")!,
            ]
            let transport = GatedTransport(payloads: Dictionary(uniqueKeysWithValues: urls.map { ($0, payload) }))
            let installer = MLModelInstaller(layout: layout, transport: transport)
            let entries = urls.enumerated().map { index, url in
                entry(
                    id: "model-uninstall",
                    plan: plan(revision: "uninstall-revision", files: [("weights-\(index).bin", payload, url)]))
            }

            if operation == "freshAfterCancel" { await installer.cancelInstall(of: entries[0].id) }
            let first = Task { try await installer.install(entries[0]) { _ in } }
            await transport.gate.waitForFirstStart()
            let (retired, announceRemoval) = AsyncStream<Void>.makeStream()
            let successor = Task {
                try await MLModelInstaller.$afterWaitingForInstall.withValue({
                    var removal = retired.makeAsyncIterator()
                    _ = await removal.next()
                }) {
                    try await installer.install(entries[1]) { _ in }
                }
            }
            await installer.waitForInstallWaiters(1)
            if operation == "uninstallDuringDownload" {
                let removal = Task { await installer.uninstall(entries[0]) }
                await installer.waitForFenceOwners(modelID: entries[0].id, minimum: 1)
                await transport.gate.releaseFirst()
                await removal.value
                await #expect(throws: MLModelInstallError.cancelled) { _ = try await first.value }
            } else {
                await transport.gate.releaseFirst()
                await #expect(throws: Never.self) { _ = try await first.value }
                switch operation {
                case "uninstall": await installer.uninstall(entries[0])
                case "cancelInstall": await installer.cancelInstall(of: entries[0].id)
                case "cancelAllInstalls": await installer.cancelAllInstalls()
                default: break
                }
            }
            announceRemoval.finish()

            let result = await successor.result
            let fresh: MLModelInstallRecord
            if operation == "freshAfterCancel" {
                fresh = try result.get()
            } else {
                #expect(throws: MLModelInstallError.cancelled) { _ = try result.get() }
                #expect(transport.downloadCount(urls[1]) == 0)
                if operation.hasPrefix("uninstall") {
                    #expect(installer.installedRecord(for: entries[0], revision: "uninstall-revision") == nil)
                    #expect(!FileManager.default.fileExists(atPath: layout.modelDirectory(for: entries[0].id).path))
                    #expect(
                        !FileManager.default.fileExists(
                            atPath: layout.runtimeCacheModelDirectory(for: entries[0].id).path))
                    #expect(layout.stagingDirectories(for: entries[0].id).isEmpty)
                }

                fresh = try await installer.install(entries[1]) { _ in }
            }
            #expect(installer.installedRecord(for: entries[1], revision: "uninstall-revision") == fresh)
        }
    #endif

    @Test(arguments: ["Test.mlmodelc", "Test.MLPACKAGE", "model..mlmodelc", "model.v1.mlpackage"])
    func localDeveloperInstallHashesAndInstallsContent(modelName: String) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MLModelInstallLayout(rootDirectory: root)
        let source = root.appendingPathComponent("dev-artifact", isDirectory: true)
        let model = source.appendingPathComponent(modelName, isDirectory: true)
        try FileManager.default.createDirectory(
            at: model.appendingPathComponent("Weights"), withIntermediateDirectories: true)
        try Data("manifest".utf8).write(to: model.appendingPathComponent("Manifest.json"))
        try Data("weights".utf8).write(to: model.appendingPathComponent("Weights/weight.bin"))
        let testEntry = entry(id: "model-dev", plan: nil, track: .developerOnly)
        let installer = MLModelInstaller(layout: layout, transport: ScriptedTransport(payloads: [:]))

        let record = try await installer.installFromLocalArtifact(testEntry, artifactDirectory: source)
        #expect(record.revision.hasPrefix("local-"))
        #expect(record.artifacts.count == 2)
        #expect(installer.anyInstalledRecord(for: testEntry)?.revision == record.revision)

        // Re-install of identical content is a no-op with the same revision.
        let again = try await installer.installFromLocalArtifact(testEntry, artifactDirectory: source)
        #expect(again.revision == record.revision)

        // A record whose files were tampered with (size change) is no longer trusted.
        try Data("weights-tampered".utf8).write(
            to: layout.installDirectory(for: testEntry.id, revision: record.revision)
                .appendingPathComponent(modelName + "/Weights/weight.bin")
        )
        #expect(installer.anyInstalledRecord(for: testEntry) == nil)
    }

    @Test(arguments: [
        ".mlmodelc", "..mlmodelc", ".mlpackage", "model.mlmodelc.", "model.mlmodelc ", "model.mlmodelc.tar",
        "model%2Emlmodelc",
    ])
    func localInstallRejectsNonModelNames(modelName: String) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        let model = source.appendingPathComponent(modelName, isDirectory: true)
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        try Data("model".utf8).write(to: model.appendingPathComponent("weights.bin"))
        let installer = MLModelInstaller(
            layout: MLModelInstallLayout(rootDirectory: root.appendingPathComponent("install")),
            transport: ScriptedTransport(payloads: [:])
        )
        await #expect(throws: MLModelInstallError.artifactMissing("*.mlmodelc or *.mlpackage")) {
            _ = try await installer.installFromLocalArtifact(
                entry(id: "local-name", plan: nil, track: .developerOnly), artifactDirectory: source)
        }
    }

    @Test func localInstallRejectsMultipleModelRepresentations() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("ambiguous", isDirectory: true)
        try FileManager.default.createDirectory(
            at: source.appendingPathComponent("Model.mlmodelc"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: source.appendingPathComponent("Model.mlpackage"), withIntermediateDirectories: true)
        try Data("compiled".utf8).write(to: source.appendingPathComponent("Model.mlmodelc/model.bin"))
        try Data("package".utf8).write(to: source.appendingPathComponent("Model.mlpackage/model.bin"))
        let installer = MLModelInstaller(
            layout: MLModelInstallLayout(rootDirectory: root.appendingPathComponent("install")),
            transport: ScriptedTransport(payloads: [:])
        )

        await #expect(throws: MLModelInstallError.ambiguousModelArtifact) {
            _ = try await installer.installFromLocalArtifact(
                entry(id: "ambiguous", plan: nil, track: .developerOnly),
                artifactDirectory: source
            )
        }
    }

    @Test func restrictedLicenseIsTechnicallyBlockedFromDownload() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MLModelInstallLayout(rootDirectory: root)
        let payload = Data("restricted-weights".utf8)
        let url = URL(string: "https://example.test/restricted.bin")!
        // The transfer boundary enforces the license independently of catalog filtering.
        let testEntry = entry(
            id: "model-restricted",
            plan: plan(files: [("weights.bin", payload, url)]),
            license: MLModelLicense(
                identifier: "Test-Restricted",
                allowsRedistribution: false,
                allowsProductUse: false
            )
        )
        #expect(!testEntry.isDownloadable)
        let transport = ScriptedTransport(payloads: [url: payload])
        let installer = MLModelInstaller(layout: layout, transport: transport)

        do {
            _ = try await installer.install(testEntry) { _ in }
            Issue.record("install must fail on a restricted license")
        } catch let error as MLModelInstallError {
            #expect(error == .licenseProhibitsDistribution)
        }
        #expect(transport.downloadCount(url) == 0, "restricted weights must not be fetched")
        #expect(installer.anyInstalledRecord(for: testEntry) == nil)
        #expect(!FileManager.default.fileExists(atPath: layout.modelDirectory(for: testEntry.id).path))
    }

    @Test func uninstallRemovesEveryRevision() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = MLModelInstallLayout(rootDirectory: root)
        let payload = Data("bytes".utf8)
        let url = URL(string: "https://example.test/u.bin")!
        let testEntry = entry(id: "model-u", plan: plan(files: [("weights.bin", payload, url)]))
        let installer = MLModelInstaller(layout: layout, transport: ScriptedTransport(payloads: [url: payload]))

        _ = try await installer.install(testEntry) { _ in }
        let partialRevision = layout.stagingDirectory(for: testEntry.id, revision: "interrupted")
        try FileManager.default.createDirectory(at: partialRevision, withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: partialRevision.appendingPathComponent("weights.bin.partial"))
        await installer.uninstall(testEntry)
        #expect(installer.anyInstalledRecord(for: testEntry) == nil)
        #expect(!FileManager.default.fileExists(atPath: layout.modelDirectory(for: testEntry.id).path))
        #expect(!FileManager.default.fileExists(atPath: partialRevision.path))
    }
}

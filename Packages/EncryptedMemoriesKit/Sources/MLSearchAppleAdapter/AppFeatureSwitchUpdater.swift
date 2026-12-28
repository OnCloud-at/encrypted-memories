import Foundation
import PhotosCore

/// Reads the signed file with the switched-off features, keeps the last valid one on disk, and puts it into effect.
/// A missing, invalid, older or unreachable file changes nothing.
public actor AppFeatureSwitchUpdater {
    private static func production(onUpdateRequired: @escaping @Sendable () -> Void) -> AppFeatureSwitchUpdater {
        #if DEBUG
            let endpoint = AppleSmartSearchCatalogEndpoint.debugEndpoint(
                environment: ProcessInfo.processInfo.environment)
        #else
            let endpoint = AppleSmartSearchCatalogEndpoint.production
        #endif
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 30
        return AppFeatureSwitchUpdater(
            // Outside the account data and the preferences: a sign-out deletes both, and the last valid file must stay.
            directory: URL.applicationSupportDirectory.appending(
                path: endpoint.channel == .production
                    ? "EncryptedMemoriesFeatureSwitches" : "EncryptedMemoriesFeatureSwitches-Preview"),
            url: endpoint.featureSwitchesURL, session: URLSession(configuration: configuration)
        ) { switches in
            AppFeatureSwitches.apply(switches)
            if switches.requiresUpdate { onUpdateRequired() }
        }
    }

    /// The app asks at every opening, but never sooner than this after the last answer.
    static let minimumInterval: TimeInterval = 5 * 60
    /// A longer `max-age` of the server counts as this, so a wrong header never ends the checks.
    static let maximumInterval: TimeInterval = 24 * 60 * 60
    private static let maximumBytes = 64 * 1024

    // Allow room for the local wrapper, JSON escaping and validator.
    private static let maximumStoredBytes = 2 * maximumBytes

    /// The published file: the signature covers the bytes of `document`.
    private struct Envelope: Codable, Equatable {
        let algorithm: String
        let document: Data
        let signature: Data
    }

    private struct Stored: Codable, Equatable {
        let envelope: Envelope
        let etag: String?
    }

    private let file: URL
    private let url: URL
    private let session: URLSession
    private let keys: MLCatalogTrustedKeys
    private let now: @Sendable () -> Date
    private let apply: @Sendable (AppFeatureSwitches) -> Void
    private var accepted: (switches: AppFeatureSwitches, stored: Stored)?
    private var nextCheck = Date.distantPast
    private var isChecking = false

    /// Puts the stored file into effect before it returns, so no action runs before the last known switches.
    init(
        directory: URL, url: URL, session: URLSession,
        keys: MLCatalogTrustedKeys = .featureSwitches, now: @escaping @Sendable () -> Date = { Date() },
        apply: @escaping @Sendable (AppFeatureSwitches) -> Void
    ) {
        self.file = directory.appending(path: "state.json")
        self.url = url
        self.session = session
        self.keys = keys
        self.now = now
        self.apply = apply
        if let handle = try? FileHandle(forReadingFrom: file),
            let data = try? handle.read(upToCount: Self.maximumStoredBytes + 1), data.count <= Self.maximumStoredBytes,
            let stored = try? JSONDecoder().decode(Stored.self, from: data),
            let switches = try? Self.verified(stored.envelope, keys: keys)
        {
            accepted = (switches, stored)
            apply(switches)
        }
    }

    /// Puts the stored file into effect and asks for a newer one now and whenever the app posts `opened`, its system
    /// notification for a return to the foreground. The app calls it once at launch, before anything can start or
    /// resume an action.
    public static func install(
        askingAgainOn opened: Notification.Name, onUpdateRequired: @escaping @Sendable () -> Void
    ) {
        #if DEBUG || ENCRYPTED_MEMORIES_UPGRADE_TEST
            // A test must not depend on what is published right now.
            let process = ProcessInfo.processInfo
            if process.arguments.contains("-EncryptedMemoriesUITestFixture")
                || process.environment["XCTestConfigurationFilePath"] != nil
            {
                return
            }
        #endif
        // The first use reads the stored file. It must not wait for the task.
        let updater = production(onUpdateRequired: onUpdateRequired)
        let refresh: @Sendable () -> Void = { Task(priority: .utility) { await updater.refreshIfDue() } }
        NotificationCenter.default.addObserver(forName: opened, object: nil, queue: nil) { _ in refresh() }
        refresh()
    }

    func refreshIfDue() async {
        let wait = nextCheck.timeIntervalSince(now())
        // A wait above the maximum means that the clock moved back.
        guard !isChecking, wait <= 0 || wait > Self.maximumInterval else { return }
        isChecking = true
        defer { isChecking = false }
        let etag = accepted?.stored.etag
        // A request without an answer leaves `nextCheck`, so the next opening asks again.
        guard
            let (data, response) = try? await SignedFileRequest.data(
                from: url, session: session, maximumBytes: Self.maximumBytes,
                configure: { request in
                    request.httpShouldHandleCookies = false
                    if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
                })
        else { return }
        nextCheck = now().addingTimeInterval(
            Self.interval(cacheControl: response.value(forHTTPHeaderField: "Cache-Control")))
        guard response.statusCode == 200, let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else {
            return
        }
        accept(Stored(envelope: envelope, etag: response.value(forHTTPHeaderField: "ETag")))
    }

    private func accept(_ received: Stored) {
        guard received != accepted?.stored,
            let switches = try? Self.verified(received.envelope, keys: keys)
        else { return }
        if let accepted {
            guard
                switches.sequence > accepted.switches.sequence
                    || received.envelope.document == accepted.stored.envelope.document
            else { return }
        }
        // Commit the file before advancing either the switches or the validator.
        do { try save(received) } catch { return }
        accepted = (switches, received)
        apply(switches)
    }

    private static func verified(_ envelope: Envelope, keys: MLCatalogTrustedKeys) throws -> AppFeatureSwitches {
        guard let algorithm = MLCatalogTrustedKeys.Algorithm(rawValue: envelope.algorithm),
            keys.isValidSignature(envelope.signature, algorithm: algorithm, for: envelope.document)
        else { throw MLRemoteCatalogTransportError.invalidSignature }
        return try AppFeatureSwitches(document: envelope.document)
    }

    static func interval(cacheControl: String?) -> TimeInterval {
        let maxAge = cacheControl?.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .first { $0.hasPrefix("max-age=") }
            .flatMap { Int($0.dropFirst("max-age=".count)) }
        return min(max(TimeInterval(maxAge ?? 0), minimumInterval), maximumInterval)
    }

    /// No file protection: the file is public, and a background launch before the first unlock reads it too.
    private func save(_ stored: Stored) throws {
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try DeviceFileWriting.excludeFromBackup(directory)
        let data = try JSONEncoder().encode(stored)
        guard data.count <= Self.maximumStoredBytes else { throw MLRemoteCatalogTransportError.responseTooLarge }
        try data.write(to: file, options: [.atomic, .noFileProtection])
    }
}

import Foundation
import PhotosCore

/// A lifecycle-owned read and write lease. Hosts cannot write after its account or model retires.
public struct MLSearchSuggestionCacheAccess: Sendable {
    public let data: Data?
    public let isCurrent: @Sendable () async -> Bool
    public let save: @Sendable (Data) async throws -> Void

    public init(
        data: Data?, isCurrent: @escaping @Sendable () async -> Bool,
        save: @escaping @Sendable (Data) async throws -> Void
    ) {
        self.data = data
        self.isCurrent = isCurrent
        self.save = save
    }
}

/// The search state that a first-paint record belongs to: Smart Search on or off, the selected model, the
/// activated model revision and the activated descriptor. A record of another state is never shown, and a write
/// for another state is refused. The descriptor makes a record unusable when only the descriptor changed, also when
/// removing the record failed.
public struct MLSearchFirstPaintState: Codable, Equatable, Sendable {
    public let isEnabled: Bool
    public let selectedModelID: MLModelID?
    public let activatedRevision: String?
    public let activatedDescriptor: MLModelDescriptor?

    public init(
        isEnabled: Bool, selectedModelID: MLModelID?, activatedRevision: String?,
        activatedDescriptor: MLModelDescriptor? = nil
    ) {
        self.isEnabled = isEnabled
        self.selectedModelID = isEnabled ? selectedModelID : nil
        self.activatedRevision = isEnabled ? activatedRevision : nil
        self.activatedDescriptor = isEnabled ? activatedDescriptor : nil
    }
}

/// A lifecycle-owned lease for the small first-paint record. It needs no model session. It stays current only
/// while the search state that it names is the current one.
public struct MLSearchFirstPaintAccess: Sendable {
    public let data: Data?
    public let state: MLSearchFirstPaintState
    public let isCurrent: @Sendable () async -> Bool
    public let save: @Sendable (Data) async throws -> Void

    public init(
        data: Data?, state: MLSearchFirstPaintState, isCurrent: @escaping @Sendable () async -> Bool,
        save: @escaping @Sendable (Data) async throws -> Void
    ) {
        self.data = data
        self.state = state
        self.isCurrent = isCurrent
        self.save = save
    }
}

struct MLSearchSuggestionCacheIdentity: Codable, Equatable, Sendable {
    let descriptor: MLModelDescriptor?
    let modelRevision: String?
    let indexGeneration: UInt64?
    let visualSearchEnabled: Bool
}

/// Rebuildable, authenticated account data. Only the lifecycle calls this synchronous store,
/// so its writes finish before shutdown or the existing whole-root Smart Search purge.
public struct MLSearchSuggestionCache: Sendable {
    private struct Envelope: Codable {
        let version: Int
        let identity: MLSearchSuggestionCacheIdentity
        let payload: Data
    }

    enum CacheError: Error { case tooLarge, incompatibleVersion }
    static let maximumBytes = 64 * 1_024 * 1_024
    /// The first-paint record holds a few rows with two preview identities each. Far less than this is normal.
    static let maximumFirstPaintBytes = 256 * 1_024
    private let url: URL
    private let firstPaintURL: URL
    private let cipher: any MLDerivedDataCipher
    private let context: MLDerivedDataCipherContext
    private let firstPaintContext: MLDerivedDataCipherContext

    public init(layout: MLModelInstallLayout, accountIdentifier: String, cipher: any MLDerivedDataCipher) {
        url = layout.rootDirectory.appendingPathComponent("suggestions-v1.enc")
        firstPaintURL = layout.rootDirectory.appendingPathComponent("suggestions-first-paint-v1.enc")
        self.cipher = cipher
        context = MLDerivedDataCipherContext(
            accountIdentifier: accountIdentifier,
            uid: PhotoUID(volumeID: "suggestions", nodeID: "snapshot"),
            artifactNamespace: "search-suggestions-v1")
        // Another artifact namespace and node: the sealed first-paint file cannot stand in for the full snapshot.
        firstPaintContext = MLDerivedDataCipherContext(
            accountIdentifier: accountIdentifier,
            uid: PhotoUID(volumeID: "suggestions", nodeID: "first-paint"),
            artifactNamespace: "search-suggestions-first-paint-v1")
    }

    func loadFirstPaint() throws -> Data? {
        try Self.loadSealed(at: firstPaintURL, limit: Self.maximumFirstPaintBytes).map {
            try cipher.open($0, context: firstPaintContext)
        }
    }

    func saveFirstPaint(_ payload: Data) throws {
        try Task.checkCancellation()
        try saveSealed(
            cipher.seal(payload, context: firstPaintContext), at: firstPaintURL, limit: Self.maximumFirstPaintBytes)
    }

    func load(identity: MLSearchSuggestionCacheIdentity) throws -> Data? {
        guard let sealed = try Self.loadSealed(at: url, limit: Self.maximumBytes) else { return nil }
        let plaintext = try cipher.open(sealed, context: context)
        let envelope = try PropertyListDecoder().decode(Envelope.self, from: plaintext)
        guard envelope.version == 1 else { throw CacheError.incompatibleVersion }
        guard envelope.identity == identity else {
            PhotoDiagnostics.shared.emitDebug("SearchSuggestions", ["cache": "identityMismatch"])
            return nil
        }
        PhotoDiagnostics.shared.emitDebug(
            "SearchSuggestions", ["cache": "loaded", "bytes": "\(envelope.payload.count)"])
        return envelope.payload
    }

    func save(_ payload: Data, identity: MLSearchSuggestionCacheIdentity) throws {
        try Task.checkCancellation()
        guard payload.count <= Self.maximumBytes else { throw CacheError.tooLarge }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let plaintext = try encoder.encode(Envelope(version: 1, identity: identity, payload: payload))
        try saveSealed(cipher.seal(plaintext, context: context), at: url, limit: Self.maximumBytes)
    }

    /// The sealed bytes of a file, or nil when it does not exist. It reads at most one byte more than the limit,
    /// so a file above the limit fails without being read whole.
    private static func loadSealed(at url: URL, limit: Int) throws -> Data? {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch let error as NSError
            where error.domain == NSCocoaErrorDomain
            && (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError)
        {
            return nil
        }
        defer { try? handle.close() }
        let sealed = try handle.read(upToCount: limit + 1) ?? Data()
        guard sealed.count <= limit else { throw CacheError.tooLarge }
        return sealed
    }

    private func saveSealed(_ sealed: Data, at file: URL, limit: Int) throws {
        guard sealed.count <= limit else { throw CacheError.tooLarge }
        try Task.checkCancellation()
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try sealed.write(to: file, options: .atomic)
    }

    /// Removes only the first-paint record, for example when a new model revision retires its rows.
    func removeFirstPaint() throws {
        try Self.removeIfPresent([firstPaintURL])
    }

    /// Removes the snapshot and the first-paint record. Both go together, so no row outlives its snapshot.
    func remove() throws {
        try Self.removeIfPresent([url, firstPaintURL])
    }

    private static func removeIfPresent(_ files: [URL]) throws {
        var firstFailure: (any Error)?
        for file in files {
            do {
                try FileManager.default.removeItem(at: file)
            } catch let error as NSError
                where error.domain == NSCocoaErrorDomain
                && (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError)
            {
                // Journal recovery can repeat a completed removal.
            } catch {
                firstFailure = firstFailure ?? error
            }
        }
        if let firstFailure { throw firstFailure }
    }
}

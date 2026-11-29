import AppleSecurityCore
import Foundation

/// A Keychain that keeps its items in memory, for tests of the stores that use `AppleKeychainStoring`.
public final class MemoryKeychainStore: AppleKeychainStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [AppleKeychainItem: Data] = [:]
    private var storedFailure: OSStatus?

    public init() {}

    /// Every later call fails with this status, for example `errSecInteractionNotAllowed` before the first unlock.
    /// Nil lets the calls succeed.
    public var failure: OSStatus? {
        get { lock.withLock { storedFailure } }
        set { lock.withLock { storedFailure = newValue } }
    }

    /// The items that the store holds now.
    public var storedItems: [AppleKeychainItem] { lock.withLock { Array(storage.keys) } }
    /// Every item that `data(for:)` was asked for, in order, so a test can wait until a read happened.
    public let reads = Recorder<AppleKeychainItem>()

    public func data(for item: AppleKeychainItem) throws -> Data? {
        reads.append(item)
        return try lock.withLock {
            try fail(.read)
            return storage[item]
        }
    }

    public func setData(_ data: Data, for item: AppleKeychainItem) throws {
        try lock.withLock {
            try fail(.update)
            storage[item] = data
        }
    }

    public func dataOrInsert(_ data: Data, for item: AppleKeychainItem) throws -> Data {
        try lock.withLock {
            try fail(.add)
            if let existing = storage[item] { return existing }
            storage[item] = data
            return data
        }
    }

    public func removeData(for item: AppleKeychainItem) throws {
        try lock.withLock {
            try fail(.delete)
            _ = storage.removeValue(forKey: item)
        }
    }

    /// Like the system store, a service without an access group matches the items of every access group.
    public func removeAllData(service: String) throws {
        try lock.withLock {
            try fail(.delete)
            storage = storage.filter { $0.key.service != service }
        }
    }

    private func fail(_ operation: AppleSecurityOperation) throws {
        if let storedFailure { throw AppleSecurityError(operation: operation, status: storedFailure) }
    }
}

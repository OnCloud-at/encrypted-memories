import Foundation
import PhotosCore

/// The stored ledger of one account on this installation. An adapter keeps it device-local, for example in the
/// Keychain next to the device identifier, and removes it with the other sign-out data.
public protocol UploadClientUIDLedgerStorage: Sendable {
    /// The stored ledger, or nil when none exists. Throws when the store cannot be read.
    func loadLedger() throws -> Data?
    /// Replaces the stored ledger in one write.
    func saveLedger(_ data: Data) throws
}

/// The upload client identities that this installation used for one account.
public protocol UploadClientUIDLedgerReading: Sendable {
    /// Every recorded identity. A store that cannot be read gives an empty set: no draft counts as this
    /// installation's own work then (fail closed).
    func recordedClientUIDs() -> Set<String>
}

/// The upload client identity (`ClientUID`) changes at every sign-in, because it hashes the session UID. A draft
/// that an earlier sign-in of this installation left behind therefore looks like another device's draft. This
/// ledger remembers the identities of this installation for one account, so the duplicate check can recognize such
/// a draft. It holds only the identities, which are already hashes; never a session UID or a device identifier.
/// The ledger keeps the newest `bound` identities and drops the oldest one.
public struct UploadClientUIDLedger: UploadClientUIDLedgerReading {
    public static let bound = 32
    /// Serializes the read-modify-write of `record` in this process. The write itself replaces the item at once.
    private static let lock = NSLock()

    private let storage: any UploadClientUIDLedgerStorage

    public init(storage: any UploadClientUIDLedgerStorage) {
        self.storage = storage
    }

    /// Adds `clientUID` before the first upload of a sign-in. An identity that the ledger already holds changes
    /// nothing. Returns whether the ledger holds the identity afterwards. A failed read writes nothing, so a
    /// ledger that is only unreadable for now is never overwritten.
    @discardableResult
    public func record(_ clientUID: String) -> Bool {
        guard Self.isClientUID(clientUID) else {
            Self.report("invalidIdentity")
            return false
        }
        return Self.lock.withLock {
            let stored: Data?
            do {
                stored = try storage.loadLedger()
            } catch {
                Self.report("readFailed")
                return false
            }
            var entries: [String] = []
            if let stored {
                if let decoded = Self.decode(stored) {
                    entries = decoded
                } else {
                    // A damaged ledger proves nothing; it starts again with the current identity.
                    Self.report("decodeFailed")
                }
            }
            let updated = Self.appending(clientUID, to: entries)
            guard updated != entries else { return true }
            do {
                try storage.saveLedger(Self.encode(updated))
                return true
            } catch {
                Self.report("writeFailed")
                return false
            }
        }
    }

    public func recordedClientUIDs() -> Set<String> {
        do {
            guard let stored = try storage.loadLedger() else { return [] }
            guard let entries = Self.decode(stored) else {
                Self.report("decodeFailed")
                return []
            }
            return Set(entries)
        } catch {
            Self.report("readFailed")
            return []
        }
    }

    /// The ledger after `clientUID`: unchanged when it holds the identity, otherwise the identity is added as the
    /// newest entry and the oldest entries leave until `bound` remain.
    static func appending(
        _ clientUID: String, to entries: [String], bound: Int = UploadClientUIDLedger.bound
    ) -> [String] {
        guard !entries.contains(clientUID) else { return entries }
        let updated = entries + [clientUID]
        return Array(updated.suffix(max(1, bound)))
    }

    /// The entries of a stored ledger, or nil when it is not a list of upload client identities.
    static func decode(_ data: Data) -> [String]? {
        guard let entries = try? JSONDecoder().decode([String].self, from: data),
            entries.allSatisfy(isClientUID)
        else { return nil }
        return entries
    }

    static func encode(_ entries: [String]) -> Data {
        (try? JSONEncoder().encode(entries)) ?? Data("[]".utf8)
    }

    /// Whether `value` has the shape of an upload client identity: a platform prefix and a SHA-256 hex digest.
    static func isClientUID(_ value: String) -> Bool {
        guard let prefix = UploadClientUIDPrefix.allCases.first(where: { value.hasPrefix($0.rawValue) }) else {
            return false
        }
        let digest = value.dropFirst(prefix.rawValue.count)
        return digest.count == 64 && digest.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    private static func report(_ failure: String) {
        PhotoDiagnostics.shared.increment("upload.clientLedger.\(failure)")
        PhotoDiagnostics.shared.emitDebug("UploadClientLedger", ["failure": failure], throttleSeconds: 60)
    }
}

/// The platform prefixes of upload client identities, the only part of an identity that a diagnostic line names.
public enum UploadClientUIDPrefix: String, CaseIterable, Sendable {
    case macOS = "macOS_"
    case iOS = "iOS_"
    case apple = "apple_"

    /// The diagnostic label of `clientUID`: its platform prefix, `other` for another client, `none` without one.
    public static func label(of clientUID: String?) -> String {
        guard let clientUID, !clientUID.isEmpty else { return "none" }
        return allCases.first { clientUID.hasPrefix($0.rawValue) }?.rawValue ?? "other"
    }
}

import AppleSecurityCore
import Foundation

/// Keychain that refuses every call, for tests that must never reach saved credentials.
struct DenyingKeychainStore: AppleKeychainStoring {
    func data(for item: AppleKeychainItem) throws -> Data? { throw CocoaError(.userCancelled) }
    func setData(_ data: Data, for item: AppleKeychainItem) throws { throw CocoaError(.userCancelled) }
    func dataOrInsert(_ data: Data, for item: AppleKeychainItem) throws -> Data { throw CocoaError(.userCancelled) }
    func removeData(for item: AppleKeychainItem) throws { throw CocoaError(.userCancelled) }
    func removeAllData(service: String) throws { throw CocoaError(.userCancelled) }
}

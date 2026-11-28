import CryptoKit
import Foundation

/// One small file of an account, sealed with AES-GCM under a key that the account's key password derives for this
/// account. The file name is the sealed file's authenticated purpose, so a file copied under another name does not
/// open. It lives in the account directory, so sign-out, account removal and the deletion of local data remove it
/// with the rest of the account. Nothing of its content, and no key, is ever written in clear text.
public struct AccountSealedFile: Sendable {
    private let url: URL
    private let key: SymmetricKey
    private let context: Data

    /// - Parameters:
    ///   - directory: the account directory; the file only exists while the directory does.
    ///   - name: the file name, also the purpose that the authenticated context binds to.
    public init(directory: URL, name: String, accountUID: String, keyPassword: String) {
        url = directory.appendingPathComponent(name)
        let input = SymmetricKey(data: Data(keyPassword.utf8))
        let salt = Data("EncryptedMemories.sealed-file.v1.\(accountUID)".utf8)
        key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: input, salt: salt, info: Data("account-sealed-file".utf8), outputByteCount: 32)
        context = Data("file=\(name)\u{1f}v=1".utf8)
    }

    /// The content, or nil when the file is missing or does not open with this account's key.
    public func read() -> Data? {
        guard let blob = try? Data(contentsOf: url),
            let box = try? AES.GCM.SealedBox(combined: blob)
        else { return nil }
        return try? AES.GCM.open(box, using: key, authenticating: context)
    }

    /// Seals and writes `data`. A write never creates the account directory, so one that races a sign-out purge
    /// cannot bring account data back. Returns false when nothing was written.
    @discardableResult
    public func write(_ data: Data) -> Bool {
        guard let sealed = try? AES.GCM.seal(data, using: key, authenticating: context).combined else { return false }
        #if os(iOS)
            let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
            let options: Data.WritingOptions = [.atomic]
        #endif
        return (try? sealed.write(to: url, options: options)) != nil
    }
}

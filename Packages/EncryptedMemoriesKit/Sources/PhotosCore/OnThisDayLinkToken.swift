import Foundation

/// The form of the token in `encryptedmemories://onthisday/<token>`: `byteCount` bytes in base64url without padding.
/// The widget makes the token (`OnThisDayWidgetLink`), the app's link parser checks it; both use this one definition.
public enum OnThisDayLinkToken {
    /// The bytes of a token.
    public static let byteCount = 16
    /// The characters of a token: base64url without padding of `byteCount` bytes.
    public static let length = (byteCount * 8 + 5) / 6

    private static let alphabet = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)

    /// `bytes` in base64url without padding.
    public static func encode(_ bytes: Data) -> String {
        bytes.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// True for exactly `length` bytes of the base64url alphabet. The check reads bytes, not characters: a character
    /// such as the Kelvin sign equals "K" as a Swift character but is no byte of the alphabet.
    public static func isValid(_ text: Substring) -> Bool {
        text.utf8.count == length && text.utf8.allSatisfy(alphabet.contains)
    }

    /// The bytes of `token`; nil when it is no token of this form. Only the one text that `encode` makes of the bytes
    /// decodes, so a token whose unused last bits differ never stands for the same bytes.
    public static func decode(_ token: String) -> Data? {
        guard isValid(Substring(token)) else { return nil }
        let base64 = token.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let bytes = Data(base64Encoded: base64 + String(repeating: "=", count: (4 - length % 4) % 4)),
            encode(bytes) == token
        else { return nil }
        return bytes
    }

    /// Compares the bytes of two tokens in a time that depends only on their length, not on where they differ.
    public static func matches(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var difference: UInt8 = 0
        for (left, right) in zip(lhs, rhs) { difference |= left ^ right }
        return difference == 0
    }
}

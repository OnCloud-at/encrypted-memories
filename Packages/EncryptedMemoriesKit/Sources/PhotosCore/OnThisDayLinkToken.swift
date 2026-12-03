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

    /// Compares two tokens in a time that depends only on their length, not on where they differ.
    public static func matches(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        guard left.count == right.count else { return false }
        var difference: UInt8 = 0
        for index in left.indices { difference |= left[index] ^ right[index] }
        return difference == 0
    }
}

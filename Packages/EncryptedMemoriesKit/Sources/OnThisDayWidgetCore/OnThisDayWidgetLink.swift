import CryptoKit
import Foundation
import PhotosCore

/// The opaque token that a widget link carries instead of a photo identity. It is the start of an HMAC-SHA256 of the
/// photo identity under the link key of the widget folder, so it cannot be turned back into an identity, it differs
/// per device and per key, and every token is unknown once the key is gone (switch off, sign-out). The app finds the
/// photo by computing the tokens of the photos the widget can show and comparing.
public enum OnThisDayWidgetLink {
    /// The token of `uid` under the link key of `keys`, in the form of `OnThisDayLinkToken`.
    public static func token(for uid: PhotoUID, keys: OnThisDayWidgetFolder.Keys) -> String {
        var message = Data("on-this-day-link".utf8)
        message.append(Data(uid.volumeID.utf8))
        message.append(0)
        message.append(Data(uid.nodeID.utf8))
        let digest = HMAC<SHA256>.authenticationCode(for: message, using: keys.link)
        return OnThisDayLinkToken.encode(Data(digest.prefix(OnThisDayLinkToken.byteCount)))
    }

    /// The photo among `candidates` whose token is `token`, or nil. Every candidate is compared, in constant time, also
    /// after a match, so the time does not show where the photo is.
    public static func photo(
        for token: String, among candidates: some Sequence<PhotoUID>, keys: OnThisDayWidgetFolder.Keys
    ) -> PhotoUID? {
        var found: PhotoUID?
        for uid in candidates where OnThisDayLinkToken.matches(Self.token(for: uid, keys: keys), token) {
            found = found ?? uid
        }
        return found
    }
}

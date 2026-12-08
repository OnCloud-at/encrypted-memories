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
        OnThisDayLinkToken.encode(Signer(keys: keys).bytes(for: uid))
    }

    /// The photo among `candidates` whose token is `token`, or nil. Every candidate is compared, in constant time, also
    /// after a match, so the time does not show where the photo is. The token is decoded once and each candidate's
    /// bytes are compared, so a whole library takes about a microsecond per photo.
    public static func photo(
        for token: String, among candidates: some Sequence<PhotoUID>, keys: OnThisDayWidgetFolder.Keys
    ) -> PhotoUID? {
        guard let wanted = OnThisDayLinkToken.decode(token) else { return nil }
        let signer = Signer(keys: keys)
        var found: PhotoUID?
        for uid in candidates where OnThisDayLinkToken.matches(signer.bytes(for: uid), wanted) {
            found = found ?? uid
        }
        return found
    }

    /// The HMAC under the link key after its fixed label, made once and copied for each photo.
    private struct Signer {
        private let labelled: HMAC<SHA256>

        init(keys: OnThisDayWidgetFolder.Keys) {
            var hmac = HMAC<SHA256>(key: keys.link)
            hmac.update(data: Data("on-this-day-link".utf8))
            labelled = hmac
        }

        /// The token bytes of `uid`: the start of the HMAC of its volume, a zero byte and its node.
        func bytes(for uid: PhotoUID) -> Data {
            var hmac = labelled
            hmac.update(data: Data(uid.volumeID.utf8))
            hmac.update(data: Data([0]))
            hmac.update(data: Data(uid.nodeID.utf8))
            return Data(hmac.finalize().prefix(OnThisDayLinkToken.byteCount))
        }
    }
}

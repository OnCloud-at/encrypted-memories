import CryptoKit
import Foundation
import Testing

@testable import OnThisDayWidgetCore
@testable import PhotosCore

@Suite struct OnThisDayWidgetLinkTests {
    private let keys = OnThisDayWidgetFolder.Keys(widgetKey: SymmetricKey(data: Data(repeating: 7, count: 32)))
    private let uid = PhotoUID(volumeID: "volume-1", nodeID: "node-1")

    /// The same key and photo give the same token in every run; it has the form that the link parser accepts.
    @Test func theTokenIsStableAndFitsTheLink() throws {
        let token = OnThisDayWidgetLink.token(for: uid, keys: keys)
        #expect(token == OnThisDayWidgetLink.token(for: PhotoUID(volumeID: "volume-1", nodeID: "node-1"), keys: keys))
        #expect(token.utf8.count == OnThisDayLinkToken.length)
        #expect(OnThisDayLinkToken.isValid(Substring(token)))
        let url = AppRouteURL.url(for: .onThisDayPhoto(token: token))
        #expect(AppRouteURL.route(from: url) == .onThisDayPhoto(token: token))
    }

    /// A fixed key and photo give a fixed token: HMAC-SHA256 under the key that HKDF-SHA256 derives with the label
    /// "link", its first 16 bytes in base64url. Computed independently of this code; the widget key itself would give
    /// "eakFAw53e1lDjfKpyk-Pww".
    @Test func theTokenIsTheHMACUnderTheDerivedLinkKey() {
        #expect(OnThisDayWidgetLink.token(for: uid, keys: keys) == "6crGueki33a0bthawuiNtQ")
    }

    /// The token form is one definition: its byte count in base64url without padding has its length.
    @Test func theTokenFormFitsItsLength() {
        #expect(OnThisDayLinkToken.length == 22)
        #expect(OnThisDayLinkToken.encode(Data(repeating: 0xFF, count: OnThisDayLinkToken.byteCount)).count == 22)
    }

    /// Another key, another photo or another split of volume and node gives another token; no token shows an id.
    @Test func theTokenDiffersPerKeyAndPhotoAndHidesTheIdentity() {
        let token = OnThisDayWidgetLink.token(for: uid, keys: keys)
        let otherKeys = OnThisDayWidgetFolder.Keys(widgetKey: SymmetricKey(data: Data(repeating: 8, count: 32)))
        #expect(token != OnThisDayWidgetLink.token(for: uid, keys: otherKeys))
        #expect(token != OnThisDayWidgetLink.token(for: PhotoUID(volumeID: "volume-1", nodeID: "node-2"), keys: keys))
        #expect(token != OnThisDayWidgetLink.token(for: PhotoUID(volumeID: "volume-", nodeID: "1node-1"), keys: keys))
        #expect(!token.contains("volume") && !token.contains("node"))
        #expect(token != uid.nodeID && token != uid.volumeID)
    }

    @Test func aTokenFindsOnlyItsPhoto() {
        let other = PhotoUID(volumeID: "volume-1", nodeID: "node-9")
        let token = OnThisDayWidgetLink.token(for: uid, keys: keys)
        #expect(OnThisDayWidgetLink.photo(for: token, among: [other, uid], keys: keys) == uid)
        #expect(OnThisDayWidgetLink.photo(for: token, among: [uid, other], keys: keys) == uid)
        #expect(OnThisDayWidgetLink.photo(for: token, among: [other], keys: keys) == nil)
        let otherKeys = OnThisDayWidgetFolder.Keys(widgetKey: SymmetricKey(data: Data(repeating: 9, count: 32)))
        #expect(OnThisDayWidgetLink.photo(for: token, among: [uid], keys: otherKeys) == nil)
    }

    /// The lookup visits every candidate, also after the match.
    @Test func theLookupComparesEveryCandidate() {
        let token = OnThisDayWidgetLink.token(for: uid, keys: keys)
        let candidates = CountingCandidates(
            [uid, PhotoUID(volumeID: "volume-1", nodeID: "node-8"), PhotoUID(volumeID: "volume-1", nodeID: "node-9")])
        #expect(OnThisDayWidgetLink.photo(for: token, among: candidates, keys: keys) == uid)
        #expect(candidates.visited == 3)
    }

    /// Candidates that count how many of them a lookup visited.
    private final class CountingCandidates: Sequence {
        private let uids: [PhotoUID]
        private(set) var visited = 0
        init(_ uids: [PhotoUID]) { self.uids = uids }
        func makeIterator() -> AnyIterator<PhotoUID> {
            var index = 0
            return AnyIterator { [self] in
                guard index < uids.count else { return nil }
                defer { index += 1 }
                visited += 1
                return uids[index]
            }
        }
    }

    /// Two tokens match only byte for byte; a token of another length never matches.
    @Test func tokensMatchOnlyWhenEqual() throws {
        let token = try #require(OnThisDayLinkToken.decode(OnThisDayWidgetLink.token(for: uid, keys: keys)))
        var changedLast = token
        changedLast[changedLast.count - 1] ^= 1
        var changedFirst = token
        changedFirst[0] ^= 1
        #expect(OnThisDayLinkToken.matches(token, token))
        #expect(!OnThisDayLinkToken.matches(token, changedLast))
        #expect(!OnThisDayLinkToken.matches(token, changedFirst))
        #expect(!OnThisDayLinkToken.matches(token, token.dropLast()))
        #expect(!OnThisDayLinkToken.matches(token.dropLast(), token))
        #expect(!OnThisDayLinkToken.matches(token, Data()))
    }

    /// A token decodes to its bytes; text that is no token decodes to nothing.
    @Test func aTokenDecodesToItsBytes() {
        let bytes = Data((0..<OnThisDayLinkToken.byteCount).map { UInt8($0 * 17) })
        #expect(OnThisDayLinkToken.decode(OnThisDayLinkToken.encode(bytes)) == bytes)
        #expect(OnThisDayLinkToken.decode("6crGueki33a0bthawuiNt") == nil)
        #expect(OnThisDayLinkToken.decode("6crGueki33a0bthawuiNt+") == nil)
    }

    /// The last character of a token holds 4 unused bits; a text that sets them is no token, also when it has the form
    /// of one: it never finds the photo of the token that `encode` makes.
    @Test func onlyTheCanonicalTextDecodes() {
        let token = OnThisDayWidgetLink.token(for: uid, keys: keys)
        #expect(token == "6crGueki33a0bthawuiNtQ")
        let unusedBitsSet = String(token.dropLast()) + "R"
        #expect(OnThisDayLinkToken.isValid(Substring(unusedBitsSet)))
        #expect(OnThisDayLinkToken.decode(unusedBitsSet) == nil)
        #expect(OnThisDayWidgetLink.photo(for: unusedBitsSet, among: [uid], keys: keys) == nil)
    }

    /// The files and the links use two keys derived from the widget key: neither is the widget key, and a file sealed
    /// under one widget key opens under no other.
    @Test func theSealAndLinkKeysAreSeparate() throws {
        let widgetKey = SymmetricKey(data: Data(repeating: 7, count: 32))
        let bytes = { (key: SymmetricKey) in key.withUnsafeBytes { Data($0) } }
        #expect(bytes(keys.seal) != bytes(keys.link))
        #expect(bytes(keys.seal) != bytes(widgetKey))
        #expect(bytes(keys.link) != bytes(widgetKey))
        let sealed = try OnThisDayWidgetFolder.seal(Data("photo".utf8), name: "a", keys: keys)
        #expect(OnThisDayWidgetFolder.open(sealed, name: "a", keys: keys) == Data("photo".utf8))
        let otherKeys = OnThisDayWidgetFolder.Keys(widgetKey: SymmetricKey(data: Data(repeating: 8, count: 32)))
        #expect(OnThisDayWidgetFolder.open(sealed, name: "a", keys: otherKeys) == nil)
    }
}

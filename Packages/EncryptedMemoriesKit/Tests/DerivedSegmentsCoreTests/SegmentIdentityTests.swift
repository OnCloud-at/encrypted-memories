import CryptoKit
import Foundation
import Testing

@testable import DerivedSegmentsCore

@Suite("Segment identity and keys")
struct SegmentIdentityTests {
    private func hex(_ data: some DataProtocol) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    @Test func spaceIdentityHasGoldenCanonicalFormAndName() throws {
        let space = try SegmentFixture.space()
        #expect(
            space.canonicalJSON
                == #"{"compatibilityKey":"recipe-b","descriptorVersion":1,"dimension":4,"format":1,"modelIdentifier":"model-b","precision":"f16","preprocessingID":"prep-b"}"#
        )
        #expect(space.id == "7218515a91dbfde4ed06366f0776a288")

        func wide(_ version: Int) throws -> SegmentSpace {
            try SegmentSpace(
                compatibilityKey: "recipe-b", modelIdentifier: "model-b", descriptorVersion: version,
                dimension: 512, preprocessingID: "prep-b")
        }
        #expect(try wide(3).id == "e712c9422c576d9db6c578b24e8b298b")
        #expect(try wide(4).id == "b98143f920834dfffc8b053439590f15")
    }

    @Test func spaceIdentityEscapesOnlyQuoteAndBackslashAndRejectsUnusableFields() throws {
        let escaped = try SegmentSpace(
            compatibilityKey: #"a"b\c"#, modelIdentifier: "m", descriptorVersion: 1, dimension: 4,
            preprocessingID: "p")
        #expect(escaped.canonicalJSON.contains(#""compatibilityKey":"a\"b\\c""#))

        func make(
            compat: String = "c", model: String = "m", version: Int = 1, dimension: Int = 4, prep: String = "p"
        ) throws -> SegmentSpace {
            try SegmentSpace(
                compatibilityKey: compat, modelIdentifier: model, descriptorVersion: version,
                dimension: dimension, preprocessingID: prep)
        }
        #expect(throws: SegmentFieldError(field: "compatibilityKey")) { try make(compat: "") }
        #expect(throws: SegmentFieldError(field: "modelIdentifier")) { try make(model: "line\nbreak") }
        #expect(throws: SegmentFieldError(field: "modelIdentifier")) { try make(model: "caf\u{E9}") }
        #expect(throws: SegmentFieldError(field: "preprocessingID")) { try make(prep: "tab\there") }
        let longText = String(repeating: "x", count: 257)
        #expect(throws: SegmentFieldError(field: "preprocessingID")) { try make(prep: longText) }
        #expect(throws: SegmentFieldError(field: "descriptorVersion")) { try make(version: -1) }
        #expect(try make(version: Int(UInt32.max)).canonicalJSON.contains(#""descriptorVersion":4294967295"#))
        #expect(throws: SegmentFieldError(field: "descriptorVersion")) { try make(version: Int(UInt32.max) + 1) }
        #expect(throws: SegmentFieldError(field: "modelIdentifier")) { try make(model: "a\u{1F}b") }
        #expect(throws: SegmentFieldError(field: "modelIdentifier")) { try make(model: "a\u{7F}b") }
        #expect(try make(model: " m ").canonicalJSON.contains(#""modelIdentifier":" m ""#))
        #expect(throws: SegmentFieldError(field: "dimension")) { try make(dimension: 0) }
        #expect(throws: SegmentFieldError(field: "dimension")) { try make(dimension: SegmentLimits.maxDimension + 1) }

        let space = try make()
        func header(
            writer: String = SegmentFixture.writerID, file: String = SegmentFixture.fileID, build: String = "1"
        ) throws -> SegmentHeader {
            try SegmentHeader(
                space: space, writerID: writer, fileID: file, appBuild: build, recordCount: 0, keyEpoch: 1)
        }
        #expect(throws: SegmentFieldError(field: "writerID")) { try header(writer: "NOT-HEX") }
        #expect(throws: SegmentFieldError(field: "fileID")) { try header(file: "00") }
        #expect(throws: SegmentFieldError(field: "appBuild")) { try header(build: "build \u{2603}") }
        #expect(throws: SegmentFieldError(field: "appBuild")) { try header(build: String(repeating: "9", count: 65)) }
    }

    @Test func derivedKeysSplitByPurposeAndTagsAndInputChecksMatchTheReference() throws {
        let secret = Data((0..<32).map { UInt8($0) })
        func bytes(_ key: SymmetricKey) -> String { hex(key.withUnsafeBytes { Data($0) }) }
        func derived(_ userID: String, _ epoch: UInt32) throws -> SegmentKey {
            try SegmentKeyDerivation.derive(secret: secret, userID: userID, epoch: epoch)
        }

        let key = try derived("user-1", 1)
        #expect(key.epoch == 1)
        #expect(bytes(key.aeadKey) == "c81f59201248fa2968b953bf484b2e9e5f23521226aa30b8bf000d3cf7fd5b5b")
        #expect(bytes(key.recordKey) == "e534e01768ae39e3874324861ec87bf6877742d56673c62da4d03c56d0943b6f")
        let second = try derived("user-1", 2)
        #expect(bytes(second.aeadKey) == "ed549c52ce46010b864bb9aef520a147967213804a81afa99a14901bf594318a")
        #expect(bytes(second.recordKey) == "fa98f95893e2664947a4bbacc8f5b2781cbbdbf8448017b690a47ac092eedba3")
        let other = try derived("user-2", 1)
        #expect(bytes(other.aeadKey) == "681c9521b227c350ad31999e06f6a8fc7656c32b07992822bc403ddd1ef178ac")
        #expect(bytes(other.recordKey) == "f8a570882939f3092b7d9cb2f9ccc2b2eabbf6203d24e3bbb47add67f0ad348d")

        let photoKey = try SegmentRecordKey.make(volumeID: "vol-1", nodeID: "node-1", key: key)
        #expect(hex(photoKey.bytes) == "9bc3c2915f6d231ca604418175a84749")
        #expect(
            try SegmentRecordKey.make(volumeID: "vol-1", nodeID: "node-1", key: key)
                != SegmentRecordKey.make(volumeID: "vol-1node", nodeID: "-1", key: key))
        // The separator 0x1F is refused in either id, so ("a\u{1F}b", "c") and ("a", "b\u{1F}c") cannot collide.
        #expect(throws: SegmentFieldError(field: "volumeID")) {
            try SegmentRecordKey.make(volumeID: "a\u{1F}b", nodeID: "c", key: key)
        }
        #expect(throws: SegmentFieldError(field: "nodeID")) {
            try SegmentRecordKey.make(volumeID: "a", nodeID: "b\u{1F}c", key: key)
        }
        #expect(hex(SegmentRevisionTag.make(revisionUID: "rev-1").bytes) == "a6d1d4ea8e5a4fa0")
        #expect(SegmentRevisionTag.make(revisionUID: nil) == .unknown)
        #expect(SegmentRevisionTag.unknown.bytes == [UInt8](repeating: 0, count: 8))

        #expect(throws: SegmentFieldError(field: "secret")) {
            try SegmentKeyDerivation.derive(secret: Data(), userID: "user-1", epoch: 1)
        }
        #expect(throws: SegmentFieldError(field: "userID")) {
            try SegmentKeyDerivation.derive(secret: secret, userID: "", epoch: 1)
        }
        for size in [SymmetricKeySize.bits128, .bits192] {
            #expect(throws: SegmentFieldError(field: "key")) {
                try SegmentKey(epoch: 1, epochKey: SymmetricKey(size: size))
            }
        }
    }
}

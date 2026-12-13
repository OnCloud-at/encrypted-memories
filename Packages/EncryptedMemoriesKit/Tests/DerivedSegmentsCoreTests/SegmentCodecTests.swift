import CryptoKit
import Foundation
import Testing

@testable import DerivedSegmentsCore

@Suite("Segment container")
struct SegmentCodecTests {
    private func hex(_ data: some DataProtocol) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private func flipped(_ file: Data, at offset: Int) -> Data {
        var copy = file
        copy[offset] ^= 0x01
        return copy
    }

    // MARK: Writing and golden bytes

    @Test func goldenFileHasTheDocumentedBytesAndRoundTrips() throws {
        let file = try SegmentFixture.goldenFile()
        #expect(file.count == 65881)
        #expect(hex(file.prefix(10)) == "454d5347010033010000")
        let headerRange = SegmentFixture.headerRange(of: file)
        #expect(
            String(decoding: file[headerRange], as: UTF8.self)
                == #"{"build":"1.5.0 (42)","epoch":1,"file":"a0a1a2a3a4a5a6a7a8a9aaabacadaeaf","kind":"vectors","records":2,"space":{"compatibilityKey":"recipe-b","descriptorVersion":1,"dimension":4,"format":1,"modelIdentifier":"model-b","precision":"f16","preprocessingID":"prep-b"},"writer":"00112233445566778899aabbccddeeff"}"#
        )
        #expect(hex(file[headerRange.upperBound..<headerRange.upperBound + 12]) == "000000000000000000000001")
        #expect(hex(file.suffix(16)) == "97f8a890b8fdb5b901ffea1ce1c3742c")
        let goldenName = "58795c03c8c7c62f6869d2f8a979b919f1fbd41f6c7fa3c6cd390222b5fc3fd1"
        #expect(SegmentCodec.segmentName(of: file) == goldenName)
        #expect(try SegmentFixture.goldenFile() == file)

        let opened = try SegmentFixture.open(file, expectedName: goldenName)
        #expect(opened.records == (try SegmentFixture.goldenRecords()))
        #expect(opened.header.writerID == SegmentFixture.writerID)
        #expect(opened.header.fileID == SegmentFixture.fileID)
        #expect(opened.header.appBuild == SegmentFixture.build)
        #expect(opened.header.recordCount == 2)
        #expect(opened.header.keyEpoch == 1)
        #expect(opened.header.space == (try SegmentFixture.space()))

        // A slice that does not start at index 0 reads the same.
        let sliced = (Data([0xFF]) + file).dropFirst()
        #expect(sliced.startIndex == 1)
        #expect(try SegmentFixture.open(sliced, expectedName: goldenName) == opened)
    }

    @Test(arguments: [0, 1, 2048], [512, 768])
    func roundTripsEveryCountAndBothDimensions(count: Int, dimension: Int) throws {
        let space = try SegmentFixture.space(dimension: dimension)
        let records = try SegmentFixture.records(count: count, dimension: dimension)
        let file = try SegmentCodec().seal(
            records: records, space: space, writerID: SegmentFixture.writerID, appBuild: SegmentFixture.build,
            key: SegmentFixture.key())
        let opened = try SegmentFixture.open(file, space: space, codec: SegmentCodec())
        #expect(opened.records == records)
        #expect(opened.header.recordCount == count)
    }

    @Test func recordsAreWrittenInKeyOrderAndTheWriterRefusesBadInput() throws {
        let golden = try SegmentFixture.goldenRecords()
        let space = try SegmentFixture.space()
        let key = try SegmentFixture.key()
        let reordered = try SegmentFixture.codec.seal(
            records: golden.reversed(), space: space, writerID: SegmentFixture.writerID,
            appBuild: SegmentFixture.build, key: key)
        #expect(reordered == (try SegmentFixture.goldenFile()))

        func seal(_ records: [SegmentRecord], codec: SegmentCodec = SegmentFixture.codec) throws -> Data {
            try codec.seal(
                records: records, space: space, writerID: SegmentFixture.writerID, appBuild: SegmentFixture.build,
                key: key)
        }
        #expect(throws: SegmentWriteError.duplicateKey) { try seal([golden[0], golden[0]]) }
        #expect(throws: SegmentWriteError.vectorLengthMismatch) {
            try seal([SegmentRecord(key: golden[0].key, revision: .unknown, vector: [1, 2, 3])])
        }
        #expect(throws: SegmentWriteError.tooManyRecords) {
            try seal(try SegmentFixture.records(count: SegmentLimits.maxRecords + 1, dimension: 4))
        }
        let zeroKey = try #require(SegmentRecordKey(bytes: [UInt8](repeating: 0, count: 16)))
        #expect(throws: SegmentWriteError.zeroKey) {
            try seal([SegmentRecord(key: zeroKey, revision: .unknown, vector: [1, 2, 3, 4])])
        }
        let shortNonce = SegmentCodec(
            randomSource: SegmentRandomSource(nonce: { _ in Data(count: 11) }, fileID: { Data(count: 16) }))
        #expect(throws: SegmentWriteError.invalidRandomInput) { try seal(golden, codec: shortNonce) }
        let shortFileID = SegmentCodec(
            randomSource: SegmentRandomSource(nonce: { _ in Data(count: 12) }, fileID: { Data(count: 15) }))
        #expect(throws: SegmentWriteError.invalidRandomInput) { try seal(golden, codec: shortFileID) }
    }

    @Test func productionCodecDrawsFreshNoncesAndFileIds() throws {
        let space = try SegmentFixture.space()
        let write = {
            try SegmentCodec().seal(
                records: try SegmentFixture.goldenRecords(), space: space, writerID: SegmentFixture.writerID,
                appBuild: SegmentFixture.build, key: SegmentFixture.key())
        }
        let first = try write()
        let second = try write()
        #expect(first != second)
        #expect(SegmentCodec.segmentName(of: first) != SegmentCodec.segmentName(of: second))
        let openedFirst = try SegmentFixture.open(first)
        let openedSecond = try SegmentFixture.open(second)
        #expect(openedFirst.records == openedSecond.records)
        #expect(openedFirst.header.fileID != openedSecond.header.fileID)
        #expect(openedFirst.header.fileID.count == 32)
        // The nonce of the first chunk follows the header.
        let firstNonceStart = SegmentFixture.headerRange(of: first).upperBound
        let secondNonceStart = SegmentFixture.headerRange(of: second).upperBound
        #expect(first[firstNonceStart..<firstNonceStart + 12] != second[secondNonceStart..<secondNonceStart + 12])
    }

    // MARK: Padding

    @Test func tailsArePaddedToTheDocumentedBucketsAndFullContainersKeepTheirSize() throws {
        func padded(_ count: Int, _ dimension: Int) -> Int {
            SegmentLayout.paddedPlaintextByteCount(recordCount: count, dimension: dimension)
        }
        // 512 values: 1,048 bytes for each record.
        #expect(padded(0, 512) == 65_536)
        #expect(padded(62, 512) == 65_536)
        #expect(padded(63, 512) == 262_144)
        #expect(padded(250, 512) == 262_144)
        #expect(padded(251, 512) == 1_048_576)
        #expect(padded(1000, 512) == 1_048_576)
        // Above 1 MiB every size is that of a full container: 2,048 records of 1,048 bytes.
        #expect(padded(1001, 512) == 2_146_304)
        #expect(padded(1500, 512) == 2_146_304)
        #expect(padded(2048, 512) == 2_146_304)
        // 768 values: 1,560 bytes for each record.
        #expect(padded(1500, 768) == 3_194_880)
        #expect(padded(2048, 768) == 3_194_880)

        // The written file is the padded size plus one nonce and one tag for each 1 MiB chunk.
        let space = try SegmentFixture.space(dimension: 512)
        func fileSize(_ count: Int) throws -> Int {
            try SegmentCodec().seal(
                records: try SegmentFixture.records(count: count, dimension: 512), space: space,
                writerID: SegmentFixture.writerID, appBuild: SegmentFixture.build, key: SegmentFixture.key()
            ).count
        }
        func expected(_ count: Int, plaintext: Int, chunks: Int = 1) throws -> Int {
            10 + (try SegmentFixture.header(recordCount: count, dimension: 512).canonicalBytes.count) + plaintext
                + chunks * 28
        }
        #expect(try fileSize(0) == expected(0, plaintext: 65_536))
        #expect(try fileSize(63) == expected(63, plaintext: 262_144))
        #expect(try fileSize(251) == expected(251, plaintext: 1_048_576))
        #expect(try fileSize(1500) == expected(1500, plaintext: 2_146_304, chunks: 3))
        #expect(try fileSize(2048) == expected(2048, plaintext: 2_146_304, chunks: 3))
    }

    @Test func aPaddingByteThatIsNotZeroIsRefused() throws {
        let golden = try SegmentFixture.goldenRecords()
        let extra = SegmentRecord(key: try SegmentFixture.recordKey(0x33), revision: .unknown, vector: [1, 1, 1, 1])
        // The header counts two records but the body holds a third one inside the padding.
        let file = try SegmentFixture.codec.sealUnchecked(
            records: golden + [extra], header: try SegmentFixture.header(recordCount: 2), key: SegmentFixture.key())
        #expect(throws: SegmentReadError.corrupt(.paddingNotZero)) { try SegmentFixture.open(file) }
    }

    // MARK: Order and count

    @Test func unsortedAndDuplicateKeysAreRefused() throws {
        let golden = try SegmentFixture.goldenRecords()
        let header = try SegmentFixture.header(recordCount: 2)
        let unsorted = try SegmentFixture.codec.sealUnchecked(
            records: golden.reversed(), header: header, key: SegmentFixture.key())
        #expect(throws: SegmentReadError.corrupt(.unsortedKeys)) { try SegmentFixture.open(unsorted) }
        let duplicate = try SegmentFixture.codec.sealUnchecked(
            records: [golden[0], golden[0]], header: header, key: SegmentFixture.key())
        #expect(throws: SegmentReadError.corrupt(.duplicateKey)) { try SegmentFixture.open(duplicate) }
    }

    @Test func aHeaderCountThatDoesNotMatchTheBodyIsRefused() throws {
        let golden = try SegmentFixture.goldenRecords()
        let key = try SegmentFixture.key()
        // Count above the records: a missing record reads back as zero bytes.
        let larger = try SegmentFixture.codec.sealUnchecked(
            records: golden, header: try SegmentFixture.header(recordCount: 3), key: key)
        #expect(throws: SegmentReadError.corrupt(.zeroKey)) { try SegmentFixture.open(larger) }
        // One record over no record at all: no earlier key exists to compare with.
        let single = try SegmentFixture.codec.sealUnchecked(
            records: [], header: try SegmentFixture.header(recordCount: 1), key: key)
        #expect(throws: SegmentReadError.corrupt(.zeroKey)) { try SegmentFixture.open(single) }
        // Count in a larger size class than the body: the body is shorter than the header implies.
        let space = try SegmentFixture.space(dimension: 512)
        let otherClass = try SegmentFixture.codec.sealUnchecked(
            records: try SegmentFixture.records(count: 2, dimension: 512),
            header: try SegmentFixture.header(recordCount: 63, dimension: 512), key: key)
        #expect(throws: SegmentReadError.corrupt(.truncated)) {
            try SegmentFixture.open(otherClass, space: space)
        }
    }

    @Test func countsAndSizesAboveTheLimitsAreRefusedBeforeTheBodyIsSized() throws {
        let valid = try SegmentFixture.goldenFile()
        let validHeader = String(decoding: valid[SegmentFixture.headerRange(of: valid)], as: UTF8.self)

        // A header length above the limit is refused with no header bytes present at all.
        for length in [UInt32(SegmentLimits.maxHeaderBytes + 1), UInt32.max] {
            let file = SegmentFixture.assemble(headerLength: length, header: Data())
            #expect(throws: SegmentReadError.corrupt(.headerTooLarge)) { try SegmentFixture.open(file) }
        }

        // A record count above the limit is refused before the body is sized; the body is empty.
        for count in ["2049", "4294967295", "9223372036854775807"] {
            let header = validHeader.replacingOccurrences(of: #""records":2"#, with: #""records":\#(count)"#)
            let file = SegmentFixture.assemble(header: Data(header.utf8))
            #expect(throws: SegmentReadError.corrupt(.countAboveLimit)) { try SegmentFixture.open(file) }
        }

        // A dimension above the limit would imply an oversize chunk count.
        let wide = validHeader.replacingOccurrences(of: #""dimension":4"#, with: #""dimension":4097"#)
        #expect(throws: SegmentReadError.corrupt(.dimensionAboveLimit)) {
            try SegmentFixture.open(SegmentFixture.assemble(header: Data(wide.utf8)))
        }
    }

    // MARK: Format and header

    @Test func aNewerFormatIsReportedSeparatelyAndBeforeAnythingElseIsRead() throws {
        let garbage = Data("not json at all".utf8)
        for format: UInt16 in [2, 7, UInt16.max] {
            let file = SegmentFixture.assemble(format: format, header: garbage)
            #expect(throws: SegmentReadError.unsupportedNewerFormat(format)) { try SegmentFixture.open(file) }
        }
        // Only the six bytes that carry the format are present.
        let short = Data("EMSG".utf8) + Data([2, 0])
        #expect(throws: SegmentReadError.unsupportedNewerFormat(2)) { try SegmentFixture.open(short) }

        var newer = try SegmentFixture.goldenFile()
        newer[4] = 2
        #expect(throws: SegmentReadError.unsupportedNewerFormat(2)) { try SegmentFixture.open(newer) }
        #expect(SegmentReadError.unsupportedNewerFormat(2) != .corrupt(.unknownHeader))
    }

    @Test func aWrongMagicOrFormatZeroIsCorrupt() throws {
        let golden = try SegmentFixture.goldenFile()
        var wrongMagic = golden
        wrongMagic[0] = 0x58
        #expect(throws: SegmentReadError.corrupt(.badMagic)) { try SegmentFixture.open(wrongMagic) }
        var zero = golden
        zero[4] = 0
        #expect(throws: SegmentReadError.corrupt(.invalidFormat)) { try SegmentFixture.open(zero) }
    }

    @Test func anUnreadableOrNonCanonicalHeaderIsCorrupt() throws {
        let body = try SegmentFixture.goldenFile()
        let range = SegmentFixture.headerRange(of: body)
        let tail = Data(body[range.upperBound...])
        let header = String(decoding: body[range], as: UTF8.self)

        let variants: [String: String] = [
            "whitespace": header.replacingOccurrences(of: #""epoch":1,"#, with: #""epoch": 1,"#),
            "not json": "EMSG",
            "missing field": header.replacingOccurrences(of: #""kind":"vectors","#, with: ""),
            "wrong type": header.replacingOccurrences(of: #""records":2"#, with: #""records":"2""#),
            "negative count": header.replacingOccurrences(of: #""records":2"#, with: #""records":-1"#),
            "space format zero": header.replacingOccurrences(of: #""format":1"#, with: #""format":0"#),
            "space format negative": header.replacingOccurrences(of: #""format":1"#, with: #""format":-1"#),
            "bad writer": header.replacingOccurrences(of: "00112233445566778899aabbccddeeff", with: "xyz"),
            "bad file id": header.replacingOccurrences(of: "a0a1a2a3a4a5a6a7a8a9aaabacadaeaf", with: "A0"),
            "non-ascii build": header.replacingOccurrences(of: "1.5.0 (42)", with: "1.5.0 \u{E9}"),
        ]
        for (name, text) in variants {
            let file = SegmentFixture.assemble(header: Data(text.utf8), body: tail)
            #expect(throws: SegmentReadError.corrupt(.unknownHeader), Comment(rawValue: name)) {
                try SegmentFixture.open(file)
            }
        }
    }

    @Test func aReadableHeaderWithUnknownContentIsReportedSeparatelyFromDamage() throws {
        let body = try SegmentFixture.goldenFile()
        let range = SegmentFixture.headerRange(of: body)
        let tail = Data(body[range.upperBound...])
        let header = String(decoding: body[range], as: UTF8.self)

        let variants: [String: String] = [
            "extra field": header.replacingOccurrences(of: #""kind""#, with: #""aaa":1,"kind""#),
            "other kind": header.replacingOccurrences(of: #""vectors""#, with: #""records""#),
            "other precision": header.replacingOccurrences(of: #""f16""#, with: #""f32""#),
            "other space format": header.replacingOccurrences(of: #""format":1"#, with: #""format":2"#),
            "extra space field": header.replacingOccurrences(
                of: #""compatibilityKey""#, with: #""aaa":1,"compatibilityKey""#),
        ]
        for (name, text) in variants {
            let file = SegmentFixture.assemble(header: Data(text.utf8), body: tail)
            #expect(throws: SegmentReadError.unsupportedContent, Comment(rawValue: name)) {
                try SegmentFixture.open(file)
            }
            // Under the name of another file the same bytes are damage, not newer content.
            #expect(throws: SegmentReadError.corrupt(.nameMismatch), Comment(rawValue: name)) {
                try SegmentFixture.open(file, expectedName: SegmentCodec.segmentName(of: body))
            }
        }
        #expect(SegmentReadError.unsupportedContent != .corrupt(.unknownHeader))
    }

    @Test func aFileOfAnotherSpaceOrKeyEpochIsRefused() throws {
        let file = try SegmentFixture.goldenFile()
        let other = try SegmentSpace(
            compatibilityKey: "recipe-b", modelIdentifier: "model-b", descriptorVersion: 2, dimension: 4,
            preprocessingID: "prep-b")
        #expect(throws: SegmentReadError.wrongSpace) { try SegmentFixture.open(file, space: other) }
        let otherEpoch = try SegmentFixture.key(epoch: 2)
        #expect(throws: SegmentReadError.wrongKeyEpoch) { try SegmentFixture.open(file, key: otherEpoch) }
    }

    // MARK: Authentication

    @Test func aWrongKeyFailsAuthenticationWithoutReturningRecords() throws {
        let file = try SegmentFixture.goldenFile()
        let otherKey = try SegmentFixture.key(seed: 1)
        #expect(throws: SegmentReadError.authenticationFailed) { try SegmentFixture.open(file, key: otherKey) }
    }

    @Test func aFlippedBitInTheHeaderTheNonceTheCiphertextOrTheTagIsRefused() throws {
        let file = try SegmentFixture.goldenFile()
        let header = SegmentFixture.headerRange(of: file)
        // The build text is readable, so the header stays well-formed and only the check can refuse it.
        let buildOffset = header.lowerBound + 10
        #expect(try SegmentFixture.open(file).header.appBuild == SegmentFixture.build)
        for offset in [
            buildOffset, header.upperBound + 3, header.upperBound + 12, header.upperBound + 40_000, file.count - 1,
            file.count - 16,
        ] {
            #expect(throws: SegmentReadError.authenticationFailed) {
                try SegmentFixture.open(flipped(file, at: offset))
            }
        }
    }

    @Test func chunksAreBoundToTheirPositionAndTheirHeader() throws {
        let space = try SegmentFixture.space(dimension: 512)
        let key = try SegmentFixture.key()
        let file = try SegmentFixture.codec.seal(
            records: try SegmentFixture.records(count: 2048, dimension: 512), space: space,
            writerID: SegmentFixture.writerID, appBuild: SegmentFixture.build, key: key)
        let start = SegmentFixture.headerRange(of: file).upperBound
        let chunk = 1_048_576 + 28
        #expect(try SegmentFixture.open(file, space: space, key: key).records.count == 2048)

        var swapped = file
        swapped.replaceSubrange(start..<start + chunk, with: file[start + chunk..<start + 2 * chunk])
        swapped.replaceSubrange(start + chunk..<start + 2 * chunk, with: file[start..<start + chunk])
        #expect(throws: SegmentReadError.authenticationFailed) {
            try SegmentFixture.open(swapped, space: space, key: key)
        }
        #expect(throws: SegmentReadError.authenticationFailed) {
            try SegmentFixture.open(flipped(file, at: start + chunk + 500), space: space, key: key)
        }
    }

    @Test func chunksOfTwoFilesWithEqualHeaderFieldsCannotBeSpliced() throws {
        let space = try SegmentFixture.space(dimension: 512)
        let key = try SegmentFixture.key()
        // Same space, writer, build, key and record count: only the random file id and the vectors differ.
        func seal(fileIDBase: UInt8, seed: Int) throws -> Data {
            try SegmentFixture.makeCodec(fileIDBase: fileIDBase).seal(
                records: try SegmentFixture.records(count: 2048, dimension: 512, seed: seed), space: space,
                writerID: SegmentFixture.writerID, appBuild: SegmentFixture.build, key: key)
        }
        let first = try seal(fileIDBase: 0xA0, seed: 0)
        let second = try seal(fileIDBase: 0xB0, seed: 1)
        let firstID = try SegmentFixture.open(first, space: space, key: key).header.fileID
        let secondID = try SegmentFixture.open(second, space: space, key: key).header.fileID
        #expect(firstID != secondID)

        let firstStart = SegmentFixture.headerRange(of: first).upperBound
        let secondStart = SegmentFixture.headerRange(of: second).upperBound
        #expect(firstStart == secondStart)
        let chunk = 1_048_576 + 28
        // Chunks 0 and 1 of the first file, chunk 2 of the second file, under the header of the first file.
        let spliced = Data(first[0..<firstStart + 2 * chunk]) + Data(second[(secondStart + 2 * chunk)...])
        #expect(spliced.count == first.count)
        #expect(throws: SegmentReadError.authenticationFailed) {
            try SegmentFixture.open(spliced, space: space, key: key)
        }
    }

    // MARK: Truncation, trailing bytes, name

    @Test func truncationAtEveryOffsetClassIsRefusedAndNeverRepaired() throws {
        let file = try SegmentFixture.goldenFile()
        let header = SegmentFixture.headerRange(of: file)
        let offsets = [
            0, 2, 4, 5, 8, 9, 10, header.lowerBound + 5, header.upperBound - 1, header.upperBound,
            header.upperBound + 6, header.upperBound + 12, header.upperBound + 30_000, file.count - 17,
            file.count - 1,
        ]
        for offset in offsets {
            #expect(throws: SegmentReadError.corrupt(.truncated), Comment(rawValue: "cut at \(offset)")) {
                try SegmentFixture.open(Data(file.prefix(offset)))
            }
        }
    }

    @Test func trailingBytesAfterTheLastChunkAreRefused() throws {
        let file = try SegmentFixture.goldenFile()
        #expect(throws: SegmentReadError.corrupt(.trailingBytes)) { try SegmentFixture.open(file + Data([0])) }
        #expect(throws: SegmentReadError.corrupt(.trailingBytes)) {
            try SegmentFixture.open(file + Data(count: 28))
        }
    }

    @Test func theNameIsCheckedFirstAndOnlyAFileWithAMatchingNameCanBeNewer() throws {
        let file = try SegmentFixture.goldenFile()
        let name = SegmentCodec.segmentName(of: file)
        #expect(name == hex(Data(SHA256.hash(data: file))))
        #expect(name.count == 64 && name == name.lowercased())
        #expect(try SegmentFixture.open(file, expectedName: name).records.count == 2)
        #expect(throws: SegmentReadError.corrupt(.nameMismatch)) {
            try SegmentFixture.open(file, expectedName: SegmentCodec.segmentName(of: file + Data([0])))
        }
        #expect(throws: SegmentReadError.corrupt(.nameMismatch)) {
            try SegmentFixture.open(flipped(file, at: file.count - 1), expectedName: name)
        }

        // A flipped bit in the format field is damage, not a newer format, when the name is known.
        let damaged = flipped(file, at: 4)
        #expect(damaged[4] == 0)
        #expect(throws: SegmentReadError.corrupt(.nameMismatch)) {
            try SegmentFixture.open(damaged, expectedName: name)
        }
        var newer = file
        newer[4] = 2
        #expect(throws: SegmentReadError.corrupt(.nameMismatch)) { try SegmentFixture.open(newer, expectedName: name) }
        // A newer file whose name is its own hash is a newer format.
        #expect(throws: SegmentReadError.unsupportedNewerFormat(2)) {
            try SegmentFixture.open(newer, expectedName: SegmentCodec.segmentName(of: newer))
        }
    }
}

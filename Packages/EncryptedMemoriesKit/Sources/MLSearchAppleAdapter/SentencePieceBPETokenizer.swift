import Foundation
import MLSearchCore

public enum SentencePieceBPETokenizerError: Error, Equatable {
    case invalidVocabulary
    case unsupportedType(String)
}

/// SentencePiece BPE tokenizer driven by the verified artifact vocabulary and flags.
///
/// Supports optional lowercasing, space escaping, score-based merges, byte fallback,
/// and fixed-length special-token padding.
public final class SentencePieceBPETokenizer: MLTextTokenizer {
    private struct Document: Decodable {
        struct Piece: Decodable {
            let piece: String
            let score: Float
        }

        let type: String
        let contextLength: Int
        let padID: Int32
        let bosID: Int32?
        let eosID: Int32?
        let unkID: Int32
        let addBOS: Bool
        let addEOS: Bool
        /// SigLIP-family canonical preprocessing lowercases text before segmentation.
        let lowercase: Bool?
        let pieces: [Piece]

        private enum CodingKeys: String, CodingKey {
            case type
            case contextLength = "context_length"
            case padID = "pad_id"
            case bosID = "bos_id"
            case eosID = "eos_id"
            case unkID = "unk_id"
            case addBOS = "add_bos"
            case addEOS = "add_eos"
            case lowercase
            case pieces
        }
    }

    private struct Candidate {
        let id: Int32
        let score: Float
    }

    public let contextLength: Int

    private let piecesByText: [String: Candidate]
    private let byteFallbackIDs: [Int32]  // 256 entries, or empty when unavailable
    private let padID: Int32
    private let bosID: Int32?
    private let eosID: Int32?
    private let unkID: Int32
    private let addBOS: Bool
    private let addEOS: Bool
    private let lowercases: Bool

    #if DEBUG
        @TaskLocal static var beforeFullRead: (@Sendable () throws -> Void)?
    #endif

    public convenience init(data: Data) throws {
        guard let document = try? JSONDecoder().decode(Document.self, from: data) else {
            throw SentencePieceBPETokenizerError.invalidVocabulary
        }
        var vocabulary = Vocabulary()
        vocabulary.byText.reserveCapacity(document.pieces.count)
        vocabulary.append(document.pieces)
        try self.init(document, vocabulary: vocabulary)
    }

    public convenience init(fileURL: URL) throws {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        let batches: (Document, Vocabulary)?
        do {
            batches = try Self.readBatches(handle)
        } catch is DecodingError {
            // A different field order or a nested array may span an apparent record boundary.
            batches = nil
        }
        if let (header, vocabulary) = batches {
            try self.init(header, vocabulary: vocabulary)
        } else {
            #if DEBUG
                try Self.beforeFullRead?()
            #endif
            try handle.seek(toOffset: 0)
            try self.init(data: handle.readToEnd() ?? Data())
        }
    }

    private init(_ document: Document, vocabulary: Vocabulary) throws {
        guard document.type == "sentencepiece-bpe" else {
            throw SentencePieceBPETokenizerError.unsupportedType(document.type)
        }
        guard document.contextLength > 0, vocabulary.count > 0 else {
            throw SentencePieceBPETokenizerError.invalidVocabulary
        }

        self.contextLength = document.contextLength
        self.piecesByText = vocabulary.byText
        let bytes = vocabulary.byteIDs
        self.byteFallbackIDs = bytes.contains(-1) ? [] : bytes
        self.padID = document.padID
        self.bosID = document.bosID
        self.eosID = document.eosID
        self.unkID = document.unkID
        self.addBOS = document.addBOS
        self.addEOS = document.addEOS
        self.lowercases = document.lowercase ?? false
    }

    private struct Vocabulary {
        var byText: [String: Candidate] = [:]
        var byteIDs = [Int32](repeating: -1, count: 256)
        var count = 0

        mutating func append(_ pieces: [Document.Piece]) {
            for piece in pieces {
                let id = Int32(count)
                count += 1
                // Byte-fallback pieces are control tokens, never direct matches.
                if piece.piece.hasPrefix("<0x"), piece.piece.count == 6, piece.piece.hasSuffix(">"),
                    let byte = UInt8(piece.piece.dropFirst(3).dropLast(), radix: 16)
                {
                    byteIDs[Int(byte)] = id
                    continue
                }
                // First writer wins on duplicate surface forms (matches sentencepiece).
                let candidate = Candidate(id: id, score: piece.score)
                if let first = byText.updateValue(candidate, forKey: piece.piece) {
                    byText[piece.piece] = first
                }
            }
        }
    }

    // The exported vocabulary ends with a single array. Decode complete slices
    // directly into the lookup table so only one slice needs a JSON index.
    private static func readBatches(_ handle: FileHandle) throws -> (Document, Vocabulary)? {
        let blockSize = 32 * 1024
        let size = try handle.seekToEnd()
        guard size > blockSize else { return nil }
        try handle.seek(toOffset: 0)

        func read() throws -> Data? {
            try autoreleasepool { try handle.read(upToCount: blockSize) }
        }

        guard var buffer = try read(), let array = buffer.firstIndex(of: UInt8(ascii: "[")) else { return nil }
        let decoder = JSONDecoder()
        let header = try decoder.decode(Document.self, from: buffer[...array] + Data("]}".utf8))
        buffer.removeSubrange(...array)

        var vocabulary = Vocabulary()
        // The 256,000-piece export averages 42 bytes per entry. This is only a capacity hint.
        vocabulary.byText.reserveCapacity(Int(min(256_000, size / 42)))
        func append(_ records: Data) throws {
            let batch = Data("[".utf8) + records + Data("]".utf8)
            vocabulary.append(try decoder.decode([Document.Piece].self, from: batch))
        }

        let compact = Data(#"},{"piece":"#.utf8)
        let separator = buffer.range(of: compact) == nil ? Data(#"}, {"piece":"#.utf8) : compact
        while let next = try read(), !next.isEmpty {
            guard let split = buffer.range(of: separator, options: .backwards) else { return nil }
            let comma = split.lowerBound + 1
            try append(buffer[..<comma])
            buffer = Data(buffer[(comma + 1)...])
            buffer.append(next)
        }
        guard buffer.suffix(2).elementsEqual("]}".utf8) else { return nil }
        try append(buffer.dropLast(2))
        return (header, vocabulary)
    }

    public func tokenize(_ text: String) throws -> MLTokenizedText {
        var ids: [Int32] = []
        ids.reserveCapacity(contextLength)
        if addBOS, let bosID { ids.append(bosID) }
        ids.append(contentsOf: segment(normalize(text)))

        // Truncate, keeping room for EOS (HF semantics: specials count toward max_length).
        let bodyLimit = contextLength - (addEOS && eosID != nil ? 1 : 0)
        if ids.count > bodyLimit {
            ids.removeSubrange(bodyLimit..<ids.count)
        }
        if addEOS, let eosID { ids.append(eosID) }
        let endIndex = max(0, ids.count - 1)
        if ids.count < contextLength {
            ids.append(contentsOf: repeatElement(padID, count: contextLength - ids.count))
        }
        return MLTokenizedText(inputIDs: ContiguousArray(ids), endTokenIndex: endIndex)
    }

    /// Identity normalizer plus the two Gemma/SigLIP specifics: optional lowercase
    /// (data-driven) and spaces escaped as ▁. No dummy prefix, no NFKC.
    private func normalize(_ text: String) -> String {
        let cased = lowercases ? text.lowercased() : text
        return String(cased.map { $0 == " " ? "\u{2581}" : $0 })
    }

    /// SentencePiece BPE: start from single code points, repeatedly merge the adjacent pair
    /// whose concatenation is a vocabulary piece with the highest score (scores are negative
    /// merge ranks, so the earliest-learned merge wins; leftmost wins score ties).
    private func segment(_ text: String) -> [Int32] {
        var symbols = text.unicodeScalars.map(String.init)
        guard !symbols.isEmpty else { return [] }

        while symbols.count > 1 {
            var bestIndex = -1
            var bestScore = -Float.infinity
            for index in 0..<(symbols.count - 1) {
                guard let candidate = piecesByText[symbols[index] + symbols[index + 1]] else { continue }
                if candidate.score > bestScore {
                    bestScore = candidate.score
                    bestIndex = index
                }
            }
            guard bestIndex >= 0 else { break }
            symbols[bestIndex] += symbols[bestIndex + 1]
            symbols.remove(at: bestIndex + 1)
        }

        var ids: [Int32] = []
        ids.reserveCapacity(symbols.count)
        for symbol in symbols {
            if let candidate = piecesByText[symbol] {
                ids.append(candidate.id)
            } else {
                // Single code point not in the vocabulary: byte fallback (or UNK).
                ids.append(contentsOf: fallbackIDs(for: symbol))
            }
        }
        return ids
    }

    private func fallbackIDs(for symbol: String) -> [Int32] {
        guard !byteFallbackIDs.isEmpty else { return [unkID] }
        return symbol.utf8.map { byteFallbackIDs[Int($0)] }
    }
}

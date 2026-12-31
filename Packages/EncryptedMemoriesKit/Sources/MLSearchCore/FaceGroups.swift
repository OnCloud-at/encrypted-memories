import Foundation

/// ID of one person group. A name belongs to this ID.
public struct FacePersonID: RawRepresentable, Hashable, Sendable {
    public let rawValue: Int64
    public init(rawValue: Int64) { self.rawValue = rawValue }

    /// A random ID, so a group never takes over the ID, and with it the name, of an earlier group.
    static func new() -> FacePersonID { FacePersonID(rawValue: .random(in: 1...Int64.max)) }
}

/// The groups that a new face can join, as one sum of unit vectors for each group.
///
/// The dot product of a unit vector with a sum, divided by the number of faces, is the average cosine similarity to
/// the group. A new face therefore costs one dot product for each group, and the memory does not grow with the faces.
struct FaceGroups {
    /// A face joins a group only above this average similarity. A wrong match is worse than a missing one.
    static let joinSimilarity: Float32 = 0.55
    /// Bounds the memory and the time for each face: 10 MB and 2.6 million multiplications for 128 components. When it
    /// is full, a new group takes the place of a group with one face. That face stays in the store as its own person.
    static let maximumGroups = 20_000

    private let maximumGroups: Int
    private let dimension: Int
    private var rows: [FacePersonID: Int] = [:]
    private var persons: [FacePersonID] = []
    private var counts: [Float32] = []
    private var sums: [Float32] = []
    /// The next place to look for a group with one face. It moves from the last row to the first and starts again.
    private var candidate = 0
    /// Once every full row has multiple faces, additions cannot create another single-face row.
    private var replacementExhausted = false

    init(dimension: Int, maximumGroups: Int = Self.maximumGroups) {
        self.dimension = dimension
        self.maximumGroups = maximumGroups
    }

    /// Whether a new group no longer fits without taking the place of another one.
    var isFull: Bool { persons.count >= maximumGroups }

    mutating func add(_ unitVector: ContiguousArray<Float32>, to person: FacePersonID) {
        let row: Int
        if let known = rows[person] {
            row = known
        } else if isFull {
            guard let freed = freeRow() else { return }
            row = freed
            rows[person] = row
            persons[row] = person
        } else {
            row = persons.count
            rows[person] = row
            persons.append(person)
            counts.append(0)
            sums.append(contentsOf: repeatElement(0, count: dimension))
        }
        counts[row] += 1
        for component in 0..<dimension { sums[row * dimension + component] += unitVector[component] }
    }

    /// Empties the next row that holds a single face. Nil when every group has more.
    private mutating func freeRow() -> Int? {
        guard !replacementExhausted else { return nil }
        for _ in persons.indices {
            candidate = candidate == 0 ? persons.count - 1 : candidate - 1
            guard counts[candidate] == 1 else { continue }
            rows[persons[candidate]] = nil
            counts[candidate] = 0
            for component in 0..<dimension { sums[candidate * dimension + component] = 0 }
            return candidate
        }
        replacementExhausted = true
        return nil
    }

    /// The most similar group above `joinSimilarity`. `taken` holds the people that the photo shows already.
    func bestMatch(
        for unitVector: ContiguousArray<Float32>, excluding taken: Set<FacePersonID>
    ) -> FacePersonID? {
        var best: FacePersonID?
        var bestSimilarity = Self.joinSimilarity
        unitVector.withUnsafeBufferPointer { vector in
            sums.withUnsafeBufferPointer { sums in
                for row in persons.indices {
                    var product = SIMD4<Float32>.zero
                    var component = 0
                    let base = row * dimension
                    while component + 4 <= dimension {
                        product +=
                            SIMD4(
                                vector[component], vector[component + 1], vector[component + 2], vector[component + 3])
                            * SIMD4(
                                sums[base + component], sums[base + component + 1], sums[base + component + 2],
                                sums[base + component + 3])
                        component += 4
                    }
                    var similarity = product.sum()
                    while component < dimension {
                        similarity += vector[component] * sums[base + component]
                        component += 1
                    }
                    similarity /= counts[row]
                    if similarity > bestSimilarity, !taken.contains(persons[row]) {
                        bestSimilarity = similarity
                        best = persons[row]
                    }
                }
            }
        }
        return best
    }
}

/// One immutable search result. Its identity is the revision, so redrawing a grid never hashes photo sets.
public final class PhotoSearchMatches: Hashable, Sendable {
    public let rankedUIDs: [PhotoUID]
    public let all: Set<PhotoUID>
    public let hasNameOnly: Bool
    private let fallback: PhotoSearchMatches?
    public var ordinary: PhotoSearchMatches { fallback ?? self }

    public init(rankedUIDs: [PhotoUID]) {
        self.rankedUIDs = rankedUIDs
        all = Set(rankedUIDs)
        hasNameOnly = false
        fallback = nil
    }

    /// Keep the independently ranked result ready for immediate use when names are revoked.
    public func including(people: [PhotoUID]) -> PhotoSearchMatches {
        people.isEmpty ? ordinary : PhotoSearchMatches(ordinary: ordinary, people: people)
    }

    private init(ordinary: PhotoSearchMatches, people: [PhotoUID]) {
        let named = Set(people)
        rankedUIDs = people + ordinary.rankedUIDs.filter { !named.contains($0) }
        hasNameOnly = !named.isSubset(of: ordinary.all)
        all = named.union(ordinary.all)
        fallback = ordinary
    }

    public static func == (lhs: PhotoSearchMatches, rhs: PhotoSearchMatches) -> Bool { lhs === rhs }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

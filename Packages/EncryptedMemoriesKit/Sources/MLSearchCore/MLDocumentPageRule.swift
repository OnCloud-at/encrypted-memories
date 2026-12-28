/// A document needs readable text and a stronger document label than competing visual labels.
public enum MLDocumentPageRule {
    public static let minimumWords = 8
    private static let minimumDocumentScore: Float = 0.20
    private static let minimumLead: Float = 0.10
    private static let documentLabels: Set<String> = ["document", "printed_page", "receipt", "handwriting", "ticket"]
    // Vision may label a borderless scan as a screenshot. The library tag handles screenshot exclusion.
    private static let competingLabels: Set<String> = [
        "sign", "street_sign", "billboards", "whiteboard", "chalkboard", "book", "newspaper", "cardboard_box",
    ]

    public static func matches(_ classifications: [MLClassificationObservation]) -> Bool {
        let documentScore = maximumScore(in: documentLabels, classifications: classifications)
        let competingScore = maximumScore(in: competingLabels, classifications: classifications)
        return documentScore >= minimumDocumentScore && documentScore - competingScore >= minimumLead
    }

    private static func maximumScore(
        in labels: Set<String>, classifications: [MLClassificationObservation]
    ) -> Float {
        classifications.lazy.filter { labels.contains($0.identifier) }.map(\.confidence).max() ?? 0
    }
}

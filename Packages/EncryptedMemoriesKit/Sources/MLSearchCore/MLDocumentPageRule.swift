/// Which photos count as a document. Readable text alone does not: a street sign has some, too.
///
/// A photo counts with many words, or when Vision finds a document in it and the stored thumbnail, read again at its full
/// size, has some words. New limits need a new schema epoch of the document page stage; then only this stage runs again.
public enum MLDocumentPageRule {
    /// Different words at the size of the analysis that need no further evidence.
    public static let certainWords = 15
    /// Different words in a found document at `readingPixels`.
    public static let minimumWords = 8
    public static let minimumConfidence: Float = 0.9
    /// The part of the photo that the found document covers. A road sign covers less.
    public static let minimumArea = 0.15
    /// The analysis reads grid thumbnails, where the print of a letter is too small. Stored thumbnails hold up to this.
    public static let readingPixels: Double = 512

    public static func isWorthReading(confidence: Float, area: Double) -> Bool {
        confidence >= minimumConfidence && area >= minimumArea
    }
}

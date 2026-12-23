import MLSearchCore

/// Which recognized animals the analysis stores. A stored result puts the photo into Cats & Dogs, so a weak detection is
/// not stored.
enum AppleVisionPetRule {
    /// A starting value that no labelled photo set calibrated. A new value needs a new schema epoch of the stage, because
    /// it applies only to photos that are analysed again.
    static let minimumConfidence: Float = 0.6

    /// Vision's label confidences of one object sum to 1 under the condition that the object is there, so the confidence
    /// of the animal is the label's times the object's.
    static func region(
        label: String, labelConfidence: Float, objectConfidence: Float, bounds: MLNormalizedRect
    ) -> MLDetectedRegion? {
        let label = label.lowercased()
        let confidence = labelConfidence * objectConfidence
        guard let species = [MLRegionSpecies.cat, .dog].first(where: { $0.rawValue == label }),
            confidence >= minimumConfidence
        else { return nil }
        return MLDetectedRegion(label: label, species: species, confidence: confidence, bounds: bounds)
    }
}

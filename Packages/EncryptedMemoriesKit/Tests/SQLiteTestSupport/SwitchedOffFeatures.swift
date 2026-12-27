import Foundation
import PhotosCore

extension AppFeatureSwitches {
    /// A switch file that turns `features` off in every version of every platform.
    public init(off features: Set<AppFeatureID>) {
        let entries = features.map { #""\#($0.rawValue)":{"iOS":"off","macOS":"off"}"# }.joined(separator: ",")
        let document = #"{"kind":"feature-switches","schemaVersion":1,"sequence":1,"features":{\#(entries)}}"#
        // swift-format-ignore: NeverUseForceTry
        try! self.init(document: Data(document.utf8))
    }
}

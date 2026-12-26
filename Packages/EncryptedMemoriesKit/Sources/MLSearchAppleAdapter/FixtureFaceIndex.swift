#if DEBUG
    import Foundation
    import MLSearchCore
    import PhotosCore

    extension FaceIndex {
        /// An isolated set of drawn faces. The fixture has no recognition model or network dependency.
        public static func fixture(
            layout: MLModelInstallLayout, installer: MLModelInstaller, groups: [[PhotoUID]]
        ) -> FaceIndex {
            let cipher = CryptoKitMLDerivedDataCipher(
                keys: MLSearchKeyDerivation.localDerivedDataKeys(
                    accountUID: "fixture", keyPassword: UUID().uuidString))
            return FaceIndex(
                layout: layout, installer: installer,
                makeStore: {
                    guard
                        let store = SQLiteFaceStore(
                            url: layout.faceDatabaseURL, accountIdentifier: "fixture", cipher: cipher)
                    else { return nil }
                    do {
                        let box = try MLNormalizedRect(x: 0.24, y: 0.25, width: 0.52, height: 0.58)
                        let version = FaceAnalysisVersion(
                            detectorRevision: "drawing",
                            model: MLModelDescriptor(
                                identifier: "fixture", version: 1, embeddingDimension: groups.count))
                        for (index, photos) in groups.enumerated() {
                            var vector = ContiguousArray<Float>(repeating: 0, count: groups.count)
                            vector[index] = 1
                            let face = DetectedFace(box: box, quality: 1, vector: vector)
                            let rows = photos.map { FaceAnalysis(uid: $0, faces: [face]) }
                            guard try store.writeBatch(rows, version: version) == [] else {
                                throw FaceStoreError.unavailable
                            }
                        }
                        return store
                    } catch {
                        store.close()
                        assertionFailure("Could not prepare the drawn faces")
                        return nil
                    }
                }, makeAnalyzer: { _ in throw FaceStoreError.unavailable })
        }
    }
#endif

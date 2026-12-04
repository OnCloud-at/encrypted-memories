import Photos

/// By-identifier PhotoKit lookup for the local previews of pending photos: the grid tile and the viewer.
///
/// - It includes every photo of a burst series. The default fetch hides each photo of a series except its
///   representative and the user's picks, but the main photo that backup chooses for a series without a
///   representative is one of the hidden ones (`PhotoKitAssetMapper.scanFetchOptions()`).
/// - It includes hidden assets explicitly. A by-identifier fetch without options includes them
///   (`PHAsset.h`), so a photo that the person hides after it was queued kept its tile and its viewer.
///   An explicit options object leaves `includeHiddenAssets` at its default NO, so the lookup sets it.
///   The library scans do not: hidden photos are not backed up.
struct PhotoKitAllBurstLookup: Sendable {
    /// One PhotoKit by-identifier fetch with the given options. Tests replace it with a fake library.
    typealias Fetch = @Sendable (_ identifiers: [String], _ options: PHFetchOptions) -> [PHAsset]

    private let fetch: Fetch

    init(fetch: @escaping Fetch = Self.photoKit) {
        self.fetch = fetch
    }

    /// The assets that exist for `identifiers`, in PhotoKit's order.
    func assets(withLocalIdentifiers identifiers: [String]) -> [PHAsset] {
        let options = PhotoKitAssetMapper.scanFetchOptions()
        options.includeHiddenAssets = true
        return fetch(identifiers, options)
    }

    func asset(withLocalIdentifier identifier: String) -> PHAsset? {
        assets(withLocalIdentifiers: [identifier]).first
    }

    static let photoKit: Fetch = { identifiers, options in
        let result = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: options)
        var assets: [PHAsset] = []
        assets.reserveCapacity(result.count)
        result.enumerateObjects { asset, _, _ in assets.append(asset) }
        return assets
    }
}

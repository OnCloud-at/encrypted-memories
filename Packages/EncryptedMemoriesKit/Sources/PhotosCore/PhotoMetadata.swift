import Foundation

/// Full file metadata for the viewer's info panel - filename, capture/EXIF-ish data, dimensions and
/// location. Sourced from the decrypted Drive link `Name` + the file's `XAttr` (Proton stores only a
/// device string, not full EXIF: no aperture/ISO/lens are available).
public struct PhotoMetadata: Sendable, Equatable {
    public var filename: String?
    public var mimeType: String?
    public var fileSize: Int?  // bytes
    public var pixelWidth: Int?
    public var pixelHeight: Int?
    public var device: String?  // capturing device/camera model
    public var durationSeconds: Double?  // videos
    public var modificationTime: Date?
    public var latitude: Double?
    public var longitude: Double?
    /// An unreadable location must stay eligible for a later scan.
    package var hasUnreadableLocation = false

    public init(
        filename: String? = nil,
        mimeType: String? = nil,
        fileSize: Int? = nil,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        device: String? = nil,
        durationSeconds: Double? = nil,
        modificationTime: Date? = nil,
        latitude: Double? = nil,
        longitude: Double? = nil
    ) {
        self.filename = filename
        self.mimeType = mimeType
        self.fileSize = fileSize
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.device = device
        self.durationSeconds = durationSeconds
        self.modificationTime = modificationTime
        self.latitude = latitude
        self.longitude = longitude
    }

    public var hasLocation: Bool { latitude != nil && longitude != nil }
}

/// Optional backend capability: fetch full metadata for a photo/video (link name + decrypted XAttr).
public protocol PhotoMetadataProvider: Sendable {
    func metadata(for uid: PhotoUID) async throws -> PhotoMetadata
}

/// Nil slots and answers invalidated before use need a fresh individual read.
package typealias PhotoMetadataPage = (values: ArraySlice<PhotoMetadata?>, isCurrent: @Sendable () async -> Bool)

/// Optional shortcut for a prefix of the requested UIDs.
package protocol PhotoMetadataPageProvider: PhotoMetadataProvider {
    func metadataPage(for uids: [PhotoUID]) async throws -> PhotoMetadataPage
}

/// One read for the neighbors already admitted together. Each slot has exactly one consumer.
/// A cancelled consumer leaves promptly. The last to leave also stops and joins the shared read.
package actor PhotoMetadataWindow: PhotoMetadataProvider {
    private let provider: any PhotoMetadataPageProvider
    private let uids: [PhotoUID]
    private var page: Task<PhotoMetadataPage, any Error>?
    private var remaining: Int

    package init?(_ uids: [PhotoUID], from provider: (any PhotoMetadataProvider)?) {
        guard let provider = provider as? any PhotoMetadataPageProvider, uids.count > 1,
            !uids[0].isLocalPending, uids.allSatisfy({ $0.volumeID == uids[0].volumeID }),
            Set(uids).count == uids.count
        else { return nil }
        self.provider = provider
        self.uids = uids
        remaining = uids.count
    }

    package func metadata(for uid: PhotoUID) async throws -> PhotoMetadata {
        // The current photo is submitted first. Start the page only when a neighbor actually wants it.
        if Task.isCancelled {
            await leave()
            throw CancellationError()
        }
        let page = page ?? Task { [provider, uids] in try await provider.metadataPage(for: uids) }
        self.page = page
        let reply: PhotoMetadataPage?
        do {
            reply = try await page.valueUntilCancelled()
        } catch {
            await leave()
            if FailureCancellation.isCancellation(error) { throw CancellationError() }
            // One unavailable photo can fail the page. Each remaining caller can still read its own name.
            reply = nil
        }
        try Task.checkCancellation()
        if let reply, reply.values.count <= uids.count, let index = uids.firstIndex(of: uid),
            index < reply.values.count,
            let metadata = reply.values[reply.values.startIndex + index], await reply.isCurrent()
        {
            return metadata
        }
        try Task.checkCancellation()
        return try await provider.metadata(for: uid)
    }

    private func leave() async {
        remaining -= 1
        if remaining == 0, let page {
            page.cancel()
            _ = await page.result
        }
    }
}

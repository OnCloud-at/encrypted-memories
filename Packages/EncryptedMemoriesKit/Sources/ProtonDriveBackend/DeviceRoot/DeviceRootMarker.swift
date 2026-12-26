import CryptoKit
import DeviceRootCore
import Foundation
import PhotosCore

/// A signed child folder carries this name. The digest binds its claim to one container.
enum DeviceRootMarker {
    static let prefix = "em-root-v1-"
    /// A child of the app root with this prefix is a sign. A sign that a build does not know stops all its writes, so a
    /// later version can change the storage. Never give this prefix to a child that older versions may ignore.
    static let signPrefix = "em-"
    static let incarnationLength = 36
    static let rootName = "Encrypted Memories"

    private struct Context: Encodable {
        let version = 1
        let location: DeviceRootLocation
        let deviceUID: String
        let rootFolderUID: String
        let incarnation: String
    }

    static func name(for device: DeviceRootSDKListedDevice, incarnation: String) -> String? {
        guard validIncarnation(incarnation), !device.deviceUID.isEmpty,
            !device.rootFolderUID.isEmpty
        else { return nil }
        let context = Context(
            location: device.location, deviceUID: device.deviceUID,
            rootFolderUID: device.rootFolderUID, incarnation: incarnation)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let bytes = try? encoder.encode(context) else { return nil }
        let digest = SHA256.hash(data: bytes).lowercaseHexString
        return "\(prefix)\(incarnation)-\(digest)"
    }

    static func incarnation(
        from name: String?, for device: DeviceRootSDKListedDevice
    ) -> String? {
        guard let name, name.hasPrefix(prefix) else { return nil }
        let start = name.index(name.startIndex, offsetBy: prefix.count)
        let remaining = name[start...]
        guard remaining.count == incarnationLength + 1 + 64 else { return nil }
        let incarnation = String(remaining.prefix(incarnationLength))
        guard let expected = self.name(for: device, incarnation: incarnation), expected == name
        else { return nil }
        return incarnation
    }

    private static func validIncarnation(_ value: String) -> Bool {
        guard value.count == incarnationLength, let uuid = UUID(uuidString: value),
            uuid.uuidString.lowercased() == value
        else { return false }
        let characters = Array(value)
        return characters[14] == "4" && "89ab".contains(characters[19])
    }
}

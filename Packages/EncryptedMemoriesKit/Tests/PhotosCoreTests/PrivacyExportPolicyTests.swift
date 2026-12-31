import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

@testable import PhotosCore

final class PrivacyExportPolicyTests: XCTestCase {
    func testSingleExportWithUnsetPreferenceRemovesGPSAndKeepsOriginal() async throws {
        try await assertLocationCopy(drag: false, storedPreference: nil)
    }

    func testDragOutWithUnsetPreferenceRemovesGPSAndKeepsOriginal() async throws {
        try await assertLocationCopy(drag: true, storedPreference: nil)
    }

    func testArchiveWithUnsetPreferenceRemovesGPSAndKeepsLensAndOriginals() async throws {
        let defaults = UserDefaults.standard
        let key = AppSettingsKey.removeLocationWhenSharing
        let previous = defaults.object(forKey: key)
        defer {
            if let previous { defaults.set(previous, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        defaults.removeObject(forKey: key)
        XCTAssertNil(defaults.object(forKey: key))
        let directory = try makeDirectory()
        let archive = directory.appendingPathComponent("Export.zip")
        var originals: [URL] = []
        var bytes: [Data] = []
        var photos: [PhotoItem] = []
        for type in [UTType.jpeg, UTType.heic] {
            let ext = try XCTUnwrap(type.preferredFilenameExtension)
            let original = directory.appendingPathComponent("original.\(ext)")
            try makeGPSImage(at: original, type: type)
            originals.append(original)
            bytes.append(try Data(contentsOf: original))
            photos.append(
                PhotoItem(
                    uid: PhotoUID(volumeID: "test", nodeID: ext), captureTime: .now, mediaType: type.preferredMIMEType!)
            )
        }
        let provider = ArchiveGPSFileProvider(
            originals: Dictionary(uniqueKeysWithValues: zip(photos.map(\.uid), originals)))
        try await OriginalExportWriter.writeArchive(items: photos, to: archive, provider: provider) { _ in }
        let extracted = directory.appendingPathComponent("extracted", isDirectory: true)
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-q", archive.path, "-d", extracted.path]
        try unzip.run()
        unzip.waitUntilExit()
        XCTAssertEqual(unzip.terminationStatus, 0)
        XCTAssertEqual(
            Set(try FileManager.default.contentsOfDirectory(atPath: extracted.path)),
            Set(originals.map(\.lastPathComponent)))
        for (index, original) in originals.enumerated() {
            let output = extracted.appendingPathComponent(original.lastPathComponent)
            XCTAssertNil(gpsProperties(at: output))
            XCTAssertNil(iptcCity(at: output))
            XCTAssertEqual(lensModel(at: output), Self.lensModel)
            XCTAssertNotNil(gpsProperties(at: original))
            XCTAssertEqual(try Data(contentsOf: original), bytes[index])
        }
    }

    private struct ArchiveGPSFileProvider: OriginalFileProvider, PhotoMetadataProvider {
        let originals: [PhotoUID: URL]
        func writeOriginal(
            for uid: PhotoUID, to destination: URL, onProgress: @escaping @Sendable (Double) -> Void
        ) async throws {
            let original = try XCTUnwrap(originals[uid])
            try Data(contentsOf: original).write(to: destination)
            onProgress(1)
        }
        func metadata(for uid: PhotoUID) async throws -> PhotoMetadata {
            PhotoMetadata(filename: try XCTUnwrap(originals[uid]).lastPathComponent)
        }
    }

    func testSingleExportWithExplicitOptOutKeepsGPSAndOriginalBytes() async throws {
        try await assertLocationCopy(drag: false, storedPreference: false)
    }

    func testDragOutWithExplicitOptOutKeepsGPSAndOriginalBytes() async throws {
        try await assertLocationCopy(drag: true, storedPreference: false)
    }

    private func assertLocationCopy(drag: Bool, storedPreference: Bool?) async throws {
        let defaults = UserDefaults.standard
        let key = AppSettingsKey.removeLocationWhenSharing
        let previous = defaults.object(forKey: key)
        defer {
            if let previous { defaults.set(previous, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        if let storedPreference {
            defaults.set(storedPreference, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
            XCTAssertNil(defaults.object(forKey: key), "exercise the unset default, not an explicit opt-in")
        }

        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = directory.appendingPathComponent("original.jpg")
        try makeGPSImage(at: original)
        let originalBytes = try Data(contentsOf: original)
        let provider = GPSFileProvider(original: original)
        let photo = PhotoItem(
            uid: PhotoUID(volumeID: "test-volume", nodeID: "test-photo"), captureTime: .now, mediaType: "image/jpeg")
        let output: URL
        if drag {
            let stager = DragOutStager(
                fileProvider: provider, stagingDirectory: directory.appendingPathComponent("drag"), safetyMarginBytes: 0
            )
            let decision = await stager.beginPrefetch(items: [photo])
            XCTAssertTrue(decision.isAllowed)
            output = try await stager.awaitStaged(uid: photo.uid).get()
        } else {
            output = directory.appendingPathComponent("export.jpg")
            try await OriginalExportWriter.writeSingle(item: photo, to: output, provider: provider) { _ in }
        }

        if storedPreference == false {
            XCTAssertNotNil(gpsProperties(at: output))
            XCTAssertEqual(try Data(contentsOf: output), originalBytes)
        } else {
            XCTAssertNil(gpsProperties(at: output))
            XCTAssertNil(iptcCity(at: output))
            XCTAssertEqual(lensModel(at: output), Self.lensModel)
        }
        XCTAssertNotNil(gpsProperties(at: original))
        XCTAssertEqual(try Data(contentsOf: original), originalBytes)
    }

    private struct GPSFileProvider: OriginalFileProvider {
        let original: URL

        func writeOriginal(
            for uid: PhotoUID, to destination: URL, onProgress: @escaping @Sendable (Double) -> Void
        ) async throws {
            try Data(contentsOf: original).write(to: destination)
            onProgress(1)
        }
    }

    func testImageCopyDropsGPSWhileStoredOriginalKeepsIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // iPhone photos are HEIC; both formats must lose their location and keep everything else.
        for type in [UTType.jpeg, UTType.heic] {
            let ext = try XCTUnwrap(type.preferredFilenameExtension)
            let original = directory.appendingPathComponent("original.\(ext)")
            let shared = directory.appendingPathComponent("shared.\(ext)")
            try makeGPSImage(at: original, type: type)
            let originalBytes = try Data(contentsOf: original)

            try await LocationSanitizedCopy.write(from: original, to: shared)

            XCTAssertNotNil(gpsProperties(at: original), ext)
            XCTAssertNil(gpsProperties(at: shared), ext)
            XCTAssertNil(iptcCity(at: shared), ext)
            XCTAssertEqual(lensModel(at: shared), Self.lensModel, ext)
            XCTAssertEqual(try Data(contentsOf: original), originalBytes, ext)
        }
    }

    func testUnsupportedCopyFailsClosedWithoutWritingTheOriginal() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = directory.appendingPathComponent("unknown.bin")
        let shared = directory.appendingPathComponent("shared.bin")
        let bytes = Data("possible location metadata".utf8)
        try bytes.write(to: original)

        do {
            try await LocationSanitizedCopy.write(from: original, to: shared)
            XCTFail("Unknown formats must not leave the privacy gate with their bytes intact")
        } catch {
            XCTAssertFalse(FileManager.default.fileExists(atPath: shared.path))
            XCTAssertEqual(try Data(contentsOf: original), bytes)
        }
    }

    func testVideoCopyDropsLocationWhileStoredOriginalKeepsIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = directory.appendingPathComponent("original.mov")
        let shared = directory.appendingPathComponent("shared.mov")
        try await makeGPSVideo(at: original)
        let originalBytes = try Data(contentsOf: original)

        try await LocationSanitizedCopy.write(from: original, to: shared)

        let originalHasLocation = try await hasVideoLocation(at: original)
        let sharedHasLocation = try await hasVideoLocation(at: shared)
        XCTAssertTrue(originalHasLocation)
        XCTAssertFalse(sharedHasLocation)
        XCTAssertEqual(try Data(contentsOf: original), originalBytes)
    }

    /// A staged download has no media extension. The movie must still open, like the motion video of a Live Photo
    /// that the share sheet and the drag stage as `.download` files.
    func testStagedMovieWithoutMediaExtensionLosesItsLocationAndKeepsItsPairing() async throws {
        let directory = try makeDirectory()
        let movie = directory.appendingPathComponent("IMG_0001.mov")
        try await makeGPSVideo(at: movie)
        let staged = directory.appendingPathComponent(".staged.download")
        try FileManager.default.moveItem(at: movie, to: staged)

        let written = try await LocationSanitizedCopy.write(
            from: staged, to: directory.appendingPathComponent("IMG_0001.MOV"))

        XCTAssertEqual(written.lastPathComponent, "IMG_0001.MOV")
        let hasLocation = try await hasVideoLocation(at: written)
        let identifier = try await movieContentIdentifier(at: written)
        XCTAssertFalse(hasLocation)
        XCTAssertEqual(identifier, Self.livePhotoContentIdentifier)
    }

    /// A photo or movie without location leaves as its original bytes, whatever its format.
    func testCopiesWithoutLocationKeepTheOriginalBytes() async throws {
        let directory = try makeDirectory()
        let photo = directory.appendingPathComponent("plain.png")
        try makeImage(at: photo, type: .png, gps: false)
        let movie = directory.appendingPathComponent("plain.download")
        try await makeVideo(at: directory.appendingPathComponent("plain.mov"), location: false)
        try FileManager.default.moveItem(at: directory.appendingPathComponent("plain.mov"), to: movie)

        let sharedPhoto = try await LocationSanitizedCopy.write(
            from: photo, to: directory.appendingPathComponent("shared.png"))
        let sharedMovie = try await LocationSanitizedCopy.write(
            from: movie, to: directory.appendingPathComponent("shared.mov"))

        XCTAssertEqual(try Data(contentsOf: sharedPhoto), try Data(contentsOf: photo))
        XCTAssertEqual(try Data(contentsOf: sharedMovie), try Data(contentsOf: movie))
    }

    /// Every photo format that ImageIO writes keeps its format and loses its location.
    func testEveryWritablePhotoFormatLosesItsLocation() async throws {
        let directory = try makeDirectory()
        for type in [UTType.jpeg, .heic, .png, .tiff, UTType("public.avif")!] {
            let ext = try XCTUnwrap(type.preferredFilenameExtension)
            let original = directory.appendingPathComponent("original.\(ext)")
            try makeImage(at: original, type: type, gps: true)
            XCTAssertNotNil(gpsProperties(at: original), ext)

            let written = try await LocationSanitizedCopy.write(
                from: original, to: directory.appendingPathComponent("shared.\(ext)"))

            XCTAssertEqual(written.pathExtension, ext)
            XCTAssertNil(gpsProperties(at: written), ext)
        }

        // AVIF has no lossless copy, so its matte is rendered again.
        let matte = directory.appendingPathComponent("with-matte.avif")
        try makeMattePhoto(at: matte, type: UTType("public.avif")!)
        let written = try await LocationSanitizedCopy.write(
            from: matte, to: directory.appendingPathComponent("shared-matte.avif"))
        XCTAssertNil(gpsProperties(at: written))
        XCTAssertEqual(auxiliaryTypes(at: written), auxiliaryTypes(at: matte))
    }

    /// A photo format that ImageIO reads but cannot write, like RAW, DNG, or WebP, leaves as a JPEG without location.
    func testUnwritablePhotoFormatLeavesAsAJPEGWithoutLocation() async throws {
        let directory = try makeDirectory()
        let original = directory.appendingPathComponent("original.jpg")
        try makeGPSImage(at: original)

        let written = try await LocationSanitizedCopy.write(
            from: original, to: directory.appendingPathComponent("IMG_0001.dng"), writableImageTypes: [])

        XCTAssertEqual(written.lastPathComponent, "IMG_0001.jpg")
        XCTAssertNil(gpsProperties(at: written))
        XCTAssertNil(iptcCity(at: written))
        XCTAssertEqual(lensModel(at: written), Self.lensModel)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("IMG_0001.dng").path))
    }

    func testRemovingLocationNeverFlattensASpatialPhoto() async throws {
        let directory = try makeDirectory()
        let original = directory.appendingPathComponent("spatial.heic")
        try makeSpatialPhoto(at: original)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(original as CFURL, nil))
        XCTAssertNotNil(gpsProperties(at: original))
        XCTAssertEqual(auxiliaryTypes(at: original).count, 2)

        let shared = try await LocationSanitizedCopy.write(
            from: original, to: directory.appendingPathComponent("shared.heic"))
        let rendered = try LocationSanitizedCopy.render(
            source, as: UTType.heic.identifier as CFString, to: directory.appendingPathComponent("rendered.heic"),
            keeping: true)
        for url in [shared, rendered] {
            let copy = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            XCTAssertEqual(CGImageSourceGetCount(copy), 2)
            XCTAssertNil(gpsProperties(at: url))
            XCTAssertEqual(auxiliaryTypes(at: url), auxiliaryTypes(at: original))
            let properties = CGImageSourceCopyProperties(copy, nil) as? [CFString: Any]
            let groups = properties?[kCGImagePropertyGroups] as? [[CFString: Any]]
            XCTAssertEqual(groups?.first?[kCGImagePropertyGroupImageIndexRight] as? Int, 1)
            XCTAssertEqual(CGImageSourceGetPrimaryImageIndex(copy), 1)
        }
        // Rendering keeps the depth settings and drops the GPS fields that a depth map can carry.
        let copy = try XCTUnwrap(CGImageSourceCreateWithURL(rendered as CFURL, nil))
        let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(copy, 0, kCGImageAuxiliaryDataTypeDepth)
        let metadata = try XCTUnwrap((info as? [CFString: Any])?[kCGImageAuxiliaryDataInfoMetadata])
        let xmp = try XCTUnwrap(CGImageMetadataCreateXMPData(metadata as! CGImageMetadata, nil) as Data?)
        XCTAssertTrue(String(decoding: xmp, as: UTF8.self).contains("SimulatedAperture"))
        XCTAssertFalse(String(decoding: xmp, as: UTF8.self).contains("GPSLatitude"))

        do {
            _ = try await LocationSanitizedCopy.write(
                from: original, to: directory.appendingPathComponent("flat.dng"), writableImageTypes: [])
            XCTFail("A JPEG cannot keep both eyes")
        } catch is LocationSanitizedCopy.Failure {
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("flat.jpg").path))
        }

        // A copy that lost a part is no copy.
        for missing in [kCGImagePropertyGroups, kCGImagePropertyHEIFDictionary] {
            let incomplete = directory.appendingPathComponent("incomplete-\(missing).heic")
            try makeSpatialPhoto(at: incomplete, gps: false, omitting: missing)
            XCTAssertThrowsError(
                try LocationSanitizedCopy.verifyCopy(of: source, at: incomplete, keeping: true), "\(missing)")
        }
        // Neither is one that lists a type without handing out its data. ImageIO cannot read back auxiliary data that
        // it wrote with a foreign qualifier.
        let xml = """
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description xmlns:a="http://ns.apple.com/depthData/1.0/" xmlns:t="http://example.com/t/">
            <a:Quality rdf:parseType="Resource"><rdf:value>high</rdf:value><t:Note>1</t:Note></a:Quality>
            </rdf:Description></rdf:RDF></x:xmpmeta>
            """
        let unreadable = directory.appendingPathComponent("unreadable.heic")
        try makeSpatialPhoto(
            at: unreadable, gps: false,
            depthMetadata: try XCTUnwrap(CGImageMetadataCreateFromXMPData(Data(xml.utf8) as CFData)))
        XCTAssertEqual(auxiliaryTypes(at: unreadable), auxiliaryTypes(at: original))
        XCTAssertThrowsError(try LocationSanitizedCopy.verifyCopy(of: source, at: unreadable, keeping: true))

        // Without location nothing is rewritten, not even a photo that could not be rendered.
        let kept = try await LocationSanitizedCopy.write(
            from: unreadable, to: directory.appendingPathComponent("kept.heic"))
        XCTAssertEqual(try Data(contentsOf: kept), try Data(contentsOf: unreadable))
        let plain = try await LocationSanitizedCopy.write(
            from: unreadable, to: directory.appendingPathComponent("free.dng"), writableImageTypes: [])
        XCTAssertEqual(plain.lastPathComponent, "free.jpg")

        // Newer cameras list auxiliary types that ImageIO does not expose. Only the lossless copy keeps them.
        let styles = directory.appendingPathComponent("styles.heic")
        let matte = "urn:com:apple:photo:2019:aux:semanticskinmatte"
        try makeMattePhoto(at: styles, renaming: (matte, "tag:apple.com,2023:photo:aux:styledeltamap"))
        let lossless = try await LocationSanitizedCopy.write(
            from: styles, to: directory.appendingPathComponent("lossless.heic"))
        XCTAssertNil(gpsProperties(at: lossless))
        XCTAssertEqual(auxiliaryTypes(at: lossless), ["tag:apple.com,2023:photo:aux:styledeltamap"])
        let flat = try await LocationSanitizedCopy.write(
            from: styles, to: directory.appendingPathComponent("flat-matte.dng"), writableImageTypes: [])
        XCTAssertEqual(flat.lastPathComponent, "flat-matte.jpg")
        let listed = try XCTUnwrap(CGImageSourceCreateWithURL(styles as CFURL, nil))
        XCTAssertThrowsError(
            try LocationSanitizedCopy.render(
                listed, as: UTType.heic.identifier as CFString, to: directory.appendingPathComponent("r.heic"),
                keeping: true))
    }

    func testOutputNamesFollowTheFormatThatLeaves() {
        XCTAssertEqual(LocationSanitizedCopy.outputFilename(forOriginalName: "IMG_1.DNG"), "IMG_1.jpg")
        XCTAssertEqual(LocationSanitizedCopy.outputFilename(forOriginalName: "DSC_2.NEF"), "DSC_2.jpg")
        XCTAssertEqual(LocationSanitizedCopy.outputFilename(forOriginalName: "a.webp"), "a.jpg")
        XCTAssertEqual(LocationSanitizedCopy.outputFilename(forOriginalName: "IMG_3.HEIC"), "IMG_3.HEIC")
        XCTAssertEqual(LocationSanitizedCopy.outputFilename(forOriginalName: "clip.3gp"), "clip.mov")
        XCTAssertEqual(LocationSanitizedCopy.outputFilename(forOriginalName: "clip.mp4"), "clip.mp4")
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    /// A Live Photo pairs its still and its movie by this identifier; a copy without location must keep it.
    func testCopiesKeepTheLivePhotoPairingIdentifier() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let still = directory.appendingPathComponent("IMG_0001.heic")
        let movie = directory.appendingPathComponent("IMG_0001.mov")
        try makeGPSImage(at: still, type: .heic)
        try await makeGPSVideo(at: movie)
        let sharedStill = directory.appendingPathComponent("shared.heic")
        let sharedMovie = directory.appendingPathComponent("shared.mov")

        try await LocationSanitizedCopy.write(from: still, to: sharedStill)
        try await LocationSanitizedCopy.write(from: movie, to: sharedMovie)

        XCTAssertNil(gpsProperties(at: sharedStill))
        XCTAssertEqual(stillContentIdentifier(at: sharedStill), Self.livePhotoContentIdentifier)
        let sharedHasLocation = try await hasVideoLocation(at: sharedMovie)
        let sharedIdentifier = try await movieContentIdentifier(at: sharedMovie)
        XCTAssertFalse(sharedHasLocation)
        XCTAssertEqual(sharedIdentifier, Self.livePhotoContentIdentifier)
    }

    private static let livePhotoContentIdentifier = "6F1C1D2E-0000-4000-8000-00000000A11E"
    private static let lensModel = "Test lens"

    private func iptcCity(at url: URL) -> String? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let iptc = properties[kCGImagePropertyIPTCDictionary] as? [CFString: Any]
        else { return nil }
        return iptc[kCGImagePropertyIPTCCity] as? String
    }

    private func lensModel(at url: URL) -> String? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        else { return nil }
        return exif[kCGImagePropertyExifLensModel] as? String
    }

    private func stillContentIdentifier(at url: URL) -> String? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let apple = properties[kCGImagePropertyMakerAppleDictionary] as? [String: Any]
        else { return nil }
        return apple["17"] as? String
    }

    private func movieContentIdentifier(at url: URL) async throws -> String? {
        let metadata = try await AVURLAsset(url: url).load(.metadata)
        guard let item = metadata.first(where: { $0.identifier == .quickTimeMetadataContentIdentifier }) else {
            return nil
        }
        return try await item.load(.stringValue)
    }

    private func makeGPSImage(at url: URL, type: UTType = .jpeg) throws {
        try makeImage(at: url, type: type, gps: true)
        XCTAssertNotNil(gpsProperties(at: url))
        XCTAssertEqual(iptcCity(at: url), "Test City")
        XCTAssertEqual(stillContentIdentifier(at: url), Self.livePhotoContentIdentifier)
    }

    private func makeImage(at url: URL, type: UTType, gps withLocation: Bool) throws {
        let context = try XCTUnwrap(
            CGContext(
                data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        let gps: [CFString: Any] = [
            kCGImagePropertyGPSLatitude: 12.25,
            kCGImagePropertyGPSLatitudeRef: "N",
            kCGImagePropertyGPSLongitude: 45.5,
            kCGImagePropertyGPSLongitudeRef: "E",
        ]
        let apple: [String: Any] = ["17": Self.livePhotoContentIdentifier]
        var properties: [CFString: Any] = [
            kCGImagePropertyMakerAppleDictionary: apple,
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifLensModel: Self.lensModel],
        ]
        if withLocation {
            properties[kCGImagePropertyGPSDictionary] = gps
            properties[kCGImagePropertyIPTCDictionary] = [kCGImagePropertyIPTCCity: "Test City"]
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    private func makeSpatialPhoto(
        at url: URL, gps: Bool = true, omitting missing: CFString? = nil, depthMetadata: CGImageMetadata? = nil
    ) throws {
        let still = url.deletingLastPathComponent().appendingPathComponent("eye.jpg")
        try makeImage(at: still, type: .jpeg, gps: gps)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(still as CFURL, nil))
        let writer = try XCTUnwrap(
            CGImageDestinationCreateWithURL(url as CFURL, UTType.heic.identifier as CFString, 2, nil))
        for eye in 0...1 {
            let group: [CFString: Any] = [
                kCGImagePropertyGroupIndex: 0, kCGImagePropertyGroupType: kCGImagePropertyGroupTypeStereoPair,
                (eye == 0 ? kCGImagePropertyGroupImageIsLeftImage : kCGImagePropertyGroupImageIsRightImage): true,
                kCGImagePropertyGroupImageDisparityAdjustment: 100,
            ]
            let camera: [CFString: Any] = [
                kIIOMetadata_CameraExtrinsicsKey: [
                    kIIOCameraExtrinsics_Position: [0.064 * Double(eye), 0, 0],
                    kIIOCameraExtrinsics_Rotation: [1, 0, 0, 0, 1, 0, 0, 0, 1],
                ],
                kIIOMetadata_CameraModelKey: [
                    kIIOCameraModel_Intrinsics: [64, 0, 32, 0, 64, 32, 0, 0, 1],
                    kIIOCameraModel_ModelType: kIIOCameraModelType_SimplifiedPinhole,
                ] as [CFString: Any],
            ]
            var options: [CFString: Any] = [
                kCGImagePropertyGroups: group, kCGImagePropertyHEIFDictionary: camera,
            ]
            if eye == 1 { options[kCGImagePropertyPrimaryImage] = 1 }
            if let missing { options[missing] = nil }
            CGImageDestinationAddImageFromSource(writer, source, 0, options as CFDictionary)
            guard eye == 0 else { continue }
            let xml = """
                <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description xmlns:a="http://ns.apple.com/depthBlurEffect/1.0/" a:SimulatedAperture="4.5"
                    xmlns:exif="http://ns.adobe.com/exif/1.0/" exif:GPSLatitude="12,0N"/>
                </rdf:RDF></x:xmpmeta>
                """
            let depth = try XCTUnwrap(depthMetadata ?? CGImageMetadataCreateFromXMPData(Data(xml.utf8) as CFData))
            addAuxiliary(to: writer, kCGImageAuxiliaryDataTypeDepth, kCVPixelFormatType_DepthFloat16, 128, depth)
            addAuxiliary(
                to: writer, kCGImageAuxiliaryDataTypeHDRGainMap, kCVPixelFormatType_OneComponent8, 64,
                CGImageMetadataCreateMutable())
        }
        XCTAssertTrue(CGImageDestinationFinalize(writer))
    }

    private func addAuxiliary(
        to writer: CGImageDestination, _ kind: CFString, _ format: OSType, _ stride: Int, _ metadata: CGImageMetadata
    ) {
        let info: [CFString: Any] = [
            kCGImageAuxiliaryDataInfoData: Data(repeating: 60, count: stride * 64),
            kCGImageAuxiliaryDataInfoDataDescription: [
                kCGImagePropertyWidth: 64, kCGImagePropertyHeight: 64, kCGImagePropertyBytesPerRow: stride,
                kCGImagePropertyPixelFormat: Int(format),
            ],
            kCGImageAuxiliaryDataInfoMetadata: metadata,
        ]
        CGImageDestinationAddAuxiliaryDataInfo(writer, kind, info as CFDictionary)
    }

    private func auxiliaryTypes(at url: URL) -> Set<String> {
        let source = CGImageSourceCreateWithURL(url as CFURL, nil)
        let properties = source.flatMap { CGImageSourceCopyProperties($0, nil) as? [CFString: Any] }
        let contents = properties?[kCGImagePropertyFileContentsDictionary] as? [CFString: Any]
        let images = contents?[kCGImagePropertyImages] as? [[CFString: Any]]
        let entries = images?.flatMap { $0[kCGImagePropertyAuxiliaryData] as? [[CFString: Any]] ?? [] } ?? []
        return Set(entries.compactMap { $0[kCGImagePropertyAuxiliaryDataType] as? String })
    }

    /// Writes a picture with GPS and a skin matte. `renaming` replaces an identifier everywhere, such as the matte type.
    private func makeMattePhoto(
        at url: URL, type: UTType = .heic, renaming: (old: String, new: String)? = nil
    ) throws {
        let still = url.deletingLastPathComponent().appendingPathComponent("matte.jpg")
        try makeImage(at: still, type: .jpeg, gps: true)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(still as CFURL, nil))
        let writer = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImageFromSource(writer, source, 0, nil)
        addAuxiliary(
            to: writer, kCGImageAuxiliaryDataTypeSemanticSegmentationSkinMatte, kCVPixelFormatType_OneComponent8, 64,
            CGImageMetadataCreateMutable())
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        guard let renaming else { return }
        var bytes = try Data(contentsOf: url)
        let replacement = Data(renaming.new.utf8) + Data(count: renaming.old.utf8.count - renaming.new.utf8.count)
        while let range = bytes.range(of: Data(renaming.old.utf8)) { bytes.replaceSubrange(range, with: replacement) }
        try bytes.write(to: url)
    }

    private func gpsProperties(at url: URL) -> [CFString: Any]? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return nil }
        return properties[kCGImagePropertyGPSDictionary] as? [CFString: Any]
    }

    private func makeGPSVideo(at url: URL) async throws {
        try await makeVideo(at: url, location: true)
        let hasLocation = try await hasVideoLocation(at: url)
        XCTAssertTrue(hasLocation)
    }

    private func makeVideo(at url: URL, location withLocation: Bool) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let location = AVMutableMetadataItem()
        location.identifier = .quickTimeMetadataLocationISO6709
        location.value = "+12.2500+045.5000/" as NSString
        let pairing = AVMutableMetadataItem()
        pairing.identifier = .quickTimeMetadataContentIdentifier
        pairing.value = Self.livePhotoContentIdentifier as NSString
        writer.metadata = withLocation ? [location, pairing] : [pairing]

        let width = 16
        let height = 16
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
            ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let pool = try XCTUnwrap(adaptor.pixelBufferPool)
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer), kCVReturnSuccess)
        let frame = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(frame, [])
        if let base = CVPixelBufferGetBaseAddress(frame) {
            memset(base, 0, CVPixelBufferGetDataSize(frame))
        }
        CVPixelBufferUnlockBaseAddress(frame, [])
        XCTAssertTrue(adaptor.append(frame, withPresentationTime: .zero))
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }

    private func hasVideoLocation(at url: URL) async throws -> Bool {
        let metadata = try await AVURLAsset(url: url).load(.metadata)
        return metadata.contains { $0.identifier == .quickTimeMetadataLocationISO6709 }
    }
}

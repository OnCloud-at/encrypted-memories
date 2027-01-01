import AVFoundation
import Foundation
import PhotosCore
import ProtonAuth
import ProtonCoreCryptoDrivePatchedGoImplementation
import ProtonCoreCryptoGoInterface
import XCTest

@testable import ProtonDriveBackend

final class VideoResourceFailureTests: XCTestCase {
    @MainActor func testWhatAVFoundationReportsWhenAProtonVideoBlockLosesItsConnection() async throws {
        injectDefaultCryptoImplementation()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = LibraryRuntimeState(initial: LibraryRuntimeSnapshot(network: .undetermined))
        let connection = ConnectionLossWait(state: runtime)
        let session = DriveSession(
            session: ProtonSession(uid: "test", accessToken: "test", refreshToken: "test", keyPassword: "test"),
            store: SessionKeychainStore(service: "tests.video-connection.unused"), accountCacheDirectory: root,
            requestGovernor: ProtonRequestGovernor(connectionLoss: connection),
            urlProtocolClasses: [LostVideoBlockProtocol.self])
        let crypto = DriveCrypto(addressKeys: [], signers: [])
        let source = PhotoVideoStreamSource(session: session, crypto: crypto, shareID: "test")
        let key = try XCTUnwrap(CryptoGo.CryptoNewSessionKeyFromToken(Data(repeating: 3, count: 32), "aes256"))
        let uid = PhotoUID(volumeID: "test", nodeID: "video")
        let prepared = PreparedVideo(
            revision: MediaRevision(uid: uid, id: "revision"), totalSize: 64,
            contentTypeUTI: "com.apple.quicktime-movie",
            blocks: [
                VideoBlock(
                    index: 1, url: "https://video-block.invalid/block", token: nil, clearOffset: 0, clearSize: 64
                )
            ],
            sessionKey: key)
        let loader = ProtonVideoResourceLoader(
            prepared: prepared, source: source, crypto: crypto, admission: JoinedShutdownGate(),
            cache: VideoByteRangeCache(rootDirectory: root.appendingPathComponent("blocks")))
        let asset = AVURLAsset(url: try XCTUnwrap(URL(string: "protonvideo://test/video.mov")))
        asset.resourceLoader.setDelegate(loader, queue: DispatchQueue(label: "tests.video-connection"))
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        let probe = PlayerFailureProbe()
        let observer = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: nil
        ) { note in
            probe.record(note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError)
        }
        defer {
            NotificationCenter.default.removeObserver(observer)
            player.replaceCurrentItem(with: nil)
            loader.close()
        }
        let expectedToken = try XCTUnwrap(connection.restorationToken(for: uid))
        player.play()

        let terminal = try await pollUntil(timeout: .seconds(15)) {
            item.status == .failed || probe.receivedNotification
        }
        print("Video resource probe item.error=\(Self.chain(item.error as NSError?))")
        print("Video resource probe failedToEnd=\(probe.receivedNotification) error=\(Self.chain(probe.error))")
        XCTAssertTrue(terminal, "AVFoundation never reported a terminal failure")
        XCTAssertTrue(LostVideoBlockProtocol.receivedBlockRequest)
        let failure = try XCTUnwrap(loader.playbackInterruption)
        XCTAssertEqual(failure.uid, uid)
        XCTAssertEqual(failure.after, expectedToken)
        runtime.update { $0.network = .init(isReachable: false) }
        runtime.update { $0.network = .init() }
        let returned = await connection.waitForRestoration(after: failure.after)
        XCTAssertTrue(returned)
    }

    private static func chain(_ error: NSError?) -> [String] {
        var current = error
        var result: [String] = []
        for _ in 0..<5 {
            guard let error = current else { break }
            result.append("\(error.domain):\(error.code)")
            current = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return result
    }
}

private final class PlayerFailureProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var result: (received: Bool, error: NSError?) = (false, nil)
    var receivedNotification: Bool { lock.withLock { result.received } }
    var error: NSError? { lock.withLock { result.error } }
    func record(_ error: NSError?) { lock.withLock { result = (true, error) } }
}

private final class LostVideoBlockProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var requested = false
    static var receivedBlockRequest: Bool { lock.withLock { requested } }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "video-block.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.withLock { Self.requested = true }
        client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
    }
    override func stopLoading() {}
}

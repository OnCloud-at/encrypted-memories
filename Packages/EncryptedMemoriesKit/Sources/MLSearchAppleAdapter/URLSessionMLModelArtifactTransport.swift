import Foundation
import MLSearchCore
import PhotosCore

public enum MLArtifactTransportError: Error, Equatable, FailureClassifiable {
    case httpStatus(Int)
    case notHTTPS
    case invalidContentRange
    case rangeUnsupported
    case responseTooLarge
    case responseTooSmall
    case unexpectedResponseURL

    public var failureCause: FailureCause {
        switch self {
        case .httpStatus(404), .httpStatus(410): .sourceGone
        case .notHTTPS: .permanent
        default: .unknown
        }
    }
}

/// A foreground range may have to stop even when a new range is already eligible in the background.
private func policyInterruption(_ access: FaceRecognitionAccess?) -> any Error {
    if access?.isEnabled == true { return FaceTransferPause.policy }
    return CancellationError()
}

/// Resumable HTTPS transport for immutable model artifacts.
///
/// Transfers bounded ranges into an installer-owned partial file. A suspended app resumes at
/// the exact byte boundary without retaining a model-sized `Data` value in memory.
public struct URLSessionMLModelArtifactTransport: MLModelArtifactTransport {
    #if ENCRYPTED_MEMORIES_UPGRADE_TEST
        private static let chunkByteCount: Int64 = 8192
    #else
        private static let chunkByteCount: Int64 = 8 << 20
    #endif
    private let downloadClient: RangeDownloadClient
    private let runtimeState: LibraryRuntimeState
    private let automaticWork: (@Sendable () -> Bool)?
    private let access: FaceRecognitionAccess?

    public init(
        session: URLSession = MLModelNetworkSession.shared, runtimeState: LibraryRuntimeState = .shared,
        automaticWork: (@Sendable () -> Bool)? = nil
    ) {
        self.init(session: session, runtimeState: runtimeState, access: nil, automaticWork: automaticWork)
    }

    package init(
        session: URLSession = MLModelNetworkSession.shared, runtimeState: LibraryRuntimeState = .shared,
        access: FaceRecognitionAccess?, automaticWork: (@Sendable () -> Bool)?
    ) {
        self.access = access
        self.runtimeState = runtimeState
        self.automaticWork = automaticWork
        let configuration = session.configuration
        if automaticWork != nil {
            configuration.allowsConstrainedNetworkAccess = false
            configuration.allowsExpensiveNetworkAccess = false
        }
        self.downloadClient = RangeDownloadClient(configuration: configuration, automaticWork: automaticWork)
    }

    /// The configuration of the session that performs the downloads.
    var downloadConfiguration: URLSessionConfiguration { downloadClient.configuration }

    public func download(
        from url: URL,
        to destination: URL,
        expectedByteCount: Int64,
        progress: @escaping @Sendable (Int64, Int64?) async -> Void
    ) async throws {
        #if ENCRYPTED_MEMORIES_UPGRADE_TEST
            guard UpgradeTestProbe.isLoopback(url) else { throw MLArtifactTransportError.notHTTPS }
        #else
            guard url.scheme?.lowercased() == "https" else { throw MLArtifactTransportError.notHTTPS }
        #endif
        guard expectedByteCount > 0 else { throw MLArtifactTransportError.responseTooSmall }

        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        var offset = Self.fileSize(at: destination)
        if offset > expectedByteCount {
            try? fm.removeItem(at: destination)
            offset = 0
        }
        await progress(offset, expectedByteCount)

        while offset < expectedByteCount {
            try Task.checkCancellation()
            let end = min(expectedByteCount - 1, offset + Self.chunkByteCount - 1)
            var request = URLRequest(url: url)
            request.timeoutInterval = 120
            request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
            MLModelRequestIdentity.apply(to: &request)

            let (chunk, start) = (request, offset)
            let (temporaryURL, response) = try await ConnectionLossWait(state: runtimeState).read {
                if automaticWork?() == false { throw policyInterruption(access) }
                return try await downloadClient.download(
                    for: chunk, startingOffset: start, expectedByteCount: expectedByteCount,
                    rangeByteCount: end - start + 1, runtime: runtimeState, access: access, progress: progress)
            }
            defer { try? fm.removeItem(at: temporaryURL) }
            try Task.checkCancellation()
            if automaticWork?() == false { throw policyInterruption(access) }
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            guard MLModelRequestIdentity.isExactEndpoint(http.url, expected: url) else {
                throw MLArtifactTransportError.unexpectedResponseURL
            }

            switch http.statusCode {
            case 206:
                guard let range = Self.contentRange(http.value(forHTTPHeaderField: "Content-Range")),
                    range.start == offset,
                    range.end >= range.start,
                    range.total == expectedByteCount,
                    range.end < expectedByteCount,
                    range.end - range.start + 1 <= end - offset + 1
                else {
                    throw MLArtifactTransportError.invalidContentRange
                }
                let received = Self.fileSize(at: temporaryURL)
                guard received > 0,
                    received == range.end - range.start + 1,
                    Self.contentLength(http.value(forHTTPHeaderField: "Content-Length")) == nil
                        || Self.contentLength(http.value(forHTTPHeaderField: "Content-Length")) == received,
                    offset + received <= expectedByteCount
                else {
                    throw MLArtifactTransportError.invalidContentRange
                }
                try Self.append(temporaryURL, to: destination)
                offset += received
                #if ENCRYPTED_MEMORIES_UPGRADE_TEST
                    UpgradeTestProbe.checkpoint("model.partial")
                #endif

            case 200 where offset == 0:
                let received = Self.fileSize(at: temporaryURL)
                guard received > 0, received == expectedByteCount else {
                    throw received > expectedByteCount
                        ? MLArtifactTransportError.responseTooLarge
                        : MLArtifactTransportError.responseTooSmall
                }
                if let contentLength = Self.contentLength(http.value(forHTTPHeaderField: "Content-Length")),
                    contentLength != received
                {
                    throw MLArtifactTransportError.responseTooSmall
                }
                try? fm.removeItem(at: destination)
                try fm.moveItem(at: temporaryURL, to: destination)
                applyLocalFileProtection(to: destination)
                offset = received
            case 200:
                // Do not keep both a partial and a full fallback response. Discard the partial;
                // the next retry starts cleanly against a server without Range support.
                try? fm.removeItem(at: destination)
                throw MLArtifactTransportError.rangeUnsupported
            default:
                throw MLArtifactTransportError.httpStatus(http.statusCode)
            }
            applyLocalFileProtection(to: destination)
            await progress(offset, expectedByteCount)
        }
    }

    private static func append(_ source: URL, to destination: URL) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: destination.path) {
            fm.createFile(atPath: destination.path, contents: nil)
        }
        let input = try FileHandle(forReadingFrom: source)
        let output = try FileHandle(forWritingTo: destination)
        defer {
            try? input.close()
            try? output.close()
        }
        try output.seekToEnd()
        while let data = try input.read(upToCount: 1 << 20), !data.isEmpty {
            try output.write(contentsOf: data)
        }
    }

    private static func fileSize(at url: URL) -> Int64 {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return 0 }
        return (attributes[.size] as? NSNumber)?.int64Value ?? 0
    }

    private static func contentRange(_ value: String?) -> (start: Int64, end: Int64, total: Int64)? {
        guard let value, value.hasPrefix("bytes ") else { return nil }
        let components = value.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard components.count == 2,
            let dash = components[0].firstIndex(of: "-"),
            let start = Int64(components[0][..<dash]),
            let end = Int64(components[0][components[0].index(after: dash)...]),
            let total = Int64(components[1])
        else { return nil }
        return (start, end, total)
    }

    private static func contentLength(_ value: String?) -> Int64? {
        guard let value, let length = Int64(value), length >= 0 else { return nil }
        return length
    }

    /// Model weights are public, but user-selected downloads should remain unavailable before
    /// first unlock on devices that support file protection classes.
    private func applyLocalFileProtection(to url: URL) {
        #if os(iOS)
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: url.path
            )
        #endif
    }
}

/// Serializes progress callbacks for one range. URLSession's delegate queue is ordered, but the
/// shared Core callback is async; chaining tasks preserves monotonic delivery across that hop.
private final class RangeProgressReporter: @unchecked Sendable {
    private let lock = NSLock()
    private let startingOffset: Int64
    private let expectedByteCount: Int64
    private let progress: @Sendable (Int64, Int64?) async -> Void
    private var highestResponseByteCount: Int64 = -1
    private var tail = Task<Void, Never> {}

    init(
        startingOffset: Int64,
        expectedByteCount: Int64,
        progress: @escaping @Sendable (Int64, Int64?) async -> Void
    ) {
        self.startingOffset = startingOffset
        self.expectedByteCount = expectedByteCount
        self.progress = progress
    }

    func enqueue(responseByteCount: Int64) -> Task<Void, Never> {
        lock.withLock {
            let boundedResponseBytes = max(0, responseByteCount)
            guard boundedResponseBytes > highestResponseByteCount else { return tail }
            highestResponseByteCount = boundedResponseBytes
            let cumulativeBytes = min(expectedByteCount, startingOffset + boundedResponseBytes)
            let previous = tail
            let progress = self.progress
            tail = Task {
                await previous.value
                await progress(cumulativeBytes, expectedByteCount)
            }
            return tail
        }
    }
}

/// Tracks the task while Foundation converts a checked data response into a download.
private final class RangeTask: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask
    private var isStarted = false
    private var isCancelled = false

    private let access: FaceRecognitionAccess?

    init(_ task: URLSessionTask, access: FaceRecognitionAccess?) {
        self.task = task
        self.access = access
    }

    func start() {
        let refused: URLSessionTask? = lock.withLock {
            isStarted = true
            guard !isCancelled else { return task }
            if let access {
                if !access.start({ task.resume() }) { return task }
            } else {
                task.resume()
            }
            return nil
        }
        refused?.cancel()
    }

    func replace(with task: URLSessionTask) {
        let cancelled = lock.withLock {
            self.task = task
            return isCancelled
        }
        if cancelled { task.cancel() }
    }

    func cancel() {
        let task: URLSessionTask? = lock.withLock {
            isCancelled = true
            return isStarted ? self.task : nil
        }
        task?.cancel()
    }

    /// How a background range without a range answer ends.
    var refusal: any Error { access?.isEnabled == true ? FaceTransferPause.foreground : CancellationError() }

    var interruption: (any Error)? {
        lock.withLock { isCancelled } ? policyInterruption(access) : nil
    }
}

/// Owns the classic URLSession download-task bridge. Unlike the async convenience return value,
/// its download delegate receives periodic byte callbacks while Foundation writes to disk.
private final class RangeDownloadClient: @unchecked Sendable {
    private let delegate: RangeDownloadSessionDelegate
    private let session: URLSession

    init(configuration: URLSessionConfiguration, automaticWork: (@Sendable () -> Bool)?) {
        let delegate = RangeDownloadSessionDelegate(automaticWork: automaticWork)
        let queue = OperationQueue()
        queue.name = "EncryptedMemories.MLModelRangeDownload"
        queue.maxConcurrentOperationCount = 1
        self.delegate = delegate
        self.session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
    }

    var configuration: URLSessionConfiguration { session.configuration }

    deinit {
        session.invalidateAndCancel()
    }

    func download(
        for request: URLRequest,
        startingOffset: Int64,
        expectedByteCount: Int64,
        rangeByteCount: Int64,
        runtime: LibraryRuntimeState,
        access: FaceRecognitionAccess?,
        progress: @escaping @Sendable (Int64, Int64?) async -> Void
    ) async throws -> (URL, URLResponse) {
        try Task.checkCancellation()
        let snapshot = runtime.snapshot()
        guard LibraryResourcePolicy.lanes(for: .modelDownload, snapshot) > 0 else { throw policyInterruption(access) }
        let isBackground = snapshot.executionOpportunity >= .backgroundPermitted
        var request = request
        if isBackground {
            request.allowsCellularAccess = false
            request.allowsExpensiveNetworkAccess = false
            request.allowsConstrainedNetworkAccess = false
        }
        // Check the response before the system downloads a body for a background range.
        let task: URLSessionTask = isBackground ? session.dataTask(with: request) : session.downloadTask(with: request)
        task.delegate = RedirectRefusingTaskDelegate.shared
        let control = RangeTask(task, access: access)
        let watch = Task {
            for await snapshot in runtime.updates() {
                if LibraryResourcePolicy.lanes(for: .modelDownload, snapshot) == 0
                    || (!isBackground && snapshot.executionOpportunity >= .backgroundPermitted)
                {
                    control.cancel()
                    return
                }
            }
        }
        defer { watch.cancel() }
        let result: (URL, URLResponse) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.register(
                    task: task,
                    download: .init(
                        continuation: continuation,
                        reporter: .init(
                            startingOffset: startingOffset, expectedByteCount: expectedByteCount, progress: progress),
                        control: control, byteLimit: isBackground ? rangeByteCount : nil,
                        allowsFullResponse: startingOffset == 0 && expectedByteCount <= rangeByteCount)
                )
                control.start()
            }
        } onCancel: {
            control.cancel()
        }
        do {
            let current = runtime.snapshot()
            guard LibraryResourcePolicy.lanes(for: .modelDownload, current) > 0,
                isBackground || current.executionOpportunity < .backgroundPermitted
            else { throw policyInterruption(access) }
            if let error = control.interruption { throw error }
            return result
        } catch {
            try? FileManager.default.removeItem(at: result.0)
            throw error
        }
    }
}

private final class RangeDownloadSessionDelegate: NSObject, URLSessionDownloadDelegate, URLSessionDataDelegate,
    @unchecked Sendable
{
    private let automaticWork: (@Sendable () -> Bool)?
    init(automaticWork: (@Sendable () -> Bool)?) { self.automaticWork = automaticWork }

    final class PendingDownload: @unchecked Sendable {
        let continuation: CheckedContinuation<(URL, URLResponse), any Error>
        let reporter: RangeProgressReporter
        let control: RangeTask
        let byteLimit: Int64?
        let allowsFullResponse: Bool
        var downloadedURL: URL?
        var fileError: (any Error)?

        init(
            continuation: CheckedContinuation<(URL, URLResponse), any Error>,
            reporter: RangeProgressReporter,
            control: RangeTask,
            byteLimit: Int64?,
            allowsFullResponse: Bool
        ) {
            self.continuation = continuation
            self.reporter = reporter
            self.control = control
            self.byteLimit = byteLimit
            self.allowsFullResponse = allowsFullResponse
        }
    }

    private let lock = NSLock()
    private var pending: [Int: PendingDownload] = [:]

    func register(task: URLSessionTask, download: PendingDownload) {
        lock.withLock { pending[task.taskIdentifier] = download }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let download = lock.withLock({ pending[dataTask.taskIdentifier] }) else {
            return completionHandler(.cancel)
        }
        guard let http = response as? HTTPURLResponse else {
            download.fileError = URLError(.badServerResponse)
            return completionHandler(.cancel)
        }
        switch http.statusCode {
        case 206: break
        case 200 where download.allowsFullResponse: break
        case 200:
            // Leave any saved ranges for a foreground request.
            download.fileError = download.control.refusal
            return completionHandler(.cancel)
        default:
            download.fileError = MLArtifactTransportError.httpStatus(http.statusCode)
            return completionHandler(.cancel)
        }
        if let limit = download.byteLimit, response.expectedContentLength > limit {
            download.fileError = MLArtifactTransportError.responseTooLarge
            return completionHandler(.cancel)
        }
        completionHandler(.becomeDownload)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didBecome downloadTask: URLSessionDownloadTask
    ) {
        let download = lock.withLock {
            let download = pending.removeValue(forKey: dataTask.taskIdentifier)
            pending[downloadTask.taskIdentifier] = download
            return download
        }
        download?.control.replace(with: downloadTask)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let download = lock.withLock { pending[downloadTask.taskIdentifier] }
        if automaticWork?() == false {
            download?.control.cancel()
            return
        }
        if let limit = download?.byteLimit, totalBytesWritten > limit {
            download?.fileError = MLArtifactTransportError.responseTooLarge
            downloadTask.cancel()
            return
        }
        _ = download?.reporter.enqueue(responseByteCount: totalBytesWritten)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let download = lock.withLock({ pending[downloadTask.taskIdentifier] }) else { return }
        let ownedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("encryptedmemories-ml-range-\(UUID().uuidString)")
        do {
            try FileManager.default.moveItem(at: location, to: ownedURL)
            download.downloadedURL = ownedURL
        } catch {
            download.fileError = error
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: (any Error)?
    ) {
        guard let download = lock.withLock({ pending.removeValue(forKey: task.taskIdentifier) }) else { return }
        let finalReport = download.reporter.enqueue(responseByteCount: task.countOfBytesReceived)
        let response = task.response
        Task {
            await finalReport.value
            if let error = download.fileError ?? error {
                if let downloadedURL = download.downloadedURL {
                    try? FileManager.default.removeItem(at: downloadedURL)
                }
                if FailureCancellation.isCancellation(error) {
                    download.continuation.resume(throwing: download.control.interruption ?? CancellationError())
                } else {
                    download.continuation.resume(throwing: error)
                }
            } else if let downloadedURL = download.downloadedURL, let response {
                download.continuation.resume(returning: (downloadedURL, response))
            } else {
                download.continuation.resume(throwing: URLError(.unknown))
            }
        }
    }
}

/// Default catalogs use this session for the process lifetime; production never invalidates it.
/// Artifact transports copy its configuration into their owned download sessions.
/// Keep no URL cache; ephemeral cookies and credentials remain in memory only.
public enum MLModelNetworkSession {
    public static let shared: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()
}

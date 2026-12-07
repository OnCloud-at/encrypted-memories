#if os(macOS) && DEBUG
    import CryptoKit
    import Foundation
    import MediaByteCache
    import MediaFeedCore
    import PhotosCore
    import XCTest

    private enum SummaryCase: String, CaseIterable {
        case batch, item, unreported, withheld, timeout, partial, disk, skipped, late, disabled

        var errorText: String? {
            switch self {
            case .batch: "thumbnail batch failed"
            case .item: "thumbnail refused"
            case .unreported: "thumbnail batch missing"
            case .withheld: "thumbnail withheld"
            case .timeout: "thumbnail batch timed out"
            case .partial: "thumbnail refused"
            case .disk: "thumbnail refused"
            case .skipped: "thumbnail batch missing"
            case .late: "thumbnail batch missing"
            case .disabled: nil
            }
        }
    }

    /// Holds the crawl before the wrapped loader returns.
    private actor HoldingLoader: ThumbnailBatchLoader {
        let loader: any ThumbnailBatchLoader
        let runtime: LibraryRuntimeState
        private(set) var requests = 0

        init(loader: any ThumbnailBatchLoader, runtime: LibraryRuntimeState) {
            self.loader = loader
            self.runtime = runtime
        }

        func loadThumbnails(
            for uids: [PhotoUID], onLoaded: @Sendable @escaping (PhotoUID, Data) -> Void
        ) async -> ThumbnailBatchLoadResult {
            requests += 1
            runtime.update { $0.executionOpportunity = .suspended }
            return await loader.loadThumbnails(for: uids, onLoaded: onLoaded)
        }
    }

    final class ThumbnailPrefetchSummaryTests: XCTestCase {
        private static let scenarioKey = "THUMBNAIL_SUMMARY_CHILD_SCENARIO"
        private static let rootKey = "THUMBNAIL_SUMMARY_CHILD_ROOT"
        private static let outputKey = "THUMBNAIL_SUMMARY_CHILD_OUTPUT"

        /// Selected by the parent in its own process. The ordinary suite leaves this child idle.
        func testSummaryChild() async throws {
            guard let name = ProcessInfo.processInfo.environment[Self.scenarioKey] else { return }
            let scenario = try XCTUnwrap(SummaryCase(rawValue: name))
            let root = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment[Self.rootKey]))
            let isTimeout = scenario == .timeout || scenario == .late
            let runtime = LibraryRuntimeState(
                initial: LibraryRuntimeSnapshot(executionOpportunity: isTimeout ? .suspended : .foregroundActive))
            let clock = MutableClock(Date(timeIntervalSince1970: 10_000))
            let cache = ThumbnailCache(namespace: "summary-child", rootDirectory: root, runtimeState: runtime)
            cache.configure(accountUID: "summary", key: SymmetricKey(size: .bits256))
            let uids = (0..<4).map { PhotoUID(volumeID: "summary", nodeID: "\(name)-\($0)") }
            let body: any ThumbnailBatchLoader
            var disabledLoader: ControlledLateLoader?
            var lateLoader: ControlledLateLoader?
            switch scenario {
            case .batch:
                body = RecordingLoader(batchError: "batch-error")
            case .item, .skipped:
                body = RecordingLoader(itemErrors: Dictionary(uniqueKeysWithValues: uids.map { ($0, "item-error") }))
            case .unreported:
                body = RecordingLoader(failAll: true)
            case .withheld:
                body = RecordingLoader(withheldOnce: Set(uids))
            case .timeout:
                body = CancellationAwareLoader(delay: .seconds(60))
            case .disk:
                let png = makePNGData(width: 8, height: 8)
                cache.storeToDisk(png, for: uids[0])
                cache.storeToDisk(png, for: uids[1])
                body = RecordingLoader(itemErrors: [uids[2]: "item-error", uids[3]: "item-error"])
            case .late:
                let png = makePNGData(width: 8, height: 8)
                let controlled = ControlledLateLoader(
                    payloads: Dictionary(uniqueKeysWithValues: uids.map { ($0, png) }))
                lateLoader = controlled
                body = controlled
            case .disabled:
                let controlled = ControlledLateLoader(payloads: [:])
                disabledLoader = controlled
                body = controlled
            case .partial:
                let png = makePNGData(width: 8, height: 8)
                body = RecordingLoader(
                    payloads: [uids[0]: png, uids[1]: png],
                    itemErrors: [uids[2]: "item-error", uids[3]: "item-error"])
            }
            let loader = HoldingLoader(loader: body, runtime: runtime)
            let feed = ThumbnailFeedCore(
                cache: cache, loader: loader,
                configuration: ThumbnailFeedCoreConfiguration(
                    downloadConcurrencyLimit: 1, batchSize: 4, crawlBackoffSeconds: 0,
                    downloadTimeoutSeconds: isTimeout ? 0.1 : 30),
                diagnostics: PhotoDiagnostics(), clock: { clock.read() }
            )
            await feed.startPrefetch(uids)
            if isTimeout {
                try await ThumbnailFeedCoreTests.waitForCrawl(feed)
                _ = await feed.replaceVisiblePriorityDemand(uids)
            }
            if let disabledLoader {
                let started = await ThumbnailFeedCoreTests.waitForLeaseTest { await disabledLoader.isWaiting() }
                XCTAssertTrue(started)
                await feed.setPrefetchEnabled(false)
                await disabledLoader.release()
            }
            if let lateLoader {
                let cancelled = await ThumbnailFeedCoreTests.waitForLeaseTest { await lateLoader.cancellations() == 1 }
                XCTAssertTrue(cancelled)
                let outputURL = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment[Self.outputKey]))
                // This child owns its output file. Observe the real timeout summary before allowing late bytes.
                let summarized = await ThumbnailFeedCoreTests.waitForLeaseTest {
                    fflush(nil)
                    let text = (try? String(contentsOf: outputURL, encoding: .utf8)) ?? ""
                    return text.split(separator: "\n").contains {
                        $0.hasPrefix("[ThumbPrefetch] ") && $0.contains("failedTimeout=4")
                    }
                }
                XCTAssertTrue(summarized, "late: timeout summary must precede loader release")
                await lateLoader.release()
            }
            if scenario == .disabled {
                // Disabled prefetch makes waitForCrawl return immediately; stop and join the retired worker.
                await feed.stopPrefetchAndWait()
            } else {
                try await ThumbnailFeedCoreTests.waitForCrawl(feed)
            }
            if scenario == .late {
                XCTAssertTrue(uids.allSatisfy { cache.hasUsableDiskData($0) }, "late bytes were persisted")
            }
            if scenario == .skipped || scenario == .late {
                clock.advance(2)
                let queued = scenario == .skipped ? uids : []
                _ = await feed.replaceVisiblePriorityDemand(
                    queued + [PhotoUID(volumeID: "summary", nodeID: "sentinel")])
                try await ThumbnailFeedCoreTests.waitForCrawl(feed)
            }
            let requests = await loader.requests
            XCTAssertEqual(requests, scenario == .skipped || scenario == .late ? 2 : 1)
            await feed.stopPrefetchAndWait()
        }
    }
#endif

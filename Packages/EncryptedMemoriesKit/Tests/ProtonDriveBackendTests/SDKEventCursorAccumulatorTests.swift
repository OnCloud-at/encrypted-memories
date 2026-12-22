import Foundation
import PhotosCore
import ProtonDriveSDK
import Testing
import UploadCore

@testable import ProtonDriveBackend

@Suite("SDK event cursor adaptation")
struct SDKEventCursorAccumulatorTests {
    @Test func nilCursorIsSeededByCursorAdvancedEvent() throws {
        let accumulator = SDKEventCursorAccumulator(cursor: nil)

        accumulator.receive(.success(SDKDriveEvent(eventId: "event-7", kind: .cursorAdvanced)))

        #expect(
            try accumulator.result()
                == SDKEventCursorResult(
                    cursor: "event-7",
                    requiresAuthoritativeRefresh: false,
                    scopeAccessLost: false
                ))
    }

    @Test func emptyResumedEnumerationKeepsInputCursor() throws {
        let accumulator = SDKEventCursorAccumulator(cursor: "event-7")

        #expect(try accumulator.result().cursor == "event-7")
    }

    @Test func streamedEventsRetainOnlyLatestCursor() throws {
        let accumulator = SDKEventCursorAccumulator(cursor: "event-7")
        let uid = SDKNodeUid(volumeID: "volume", nodeID: "node")

        accumulator.receive(
            .success(
                SDKDriveEvent(
                    eventId: "event-8",
                    kind: .nodeUpdated(
                        nodeUid: uid,
                        parentNodeUid: nil,
                        isTrashed: false,
                        isShared: false
                    )
                )))
        accumulator.receive(.success(SDKDriveEvent(eventId: "event-9", kind: .sharedWithMeUpdated)))
        accumulator.receive(
            .success(
                SDKDriveEvent(
                    eventId: "event-10",
                    kind: .nodeDeleted(nodeUid: uid, parentNodeUid: nil)
                )))

        #expect(try accumulator.result().cursor == "event-10")
    }

    @Test func continuityLossKeepsLastCommittableCursorAndForcesFullInventory() throws {
        let accumulator = SDKEventCursorAccumulator(cursor: "event-7")

        accumulator.receive(.success(SDKDriveEvent(eventId: "event-12", kind: .continuityLost)))

        #expect(
            try accumulator.result()
                == SDKEventCursorResult(
                    cursor: "event-7",
                    requiresAuthoritativeRefresh: true,
                    scopeAccessLost: false
                ))
    }

    @Test func callbacksAfterContinuityLossCannotAdvanceTheCommittableCursor() throws {
        let accumulator = SDKEventCursorAccumulator(cursor: "event-7")

        accumulator.receive(.success(SDKDriveEvent(eventId: "event-8", kind: .continuityLost)))
        accumulator.receive(.success(SDKDriveEvent(eventId: "event-9", kind: .cursorAdvanced)))

        #expect(
            try accumulator.result()
                == SDKEventCursorResult(
                    cursor: "event-7",
                    requiresAuthoritativeRefresh: true,
                    scopeAccessLost: false
                ))
    }

    @Test func callbackFailureCannotEraseAnObservedHistoryReset() throws {
        let accumulator = SDKEventCursorAccumulator(cursor: "event-7")
        accumulator.receive(.success(SDKDriveEvent(eventId: "event-8", kind: .continuityLost)))
        accumulator.receive(.failure(URLError(.cancelled)))
        let result = try accumulator.result()
        #expect(result.requiresAuthoritativeRefresh)
        #expect(result.cursor == "event-7")
    }

    @Test func continuityLossWithoutASeedDoesNotInventACommittableCursor() throws {
        let accumulator = SDKEventCursorAccumulator(cursor: nil)

        accumulator.receive(.success(SDKDriveEvent(eventId: "event-12", kind: .continuityLost)))

        #expect(
            try accumulator.result()
                == SDKEventCursorResult(
                    cursor: nil,
                    requiresAuthoritativeRefresh: true,
                    scopeAccessLost: false
                ))
    }

    /// A lost scope fails the read and commits no cursor, also after a history reset, so the monitor retries it later.
    @Test func scopeAccessLossFailsTheReadSoItIsRetried() {
        let accumulator = SDKEventCursorAccumulator(cursor: "event-7")

        accumulator.receive(.success(SDKDriveEvent(eventId: "event-8", kind: .continuityLost)))
        accumulator.receive(.success(SDKDriveEvent(eventId: "event-8", kind: .scopeAccessLost)))
        accumulator.receive(.success(SDKDriveEvent(eventId: "event-9", kind: .cursorAdvanced)))

        #expect(throws: SDKEventCursorError.scopeAccessLost) { try accumulator.result() }
    }

    @Test func callbackFailureRejectsPartialCursor() {
        struct ExpectedFailure: Error {}
        let accumulator = SDKEventCursorAccumulator(cursor: "event-7")

        accumulator.receive(.success(SDKDriveEvent(eventId: "event-8", kind: .cursorAdvanced)))
        accumulator.receive(.failure(ExpectedFailure()))
        accumulator.receive(.success(SDKDriveEvent(eventId: "event-9", kind: .cursorAdvanced)))

        #expect(throws: ExpectedFailure.self) {
            try accumulator.result()
        }
    }

    @Test func missingSeedCursorFailsClosed() {
        let accumulator = SDKEventCursorAccumulator(cursor: nil)

        #expect(throws: SDKEventCursorError.self) {
            try accumulator.result()
        }
    }
}

@Suite("SDK upload file-system error policy")
struct SDKUploadFileSystemErrorPolicyTests {
    @Test func notFoundUsesExistingSourceMissingDomain() {
        let mapped = ProtonFailureClassifier.uploadFileSystemError(.notFound, filename: "photo.heic")

        #expect(mapped as? UploadCore.UploadError == .fileMissing("photo.heic"))
    }

    @Test func permissionDeniedUsesExistingPermissionDomain() {
        let mapped = ProtonFailureClassifier.uploadFileSystemError(.permissionDenied, filename: "photo.heic")

        #expect(mapped as? UploadCore.UploadError == .permissionDenied("photo.heic"))
    }

    @Test func outOfSpaceUsesDurableDeviceStoragePressureDomain() {
        let mapped = ProtonFailureClassifier.uploadFileSystemError(.outOfSpace, filename: "video.mov")

        #expect(mapped as? BackupTempFileStore.BackupTempFileError == .diskBudgetExceeded)
    }

    @Test func fullDeviceDuringAnOriginalDownloadReadsAsOutOfSpace() {
        let sdkFailure = URLError(.cannotWriteToFile)
        let full = DriveSDKBridge.originalTransferError(sdkFailure, fileSystemCode: .outOfSpace)
        #expect(DeviceStorage.isOutOfSpace(full))
        let denied = DriveSDKBridge.originalTransferError(sdkFailure, fileSystemCode: .permissionDenied)
        #expect(!DeviceStorage.isOutOfSpace(denied))
        #expect(!DeviceStorage.isOutOfSpace(DriveSDKBridge.originalTransferError(from: sdkFailure)))
    }

    @Test func unknownFileSystemCodeKeepsGenericFallbackAvailable() {
        #expect(ProtonFailureClassifier.uploadFileSystemError(.unknown, filename: "photo.heic") == nil)
    }
}

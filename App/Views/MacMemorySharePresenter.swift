import AppKit
import MemoriesFeature
import Observation
import PhotosCore
import PrivacyFeature

/// A card action prepares one export, then presents AppKit's picker for the available originals.
@MainActor
@Observable
final class MacMemorySharePresenter: NSObject, @MainActor NSSharingServicePickerDelegate {
    private(set) var isPreparing = false
    private let exporter = TemporaryOriginalExporter()
    private var request: Request?

    @MainActor
    private final class Request {
        weak var anchor: NSView?
        weak var window: NSWindow?
        let isCurrent: @MainActor () -> Bool
        let isMenuVisible: @MainActor () -> Bool
        var task: Task<Void, Never>?
        var stagedURLs: [URL] = []
        var alert: NSAlert?
        var picker: NSSharingServicePicker?
        var lockObservation: ProtectedScopeObservation?
        var windowObservations: [NSObjectProtocol] = []

        init(
            anchor: NSView, window: NSWindow, isCurrent: @escaping @MainActor () -> Bool,
            isMenuVisible: @escaping @MainActor () -> Bool
        ) {
            self.anchor = anchor
            self.window = window
            self.isCurrent = isCurrent
            self.isMenuVisible = isMenuVisible
        }

        func canPresent(requiresKeyWindow: Bool = true) -> Bool {
            guard let window, anchor?.window === window, window.isVisible, !window.isMiniaturized,
                NSApp.isActive, NSApp.modalWindow == nil, isCurrent()
            else { return false }
            if let alert, window.attachedSheet === alert.window { return true }
            return window.attachedSheet == nil && (!requiresKeyWindow || window.isKeyWindow)
        }
    }

    func action(
        for selection: OnThisDayShareSelection, at anchor: NSView,
        backend: any OriginalFileProvider & PhotoMetadataProvider, gate: AccessGate,
        isCurrentWindow: @escaping @MainActor () -> Bool,
        isMenuVisible: @escaping @MainActor () -> Bool
    ) -> (@MainActor () -> Void)? {
        guard request == nil, let window = anchor.window, selection.isCurrent, isCurrentWindow(),
            let stillAdmitted = gate.continuedAdmission(of: .app)
        else { return nil }

        return { [weak self, weak anchor, weak window] in
            guard let self, request == nil, let anchor, let window else { return }
            let request = Request(
                anchor: anchor, window: window,
                isCurrent: { selection.isCurrent && stillAdmitted() && isCurrentWindow() },
                isMenuVisible: isMenuVisible)
            guard request.canPresent(requiresKeyWindow: false) else { return }
            if !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
            guard request.canPresent() else { return }
            self.request = request
            observeAvailability(of: request, in: window, gate: gate)
            withObservationTracking {
                _ = selection.isRevoked
            } onChange: { [weak self, weak request] in
                Task { @MainActor in
                    guard let self, let request, self.request === request else { return }
                    self.cancel()
                }
            }
            prepare(selection, backend: backend, for: request)
        }
    }

    private func observeAvailability(of request: Request, in window: NSWindow, gate: AccessGate) {
        request.lockObservation = ProtectedScopeObservation(gate: gate) { [weak self] in self?.cancelIfUnavailable() }
        let center = NotificationCenter.default
        request.windowObservations = [
            center.addObserver(forName: MacAppProtection.willSuspendWindow, object: window, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.cancel() }
            },
            center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.request?.alert == nil, self.request?.picker == nil else { return }
                    self.cancel()
                }
            },
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: NSApp, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.cancel() }
            },
        ]
    }

    private func prepare(
        _ selection: OnThisDayShareSelection, backend: any OriginalFileProvider & PhotoMetadataProvider,
        for request: Request
    ) {
        let exporter = exporter
        let items = OutboundMedia.files(for: [selection.item]).map(\.item)
        isPreparing = true
        request.task = Task { [weak self, weak request] in
            let result = await exporter.exportOriginals(items, backend: backend)
            guard let self, let request, self.request === request else {
                exporter.cleanup(result.urls)
                return
            }
            isPreparing = false
            request.task = nil
            let urlsByUID = Dictionary(uniqueKeysWithValues: result.files.map { ($0.uid, $0.url) })
            request.stagedURLs = items.compactMap { urlsByUID[$0.uid] }
            guard request.canPresent(), !request.isMenuVisible() else {
                cancel()
                return
            }

            let failed = result.failed + selection.missingComponents
            if failed > 0 {
                offerAvailableFiles(for: request, failed: failed, ranOutOfSpace: result.ranOutOfSpace)
            } else {
                showPicker(for: request)
            }
        }
    }

    private func offerAvailableFiles(for request: Request, failed: Int, ranOutOfSpace: Bool) {
        guard let window = request.window else {
            cancel()
            return
        }
        let hasFiles = !request.stagedURLs.isEmpty
        let alert = NSAlert()
        request.alert = alert
        if hasFiles {
            alert.messageText = L10n.string("selection.share_partial_title")
            alert.informativeText =
                ranOutOfSpace
                ? L10n.string("selection.share_partial_space \(failed)")
                : L10n.string("selection.share_partial_message \(failed)")
            alert.addButton(withTitle: L10n.string("selection.share_partial_proceed"))
            alert.addButton(withTitle: L10n.string("action.cancel"))
        } else {
            alert.messageText = String(localized: "export.failed_title")
            alert.informativeText =
                ranOutOfSpace ? L10n.string("selection.share_failed_space") : L10n.string("selection.share_failed")
            alert.addButton(withTitle: L10n.string("action.ok"))
        }
        alert.beginSheetModal(for: window) { [weak self, weak request] response in
            guard let self, let request, self.request === request else { return }
            request.alert = nil
            guard response == .alertFirstButtonReturn, hasFiles else {
                cancel()
                return
            }
            Task { @MainActor [weak self, weak request] in
                guard let self, let request, self.request === request else { return }
                showPicker(for: request)
            }
        }
    }

    private func showPicker(for request: Request) {
        guard request.canPresent(), !request.isMenuVisible(), let anchor = request.anchor else {
            cancel()
            return
        }
        let picker = makePicker(for: request)
        picker.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
    }

    private func makePicker(for request: Request) -> NSSharingServicePicker {
        // AppKit can read these files as soon as the picker receives them. From that point the
        // existing cold-launch purge owns cleanup, since a callback cannot prove a receiver is done.
        let urls = request.stagedURLs
        request.stagedURLs = []
        let picker = NSSharingServicePicker(items: urls)
        picker.delegate = self
        request.picker = picker
        return picker
    }

    #if DEBUG
        // Exercise the real picker callback and file ownership without presenting a system share menu.
        func preparePickerForTesting(urls: [URL], anchor: NSView, window: NSWindow) -> NSSharingServicePicker {
            let request = Request(anchor: anchor, window: window, isCurrent: { true }, isMenuVisible: { false })
            request.stagedURLs = urls
            self.request = request
            return makePicker(for: request)
        }
    #endif

    func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker, didChoose service: NSSharingService?) {
        guard let request, request.picker === sharingServicePicker else { return }
        request.picker = nil
        cancel()
    }

    func cancelIfUnavailable() {
        if let request, !request.canPresent() { cancel() }
    }

    func competingPopoverDidOpen() {
        if request?.picker == nil { cancel() }
    }

    func cancel() {
        guard let request else { return }
        self.request = nil
        isPreparing = false
        request.task?.cancel()
        exporter.cleanup(request.stagedURLs)
        request.lockObservation?.invalidate()
        for observer in request.windowObservations { NotificationCenter.default.removeObserver(observer) }
        if let alert = request.alert, let window = request.window, window.attachedSheet === alert.window {
            window.endSheet(alert.window, returnCode: .cancel)
        }
        request.picker?.close()
    }

    isolated deinit { cancel() }
}

import AppKit
import DesignSystemCore
import SwiftUI

/// AppKit owns the Settings toolbar so account changes do not leave stale SwiftUI tab items.
struct MacSettingsTabs: NSViewControllerRepresentable {
    static let width: CGFloat = 660

    let areas: [SettingsArea]
    @Binding var selectedArea: SettingsArea
    let content: (SettingsArea) -> AnyView
    let onHeight: (CGFloat) -> Void

    func makeNSViewController(context: Context) -> SettingsTabController {
        let controller = SettingsTabController()
        controller.tabStyle = .toolbar
        controller.transitionOptions = []
        controller.canPropagateSelectedChildViewControllerTitle = false
        updateNSViewController(controller, context: context)
        return controller
    }

    func updateNSViewController(_ controller: SettingsTabController, context: Context) {
        controller.isUpdating = true
        defer { controller.isUpdating = false }
        controller.onSelection = { selectedArea = $0 }
        controller.onHeight = onHeight
        for item in controller.tabViewItems where !areas.contains(where: { $0.rawValue == item.identifier as? String })
        {
            controller.removeTabViewItem(item)
        }

        for (index, area) in areas.enumerated() {
            let root = content(area).environment(\.self, context.environment)
            if let item = controller.tabViewItems.first(where: { $0.identifier as? String == area.rawValue }),
                let pane = item.viewController as? SettingsPaneController
            {
                pane.setContent(AnyView(root))
            } else {
                let pane = SettingsPaneController()
                pane.onHeight = { [weak controller] in controller?.reportHeight() }
                pane.setContent(AnyView(root))
                let item = NSTabViewItem(viewController: pane)
                item.identifier = area.rawValue
                item.label = area.title
                item.image = NSImage(systemSymbolName: area.symbol, accessibilityDescription: area.title)
                item.toolTip = area.title
                controller.insertTabViewItem(item, at: index)
            }
        }
        let index = areas.firstIndex(of: selectedArea) ?? 0
        if controller.selectedTabViewItemIndex != index {
            controller.selectedTabViewItemIndex = index
            controller.selectedPane?.measure()
        }
        controller.reportHeight()
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize, nsViewController: SettingsTabController, context: Context
    ) -> CGSize? {
        nsViewController.paneHeight.map { CGSize(width: Self.width, height: proposal.height ?? $0) }
    }
}

final class SettingsTabController: NSTabViewController {
    var isUpdating = false
    var onSelection: ((SettingsArea) -> Void)?
    var onHeight: ((CGFloat) -> Void)?
    private var pendingReport = false
    private var reportedHeight: CGFloat?

    fileprivate var selectedPane: SettingsPaneController? {
        tabView.selectedTabViewItem?.viewController as? SettingsPaneController
    }

    var paneHeight: CGFloat? { selectedPane?.fittedHeight }

    private static let windowChanges: [Notification.Name] = [
        NSWindow.didMoveNotification, NSWindow.didChangeScreenNotification,
    ]

    override func viewDidAppear() {
        super.viewDidAppear()
        guard let window = view.window else { return }
        for change in Self.windowChanges {
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowGeometryChanged), name: change, object: window)
        }
        windowGeometryChanged()
    }

    override func viewWillDisappear() {
        for change in Self.windowChanges {
            NotificationCenter.default.removeObserver(self, name: change, object: view.window)
        }
        super.viewWillDisappear()
    }

    @objc private func windowGeometryChanged() {
        selectedPane?.keepMinimumVisible()
        reportHeight()
    }

    override func tabView(_ tabView: NSTabView, didSelect item: NSTabViewItem?) {
        super.tabView(tabView, didSelect: item)
        guard !isUpdating, let rawID = item?.identifier as? String, let area = SettingsArea(rawValue: rawID) else {
            return
        }
        selectedPane?.measure()
        reportHeight(selection: area)
    }

    func reportHeight(selection: SettingsArea? = nil) {
        if selection == nil, pendingReport { return }
        guard selection != nil || paneHeight != reportedHeight else { return }
        pendingReport = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.pendingReport = false
            if let selection, self.tabView.selectedTabViewItem?.identifier as? String == selection.rawValue {
                self.onSelection?(selection)
            }
            self.selectedPane?.keepMinimumVisible()
            if let height = self.paneHeight, height != self.reportedHeight {
                self.reportedHeight = height
                self.onHeight?(height)
            }
        }
    }
}

/// Keep each form at its natural size. The native clip view uncovers it as the window grows
/// and allows scrolling when the screen is shorter than the form.
private final class SettingsPaneController: NSViewController {
    private static let minimumScrollHeight: CGFloat = 220

    var onHeight: (() -> Void)?
    private let host = NSHostingController(rootView: AnyView(EmptyView()))
    private let scroll = NSScrollView()
    private var contentHeight: CGFloat = 0

    private var screenGeometry: (screen: CGRect, chrome: CGFloat, minimum: CGFloat)? {
        let window = view.window
        let chrome = window.map { $0.frame.height - $0.contentLayoutRect.height } ?? 80
        guard let screen = (window?.screen ?? NSScreen.main)?.visibleFrame else { return nil }
        return (screen, chrome, min(Self.minimumScrollHeight, contentHeight, max(1, floor(screen.height - chrome))))
    }

    var fittedHeight: CGFloat? {
        guard contentHeight > 0 else { return nil }
        guard let geometry = screenGeometry else { return contentHeight }
        let top = min(view.window?.frame.maxY ?? geometry.screen.maxY, geometry.screen.maxY)
        let availableHeight = floor(top - geometry.screen.minY - geometry.chrome)
        return min(contentHeight, max(geometry.minimum, availableHeight))
    }

    func keepMinimumVisible() {
        guard let window = view.window, let geometry = screenGeometry else { return }
        let requiredTop = geometry.screen.minY + geometry.chrome + geometry.minimum
        if window.frame.maxY < requiredTop {
            window.setFrameOrigin(NSPoint(x: window.frame.minX, y: requiredTop - window.frame.height))
        }
    }

    override func loadView() {
        host.sizingOptions = []
        addChild(host)
        scroll.drawsBackground = false
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.verticalScrollElasticity = .none
        scroll.documentView = host.view
        view = scroll
    }

    func setContent(_ content: AnyView) {
        host.rootView = AnyView(
            content.scrollDisabled(true)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { [weak self] in self?.fit($0) }
        )
        if contentHeight == 0 { measure() }
    }

    func measure() {
        loadViewIfNeeded()
        fit(host.sizeThatFits(in: CGSize(width: MacSettingsTabs.width, height: .greatestFiniteMagnitude)).height)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        scroll.hasVerticalScroller = (fittedHeight ?? contentHeight) < contentHeight
        onHeight?()
    }

    private func fit(_ value: CGFloat) {
        let height = ceil(value)
        guard height.isFinite, height > 0, height != contentHeight else { return }
        contentHeight = height
        host.view.setFrameSize(CGSize(width: MacSettingsTabs.width, height: height))
        if view.window != nil { onHeight?() }
    }
}

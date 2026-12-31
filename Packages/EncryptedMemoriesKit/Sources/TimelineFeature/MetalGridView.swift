import AppKit
import MetalKit
import TimelineCore

/// Draws the visible grid behind the scroll view without participating in hit testing.
final class MetalGridView: MTKView {
    override var isOpaque: Bool { true }  // draws its own opaque clear-color background
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var acceptsFirstResponder: Bool { false }
}

/// The scroll view's `documentView`: a transparent, flipped spacer sized to the full content height. It
/// provides the scrollable area (drives scrollbars / inertia / rubber-band) and, being the top-most view
/// inside the clip, is where pointer events land - so it forwards clicks + magnify while letting
/// `scrollWheel` bubble to the enclosing scroll view for native scrolling.
final class MetalGridDocumentSpacer: NSView {
    /// Reports a click in content coordinates with its click count + modifier keys.
    var onClick: ((CGPoint, Int, GridClickModifiers) -> Void)?
    var contextMenuAt: ((CGPoint) -> NSMenu?)?

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenuAt?(convert(event.locationInWindow, from: nil)) ?? super.menu(for: event)
    }
    /// Raw trackpad magnify events (for the continuous live-pinch lattice scrub; see `handleMagnify`).
    var onMagnify: ((NSEvent) -> Void)?
    /// While this returns true (a pinch / its settle / post-pinch grace is in flight) scrollWheel events are
    /// SWALLOWED instead of bubbling to the enclosing scroll view - so a pinch whose fingers also drift can't
    /// fire a wild concurrent scroll. Takes the event so momentum/inertia after a pinch can be caught too.
    var shouldBlockScroll: ((NSEvent) -> Bool)?

    /// Marquee (drag-rectangle) selection. A press that DRAGS past the threshold draws a selection rectangle
    /// (content-space rect reported live); a press that never drags falls through to `onClick` on mouse-up, so
    /// single / double / ⇧-click selection is preserved unchanged. `onMarqueeBegan` carries the mouse-down
    /// modifiers (⇧ = add to the existing selection).
    var onMarqueeBegan: ((GridClickModifiers) -> Void)?
    var onMarqueeChanged: ((CGRect) -> Void)?
    var onMarqueeEnded: (() -> Void)?

    /// DRAG-OUT ARBITRATION. Called once, when a press first crosses the marquee threshold, with
    /// the original mouse-down event. Return true when a native drag-out session claimed the
    /// gesture (the press was on a photo tile); the spacer then suppresses BOTH the marquee and
    /// the trailing click for this gesture. Return false and the marquee proceeds EXACTLY as
    /// before - drag-out must not change background-press behavior.
    var onDragThresholdArbiter: ((NSEvent, CGPoint) -> Bool)?

    /// Reject the whole press, even if the zoom finishes between mouse-down and mouse-up.
    var blocksPhotoActions: (() -> Bool)?
    var hasPendingPress: Bool { mouseDownPoint != nil && !isDragSession }
    private var mouseDownPoint: CGPoint?
    private var mouseDownClickCount = 0
    private var mouseDownModifiers: GridClickModifiers = []
    private var isMarqueeing = false
    /// True while a native drag-out session owns the current gesture (marquee + click suppressed).
    private var isDragSession = false
    private static let marqueeThreshold: CGFloat = 4  // px of drag before a press becomes a marquee (jitter-tolerant)

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func draw(_ dirtyRect: NSRect) {}

    override func mouseDown(with event: NSEvent) {
        // Defer the click DECISION to mouse-up: a press that turns into a drag becomes a marquee, not a click.
        mouseDownPoint = blocksPhotoActions?() == true ? nil : convert(event.locationInWindow, from: nil)
        mouseDownClickCount = event.clickCount
        mouseDownModifiers = MetalGridInteractionController.modifiers(from: event)
        isMarqueeing = false
        isDragSession = false
    }
    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseDownPoint else { return }
        let p = convert(event.locationInWindow, from: nil)
        if !isMarqueeing, !isDragSession {
            guard hypot(p.x - start.x, p.y - start.y) >= Self.marqueeThreshold else { return }
            // Threshold crossed: let the drag-out arbiter claim a TILE press first. When it starts
            // a native dragging session (it needs the ORIGINAL event, so AppKit can track the
            // mouse) this gesture becomes a drag-out: no marquee, no trailing click.
            if onDragThresholdArbiter?(event, start) == true {
                isDragSession = true
                return
            }
            isMarqueeing = true
            onMarqueeBegan?(mouseDownModifiers)
        }
        guard !isDragSession else { return }
        onMarqueeChanged?(
            CGRect(
                x: min(start.x, p.x), y: min(start.y, p.y),
                width: abs(p.x - start.x), height: abs(p.y - start.y)))
    }
    override func mouseUp(with event: NSEvent) {
        if isDragSession {
            // The drag-out session consumed the gesture; AppKit delivered its own mouse-up flow.
        } else if isMarqueeing {
            onMarqueeEnded?()
        } else if let start = mouseDownPoint {
            onClick?(start, mouseDownClickCount, mouseDownModifiers)  // No drag means this was a click.
        }
        mouseDownPoint = nil
        isMarqueeing = false
        isDragSession = false
    }
    override func magnify(with event: NSEvent) {
        onMagnify?(event)
        // Owned by the discrete zoom; do not forward to super (no NSScrollView live magnification).
    }
    override func scrollWheel(with event: NSEvent) {
        if shouldBlockScroll?(event) == true { return }  // Ignore the concurrent pan during a pinch.
        super.scrollWheel(with: event)  // otherwise bubble to the enclosing scroll view
    }
}

/// The translucent drag-rectangle drawn over the grid during a marquee selection. A passive overlay: it never
/// hit-tests (events pass straight through to the spacer that drives the drag) and is hidden when idle.
final class MetalGridMarqueeView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        NSColor.controlAccentColor.withAlphaComponent(0.18).setFill()
        r.fill()
        NSColor.controlAccentColor.withAlphaComponent(0.9).setStroke()
        let path = NSBezierPath(rect: r)
        path.lineWidth = 1
        path.stroke()
    }
}

/// The enclosing `NSScrollView`, subclassed so it also swallows `scrollWheel` during a pinch / its grace -
/// a second interception point behind the document spacer. Trackpad scroll/inertia that bypasses the spacer
/// (or arrives as post-gesture momentum) is the actual thing that scrolls the grid, so blocking it here is
/// the reliable backstop against the "wild scroll while pinching at the extreme detents" bug.
final class MetalGridBlockingScrollView: NSScrollView {
    var shouldBlockScroll: ((NSEvent) -> Bool)?
    /// Called after the scrollers follow the clip view or the scroll view lays them out, so an overlay that sits
    /// beside the knob reads its updated rectangle.
    var onScrollersReflected: (() -> Void)?
    override func scrollWheel(with event: NSEvent) {
        if shouldBlockScroll?(event) == true { return }
        super.scrollWheel(with: event)
    }

    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        onScrollersReflected?()
    }

    /// Above zero while the scroll view lays out its clip view and scrollers. AppKit then moves the clip itself, for
    /// example to keep it inside the document when the window changes size outside a live resize. A scroll that
    /// AppKit delivered inside this pass would count as layout too; the host starts none there.
    private(set) var tileDepth = 0

    override func tile() {
        tileDepth += 1
        super.tile()
        tileDepth -= 1
        onScrollersReflected?()
    }
}

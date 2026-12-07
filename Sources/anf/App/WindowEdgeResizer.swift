import AppKit

/// Widens the window's edge-resize hit zone. The system resize band on a titled
/// `.fullSizeContentView` window is only a couple of points wide and is swallowed
/// by the SwiftUI/WKWebView content, so grabbing an edge is unreliable. This
/// overlay sits above the content (a sibling inside the window's frame view) and
/// drives the resize itself via `setFrame`.
///
/// Cursor handling does NOT use cursor rects or tracking areas: WKWebView installs
/// its own aggressive tracking areas that constantly reset the cursor to arrow, so
/// any tracking-area approach flickers. Instead the shared event monitor watches
/// `mouseMoved` and, while the pointer is inside a resize zone, sets the resize
/// cursor AND consumes the event so the content views never get a chance to reset
/// it. This is the only approach that reliably wins over WKWebView.
final class WindowEdgeResizer: NSView {
    private struct Edges: OptionSet {
        let rawValue: Int
        static let left = Edges(rawValue: 1 << 0)
        static let right = Edges(rawValue: 1 << 1)
        static let bottom = Edges(rawValue: 1 << 2)
        static let top = Edges(rawValue: 1 << 3)
    }

    // Moderate side grab bands. The top stays tight so grabbing the titlebar is
    // always a MOVE, never a resize (that fight causes trembling). The bottom is
    // kept tight too: the path bar sits flush at the bottom and its breadcrumb
    // buttons are vertically centred ~3–23pt up, so a fat bottom band would steal
    // their hover/clicks (resize cursor + consumed mouseDown). 6pt grabs only the
    // extreme edge, leaving the crumbs clickable.
    var edgeMargin: CGFloat = 16
    var cornerMargin: CGFloat = 32
    var topEdgeMargin: CGFloat = 6
    var topCornerMargin: CGFloat = 24
    var bottomEdgeMargin: CGFloat = 6

    // A visible scroll bar under the pointer beats the resize band: with
    // "Show scroll bars: Always" the legacy scroller is a ~15 pt strip flush
    // against the right window edge — entirely inside `edgeMargin` — so without
    // this exception the overlay swallows every scrollbar hover/click (#87).
    // The outermost few points keep resizing, like the system band does over a
    // scroller in native windows.
    private static let scrollerGrip: CGFloat = 3

    private var dragEdges: Edges = []
    private var startFrame: NSRect = .zero
    private var startMouse: NSPoint = .zero
    private var eventMonitor: Any?

    deinit {
        if let m = eventMonitor { NSEvent.removeMonitor(m) }
    }
    private var wasInZone = false

    @discardableResult
    static func install(in window: NSWindow) -> WindowEdgeResizer? {
        guard let frameView = window.contentView?.superview else { return nil }
        let overlay = WindowEdgeResizer(frame: frameView.bounds)
        overlay.autoresizingMask = [.width, .height]
        frameView.addSubview(overlay, positioned: .above, relativeTo: nil)
        OverlayKeeper.keepOnTop(overlay, in: window)
        // Required so the local monitor receives mouseMoved for live cursor updates.
        window.acceptsMouseMovedEvents = true
        overlay.installEventMonitor(window: window)
        return overlay
    }

    /// One local monitor intercepts real mouse events before window dispatch:
    /// `mouseMoved` drives the cursor (consumed in-zone so WKWebView can't reset
    /// it), and the button events drive the resize drag.
    private func installEventMonitor(window: NSWindow) {
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .mouseMoved, .cursorUpdate]
        ) { [weak self, weak window] event in
            guard let self, let window, event.window === window else { return event }
            // Local monitors fire on the main thread; NSEvent just isn't Sendable,
            // so only the consume/pass DECISION crosses the assumeIsolated
            // boundary (Bool) — returning the event from inside would be a
            // non-Sendable result and a Swift 6 error.
            nonisolated(unsafe) let event = event
            let consumed = MainActor.assumeIsolated { () -> Bool in
                // A drag must always be able to END. The palette gate used to
                // return before the mouse-up below (⌘K mid-drag), and a mouse-up
                // lost to app deactivation never arrives at all — either way
                // `dragEdges` stuck, drag suppression stayed on for every window,
                // and the next unrelated drag resized from a stale start frame.
                if !self.dragEdges.isEmpty,
                   event.type == .leftMouseUp || event.type == .leftMouseDown {
                    self.mouseUp(with: event)
                    if event.type == .leftMouseUp { return true }
                }
                if InputGate.modalActive { return false }
                // Keep the overlay matched to the frame view: when the window is
                // resized (e.g. moved to a larger external display) a stale bounds
                // would put the "edge" zones in the middle and swallow clicks there
                // (e.g. the inspector divider).
                if let sv = self.superview, self.frame != sv.bounds { self.frame = sv.bounds }
                switch event.type {
                case .mouseMoved, .cursorUpdate:
                    return self.handleMouseMoved(event, window: window) == nil
                case .leftMouseDown:
                    guard window.styleMask.contains(.resizable),
                          !window.styleMask.contains(.fullScreen) else {
                        Trace.log("edge: down rejected styleMask=\(window.styleMask.rawValue)")
                        return false
                    }
                    let local = self.convert(event.locationInWindow, from: nil)
                    guard !self.edges(at: local).isEmpty,
                          !self.overlapsWindowControl(local),
                          !self.overlapsScroller(local) && !self.overlapsContentControl(local) else { return false }
                    Trace.log("edge: down consumed at \(local)")
                    self.mouseDown(with: event)
                    return true
                case .leftMouseDragged:
                    guard !self.dragEdges.isEmpty else { return false }
                    self.mouseDragged(with: event)
                    return true
                case .leftMouseUp:
                    guard !self.dragEdges.isEmpty else { return false }
                    self.mouseUp(with: event)
                    return true
                default:
                    return false
                }
            }
            return consumed ? nil : event
        }
    }

    /// Returns nil (consume) while in a resize zone so the resize cursor sticks;
    /// otherwise returns the event so content views manage their own cursor.
    private func handleMouseMoved(_ event: NSEvent, window: NSWindow) -> NSEvent? {
        guard window.styleMask.contains(.resizable),
              !window.styleMask.contains(.fullScreen) else {
            if wasInZone { NSCursor.arrow.set(); wasInZone = false }
            return event
        }
        let local = convert(event.locationInWindow, from: nil)
        let e = edges(at: local)
        let inZone = !e.isEmpty && !overlapsWindowControl(local) && !overlapsScroller(local) && !overlapsContentControl(local)
        if inZone != wasInZone {
            Trace.log("edge: \(event.type == .cursorUpdate ? "cursorUpdate" : "mouseMoved") inZone=\(inZone) at \(local)")
        }
        if inZone {
            cursor(for: e).set()
            wasInZone = true
            return event.type == .cursorUpdate ? nil : event
        } else {
            if wasInZone { NSCursor.arrow.set(); wasInZone = false }
            return event
        }
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let window, window.styleMask.contains(.resizable),
              !window.styleMask.contains(.fullScreen) else { return nil }
        let local = convert(point, from: superview)
        guard !edges(at: local).isEmpty else { return nil }
        if overlapsWindowControl(local) { return nil }
        if overlapsScroller(local) || overlapsContentControl(local) { return nil }
        return self
    }

    #if DEBUG
    /// Test seam: is `p` (in the resizer's own coords) inside a resize zone? Used
    /// to guard that the bottom path-bar strip stays click-through — the
    /// edge-resizer overlay must NOT swallow clicks meant for the breadcrumbs.
    func isResizeZoneForTest(at p: NSPoint) -> Bool { !edges(at: p).isEmpty }

    /// Test seam: stands in for the contentView hit-test when there's no window,
    /// so the scrollbar pass-through (#87) is testable headless.
    var controlProbeForTest: ((NSPoint) -> Bool)?
    var scrollerProbeForTest: ((NSPoint) -> Bool)?

    /// Test seam: the full consume decision (edge zone minus window-control and
    /// scroller exceptions) — what the event monitor and hitTest actually use.
    func wouldConsumeForTest(at p: NSPoint) -> Bool {
        !edges(at: p).isEmpty && !overlapsWindowControl(p) && !overlapsScroller(p) && !overlapsContentControl(p)
    }
    #endif

    /// True when the resize band should yield to a scroll bar under `p`:
    /// a visible NSScroller is there and `p` isn't in the outermost grip strip.
    private func overlapsScroller(_ p: NSPoint) -> Bool {
        let b = bounds
        let edgeDist = Swift.min(p.x - b.minX, b.maxX - p.x, p.y - b.minY, b.maxY - p.y)
        guard edgeDist > Self.scrollerGrip else { return false }
        return visibleScrollerUnder(p)
    }

    private func visibleScrollerUnder(_ p: NSPoint) -> Bool {
        #if DEBUG
        if let probe = scrollerProbeForTest { return probe(p) }
        #endif
        // The overlay fills the frame view, so `p` is already in frame-view
        // coords — the coordinate space `contentView.hitTest` expects.
        guard let content = window?.contentView else { return false }
        var v = content.hitTest(p)
        while let view = v {
            if let s = view as? NSScroller { return !s.isHidden && s.alphaValue > 0.01 }
            v = view.superview
        }
        return false
    }

    /// Disclosure buttons and other controls near an edge remain clickable.
    /// Keep only the outermost three points reserved for a resize grip.
    private func overlapsContentControl(_ p: NSPoint) -> Bool {
        let b = bounds
        guard min(p.x - b.minX, b.maxX - p.x, p.y - b.minY, b.maxY - p.y) > 3 else { return false }
        #if DEBUG
        if let probe = controlProbeForTest { return probe(p) }
        #endif
        guard let content = window?.contentView else { return false }
        var hit = content.hitTest(convert(p, to: content.superview))
        while let view = hit {
            if view is NSButton { return true }
            hit = view.superview
        }
        return false
    }

    private func overlapsWindowControl(_ p: NSPoint) -> Bool {
        guard let window else { return false }
        let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        for type in buttons {
            guard let button = window.standardWindowButton(type), button.superview != nil
            else { continue }
            let inWindow = button.convert(button.bounds.insetBy(dx: -2, dy: -2), to: nil)
            if convert(inWindow, from: nil).contains(p) { return true }
        }
        return false
    }

    private func edges(at p: NSPoint, slack: CGFloat = 0) -> Edges {
        let b = bounds
        let em = edgeMargin + slack, cm = cornerMargin + slack
        let tem = topEdgeMargin + slack, tcm = topCornerMargin + slack
        let bem = bottomEdgeMargin + slack
        guard b.insetBy(dx: -1, dy: -1).contains(p) else { return [] }
        // Bottom corners: horizontally generous but confined to the thin bottom
        // band so the path bar stays clickable. Top corners tight (titlebar move).
        if p.x <= b.minX + cm && p.y <= b.minY + bem { return [.left, .bottom] }
        if p.x >= b.maxX - cm && p.y <= b.minY + bem { return [.right, .bottom] }
        if p.x <= b.minX + tcm && p.y >= b.maxY - tcm { return [.left, .top] }
        if p.x >= b.maxX - tcm && p.y >= b.maxY - tcm { return [.right, .top] }
        if p.x <= b.minX + em { return .left }
        if p.x >= b.maxX - em { return .right }
        if p.y <= b.minY + bem { return .bottom }
        if p.y >= b.maxY - tem { return .top }
        return []
    }

    private func cursor(for e: Edges) -> NSCursor {
        if #available(macOS 15.0, *) {
            if e.contains(.left)  && e.contains(.bottom) { return .frameResize(position: .bottomLeft,  directions: .all) }
            if e.contains(.right) && e.contains(.bottom) { return .frameResize(position: .bottomRight, directions: .all) }
            if e.contains(.left)  && e.contains(.top)    { return .frameResize(position: .topLeft,     directions: .all) }
            if e.contains(.right) && e.contains(.top)    { return .frameResize(position: .topRight,    directions: .all) }
            if e.contains(.left)  { return .frameResize(position: .left,   directions: .all) }
            if e.contains(.right) { return .frameResize(position: .right,  directions: .all) }
            if e.contains(.top)   { return .frameResize(position: .top,    directions: .all) }
            return .frameResize(position: .bottom, directions: .all)
        } else {
            if e.contains(.left) || e.contains(.right) { return .resizeLeftRight }
            return .resizeUpDown
        }
    }

    // MARK: - Drag

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        dragEdges = edges(at: convert(event.locationInWindow, from: nil))
        guard !dragEdges.isEmpty else { return super.mouseDown(with: event) }
        startFrame = window.frame
        startMouse = window.convertPoint(toScreen: event.locationInWindow)
        OverlayKeeper.suppressDuringDrag = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard !dragEdges.isEmpty, let window else { return }
        let mouse = window.convertPoint(toScreen: event.locationInWindow)
        let dx = mouse.x - startMouse.x
        let dy = mouse.y - startMouse.y
        let minS = window.minSize
        let maxS = window.maxSize
        var f = startFrame

        if dragEdges.contains(.right) {
            f.size.width = (startFrame.width + dx).clamped(minS.width, maxS.width)
        }
        if dragEdges.contains(.left) {
            f.size.width = (startFrame.width - dx).clamped(minS.width, maxS.width)
            f.origin.x = startFrame.maxX - f.width
        }
        if dragEdges.contains(.top) {
            f.size.height = (startFrame.height + dy).clamped(minS.height, maxS.height)
        }
        if dragEdges.contains(.bottom) {
            f.size.height = (startFrame.height - dy).clamped(minS.height, maxS.height)
            f.origin.y = startFrame.maxY - f.height
        }
        window.setFrame(f, display: true)
    }

    override func mouseUp(with event: NSEvent) {
        dragEdges = []
        OverlayKeeper.suppressDuringDrag = false
    }
}

private extension CGFloat {
    func clamped(_ lo: CGFloat, _ hi: CGFloat) -> CGFloat {
        Swift.min(Swift.max(self, lo), hi)
    }
}

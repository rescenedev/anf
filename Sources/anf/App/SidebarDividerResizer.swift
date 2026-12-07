import AppKit

/// Makes the sidebar split divider actually draggable. The SwiftUI hosting views
/// on both sides swallow clicks near the hairline divider, so the native
/// NSSplitView drag zone is effectively unreachable. This overlay (a sibling
/// above the content in the window frame view) claims hits within `grabZone` of
/// the divider and drives `setPosition(_:ofDividerAt:)` itself.
final class SidebarDividerResizer: NSView {
    private weak var splitView: NSSplitView?
    var grabZone: CGFloat = 10

    private var monitorDragging = false
    private var eventMonitor: Any?
    private var resizeObserver: (any NSObjectProtocol)?

    deinit {
        if let m = eventMonitor { NSEvent.removeMonitor(m) }
        if let o = resizeObserver { NotificationCenter.default.removeObserver(o) }
    }

    @discardableResult
    static func install(in window: NSWindow, splitView: NSSplitView) -> SidebarDividerResizer? {
        guard let frameView = window.contentView?.superview else { return nil }
        let overlay = SidebarDividerResizer(frame: frameView.bounds)
        overlay.splitView = splitView
        overlay.autoresizingMask = [.width, .height]
        frameView.addSubview(overlay, positioned: .above, relativeTo: nil)
        OverlayKeeper.keepOnTop(overlay, in: window)
        overlay.installEventMonitor(window: window)
        overlay.resizeObserver = NotificationCenter.default.addObserver(
            forName: NSSplitView.didResizeSubviewsNotification, object: splitView,
            queue: .main) { [weak overlay] _ in
            MainActor.assumeIsolated { overlay?.refreshCursorRects() }
        }
        return overlay
    }

    /// Real mouse events are intercepted *before* window dispatch, so divider
    /// drags work no matter what AppKit stacks above the overlay (glass panes,
    /// titlebar machinery, hit-test quirks). The overlay's own mouse handlers
    /// stay as the path for synthetic `sendEvent` traffic and the cursor rect.
    private func installEventMonitor(window: NSWindow) {
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        ) { [weak self, weak window] event in
            guard let self, let window, event.window === window else { return event }
            // Local monitors fire on the main thread; NSEvent just isn't Sendable,
            // so only the consume/pass DECISION crosses the assumeIsolated
            // boundary (Bool) — returning the event from inside would be a
            // non-Sendable result and a Swift 6 error.
            nonisolated(unsafe) let event = event
            let consumed = MainActor.assumeIsolated { () -> Bool in
                // A drag must always be able to END (same reasoning as
                // WindowEdgeResizer): finish it on mouse-up even while the palette
                // gate is up, and drop a stale one when a fresh press arrives
                // because its mouse-up was lost to app deactivation.
                if self.monitorDragging,
                   event.type == .leftMouseUp || event.type == .leftMouseDown {
                    self.monitorDragging = false
                    self.mouseUp(with: event)
                    if event.type == .leftMouseUp { return true }
                }
                if InputGate.modalActive { return false }
                switch event.type {
                case .leftMouseDown:
                    guard let dividerX = self.dividerXInWindow,
                          abs(event.locationInWindow.x - dividerX) <= self.grabZone
                    else { return false }
                    Trace.log("sidebar: down consumed at \(event.locationInWindow)")
                    self.monitorDragging = true
                    return true
                case .leftMouseDragged:
                    guard self.monitorDragging else { return false }
                    self.mouseDragged(with: event)
                    return true
                case .leftMouseUp:
                    guard self.monitorDragging else { return false }
                    self.monitorDragging = false
                    self.mouseUp(with: event)
                    return true
                default:
                    return false
                }
            }
            return consumed ? nil : event
        }
    }

    private func refreshCursorRects() {
        window?.invalidateCursorRects(for: self)
    }

    /// The divider's x position in window coordinates, or nil when the sidebar
    /// is collapsed.
    private var dividerXInWindow: CGFloat? {
        guard let sv = splitView, let sidebar = sv.arrangedSubviews.first,
              !sidebar.isHidden, sidebar.frame.width > 1 else { return nil }
        return sv.convert(NSPoint(x: sidebar.frame.maxX, y: 0), to: nil).x
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // `point` arrives in superview (frame view == window) coordinates.
        guard let dividerX = dividerXInWindow else { return nil }
        return abs(point.x - dividerX) <= grabZone ? self : nil
    }

    override func resetCursorRects() {
        guard let dividerX = dividerXInWindow else { return }
        let local = convert(NSPoint(x: dividerX, y: 0), from: nil).x
        addCursorRect(NSRect(x: local - grabZone, y: bounds.minY,
                             width: grabZone * 2, height: bounds.height),
                      cursor: .resizeLeftRight)
    }

    override func mouseDown(with event: NSEvent) {
        // Consume the event: the default responder-chain forwarding would hand it
        // to NSSplitView's own divider tracking, whose modal event loop fights our
        // drag (and deadlocks under synthetic events).
    }

    override func mouseDragged(with event: NSEvent) {
        guard let sv = splitView else { return }
        let x = sv.convert(event.locationInWindow, from: nil).x
        sv.setPosition(x, ofDividerAt: 0)
    }

    override func mouseUp(with event: NSEvent) {
        refreshCursorRects()
    }
}

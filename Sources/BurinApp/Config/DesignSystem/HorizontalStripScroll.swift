import AppKit
import SwiftUI

extension View {
    /// A one-row chrome strip (editor tabs, breadcrumbs, terminal tabs) moves
    /// only along its row, like Xcode's and VS Code's tab bars. A vertical wheel
    /// or swipe over the strip scrolls it sideways when it overflows and is
    /// otherwise absorbed, so nothing can drag the strip out of its row.
    ///
    /// Apply it to the strip's `ScrollView(.horizontal)`. Leave it off a
    /// horizontal scroller that sits inside vertically scrolling content (a
    /// code block in the transcript): there a vertical wheel belongs to the
    /// enclosing list.
    func horizontalStripScroll() -> some View {
        scrollBounceBehavior(.basedOnSize, axes: [.horizontal, .vertical])
            .background(HorizontalStripWheelRouter())
    }
}

/// Watches wheel events over the strip it backs and turns a vertical one into
/// a sideways scroll of the strip's own scroll view.
private struct HorizontalStripWheelRouter: NSViewRepresentable {
    func makeNSView(context: Context) -> HorizontalStripWheelView { HorizontalStripWheelView() }
    func updateNSView(_ nsView: HorizontalStripWheelView, context: Context) {}
}

final class HorizontalStripWheelView: NSView {
    /// A notched mouse wheel reports lines, not points; one line moves this far.
    static let lineStep: CGFloat = 16

    /// Removed when the strip leaves its window, which AppKit does before
    /// the view is released.
    private var monitor: Any?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self else { return event }
            return self.route(event, in: event.window) ? nil : event
        }
    }

    /// Whether the strip consumed a wheel event delivered to `eventWindow`.
    func route(_ event: NSEvent, in eventWindow: NSWindow?) -> Bool {
        guard let window, eventWindow === window, !isHiddenOrHasHiddenAncestor,
              bounds.contains(convert(event.locationInWindow, from: nil)),
              abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX),
              let scrollView = stripScrollView(at: event.locationInWindow, in: window)
        else { return false }
        let step = event.hasPreciseScrollingDeltas ? 1 : Self.lineStep
        Self.scrollSideways(scrollView, by: event.scrollingDeltaY * step)
        return true
    }

    /// Moving content up (a wheel turned toward you) reveals tabs to the right.
    static func scrollSideways(_ scrollView: NSScrollView, by verticalDelta: CGFloat) {
        let clip = scrollView.contentView
        let overflow = (scrollView.documentView?.frame.width ?? 0) - clip.bounds.width
        guard overflow > 0 else { return }
        let x = min(max(clip.bounds.origin.x - verticalDelta, 0), overflow)
        clip.scroll(to: NSPoint(x: x, y: 0))
        scrollView.reflectScrolledClipView(clip)
    }

    /// The scroll view under the pointer, if it is this strip's: one no taller
    /// than the strip, so a vertical list behind it is never hijacked.
    private func stripScrollView(at location: NSPoint, in window: NSWindow) -> NSScrollView? {
        var view = window.contentView?.superview?.hitTest(location)
        while let current = view {
            if let scrollView = current as? NSScrollView {
                let frame = convert(scrollView.bounds, from: scrollView)
                return frame.height <= bounds.height + 1 && frame.intersects(bounds) ? scrollView : nil
            }
            view = current.superview
        }
        return nil
    }
}

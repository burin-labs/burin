import AcceptanceSupport
import AppKit
import SwiftUI
import XCTest
@testable import BurinApp

/// A notched-wheel event over a hosted strip. Before, a vertical wheel over the
/// editor tab bar never reached the row's horizontal axis; the strip now
/// scrolls sideways when it overflows and never vertically.
@MainActor
final class HorizontalStripScrollTests: XCTestCase {
    func testVerticalWheelScrollsAnOverflowingStripSideways() throws {
        let strip = try HostedStrip(tabCount: 30, router: true)
        strip.wheel(lines: -3)
        XCTAssertEqual(strip.clip.origin.x, 3 * HorizontalStripWheelView.lineStep, accuracy: 0.5)
        XCTAssertEqual(strip.clip.origin.y, 0)
        strip.wheel(lines: 100)
        XCTAssertEqual(strip.clip.origin.x, 0, "scrolling back stops at the first tab")
    }

    func testVerticalWheelDoesNotMoveAStripThatFits() throws {
        let strip = try HostedStrip(tabCount: 2, router: true)
        strip.wheel(lines: -3)
        XCTAssertEqual(strip.clip.origin, .zero)
    }

    /// Negative control: the same event over a bare horizontal ScrollView does
    /// not reach the row's axis, so the first test cannot pass vacuously.
    func testBareStripIgnoresVerticalWheel() throws {
        let strip = try HostedStrip(tabCount: 30, router: false)
        strip.wheel(lines: -3)
        XCTAssertEqual(strip.clip.origin.x, 0)
    }
}

@MainActor
private final class HostedStrip {
    let window: NSWindow
    let scrollView: NSScrollView
    var clip: CGRect { scrollView.contentView.bounds }

    init(tabCount: Int, router: Bool) throws {
        let row = HStack(spacing: 0) {
            ForEach(0..<tabCount, id: \.self) { Text("tab-\($0).swift").padding(.horizontal, 12) }
        }
        .frame(height: 30)
        let scroll = ScrollView(.horizontal, showsIndicators: false) { row }
        let root = Group {
            if router { scroll.horizontalStripScroll() } else { scroll }
        }
        .frame(width: 300, height: 30)
        window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 30),
                          styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: root)
        window.contentView = hosting
        Self.settle(hosting)
        scrollView = try XCTUnwrap(Self.findScrollView(in: hosting))
    }

    deinit {
        MainActor.assumeIsolated { window.close() }
    }

    func wheel(lines: Int32) {
        let center = CGPoint(x: 150, y: 15)
        guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                               wheel1: lines, wheel2: 0, wheel3: 0) else { return }
        // Place the event at the strip's center in window coordinates.
        if let probe = NSEvent(cgEvent: cg) {
            cg.location.y += probe.locationInWindow.y - center.y
            cg.location.x -= probe.locationInWindow.x - center.x
        }
        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 0)
        cg.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(lines))
        guard let event = NSEvent(cgEvent: cg) else { return }
        // An offscreen window is never under the pointer, so AppKit cannot
        // attach the event to it; hand it to the strip as its window would.
        if let router = Self.findRouter(in: window.contentView!), router.route(event, in: window) {
            Self.settle(window.contentView!)
            return
        }
        window.contentView?.superview?.hitTest(event.locationInWindow)?.scrollWheel(with: event)
        Self.settle(window.contentView!)
    }

    static func settle(_ view: NSView) {
        TestWait.steady("the strip's size and position") {
            view.layoutSubtreeIfNeeded()
            let scroll = findScrollView(in: view)
            return [scroll?.documentView?.frame, scroll?.contentView.bounds]
        }
    }

    static func findRouter(in view: NSView) -> HorizontalStripWheelView? {
        if let r = view as? HorizontalStripWheelView { return r }
        return view.subviews.lazy.compactMap(findRouter(in:)).first
    }

    static func findScrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.lazy.compactMap(findScrollView(in:)).first
    }
}

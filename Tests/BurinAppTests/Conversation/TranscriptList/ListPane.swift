import AppKit
import Combine
import SwiftUI
import XCTest
import AcceptanceSupport
@testable import BurinApp

struct ListSetup: CustomStringConvertible {
    var width: CGFloat = 420
    var hasFixedScroller = false
    /// Steps of the app's own zoom; 6 makes it 160 percent.
    var zoom = 0
    var description: String { "\(Int(width)) wide, \(hasFixedScroller ? "fixed" : "overlay") scroller, zoom \(zoom)" }

    /// Each width once, with both kinds of scroller and two text sizes.
    static let all = [
        ListSetup(width: 300, zoom: 6), ListSetup(width: 420, hasFixedScroller: true), ListSetup(width: 700, hasFixedScroller: true, zoom: 6)
    ]
}

/// The transcript in a window that is never shown.
@MainActor
final class ListPane {
    let chat: ListChat
    let window: FrontWindow
    private let host: NSHostingView<AnyView>
    private var size: CGSize
    private let fixedScroller: Bool

    init(_ chat: ListChat, _ setup: ListSetup = ListSetup(), settles: Bool = true) {
        self.chat = chat
        Self.setZoom(setup.zoom)
        fixedScroller = setup.hasFixedScroller
        size = CGSize(width: setup.width, height: 600)
        host = NSHostingView(rootView: AnyView(EmptyView()))
        host.frame = CGRect(origin: .zero, size: size)
        window = FrontWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.rootView = AnyView(ListChatView(chat: chat))
        host.layoutSubtreeIfNeeded()
        scrollView.scrollerStyle = fixedScroller ? .legacy : .overlay
        if settles { settle() }
    }

    /// Without saving it, so the tests running beside this one keep their size.
    static func setZoom(_ steps: Int) {
        let zoom = BurinZoom.shared
        let defaults = zoom.defaults
        zoom.defaults = nil
        zoom[.ui] = steps
        zoom.defaults = defaults
    }

    func close() {
        window.contentView = nil
        window.close()
    }

    // MARK: Run loop

    func step() {
        TestWait.oneTurn()
        draw()
    }

    /// One frame: what is laid out now is what a person sees.
    func draw() {
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
    }

    func settle(_ passes: Int = 6) { for _ in 0..<passes { step() } }

    /// Until every image that is on its way is there and no row moves any more.
    func wait() {
        TestWait.until("the images", limit: 10) {
            step()
            return !chat.isLoadingAnImage
        }
        TestWait.steady("the rows", limit: 10) {
            draw()
            return shown()
        }
    }

    // MARK: The list

    var scrollView: TranscriptListView { views(TranscriptListView.self, in: host)[0] }

    var offset: CGFloat { scrollView.contentView.bounds.minY }

    var distanceFromEnd: CGFloat {
        (scrollView.documentView?.frame.height ?? 0) - scrollView.contentView.bounds.maxY
    }

    func jump(to id: String) { scrollView.jump(to: id) }

    /// A click on a row's own text, as its host gets it.
    func click(_ id: String) {
        let view = rowHost(of: views(RowMarker.Marker.self, in: host).first { $0.id == id })
        guard let event = NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ) else { return }
        view?.mouseDown(with: event)
    }

    /// A press and its end through the window, at a point in the scroll view.
    /// Returns where the list was after each, then every place it went to meanwhile.
    func press(at point: NSPoint) throws -> [CGFloat] {
        window.takePresses()
        let clip = scrollView.contentView
        let place = clip.convert(NSPoint(x: point.x, y: point.y + clip.bounds.minY), to: nil)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: place, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }
        var moves: [CGFloat] = []
        let watch = NotificationCenter.default.publisher(for: NSView.boundsDidChangeNotification, object: clip).sink { _ in
            MainActor.assumeIsolated { moves.append(clip.bounds.minY) }
        }
        defer { watch.cancel() }
        // A field follows the mouse until it is let go, so that has to be on its way.
        NSApplication.shared.postEvent(try event(.leftMouseUp), atStart: false)
        window.sendEvent(try event(.leftMouseDown))
        let down = offset
        if let up = NSApplication.shared.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true) {
            window.sendEvent(up)
        }
        settle()
        return [down, offset] + moves
    }

    func field() -> NSTextField? { views(NSTextField.self, in: host).first { $0.isEditable } }

    func focusField(in id: String) {
        let marker = views(RowMarker.Marker.self, in: host).first { $0.id == id }
        window.makeFirstResponder(rowHost(of: marker).flatMap { views(NSTextField.self, in: $0).first { $0.isEditable } })
    }

    /// Asks for the rows next to the view, as AppKit does when it has time.
    func prepare() {
        guard let rows = scrollView.documentView else { return }
        rows.prepareContent(in: rows.visibleRect.insetBy(dx: 0, dy: -size.height))
        settle()
    }

    /// As the window does it when the field has no use for the key itself.
    func tab(back: Bool) {
        let text = back ? "\u{19}" : "\t"
        let before = window.firstResponder
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: back ? .shift : [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: 48
        ).map { before?.keyDown(with: $0) }
        guard window.firstResponder === before, let view = before as? NSView else { return }
        if back { window.selectKeyView(preceding: view) } else { window.selectKeyView(following: view) }
    }

    /// The row whose field has the focus, and where that field is in the view.
    func focusedRow() -> (id: String, field: CGRect)? {
        guard let editor = window.firstResponder as? NSTextView, let field = editor.delegate as? NSView,
              let id = rowHost(of: field).flatMap({ views(RowMarker.Marker.self, in: $0).first?.id })
        else { return nil }
        let clip = scrollView.contentView
        return (id, field.convert(field.bounds, to: clip).offsetBy(dx: 0, dy: -clip.bounds.minY))
    }

    private func rowHost(of view: NSView?) -> NSView? {
        var view = view
        while let next = view, !(next is NSHostingView<AnyView>) { view = next.superview }
        return view
    }

    /// Rows that exist as views, on screen or not.
    func rowViews() -> Int { views(RowMarker.Marker.self, in: host).count }

    func id(_ index: Int) -> String { "entry-\(chat.entries[index].id.uuidString)" }

    /// The rows drawn in view and where their tops are, from the view's top.
    func shown() -> [String: CGRect] {
        let clip = scrollView.contentView
        var found: [String: CGRect] = [:]
        for marker in views(RowMarker.Marker.self, in: clip) where !marker.isHiddenOrHasHiddenAncestor {
            let frame = marker.convert(marker.bounds, to: clip).offsetBy(dx: 0, dy: -clip.bounds.minY)
            if frame.maxY > 0, frame.minY < clip.bounds.height, frame.height > 0 { found[marker.id] = frame }
        }
        return found
    }

    /// The tallest part of the view without a row.
    func tallestGap() -> CGFloat {
        let height = min(scrollView.contentView.bounds.height, scrollView.documentView?.frame.height ?? 0)
        var bottom: CGFloat = 0, gap: CGFloat = 0
        for frame in shown().values.sorted(by: { $0.minY < $1.minY }) {
            gap = max(gap, frame.minY - bottom)
            bottom = max(bottom, frame.maxY)
        }
        return max(gap, height - bottom)
    }

    /// How far the text moved on screen between two moments; nil when nothing was seen in both.
    /// When a row in view grows, those on one side of it have to move, so this is
    /// the row that moved as expected, if there is one.
    static func shift(_ before: [String: CGRect], _ after: [String: CGRect], expected: CGFloat = 0) -> CGFloat? {
        before.compactMap { id, frame in after[id].map { $0.minY - frame.minY } }.min { abs($0 - expected) < abs($1 - expected) }
    }

    /// The most one row covers of the next: a row drawn taller than its place.
    func overlap() -> CGFloat {
        let frames = shown().values.sorted { $0.minY < $1.minY }
        return zip(frames, frames.dropFirst()).map { $0.maxY - $1.minY }.max() ?? 0
    }

    func words() -> String {
        let view = scrollView
        let screen = window.convertToScreen(view.convert(view.bounds, to: nil))
        return AccessibilityProbe.texts(in: view, inside: screen).joined(separator: "\n")
    }

    func state() -> String {
        let document = scrollView.documentView?.frame.height ?? -1
        return "offset \(offset), list \(document), view \(scrollView.contentView.bounds.size), gap \(tallestGap()), overlap \(overlap()), "
            + "following \(scrollView.follower.isFollowing), rows \(shown().count)"
    }

    // MARK: The reader

    /// A trackpad scroll: AppKit brackets it with notifications.
    func scroll(by distance: CGFloat, steps: Int = 1, each: () -> Void = {}) {
        let view = scrollView
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: view)
        for _ in 0..<steps {
            move(by: distance / CGFloat(steps))
            each()
        }
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: view)
    }

    /// A key moves the list without announcing it.
    func move(by distance: CGFloat) {
        let view = scrollView
        let end = max(0, (view.documentView?.frame.height ?? 0) - view.contentView.bounds.height)
        view.contentView.scroll(to: NSPoint(x: 0, y: min(max(0, offset + distance), end)))
        view.reflectScrolledClipView(view.contentView)
        draw()
    }

    func resize(to width: CGFloat) {
        size.width = width
        host.setFrameSize(size)
        window.setContentSize(size)
        draw()
    }

    private func views<View: NSView>(_ type: View.Type, in root: NSView) -> [View] {
        var found: [View] = []
        var pending = [root]
        while let view = pending.popLast() {
            if let match = view as? View { found.append(match) }
            pending.append(contentsOf: view.subviews)
        }
        return found
    }
}

/// Stops the main thread for up to a limit at every step of its run loop. The
/// lengths come from a seed, so a failure can be run again.
@MainActor
final class MainThreadStalls {
    private var observer: CFRunLoopObserver?

    init(upTo milliseconds: UInt64, seed: UInt64) {
        var state = seed
        observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.allActivities.rawValue, true, 0) { _, _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            usleep(UInt32((state >> 33) % (milliseconds * 1_000)))
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    func stop() {
        observer.map(CFRunLoopObserverInvalidate)
        observer = nil
    }
}

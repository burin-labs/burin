import AppKit
import SwiftUI

/// Lies over a file tab and takes its presses: selects as the button goes down,
/// closes with the middle button, and drags the tab once the pointer has moved.
///
/// The tabs lie in the title bar. Nothing SwiftUI offers starts a drag there;
/// macOS moves the window instead, and leaves only controls alone.
struct TabPressArea: NSViewRepresentable {
    let path: String
    /// A pinned tab has a pin in the close button's place.
    let hasCloseButton: Bool
    let onPress: () -> Void
    let onDoubleClick: () -> Void
    let onMiddleClick: () -> Void

    func makeNSView(context: Context) -> PressView { PressView(area: self) }
    func updateNSView(_ view: PressView, context: Context) { view.area = self }

    class PressView: NSControl, NSDraggingSource {
        /// A hand that shakes while it clicks moves less than this.
        static let dragDistance: CGFloat = 4

        var area: TabPressArea
        private var pressed: NSEvent?

        init(area: TabPressArea) {
            self.area = area
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override var mouseDownCanMoveWindow: Bool { false }
        override var acceptsFirstResponder: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        /// The close button, the menu, the help and the pointer's highlight belong to the tab below.
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let hit = super.hitTest(point) else { return nil }
            let event = NSApp?.currentEvent
            switch event?.type {
            case .otherMouseDown, .otherMouseUp:
                return hit
            case .mouseMoved, .mouseEntered, .mouseExited, .cursorUpdate, .scrollWheel, .rightMouseDown, .rightMouseUp:
                return nil
            case .leftMouseDown where event?.modifierFlags.contains(.control) == true:
                return nil
            default:
                return isOnCloseButton(convert(point, from: superview)) ? nil : hit
            }
        }

        override func mouseDown(with event: NSEvent) {
            pressed = event
            area.onPress()
            if event.clickCount == 2 { area.onDoubleClick() }
        }

        override func mouseDragged(with event: NSEvent) {
            guard let pressed else { return }
            let (start, now) = (pressed.locationInWindow, event.locationInWindow)
            guard hypot(now.x - start.x, now.y - start.y) >= Self.dragDistance else { return }
            self.pressed = nil
            startDrag(pressed)
        }

        override func mouseUp(with event: NSEvent) { pressed = nil }

        override func otherMouseDown(with event: NSEvent) {
            if event.buttonNumber == 2 { area.onMiddleClick() } else { super.otherMouseDown(with: event) }
        }

        func startDrag(_ press: NSEvent) {
            let writer = NSPasteboardItem()
            guard writer.setString(area.path, forType: .string) else { return }
            let item = NSDraggingItem(pasteboardWriter: writer)
            item.setDraggingFrame(bounds, contents: picture())
            beginDraggingSession(with: [item], event: press, source: self)
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            context == .withinApplication ? .move : []
        }

        private func isOnCloseButton(_ point: NSPoint) -> Bool {
            let right = bounds.maxX - BurinSpacing.xs
            return area.hasCloseButton && point.x >= right - BurinTabChrome.closeSide && point.x <= right
        }

        /// The tab itself is drawn by the window's view, not by this one.
        private func picture() -> NSImage? {
            guard let content = window?.contentView else { return nil }
            let frame = convert(bounds, to: content)
            guard let bitmap = content.bitmapImageRepForCachingDisplay(in: frame) else { return nil }
            content.cacheDisplay(in: frame, to: bitmap)
            let image = NSImage(size: frame.size)
            image.addRepresentation(bitmap)
            return image
        }
    }
}

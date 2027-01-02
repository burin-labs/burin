import AppKit
import XCTest

/// Reads what an offscreen SwiftUI view tells assistive clients.
@MainActor
enum AccessibilityProbe {
    /// SwiftUI builds its accessibility tree only once an assistive client asks for it.
    /// This asks, and takes it back when `test` ends, so later tests run without it.
    static func enable(for test: XCTestCase? = nil) {
        setEnabled(true)
        test?.addTeardownBlock { @MainActor in setEnabled(false) }
    }

    private static func setEnabled(_ enabled: Bool) {
        _ = NSApplication.shared.perform(
            NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: enabled, with: "AXEnhancedUserInterface")
    }

    /// Plain SwiftUI text gives its words as its value, not as its label.
    static func elements(_ words: String, asValue: Bool = false, in root: NSView) -> [NSAccessibilityProtocol] {
        let read = asValue ? #selector(NSView.accessibilityValue) : #selector(NSView.accessibilityLabel)
        func search(_ node: Any) -> [NSAccessibilityProtocol] {
            guard let node = node as? NSObject, node.responds(to: #selector(NSView.accessibilityChildren)) else { return [] }
            let children = node.perform(#selector(NSView.accessibilityChildren))?.takeUnretainedValue() as? [Any] ?? []
            let found = node.responds(to: read) ? node.perform(read)?.takeUnretainedValue() as? String : nil
            let own = found == words ? [unsafeBitCast(node, to: NSAccessibilityProtocol.self)] : []
            return own + children.flatMap(search)
        }
        return search(root)
    }

    /// The labels and text values of every element that touches `frame`, in screen coordinates.
    static func texts(in root: NSView, inside frame: CGRect) -> [String] {
        func search(_ node: Any) -> [String] {
            guard let node = node as? NSObject, node.responds(to: #selector(NSView.accessibilityChildren)) else { return [] }
            let element = unsafeBitCast(node, to: NSAccessibilityProtocol.self)
            let own = element.accessibilityFrame().intersects(frame)
                ? [element.accessibilityLabel(), element.accessibilityValue() as? String].compactMap { $0 } : []
            return own + (element.accessibilityChildren() ?? []).flatMap(search)
        }
        return search(root)
    }
}

//
//  MiddleClickModifier.swift
//  burin
//
//  Adds middle-click (button 3) gesture support to SwiftUI views.
//  Used for closing tabs with middle-click, matching browser/IDE convention.
//
//  IMPORTANT: This overlay must NOT intercept left/right clicks.
//  Only otherMouseDown (middle click) is handled; all other events pass through.
//

import SwiftUI
import AppKit

/// NSView that detects ONLY middle mouse button clicks.
/// Returns nil from hitTest for non-middle-click events so they pass through
/// to the SwiftUI views underneath.
class MiddleClickView: NSView {
    var onMiddleClick: (() -> Void)?

    // Only accept other-mouse events (middle click), not left/right clicks
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }

    // Pass left clicks through by not implementing mouseDown
    // (the default NSView.mouseDown forwards to superview)

    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2 {
            onMiddleClick?()
        } else {
            super.otherMouseDown(with: event)
        }
    }

    // Critical: return nil from hitTest for left/right clicks so they reach SwiftUI
    override func hitTest(_ point: NSPoint) -> NSView? {
        // Check if there's a pending otherMouse event — if so, handle it
        // Otherwise return nil to let clicks pass through to SwiftUI
        guard let currentEvent = NSApp.currentEvent else { return nil }
        if currentEvent.type == .otherMouseDown || currentEvent.type == .otherMouseUp {
            return super.hitTest(point)
        }
        return nil  // Let left/right clicks pass through
    }
}

/// NSViewRepresentable wrapper for middle-click detection.
struct MiddleClickDetector: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> MiddleClickView {
        let view = MiddleClickView()
        view.onMiddleClick = action
        return view
    }

    func updateNSView(_ nsView: MiddleClickView, context: Context) {
        nsView.onMiddleClick = action
    }
}

/// View modifier that adds a middle-click handler.
struct MiddleClickModifier: ViewModifier {
    let action: () -> Void

    func body(content: Content) -> some View {
        content.overlay(
            MiddleClickDetector(action: action)
        )
    }
}

extension View {
    /// Adds a middle-click (mouse button 3) handler to the view.
    func onMiddleClick(perform action: @escaping () -> Void) -> some View {
        modifier(MiddleClickModifier(action: action))
    }
}

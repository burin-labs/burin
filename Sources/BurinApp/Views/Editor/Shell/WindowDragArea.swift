import AppKit
import SwiftUI

/// Makes the empty part of a pane header behave as the title bar it sits in.
///
/// macOS would otherwise move the window for any drag that starts in the title
/// bar, including one that should move a tab or resize a pane. This view takes
/// those drags away from it and hands back only the ones on empty space.
struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ view: DragView, context: Context) {}

    /// A control, because macOS keeps its own window drag off controls only.
    final class DragView: NSControl {
        override var mouseDownCanMoveWindow: Bool { false }
        override var acceptsFirstResponder: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let window, isInTitleBar(of: window) else {
                nextResponder?.mouseDown(with: event)
                return
            }
            if event.clickCount == 2 {
                TitleBarDoubleClick.current().perform(on: window)
            } else {
                window.performDrag(with: event)
            }
        }

        /// A header lower down, such as the assistant's second row, is not.
        private func isInTitleBar(of window: NSWindow) -> Bool {
            !window.styleMask.contains(.fullScreen)
                && convert(bounds, to: nil).midY > window.contentLayoutRect.maxY
        }
    }
}

/// System Settings > Desktop & Dock > "Double-click a window's title bar to".
enum TitleBarDoubleClick: Equatable {
    case zoom, minimize, nothing

    static func current(_ defaults: UserDefaults = .standard) -> TitleBarDoubleClick {
        switch defaults.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": .minimize
        case "None": .nothing
        // Apps cannot ask for "Fill", so it zooms.
        default: .zoom
        }
    }

    @MainActor
    func perform(on window: NSWindow) {
        switch self {
        case .zoom: window.performZoom(nil)
        case .minimize: window.performMiniaturize(nil)
        case .nothing: break
        }
    }
}

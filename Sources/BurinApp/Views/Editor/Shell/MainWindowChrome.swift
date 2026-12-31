import AppKit
import SwiftUI

/// The main window's title, shown in the title bar, the Window menu, and
/// Mission Control.
enum MainWindowTitle {
    static func text(projectName: String?, filePath: String?) -> String {
        let parts = [projectName, filePath.map { ($0 as NSString).lastPathComponent }]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? "Burin Code" : parts.joined(separator: " \u{2014} ")
    }
}

/// Gives the system title bar the theme's color and the open file's proxy
/// icon. Title and double-click behavior stay the system's own.
struct MainWindowChrome: NSViewRepresentable {
    let representedPath: String?
    let backgroundColor: Color

    func makeNSView(context: Context) -> BindingView { BindingView() }

    func updateNSView(_ view: BindingView, context: Context) {
        // An unsaved draft has no file to point at.
        view.representedURL = representedPath.flatMap { path in
            FileManager.default.fileExists(atPath: path) ? URL(fileURLWithPath: path) : nil
        }
        view.color = NSColor(backgroundColor)
        view.apply()
    }

    final class BindingView: NSView {
        var representedURL: URL?
        var color: NSColor?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        func apply() {
            guard let window, let color else { return }
            window.representedURL = representedURL
            window.titlebarAppearsTransparent = true
            window.backgroundColor = color
        }
    }
}

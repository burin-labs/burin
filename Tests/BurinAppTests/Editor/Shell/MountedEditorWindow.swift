import SwiftUI
import XCTest
@testable import BurinApp

/// The whole editor window, offscreen, on a project of its own.
///
/// Make it from a synchronous test: opening a project needs main-actor tasks
/// to run, and none can while an `async` test pumps the run loop.
@MainActor
final class MountedEditorWindow {
    let services = EditorServices()
    let fileSystem: FileSystemModel
    let hosting: NSHostingView<EditorView>
    let directory: URL
    private let window: NSWindow
    private var savedEnvironment: [String: String?] = [:]
    private let ownsDirectory: Bool

    /// `beside` opens a second window on that window's project.
    init(
        files: [String: String] = [:], beside other: MountedEditorWindow? = nil, opensProject: Bool = true,
        fileSystem: FileSystemModel = FileSystemModel(), prepare: (URL) throws -> Void = { _ in }
    ) throws {
        let services = services
        self.fileSystem = fileSystem
        ownsDirectory = other == nil
        directory = other?.directory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("EditorWindow-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, text) in files {
            try text.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try prepare(directory)
        if opensProject { for (key, value) in ["BURIN_UI_AUTOMATION": "1", "BURIN_UI_TEST_PROJECT_PATH": directory.path] {
            savedEnvironment[key] = ProcessInfo.processInfo.environment[key]
            setenv(key, value, 1)
        } }
        hosting = NSHostingView(rootView: EditorView(
            initialProjectPath: opensProject ? directory.path : nil,
            launchOptions: FirstRunLaunchOptions(arguments: []),
            services: services,
            fileSystem: fileSystem
        ))
        window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800),
            styleMask: [.titled, .resizable], backing: .buffered, defer: true
        )
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        hosting.frame = CGRect(x: 0, y: 0, width: 1280, height: 800)
    }

    /// Closes the window and leaves its folder, for a test that reads it after.
    func closeKeepingFiles() { window.contentView = nil }

    func close() {
        window.contentView = nil
        for (key, value) in savedEnvironment {
            if let value { setenv(key, value, 1) } else { unsetenv(key) }
        }
        if ownsDirectory { try? FileManager.default.removeItem(at: directory) }
    }

    func path(_ name: String) -> String { directory.appendingPathComponent(name).path }

    /// Opens a file of this window's project, or of the other one's.
    func open(_ name: String, of other: MountedEditorWindow? = nil) {
        let file = (other ?? self).path(name)
        bringToFront()
        NotificationCenter.default.post(name: .openFileInEditor, object: nil, userInfo: ["filePath": file])
        settle(1)
        XCTAssertEqual(services.conversation.activeFilePath, file, "the switch never happened")
    }

    /// Offscreen windows never get the keyboard, so say it did.
    func bringToFront() {
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
    }

    /// As the red button does: macOS can keep the window and its views.
    func closeKeepingViews() {
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
    }

    func settle(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            hosting.layoutSubtreeIfNeeded()
        }
    }

    @discardableResult
    func wait(_ seconds: TimeInterval = 30, until isDone: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if isDone() { return true }
            settle(0.1)
        }
        return isDone()
    }

    /// The editor's text view.
    var textView: NativeEditorTextView? { textViews.first }

    /// One for each half of a split editor, from left to right.
    var textViews: [NativeEditorTextView] {
        func search(_ view: NSView) -> [NativeEditorTextView] {
            (view as? NativeEditorTextView).map { [$0] } ?? view.subviews.flatMap(search)
        }
        return search(hosting).sorted { $0.convert(NSPoint.zero, to: nil).x < $1.convert(NSPoint.zero, to: nil).x }
    }
}

extension DocumentModel {
    /// Unsaved edits outlive a closed window, and would reach the next test.
    func discardEdits() { change(to: savedContent, basedOn: content) }
}

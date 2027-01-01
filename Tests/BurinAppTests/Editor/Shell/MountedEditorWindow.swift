import BurinCore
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
    private let window: FrontWindow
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
            launchOptions: FirstRunLaunchOptions(arguments: [], welcomesNewUsers: false),
            services: services,
            fileSystem: fileSystem
        ))
        window = FrontWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        hosting.frame = CGRect(x: 0, y: 0, width: 1280, height: 800)
    }

    /// Closes the window and leaves its folder, for a test that reads it after.
    func closeKeepingFiles() {
        window.orderOut(nil)
        window.contentView = nil
    }

    func close() {
        closeKeepingFiles()
        for (key, value) in savedEnvironment {
            if let value { setenv(key, value, 1) } else { unsetenv(key) }
        }
        if ownsDirectory { try? FileManager.default.removeItem(at: directory) }
    }

    /// Call this before sending the mouse's events to the window.
    func takePresses() {
        window.takePresses()
        XCTAssertNil(window.attachedSheet, "a window with a sheet ignores presses")
    }

    func path(_ name: String) -> String { directory.appendingPathComponent(name).path }

    func open(_ name: String) {
        NotificationCenter.default.post(name: .openFileInEditor, object: nil, userInfo: ["filePath": path(name)])
        wait { services.conversation.activeFilePath == path(name) }
        XCTAssertEqual(services.conversation.activeFilePath, path(name), "the switch never happened")
        settle(1)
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
    var textView: NativeEditorTextView? {
        func search(_ view: NSView) -> NativeEditorTextView? {
            view as? NativeEditorTextView ?? view.subviews.lazy.compactMap(search).first
        }
        return search(hosting)
    }
}

/// A window that isn't in front takes a first click for itself.
final class FrontWindow: NSWindow {
    override var isKeyWindow: Bool { true }

    /// SwiftUI ignores presses in a window that was never shown. This one is
    /// shown without a trace: beside every screen, and transparent.
    func takePresses() {
        guard !isVisible else { return }
        alphaValue = 0
        setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        orderFrontRegardless()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    }

    override func constrainFrameRect(_ frame: NSRect, to screen: NSScreen?) -> NSRect { frame }
}

extension DocumentModel {
    /// Unsaved edits outlive a closed window, and would reach the next test.
    func discardEdits() { change(to: savedContent, basedOn: content) }
}

/// Records which thread frees an object.
final class FreeingThread: Sendable {
    let wasMain = MutexBox<Bool?>(initialState: nil)

    private final class Tag {
        let wasMain: MutexBox<Bool?>
        init(_ wasMain: MutexBox<Bool?>) { self.wasMain = wasMain }
        deinit { wasMain.withLock { $0 = Thread.isMainThread } }
    }

    func watch(_ object: AnyObject) {
        objc_setAssociatedObject(object, "FreeingThread", Tag(wasMain), .OBJC_ASSOCIATION_RETAIN)
    }
}

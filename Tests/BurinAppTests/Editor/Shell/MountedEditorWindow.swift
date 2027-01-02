import AcceptanceSupport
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
    let services: EditorServices
    let fileSystem: FileSystemModel
    let hosting: NSHostingView<EditorView>
    let directory: URL
    private let window: FrontWindow
    private let ownsDirectory: Bool

    /// `beside` opens a second window on that window's project.
    init(
        files: [String: String] = [:], beside other: MountedEditorWindow? = nil, opensProject: Bool = true,
        services: EditorServices = EditorServices(), fileSystem: FileSystemModel = FileSystemModel(), prepare: (URL) throws -> Void = { _ in }
    ) throws {
        self.services = services
        self.fileSystem = fileSystem
        ownsDirectory = other == nil
        directory = other?.directory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("EditorWindow-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, text) in files {
            try text.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try prepare(directory)
        if opensProject { services.take(.openProject(path: directory.path)) }
        hosting = NSHostingView(rootView: EditorView(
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

    /// A sheet left open would take the next test's presses, and a draft left
    /// behind its question about unsaved files.
    func close() {
        if let sheet {
            window.endSheet(sheet)
            sheet.orderOut(nil)
        }
        closeKeepingFiles()
        services.documents.closeAll()
        if ownsDirectory { try? FileManager.default.removeItem(at: directory) }
    }

    /// Call this before sending the mouse's events to the window.
    func takePresses() {
        show()
        XCTAssertNil(sheet, "a window with a sheet ignores presses")
    }

    func show() { window.takePresses() }

    /// Only a window that is shown has one. On a Mac without a screen,
    /// `attachedSheet` is nil although the sheet is there.
    var sheet: NSWindow? { NSApplication.shared.windows.first { $0.isVisible && $0.sheetParent === window } }

    func path(_ name: String) -> String { directory.appendingPathComponent(name).path }

    /// The window can take commands once it appears and the editor subscribes.
    func waitForOpenFile() {
        TestWait.until("the window to take Open File") {
            hosting.layoutSubtreeIfNeeded()
            return services.window === window && services.commandViews[.openFileInEditor] != nil
        }
    }

    /// Opens a file of this window's project, or of the other one's.
    func open(_ name: String, of other: MountedEditorWindow? = nil) {
        let file = (other ?? self).path(name)
        waitForOpenFile()
        bringToFront()
        NotificationCenter.default.post(
            name: .openFileInEditor, object: nil, userInfo: ["filePath": file, Notification.isFromPerson: true]
        )
        TestWait.until("the editor to show \(name)") {
            // Release old views here so a closed file can leave memory during the test.
            autoreleasepool {
                hosting.layoutSubtreeIfNeeded()
                guard services.conversation.activeFilePath == file,
                      let document = services.documents[file],
                      let editor = window.firstResponder as? NativeEditorTextView else { return false }
                return editor.editorCoordinator?.document === document && editor.string == document.content
            }
        }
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

/// A window that isn't in front takes a first click for itself.
final class FrontWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    /// A request from outside brings its window forward. A test's stays off the screen.
    override func makeKeyAndOrderFront(_ sender: Any?) {}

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

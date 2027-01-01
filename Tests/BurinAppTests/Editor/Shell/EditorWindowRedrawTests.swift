import SwiftUI
import XCTest
@testable import BurinApp

#if DEBUG
/// The window's root body rebuilds every pane, so frequent events must not run
/// it. Each case also checks that the view showing the value still changed;
/// a count of zero alone would pass on a window that ignored the event.
/// `EditorView` counts its body evaluations in debug builds only.
@MainActor
final class EditorWindowRedrawTests: XCTestCase {
    private var services: EditorServices!
    private var hosting: NSHostingView<EditorView>!
    private var window: NSWindow!
    private var directory: URL!

    private var savedLayout: LayoutPreference!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("EditorWindowRedraw-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("notes.txt")
        try "one\ntwo\nthree\n".write(to: file, atomically: true, encoding: .utf8)

        // Every pane shows, whatever the last run or the person left.
        savedLayout = EditorView.initialLayout
        EditorView.initialLayout = LayoutPreference()
        services = EditorServices()
        hosting = NSHostingView(rootView: EditorView(
            initialProjectPath: nil,
            launchOptions: FirstRunLaunchOptions(arguments: []),
            services: self.services
        ))
        let size = CGSize(width: 1280, height: 800)
        window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.titled, .resizable], backing: .buffered, defer: true
        )
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        hosting.frame = CGRect(origin: .zero, size: size)
        settle(1)
        NotificationCenter.default.post(
            name: .openFileInEditor, object: nil, userInfo: ["filePath": file.path]
        )
        settle(1.5)
    }

    override func tearDown() async throws {
        window.contentView = nil
        window = nil
        hosting = nil
        services = nil
        EditorView.initialLayout = savedLayout
        try FileManager.default.removeItem(at: directory)
    }

    func testCaretMovesReachTheStatusBarWithoutTheWindowBody() throws {
        try expect(bodies: 0, changing: statusBar) { step in
            NotificationCenter.default.post(
                name: .editorCursorMoved, object: nil, userInfo: ["line": 2, "column": 2 + step]
            )
        }
        XCTAssertEqual(services.caret.position, EditorCaret.Position(line: 2, column: 6))
    }

    func testStreamedReplyReachesTheAssistantWithoutTheWindowBody() throws {
        let entry = ChatEntry(kind: .assistantText, text: "Starting")
        _ = services.conversation.tree.append(entry: entry, parentId: nil)
        settle(0.5)
        try expect(bodies: 0, changing: assistant) { step in
            services.conversation.tree.updateEntry(id: entry.id) { $0.text += " token \(step)" }
        }
    }

    func testDividerDragMovesThePaneWithoutTheWindowBody() throws {
        let start = services.paneSizes.assistant
        try expect(bodies: 0, changing: assistant) { step in
            services.paneSizes.assistant = max(start, 360) + CGFloat(20 * (step + 1))
        }
    }

    func testUnsavedEditMarksItsTabWithoutTheWindowBody() throws {
        let document = try XCTUnwrap(services.documents.all.first?.value)
        defer { document.discardEdits() }
        NotificationCenter.default.post(name: .previewTabPromote, object: nil, userInfo: ["filePath": document.filePath])
        settle(0.5)
        try expect(bodies: 0, changing: tabBar) { step in document.change(to: document.content + "edit \(step)", basedOn: document.content) }
        try expect(bodies: 0, changing: belowBreadcrumbs) { _ in document.isDeletedOnDisk = true }
    }

    func testAnotherFileShowsWithoutTheWindowBody() throws {
        let other = directory.appendingPathComponent("other.txt")
        try "four\nfive\n".write(to: other, atomically: true, encoding: .utf8)
        let files = [directory.appendingPathComponent("notes.txt").path, other.path]
        NotificationCenter.default.post(name: .openFileInEditor, object: nil, userInfo: ["filePath": other.path])
        settle(1)
        NotificationCenter.default.post(name: .previewTabPromote, object: nil, userInfo: ["filePath": other.path])
        XCTAssertEqual(Set(services.documents.all.keys), Set(files))

        let text = CGRect(x: 300, y: 100, width: 280, height: 100)
        for region in [tabBar, text] {
            try expect(bodies: 0, changing: region) { services.selection.path = files[$0 % 2] }
            services.selection.path = other.path
            settle(0.3)
        }
    }

    // MARK: - Regions, from the top left of the window

    private var tabBar: CGRect { CGRect(x: 0, y: 0, width: 600, height: WorkbenchHeader.height) }
    private var belowBreadcrumbs: CGRect { CGRect(x: 0, y: WorkbenchHeader.height + 28, width: 600, height: 30) }
    private var statusBar: CGRect { CGRect(x: 640, y: 772, width: 640, height: 28) }
    private var assistant: CGRect { CGRect(x: 600, y: 40, width: 680, height: 700) }

    private func expect(
        bodies expected: Int, changing region: CGRect,
        file: StaticString = #filePath, line: UInt = #line, event: (Int) -> Void
    ) throws {
        // Something still loading would change the pixels by itself.
        var image = try pixels(in: region)
        var isStill = false
        for _ in 0..<20 where !isStill {
            settle(0.3)
            let next = try pixels(in: region)
            isStill = next == image
            image = next
        }
        XCTAssertTrue(isStill, "the window never settled", file: file, line: line)
        let start = EditorView.bodyEvaluations
        for step in 0..<5 {
            event(step)
            settle(0.05)
        }
        let bodies = EditorView.bodyEvaluations - start
        XCTAssertEqual(bodies, expected, "root body evaluations", file: file, line: line)
        XCTAssertNotEqual(try pixels(in: region), image, "the view showing the value did not change", file: file, line: line)
    }

    private func settle(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            hosting.layoutSubtreeIfNeeded()
        }
    }

    private func pixels(in region: CGRect) throws -> Data {
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let scale = CGFloat(rep.pixelsWide) / hosting.bounds.width
        let crop = region.applying(CGAffineTransform(scaleX: scale, y: scale))
        let image = try XCTUnwrap(rep.cgImage?.cropping(to: crop))
        return try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
    }
}
#endif

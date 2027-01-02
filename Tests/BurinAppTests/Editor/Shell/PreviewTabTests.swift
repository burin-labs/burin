import AcceptanceSupport
import SwiftUI
import XCTest
@testable import BurinApp

/// A single click in the sidebar shows a file in a tab that the next one takes over.
@MainActor
final class PreviewTabTests: XCTestCase {
    private var window: MountedEditorWindow!

    override func tearDown() async throws {
        guard let window else { return }
        for document in window.services.documents.all.values { document.discardEdits() }
        WorkspaceStateManager.shared.clear(for: Workspace(primaryPath: window.directory.path))
        window.close()
        self.window = nil
    }

    func testTheNextClickReplacesThePreview() throws {
        try openWindow()
        try click("b.txt")
        try click("c.txt")
        XCTAssertEqual(tabs(), ["a.txt", "c.txt"])
        // A file with a tab of its own leaves the preview where it is.
        try click("a.txt")
        XCTAssertEqual(tabs(), ["a.txt", "c.txt"])
        try click("b.txt")
        XCTAssertEqual(tabs(), ["a.txt", "b.txt"])
    }

    func testAnEditedPreviewStays() throws {
        try openWindow()
        try click("b.txt")
        let document = try XCTUnwrap(window.services.documents[window.path("b.txt")])
        document.change(to: "edited", basedOn: document.content)
        try click("c.txt")
        XCTAssertEqual(tabs(), ["a.txt", "b.txt", "c.txt"])
        XCTAssertEqual(document.content, "edited")
    }

    func testAPreviewInTheOtherHalfStays() throws {
        try openWindow()
        try click("b.txt")
        NotificationCenter.default.post(name: .splitEditorRight, object: nil)
        window.wait { window.textViews.count == 2 }
        try click("c.txt")
        XCTAssertEqual(tabs(), ["a.txt", "b.txt", "c.txt"])
        XCTAssertEqual(window.textViews.map(\.string), ["b", "c"])
        // The new one is the preview now. A click for the left half leaves it alone too.
        let left = try XCTUnwrap(window.textViews.first)
        XCTAssertEqual(left.window?.makeFirstResponder(left), true)
        window.settle(0.3)
        try click("d.txt")
        XCTAssertEqual(window.textViews.map(\.string), ["d", "c"])
        XCTAssertEqual(tabs(), ["a.txt", "b.txt", "c.txt", "d.txt"])
    }

    func testADraggedPreviewStays() throws {
        try openWindow()
        try click("b.txt")
        var order = [window.path("a.txt"), window.path("b.txt")]
        TabDropDelegate(targetPath: order[0], openTabPaths: Binding { order } set: { order = $0 }).move(order[1])
        XCTAssertEqual(order, [window.path("b.txt"), window.path("a.txt")])
        try click("c.txt")
        XCTAssertEqual(tabs(), ["a.txt", "b.txt", "c.txt"])
    }

    func testAPreviewComesBackAsAPreview() throws {
        try openWindow(saved: ["a.txt", "b.txt"], preview: "b.txt")
        XCTAssertEqual(tabs(), ["a.txt", "b.txt"])
        try click("c.txt")
        XCTAssertEqual(tabs(), ["a.txt", "c.txt"])
        TestWait.until("the preview saved") {
            WorkspaceStateManager.shared.load(for: Workspace(primaryPath: self.window.directory.path))?.previewTabPath == self.window.path("c.txt")
        }
    }

    private func openWindow(saved: [String] = ["a.txt"], preview: String? = nil) throws {
        AccessibilityProbe.enable(for: self)
        window = try MountedEditorWindow(files: ["a.txt": "a", "b.txt": "b", "c.txt": "c", "d.txt": "d"]) { directory in
            var state = WorkspaceState.empty
            state.openTabPaths = saved.map { directory.appendingPathComponent($0).path }
            state.selectedFilePath = state.openTabPaths.first
            state.previewTabPath = preview.map { directory.appendingPathComponent($0).path }
            WorkspaceStateManager.shared.saveImmediately(state: state, for: Workspace(primaryPath: directory.path))
        }
        TestWait.until("the last tabs") { self.tabs() == saved }
        window.settle(0.3)
    }

    private func click(_ name: String) throws {
        let label = L10n.Accessibility.file(name)
        TestWait.until("\(name) in the sidebar") {
            self.window.hosting.layoutSubtreeIfNeeded()
            return !AccessibilityProbe.elements(label, in: self.window.hosting).isEmpty
        }
        _ = AccessibilityProbe.elements(label, in: window.hosting).first?.accessibilityPerformPress()
        TestWait.until("\(name) on screen") { self.window.services.selection.path == self.window.path(name) && self.tabs().contains(name) }
        window.settle(0.3)
    }

    /// Closing a tab closes its document.
    private func tabs() -> [String] { window.services.documents.all.keys.map { ($0 as NSString).lastPathComponent }.sorted() }
}

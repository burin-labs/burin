import AppKit
import BurinCore
import XCTest
@testable import BurinApp

/// The question a window asks when a crash left unsaved text in its project.
@MainActor
final class RecoveryPromptTests: XCTestCase {
    private var windows: [MountedEditorWindow] = []

    override func setUp() async throws {
        AccessibilityProbe.enable(for: self)
    }

    override func tearDown() async throws {
        // The last one first: each puts back the environment it found.
        for window in windows.reversed() {
            window.services.documents.all.values.forEach { $0.discardEdits() }
            window.close()
        }
        windows = []
        UnsavedChangesManager.shared.updateCrashCopies()
    }

    func testItListsWhatACrashLeftAndRestoresIt() throws {
        let window = try openAfterACrash()
        try press("Restore Selected", in: window)
        window.wait { window.services.selection.path == window.path("notes.txt") }
        XCTAssertEqual(window.services.documents[window.path("notes.txt")]?.content, "typed before the crash")
    }

    func testNotNowKeepsTheCopiesForTheNextTime() throws {
        let window = try openAfterACrash()
        try press("Not now", in: window)
        XCTAssertTrue(window.wait { window.sheet == nil }, "the question stayed open")

        let next = try MountedEditorWindow(beside: window)
        windows.append(next)
        try press("Restore Selected", in: next)
        next.wait { next.services.selection.path == next.path("notes.txt") }
        XCTAssertEqual(next.services.documents[next.path("notes.txt")]?.content, "typed before the crash")
    }

    private func openAfterACrash() throws -> MountedEditorWindow {
        let earlierRun = CrashCopies(folder: URL(fileURLWithPath: BurinPlatformPaths.burinFile("recovery/unsaved")))
        addTeardownBlock { @MainActor in
            earlierRun.update([])
            earlierRun.finish()
        }
        let window = try MountedEditorWindow(files: ["notes.txt": "saved"]) { directory in
            let edited = DocumentModel(filePath: directory.appendingPathComponent("notes.txt").path)
            edited.projects = [directory.path]
            edited.change(to: "typed before the crash", basedOn: edited.content)
            earlierRun.update([edited])
            earlierRun.finish()
            edited.discardEdits()
        }
        windows.append(window)
        return window
    }

    /// Presses a button of the question, which has to list the file.
    private func press(_ label: String, in window: MountedEditorWindow) throws {
        window.show()
        window.wait { window.sheet != nil }
        let content = try XCTUnwrap(window.sheet?.contentView, "the unsaved text was never offered")
        var button: NSAccessibilityProtocol?
        window.wait {
            content.layoutSubtreeIfNeeded()
            button = AccessibilityProbe.elements(label, in: content)
                .first { $0.accessibilityRole() == .button && $0.isAccessibilityEnabled() }
            return button != nil
        }
        let texts = AccessibilityProbe.texts(in: content, inside: .infinite)
        XCTAssertTrue(texts.contains { $0.contains("notes.txt") }, "the file is not listed: \(texts)")
        XCTAssertEqual(button?.accessibilityPerformPress(), true, "\(label) cannot be pressed: \(texts)")
    }
}

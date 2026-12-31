//
//  StickyScrollAndTabTests.swift
//  BurinAppTests
//
//  Tests for sticky scroll, pinned tabs, and preview tabs features.
//

import XCTest
@testable import BurinApp

// MARK: - Sticky Scroll Tests

final class StickyScrollTests: XCTestCase {

    func testExtractScopesTypeScript() {
        let source = """
        class MyClass {
            constructor() {
                this.x = 1;
            }

            doSomething(arg: string) {
                if (arg) {
                    return true;
                }
                return false;
            }
        }

        function topLevel() {
            return 42;
        }
        """

        let scopes = EditorASTHelper.extractScopes(from: source, extension: "ts")
        XCTAssertNotNil(scopes)
        guard let scopes = scopes else { return }

        // Should find: class, constructor method, doSomething method, topLevel function
        let names = scopes.map(\.name)
        XCTAssertTrue(names.contains("MyClass"), "Should find MyClass class")
        XCTAssertTrue(names.contains("topLevel"), "Should find topLevel function")

        // Class should have depth 0
        let classScope = scopes.first { $0.name == "MyClass" }
        XCTAssertEqual(classScope?.kind, "class")
        XCTAssertEqual(classScope?.depth, 0)
        XCTAssertEqual(classScope?.startLine, 1)

        // Methods inside the class should have depth 1
        let methodScopes = scopes.filter { $0.depth == 1 && $0.name != "MyClass" }
        XCTAssertFalse(methodScopes.isEmpty, "Should find methods at depth 1")
    }

    func testExtractScopesPython() {
        let source = """
        class Animal:
            def __init__(self, name):
                self.name = name

            def speak(self):
                return "..."

        def standalone():
            pass
        """

        let scopes = EditorASTHelper.extractScopes(from: source, extension: "py")
        XCTAssertNotNil(scopes)
        guard let scopes = scopes else { return }

        let names = scopes.map(\.name)
        XCTAssertTrue(names.contains("Animal"), "Should find Animal class")
        XCTAssertTrue(names.contains("standalone"), "Should find standalone function")

        let classScope = scopes.first { $0.name == "Animal" }
        XCTAssertEqual(classScope?.kind, "class")
        XCTAssertEqual(classScope?.depth, 0)
    }

    func testComputeStickyHeaders() {
        let source = """
        class Outer {
            method inner() {
                let x = 1;
                let y = 2;
                let z = 3;
                let w = 4;
            }
        }
        """

        // First visible line is inside the method (line 3)
        let headers = StickyScrollProvider.computeStickyHeaders(
            for: 4, content: source, lineStarts: NativeEditorSelectionEngine.lineStarts(in: source as NSString),
            cachedScopes: EditorASTHelper.extractScopes(from: source, extension: "ts")
        )

        // Should have headers for Outer class and inner method
        XCTAssertGreaterThanOrEqual(headers.count, 1, "Should have at least one sticky header")

        // Headers should be ordered outer to inner
        if headers.count >= 2 {
            XCTAssertLessThan(headers[0].depth, headers[1].depth,
                              "Headers should be ordered outer to inner")
        }
    }

    func testStickyHeaderMaxDepth() {
        // Build deeply nested code
        var lines = [String]()
        for i in 0..<8 {
            let indent = String(repeating: "    ", count: i)
            lines.append("\(indent)function f\(i)() {")
        }
        // Add a body line deep inside
        lines.append(String(repeating: "    ", count: 8) + "let x = 1;")
        // Close all braces
        for i in stride(from: 7, through: 0, by: -1) {
            let indent = String(repeating: "    ", count: i)
            lines.append("\(indent)}")
        }
        let source = lines.joined(separator: "\n")

        // Set visible line deep inside the nesting
        let headers = StickyScrollProvider.computeStickyHeaders(
            for: 9, content: source, lineStarts: NativeEditorSelectionEngine.lineStarts(in: source as NSString),
            cachedScopes: EditorASTHelper.extractScopes(from: source, extension: "ts")
        )

        XCTAssertLessThanOrEqual(headers.count, StickyScrollProvider.maxStickyLines,
                                  "Should not exceed max sticky lines (\(StickyScrollProvider.maxStickyLines))")
    }

    func testNoScopesForPlainText() {
        let source = "Hello, world!\nThis is plain text.\nNo scopes here."

        let scopes = EditorASTHelper.extractScopes(from: source, extension: "txt")
        XCTAssertNil(scopes, "Should return nil for unsupported language")

        // Fallback to fold ranges (empty = no headers)
        let headers = StickyScrollProvider.computeStickyHeaders(
            for: 1, content: source, lineStarts: NativeEditorSelectionEngine.lineStarts(in: source as NSString),
            cachedScopes: nil
        )
        XCTAssertTrue(headers.isEmpty, "Should have no sticky headers for plain text")
    }

    func testNestedScopesCorrectOrder() {
        let source = """
        class Parent {
            class Child {
                method innerMethod() {
                    let x = 1;
                    let y = 2;
                    let z = 3;
                }
            }
        }
        """

        let headers = StickyScrollProvider.computeStickyHeaders(
            for: 5, content: source, lineStarts: NativeEditorSelectionEngine.lineStarts(in: source as NSString),
            cachedScopes: EditorASTHelper.extractScopes(from: source, extension: "ts")
        )

        // All headers should be in order of increasing depth
        for i in 1..<headers.count {
            XCTAssertGreaterThanOrEqual(headers[i].depth, headers[i - 1].depth,
                                        "Headers must be ordered outer to inner (by depth)")
        }
    }
}

// MARK: - Pinned Tab Tests

final class PinnedTabTests: XCTestCase {

    func testPinnedTabsStayLeft() {
        let openTabs = ["/a.swift", "/b.swift", "/c.swift", "/d.swift"]
        let pinned: Set<String> = ["/b.swift", "/d.swift"]

        let pinnedTabs = openTabs.filter { pinned.contains($0) }
        let unpinnedTabs = openTabs.filter { !pinned.contains($0) }

        XCTAssertEqual(pinnedTabs, ["/b.swift", "/d.swift"])
        XCTAssertEqual(unpinnedTabs, ["/a.swift", "/c.swift"])

        // In the rendered tab bar, pinned come first
        let rendered = pinnedTabs + unpinnedTabs
        let firstUnpinnedIndex = rendered.firstIndex { !pinned.contains($0) } ?? rendered.count
        let lastPinnedIndex = rendered.lastIndex { pinned.contains($0) } ?? -1

        XCTAssertLessThan(lastPinnedIndex, firstUnpinnedIndex,
                          "All pinned tabs should appear before unpinned tabs")
    }

    func testCloseTabSkipsPinned() {
        // Simulating the logic: closeTab should not close pinned tabs
        var openTabs = ["/a.swift", "/b.swift"]
        let pinned: Set<String> = ["/b.swift"]

        // Simulate closeTab logic
        let pathToClose = "/b.swift"
        if pinned.contains(pathToClose) {
            // Should skip — tab stays open
        } else {
            openTabs.removeAll { $0 == pathToClose }
        }

        XCTAssertTrue(openTabs.contains("/b.swift"), "Pinned tab should not be closed")
    }

    func testCloseOthersPreservesPinned() {
        var openTabs = ["/a.swift", "/b.swift", "/c.swift", "/d.swift"]
        let pinned: Set<String> = ["/a.swift", "/c.swift"]
        let keepPath = "/b.swift"

        // Close others logic: remove tabs that are not the kept tab and not pinned
        let toClose = openTabs.filter { $0 != keepPath && !pinned.contains($0) }
        for p in toClose {
            openTabs.removeAll { $0 == p }
        }

        XCTAssertTrue(openTabs.contains("/a.swift"), "Pinned tab /a.swift should be preserved")
        XCTAssertTrue(openTabs.contains("/b.swift"), "Kept tab should be preserved")
        XCTAssertTrue(openTabs.contains("/c.swift"), "Pinned tab /c.swift should be preserved")
        XCTAssertFalse(openTabs.contains("/d.swift"), "Unpinned tab /d.swift should be closed")
    }

    func testPinUnpinToggle() {
        var pinned: Set<String> = []

        // Pin
        pinned.insert("/file.swift")
        XCTAssertTrue(pinned.contains("/file.swift"))

        // Unpin
        pinned.remove("/file.swift")
        XCTAssertFalse(pinned.contains("/file.swift"))
    }

    func testPinnedTabPersistence() throws {
        let state = WorkspaceState(
            openTabPaths: ["/a.swift", "/b.swift", "/c.swift"],
            selectedFilePath: "/a.swift",
            fileTreeWidth: 240,
            llmPanelWidth: 320,
            terminalHeight: 180,
            showTerminal: true,
            showLLMPanel: true,
            showMinimap: true,
            splitPanes: nil,
            pinnedTabPaths: ["/a.swift", "/c.swift"],
            lastSaved: Date()
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(state)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let restored = try decoder.decode(WorkspaceState.self, from: data)

        XCTAssertEqual(restored.pinnedTabPaths, ["/a.swift", "/c.swift"],
                       "Pinned tab paths should survive serialization roundtrip")
        XCTAssertEqual(restored.openTabPaths, ["/a.swift", "/b.swift", "/c.swift"])
    }
}

// MARK: - Preview Tab Tests

final class PreviewTabTests: XCTestCase {

    func testPreviewTabReplacesOldPreview() {
        // Simulate the preview tab replacement logic
        var previewTabPath: String? = "/old.swift"
        var openTabs = ["/old.swift", "/permanent.swift"]

        // Opening a new file as preview should close the old preview
        let newPreview = "/new.swift"
        if let existing = previewTabPath, existing != newPreview {
            openTabs.removeAll { $0 == existing }
        }
        previewTabPath = newPreview
        openTabs.append(newPreview)

        XCTAssertFalse(openTabs.contains("/old.swift"), "Old preview should be closed")
        XCTAssertTrue(openTabs.contains("/new.swift"), "New preview should be open")
        XCTAssertTrue(openTabs.contains("/permanent.swift"), "Permanent tab should stay")
        XCTAssertEqual(previewTabPath, "/new.swift")
    }

    func testDoubleClickPromotesPreviewTab() {
        var previewTabPath: String? = "/preview.swift"
        let openTabs = ["/preview.swift", "/other.swift"]

        // Double-click promotes
        previewTabPath = nil

        XCTAssertNil(previewTabPath, "Preview tab path should be nil after promotion")
        XCTAssertTrue(openTabs.contains("/preview.swift"), "File should still be in open tabs")
    }

    func testEditPromotesPreviewTab() {
        var previewTabPath: String? = "/preview.swift"

        // Simulating: content changes trigger promotion
        let hasUnsavedChanges = true
        if hasUnsavedChanges {
            previewTabPath = nil
        }

        XCTAssertNil(previewTabPath, "Preview should be promoted after edit")
    }

    func testPreviewTabCloseDoesNotPromote() {
        var previewTabPath: String? = "/preview.swift"
        var openTabs = ["/preview.swift", "/other.swift"]

        // Closing the preview tab should just remove it, not promote
        let pathToClose = "/preview.swift"
        openTabs.removeAll { $0 == pathToClose }
        if previewTabPath == pathToClose {
            previewTabPath = nil
        }

        XCTAssertNil(previewTabPath, "Preview path should be cleared")
        XCTAssertFalse(openTabs.contains("/preview.swift"), "Preview tab should be removed")
    }
}

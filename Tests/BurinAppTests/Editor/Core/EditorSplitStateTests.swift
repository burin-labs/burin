import XCTest
@testable import BurinApp

@MainActor
final class EditorSplitStateTests: XCTestCase {

    // MARK: - Initial state

    func testInitialStateIsSinglePane() {
        let state = EditorSplitState()
        XCTAssertFalse(state.isSplit)
        XCTAssertEqual(state.root.allPanes.count, 1)
    }

    func testInitialFocusedPaneMatchesRoot() {
        let state = EditorSplitState()
        if case .leaf(let pane) = state.root {
            XCTAssertEqual(state.focusedPane, pane)
        } else {
            XCTFail("Expected leaf root")
        }
    }

    // MARK: - File selection

    func testSelectFile() {
        let state = EditorSplitState()
        state.selectFile("/foo/bar.swift")
        XCTAssertEqual(state.file(for: state.focusedPane), "/foo/bar.swift")
    }

    func testSelectFileUpdatesOnlyFocusedPane() {
        let state = EditorSplitState()
        state.selectFile("/foo/a.swift")
        let firstPane = state.focusedPane

        state.split(direction: .horizontal)
        let secondPane = state.focusedPane
        XCTAssertNotEqual(firstPane, secondPane)

        state.selectFile("/foo/b.swift")
        XCTAssertEqual(state.file(for: firstPane), "/foo/a.swift")
        XCTAssertEqual(state.file(for: secondPane), "/foo/b.swift")
    }

    // MARK: - Splitting

    func testSplitHorizontalCreatesTwoPanes() {
        let state = EditorSplitState()
        state.split(direction: .horizontal)
        XCTAssertTrue(state.isSplit)
        XCTAssertEqual(state.root.allPanes.count, 2)
    }

    func testSplitVerticalCreatesTwoPanes() {
        let state = EditorSplitState()
        state.split(direction: .vertical)
        XCTAssertTrue(state.isSplit)
        XCTAssertEqual(state.root.allPanes.count, 2)
    }

    func testSplitCopiesFileToNewPane() {
        let state = EditorSplitState()
        state.selectFile("/foo/test.swift")
        let originalPane = state.focusedPane

        state.split(direction: .horizontal)
        let newPane = state.focusedPane
        XCTAssertNotEqual(originalPane, newPane)
        XCTAssertEqual(state.file(for: newPane), "/foo/test.swift")
    }

    func testNestedSplit() {
        let state = EditorSplitState()
        state.split(direction: .horizontal)
        state.split(direction: .vertical)
        XCTAssertEqual(state.root.allPanes.count, 3)
    }

    // MARK: - Closing panes

    func testClosePaneCollapsesToSingle() {
        let state = EditorSplitState()
        let originalPane = state.focusedPane
        state.split(direction: .horizontal)
        let newPane = state.focusedPane

        state.closePane(newPane)
        XCTAssertFalse(state.isSplit)
        XCTAssertEqual(state.root.allPanes.count, 1)
        XCTAssertEqual(state.focusedPane, originalPane)
    }

    func testCloseLastPaneDoesNothing() {
        let state = EditorSplitState()
        let pane = state.focusedPane
        state.closePane(pane)
        // Should still have one pane
        XCTAssertFalse(state.isSplit)
        XCTAssertEqual(state.root.allPanes.count, 1)
    }

    func testClosePaneRemovesFileMapping() {
        let state = EditorSplitState()
        state.selectFile("/foo/a.swift")
        state.split(direction: .horizontal)
        let newPane = state.focusedPane
        state.selectFile("/foo/b.swift")

        state.closePane(newPane)
        XCTAssertNil(state.file(for: newPane))
    }

    // MARK: - SplitNode

    func testSplitNodeAllPanesLeaf() {
        let pane = PaneID()
        let node = SplitNode.leaf(pane)
        XCTAssertEqual(node.allPanes, [pane])
    }

    func testSplitNodeAllPanesSplit() {
        let p1 = PaneID()
        let p2 = PaneID()
        let node = SplitNode.split(id: UUID(), direction: .horizontal, first: .leaf(p1), second: .leaf(p2))
        XCTAssertEqual(node.allPanes.count, 2)
        XCTAssertTrue(node.allPanes.contains(p1))
        XCTAssertTrue(node.allPanes.contains(p2))
    }

    func testSplitNodeDirection() {
        let node = SplitNode.split(id: UUID(), direction: .vertical, first: .leaf(PaneID()), second: .leaf(PaneID()))
        XCTAssertEqual(node.direction, .vertical)

        let leaf = SplitNode.leaf(PaneID())
        XCTAssertNil(leaf.direction)
    }
}

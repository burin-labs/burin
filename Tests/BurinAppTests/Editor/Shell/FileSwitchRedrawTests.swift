import SwiftUI
import XCTest
@testable import BurinApp

#if DEBUG
/// Switching files changes the editor, its tab, the breadcrumb, the outline and
/// the status bar. The assistant, the file sidebar and the run menu show nothing
/// that changed, so their bodies must not run.
@MainActor
final class FileSwitchRedrawTests: XCTestCase {
    private static let quietPanes = [
        "LLMPanelView", "CatalogModelPickerButton", "ProjectSidebarView", "FileTreeView", "FileNodeView",
        "RunConfigDropdown"
    ]

    private var window: MountedEditorWindow!
    private var savedTextSize: Any?

    override func setUp() async throws {
        savedTextSize = UserDefaults.standard.object(forKey: BurinFontScaleArea.ui.defaultsKey)
    }

    override func tearDown() async throws {
        UserDefaults.standard.set(savedTextSize, forKey: BurinFontScaleArea.ui.defaultsKey)
        window?.close()
        window = nil
    }

    private func openWindow() throws {
        let rowsBefore = BodyCounts.counts["FileNodeView", default: 0]
        window = try MountedEditorWindow(files: ["one.txt": "one\n", "two.txt": "two\n"])
        XCTAssertTrue(window.wait { BodyCounts.counts["FileNodeView", default: 0] > rowsBefore }, "the project never opened")
        waitUntilIdle()
        // Both files open, so a switch only changes which one shows.
        window.open("one.txt")
        window.open("two.txt")
        waitUntilIdle()
    }

    func testSwitchingFilesLeavesTheOtherPanesAlone() throws {
        try openWindow()
        let redraws = redraws {
            for step in 0..<6 { window.open(step.isMultiple(of: 2) ? "one.txt" : "two.txt") }
        }
        for view in Self.quietPanes {
            XCTAssertGreaterThan(BodyCounts.counts[view, default: 0], 0, "\(view) was never on screen")
            XCTAssertEqual(redraws[view], 0, "\(view) redrew while switching files")
        }
    }

    /// Fonts read the text size from user defaults, which nothing observes.
    func testAChangedTextSizeStillReachesTheAssistantAndRunMenu() throws {
        try openWindow()
        let redraws = redraws {
            UserDefaults.standard.set(3, forKey: BurinFontScaleArea.ui.defaultsKey)
            ThemeManager.shared.objectWillChange.send()
            window.settle(1)
        }
        for view in ["LLMPanelView", "RunConfigDropdown"] {
            XCTAssertGreaterThan(redraws[view, default: 0], 0, "\(view) kept the old text size")
        }
    }

    private func redraws(during change: () -> Void) -> [String: Int] {
        let before = BodyCounts.counts
        change()
        let redraws = BodyCounts.counts.reduce(into: [:]) { $0[$1.key] = $1.value - before[$1.key, default: 0] }
        print("REDRAWS", redraws.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" })
        return redraws
    }

    /// Launch work, such as model probes, redraws the panes on its own.
    private func waitUntilIdle() {
        for _ in 0..<20 {
            let before = BodyCounts.counts
            window.settle(1.5)
            if BodyCounts.counts == before { return }
        }
        XCTFail("the window never stopped redrawing")
    }
}
#endif

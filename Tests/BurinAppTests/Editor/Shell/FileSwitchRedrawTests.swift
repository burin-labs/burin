import AcceptanceSupport
import Combine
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
    private var savedArguments: [String: Any] = [:]

    override func setUp() async throws {
        savedArguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
    }

    override func tearDown() async throws {
        UserDefaults.standard.setVolatileDomain(savedArguments, forName: UserDefaults.argumentDomain)
        window?.close()
        window = nil
    }

    private func openWindow() throws {
        forgetLocalModels()
        window = try MountedEditorWindow(files: ["one.txt": "one\n", "two.txt": "two\n"])
        waitUntilLaunched(window)
        // Both files open, so a switch only changes which one shows.
        window.open("one.txt")
        window.open("two.txt")
        waitUntilIdle()
    }

    /// A program that describes the sidebar's files can start long after launch,
    /// and each start makes the app choose its model again. That redraws the
    /// assistant too, so a switch counts only if the choice stayed untouched.
    func testSwitchingFilesLeavesTheOtherPanesAlone() throws {
        try openWindow()
        var modelChanges = 0
        let watch = ModelRegistry.shared.objectWillChange.sink { modelChanges += 1 }
        defer { watch.cancel() }
        var (counted, disturbed, windowRedraws) = (0, 0, 0)
        var total: [String: Int] = [:]
        while counted < 6 {
            modelChanges = 0
            let windowBodies = EditorView.bodyEvaluations
            let redraws = redraws { window.open((counted + disturbed).isMultiple(of: 2) ? "one.txt" : "two.txt") }
            guard modelChanges == 0 else {
                disturbed += 1
                guard disturbed < 12 else { return XCTFail("switching files keeps changing the model choice") }
                waitUntilIdle()
                continue
            }
            total.merge(redraws, uniquingKeysWith: +)
            windowRedraws += EditorView.bodyEvaluations - windowBodies
            counted += 1
        }
        XCTAssertEqual(windowRedraws, 0, "the whole window redrew while switching files")
        for view in Self.quietPanes {
            XCTAssertGreaterThan(BodyCounts.counts[view, default: 0], 0, "\(view) was never on screen")
            XCTAssertEqual(total[view], 0, "\(view) redrew while switching files")
        }
    }

    /// Fonts read the text size from user defaults, which nothing observes.
    func testAChangedTextSizeStillReachesTheAssistantAndRunMenu() throws {
        try openWindow()
        let redraws = redraws {
            // Only this process sees the argument domain; saved settings are shared by every test process.
            UserDefaults.standard.setVolatileDomain(
                savedArguments.merging([BurinFontScaleArea.ui.defaultsKey: 3]) { $1 }, forName: UserDefaults.argumentDomain
            )
            ThemeManager.shared.objectWillChange.send()
            window.settle(1)
        }
        for view in ["LLMPanelView", "RunConfigDropdown"] {
            XCTAssertGreaterThan(redraws[view, default: 0], 0, "\(view) kept the old text size")
        }
    }

    /// The picker reads the model from a cache, so whatever changes the model
    /// has to clear it and redraw the picker.
    func testChangedModelSettingsStillReachTheModelPicker() throws {
        try openWindow()
        for (change, object) in [
            (LocalLLMSettings.didChange, UserDefaults.standard as AnyObject),
            (WatchedEnvFile.didChange, LocalLLMSettings.environmentFile)
        ] {
            let redraws = redraws {
                NotificationCenter.default.post(name: change, object: object)
                window.settle(1)
            }
            XCTAssertGreaterThan(redraws["CatalogModelPickerButton", default: 0], 0, change.rawValue)
        }
    }

    /// The panes skip the window's redraws, so each has to notice a theme itself.
    /// Both themes are dark: a change between light and dark redraws everything.
    func testPanesTakeANewThemeWithoutAChangeOfAppearance() throws {
        let themes = ThemeManager.shared
        let (pack, scheme) = (themes.themePack, themes.colorScheme)
        defer { (themes.themePack, themes.colorScheme) = (pack, scheme) }
        themes.colorScheme = .dark
        themes.themePack = .cornflowerGarden
        try openWindow()
        let before = try picture(of: window)
        themes.themePack = .heritageViolet
        window.settle(2)
        let after = try picture(of: window)

        forgetLocalModels()
        let fresh = try MountedEditorWindow(beside: window)
        defer { fresh.close() }
        waitUntilLaunched(fresh)
        fresh.services.selection.path = window.services.selection.path
        fresh.settle(3)
        let expected = try picture(of: fresh)

        let sizes = window.services.paneSizes
        for (name, pane) in [
            ("sidebar", 0..<sizes.fileTree), ("assistant", window.hosting.bounds.width - sizes.assistant..<window.hosting.bounds.width)
        ] {
            XCTAssertGreaterThan(difference(before, after, across: pane), 0.2, "\(name) shows both themes alike")
            XCTAssertLessThan(difference(after, expected, across: pane), 0.01, "\(name) kept colors of the old theme")
        }
    }

    private func picture(of window: MountedEditorWindow) throws -> NSBitmapImageRep {
        let view = window.hosting
        let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        return image
    }

    /// The share of sampled points whose color differs.
    private func difference(_ one: NSBitmapImageRep, _ two: NSBitmapImageRep, across pane: Range<CGFloat>) -> Double {
        let scale = CGFloat(one.pixelsWide) / window.hosting.bounds.width
        var (different, total) = (0, 0)
        for x in stride(from: Int(pane.lowerBound * scale) + 6, to: Int(pane.upperBound * scale) - 6, by: 7) {
            for y in stride(from: 4, to: one.pixelsHigh - 60, by: 7) {
                guard let a = one.colorAt(x: x, y: y), let b = two.colorAt(x: x, y: y) else { continue }
                total += 1
                let gap = max(
                    abs(a.redComponent - b.redComponent), abs(a.greenComponent - b.greenComponent),
                    abs(a.blueComponent - b.blueComponent)
                )
                if gap > 0.012 { different += 1 }
            }
        }
        return Double(different) / Double(max(total, 1))
    }

    private func redraws(during change: () -> Void) -> [String: Int] {
        let before = BodyCounts.counts
        change()
        return BodyCounts.counts.reduce(into: [:]) { $0[$1.key] = $1.value - before[$1.key, default: 0] }
    }

    private static let localModelKeys = ["burin_ollamaAvailable", "burin_llamacppAvailable"]

    /// The assistant saves what it finds when a window opens.
    private func forgetLocalModels() { Self.localModelKeys.forEach(UserDefaults.standard.removeObject) }

    /// A window redraws its panes on its own until its project is open and the
    /// assistant knows its models. On a busy machine that work can rest for
    /// longer than any pause that looks like its end.
    private func waitUntilLaunched(_ window: MountedEditorWindow) {
        let conversation = window.services.conversation
        TestWait.until("the project opened") {
            conversation.projectRoot == window.directory.path && conversation.chatHistory.isLoaded && conversation.openingWorkspace == nil
        }
        TestWait.until("the search for local models") {
            Self.localModelKeys.allSatisfy { UserDefaults.standard.object(forKey: $0) != nil }
        }
        // The last check asked for is the only one that reports.
        var isChecked = false
        Task {
            await BurinSessionReadiness.shared.refresh(projectRoot: window.directory.path)
            isChecked = true
        }
        TestWait.until("the assistant's checks") { isChecked }
        waitUntilIdle()
    }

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

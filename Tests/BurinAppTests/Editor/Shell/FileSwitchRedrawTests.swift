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

    private var services: EditorServices!
    private var hosting: NSHostingView<EditorView>!
    private var window: NSWindow!
    private var directory: URL!
    private var savedEnvironment: [String: String?] = [:]
    private var savedTextSize: Any?

    override func setUp() async throws {
        savedTextSize = UserDefaults.standard.object(forKey: BurinFontScaleArea.ui.defaultsKey)
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileSwitchRedraw-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in ["one.txt", "two.txt"] {
            try "\(name)\n".write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        for (key, value) in ["BURIN_UI_AUTOMATION": "1", "BURIN_UI_TEST_PROJECT_PATH": directory.path] {
            savedEnvironment[key] = ProcessInfo.processInfo.environment[key]
            setenv(key, value, 1)
        }
    }

    /// Called from the test, not `setUp`: opening a project needs main-actor
    /// tasks to run, and none can while an async `setUp` pumps the run loop.
    private func openWindow() {
        services = EditorServices()
        hosting = NSHostingView(rootView: EditorView(
            initialProjectPath: directory.path,
            launchOptions: FirstRunLaunchOptions(arguments: []),
            services: self.services
        ))
        window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800),
            styleMask: [.titled, .resizable], backing: .buffered, defer: true
        )
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        hosting.frame = CGRect(x: 0, y: 0, width: 1280, height: 800)

        let rowsBefore = BodyCounts.counts["FileNodeView", default: 0]
        for _ in 0..<60 where BodyCounts.counts["FileNodeView", default: 0] == rowsBefore { settle(0.5) }
        XCTAssertGreaterThan(BodyCounts.counts["FileNodeView", default: 0], rowsBefore, "the project never opened")
        waitUntilIdle()
        // Both files open, so a switch only changes which one shows.
        open("one.txt")
        open("two.txt")
        waitUntilIdle()
    }

    override func tearDown() async throws {
        UserDefaults.standard.set(savedTextSize, forKey: BurinFontScaleArea.ui.defaultsKey)
        window.contentView = nil
        window = nil
        hosting = nil
        services = nil
        for (key, value) in savedEnvironment {
            if let value { setenv(key, value, 1) } else { unsetenv(key) }
        }
        try FileManager.default.removeItem(at: directory)
    }

    func testSwitchingFilesLeavesTheOtherPanesAlone() {
        openWindow()
        let redraws = redraws {
            for step in 0..<6 { open(step.isMultiple(of: 2) ? "one.txt" : "two.txt") }
        }
        for view in Self.quietPanes {
            XCTAssertGreaterThan(BodyCounts.counts[view, default: 0], 0, "\(view) was never on screen")
            XCTAssertEqual(redraws[view], 0, "\(view) redrew while switching files")
        }
    }

    /// Fonts read the text size from user defaults, which nothing observes.
    func testAChangedTextSizeStillReachesTheQuietPanes() {
        openWindow()
        let redraws = redraws {
            UserDefaults.standard.set(3, forKey: BurinFontScaleArea.ui.defaultsKey)
            ThemeManager.shared.objectWillChange.send()
            settle(1)
        }
        for view in ["LLMPanelView", "ProjectSidebarView", "RunConfigDropdown"] {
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

    private func open(_ name: String) {
        let path = directory.appendingPathComponent(name).path
        NotificationCenter.default.post(name: .openFileInEditor, object: nil, userInfo: ["filePath": path])
        settle(1)
        XCTAssertEqual(services.conversation.activeFilePath, path, "the switch never happened")
    }

    /// Launch work, such as model probes, redraws the panes on its own.
    private func waitUntilIdle() {
        for _ in 0..<20 {
            let before = BodyCounts.counts
            settle(1.5)
            if BodyCounts.counts == before { return }
        }
        XCTFail("the window never stopped redrawing")
    }

    private func settle(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            hosting.layoutSubtreeIfNeeded()
        }
    }
}
#endif

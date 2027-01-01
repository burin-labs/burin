import BurinCore
import XCTest
@testable import BurinApp

#if DEBUG
/// The app starts Harn in the background many times, for example to describe
/// files. A start that brings the model list the app already has changes nothing.
@MainActor
final class HarnStartRedrawTests: XCTestCase {
    func testAStartWithTheSameModelListLeavesTheAssistantAlone() throws {
        let window = try MountedEditorWindow(files: ["one.txt": "one\n"])
        defer { window.close() }
        XCTAssertTrue(window.wait { window.services.conversation.projectRoot == window.directory.path }, "the project never opened")
        // The first start may bring a list the app has not seen.
        try describeFiles(in: window)
        waitUntilIdle(window)

        var choices = 0
        let watch = ModelRegistry.shared.objectWillChange.sink { choices += 1 }
        defer { watch.cancel() }
        let before = BodyCounts.counts["LLMPanelView", default: 0]
        XCTAssertGreaterThan(before, 0, "the assistant was never on screen")
        try describeFiles(in: window)
        window.settle(2)
        XCTAssertEqual(choices, 0, "the app chose its model again")
        XCTAssertEqual(BodyCounts.counts["LLMPanelView", default: 0], before, "the assistant redrew")
    }

    /// Runs the same program as the file sidebar, to its end.
    private func describeFiles(in window: MountedEditorWindow) throws {
        var output: String??
        let root = window.directory.path
        Task { output = await FileBlurbGenerationService.run(projectRoot: root, visiblePaths: [], background: true) }
        XCTAssertTrue(window.wait(120) { output != nil }, "Harn never finished")
        XCTAssertNotNil(try XCTUnwrap(output), "Harn did not run")
    }

    private func waitUntilIdle(_ window: MountedEditorWindow) {
        for _ in 0..<20 {
            let before = BodyCounts.counts
            window.settle(1.5)
            if BodyCounts.counts == before { return }
        }
        XCTFail("the window never stopped redrawing")
    }
}
#endif

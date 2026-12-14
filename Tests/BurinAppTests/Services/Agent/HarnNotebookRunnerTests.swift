import AcceptanceSupport
import BurinCore
import Combine
import XCTest
@testable import BurinApp

@MainActor
final class HarnNotebookRunnerTests: XCTestCase {
    func testNotebookCellCompletesThroughSharedTurn() async throws {
        let notebook = try await runCell("harness.stdio.println(\"notebook-before-result\")")
        XCTAssertEqual(notebook.cells[0].status, .success, notebook.cells[0].output)
        XCTAssertTrue(notebook.cells[0].output.contains("notebook-before-result"), notebook.cells[0].output)
    }

    func testInvalidNotebookCellDoesNotCompleteSuccessfully() async throws {
        let notebook = try await runCell("let value =")
        XCTAssertEqual(notebook.cells[0].status, .error, notebook.cells[0].output)
        XCTAssertTrue(notebook.cells[0].output.contains("Compilation error"), notebook.cells[0].output)
    }

    func testFailedNotebookCellDoesNotCompleteSuccessfully() async throws {
        let existing = Set(HarnSessionRegistry.shared.entries.map(\.id))
        let notebook = try await runCell("harness.runtime.exit(7)")
        XCTAssertEqual(notebook.cells[0].status, .error, notebook.cells[0].output)
        XCTAssertTrue(notebook.cells[0].output.contains("Process exit requested: 7"), notebook.cells[0].output)
        let failed = try XCTUnwrap(HarnSessionRegistry.shared.entries.first {
            $0.kind == .notebookCell && !existing.contains($0.id)
        })
        defer { HarnSessionRegistry.shared.remove(id: failed.id) }
        XCTAssertEqual(failed.state, .failed)
        XCTAssertTrue(notebook.cells[0].output.contains(try XCTUnwrap(failed.failureReason)))
    }

    private func runCell(_ source: String) async throws -> HarnNotebook {
        try SubprocessIntegrationTestSupport.requireOptIn()
        _ = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")
        let notebook = HarnNotebook(cells: [NotebookCell(source: source)])
        let runner = HarnNotebookRunner()
        let settled = expectation(description: "notebook cell settles through the shared turn")
        var started = false
        let subscription = notebook.$isRunning.sink { running in
            if running {
                started = true
            } else if started {
                settled.fulfill()
            }
        }
        defer { subscription.cancel() }

        runner.runCell(notebook: notebook, cellId: notebook.cells[0].id)
        await fulfillment(of: [settled], timeout: 45)
        XCTAssertFalse(notebook.isRunning)
        return notebook
    }
}

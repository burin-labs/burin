import XCTest
@testable import BurinCore
@testable import LSPClient

final class CoreToolExecutorDiagnosticsSyncTests: XCTestCase {

    private struct RecordingLSPManagerState {
        var updates: [(path: String, version: Int)] = []
        var opens: [String] = []
    }

    /// Records the document-sync calls the executor makes so we can prove the
    /// synchronous diagnostics path pushes edited content via `updateDocument`
    /// rather than only `openDocument` (a no-op once the doc is already open,
    /// which left the server parsing stale content after the 2nd+ edit).
    private final class RecordingLSPManager: LSPRPCManaging {
        private let state = MutexBox(initialState: RecordingLSPManagerState())

        var updates: [(path: String, version: Int)] {
            state.withLock { $0.updates }
        }

        var opens: [String] {
            state.withLock { $0.opens }
        }

        func openDocument(path: String, content: String) async {
            state.withLock { $0.opens.append(path) }
        }

        func updateDocument(path: String, content: String, version: Int) async {
            state.withLock { $0.updates.append((path, version)) }
        }

        func gotoDefinition(path: String, line: Int, character: Int) async -> [LSPLocation] { [] }
        func findReferences(path: String, line: Int, character: Int) async -> [LSPLocation] { [] }
        func hover(path: String, line: Int, character: Int) async -> LSPHoverResult? { nil }
        func rename(path: String, line: Int, character: Int, newName: String) async -> LSPWorkspaceEdit? { nil }
        func codeActions(path: String, range: LSPRange, diagnostics: [LSPDiagnostic]) async -> [LSPCodeAction] { [] }
        func workspaceSymbols(query: String) async -> [LSPSymbolInfo] { [] }
        func diagnostics(path: String) async {}
        func diagnosticsForFile(path: String) -> [LSPDiagnostic] { [] }
        func hasServer(forExtension ext: String) -> Bool { true }
        func hasServer(forPath path: String) -> Bool { true }
    }

    func testSyncAppendDiagnosticsPushesVersionedUpdates() throws {
        let tempDir = NSTemporaryDirectory() + "burin-diag-sync-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tempDir) }

        let filePath = tempDir + "/sample.swift"
        try "let a = 1\n".write(toFile: filePath, atomically: true, encoding: .utf8)

        let executor = CoreToolExecutor(projectRoot: tempDir)
        let manager = RecordingLSPManager()
        executor.lspManager = manager
        let resolved = executor.resolvePath(filePath)

        // First edit.
        _ = executor.appendDiagnostics(to: "ok", forFile: filePath)
        waitForUpdate(manager, path: resolved, atLeast: 1)

        // Second edit must also reach the server with a *higher* version — the
        // bug was that openDocument no-oped here and the change never shipped.
        try "let a = 2\n".write(toFile: filePath, atomically: true, encoding: .utf8)
        _ = executor.appendDiagnostics(to: "ok", forFile: filePath)
        waitForUpdate(manager, path: resolved, atLeast: 2)

        let versions = manager.updates.filter { $0.path == resolved }.map(\.version)
        XCTAssertGreaterThanOrEqual(versions.count, 2, "each edit must emit an updateDocument")
        XCTAssertEqual(versions, versions.sorted(), "versions must increase monotonically")
        XCTAssertGreaterThan(versions[1], versions[0], "the 2nd edit needs a fresh version")
    }

    private func waitForUpdate(
        _ manager: RecordingLSPManager,
        path: String,
        atLeast count: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if manager.updates.filter({ $0.path == path }).count >= count { return }
            usleep(20_000)
        }
        XCTFail("timed out waiting for \(count) updateDocument call(s) on \(path)", file: file, line: line)
    }
}

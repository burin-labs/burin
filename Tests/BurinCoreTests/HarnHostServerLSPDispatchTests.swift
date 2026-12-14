import XCTest
@testable import BurinCore
@testable import LSPClient

final class HarnHostServerLSPDispatchTests: XCTestCase {
    private struct RecordingLSPState {
        var diagnosticsByPath: [String: [LSPDiagnostic]] = [:]
        var lastDiagnosticsPath: String?
        var serverExtensions: Set<String> = []
    }

    private final class RecordingLSPManager: LSPRPCManaging {
        private let state = MutexBox(initialState: RecordingLSPState())

        var diagnosticsByPath: [String: [LSPDiagnostic]] {
            get { state.withLock { $0.diagnosticsByPath } }
            set { state.withLock { $0.diagnosticsByPath = newValue } }
        }

        var lastDiagnosticsPath: String? {
            state.withLock { $0.lastDiagnosticsPath }
        }

        var serverExtensions: Set<String> {
            get { state.withLock { $0.serverExtensions } }
            set { state.withLock { $0.serverExtensions = newValue } }
        }

        func openDocument(path: String, content: String) async {}
        func updateDocument(path: String, content: String, version: Int) async {}
        func gotoDefinition(path: String, line: Int, character: Int) async -> [LSPLocation] { [] }
        func findReferences(path: String, line: Int, character: Int) async -> [LSPLocation] { [] }
        func hover(path: String, line: Int, character: Int) async -> LSPHoverResult? { nil }
        func rename(path: String, line: Int, character: Int, newName: String) async -> LSPWorkspaceEdit? { nil }
        func codeActions(path: String, range: LSPRange, diagnostics: [LSPDiagnostic]) async -> [LSPCodeAction] { [] }
        func workspaceSymbols(query: String) async -> [LSPSymbolInfo] { [] }

        func diagnostics(path: String) async {
            state.withLock {
                $0.lastDiagnosticsPath = path
                let ext = (path as NSString).pathExtension.lowercased()
                if !ext.isEmpty {
                    $0.serverExtensions.insert(ext)
                }
            }
        }

        func diagnosticsForFile(path: String) -> [LSPDiagnostic] {
            state.withLock { $0.diagnosticsByPath[path] ?? [] }
        }

        func hasServer(forExtension ext: String) -> Bool {
            state.withLock { $0.serverExtensions.contains(ext.lowercased()) }
        }

        func hasServer(forPath path: String) -> Bool {
            hasServer(forExtension: (path as NSString).pathExtension.lowercased())
        }
    }

    func testLSPDiagnosticsWithoutManagerReturnsUnavailableEnvelope() async throws {
        let server = makeServer()

        guard let result = try await server.dispatchHostCall(
            capability: "lsp",
            operation: "diagnostics",
            params: ["path": "src/app.ts"]
        ) as? [String: Any] else {
            return XCTFail("expected dict result")
        }

        XCTAssertEqual(result["available"] as? Bool, false)
        XCTAssertEqual(result["error_count"] as? Int, 0)
        XCTAssertEqual(result["warning_count"] as? Int, 0)
        XCTAssertEqual((result["diagnostics"] as? [Any])?.count, 0)
    }

    func testLSPDiagnosticsDispatchUsesManagerCache() async throws {
        let projectRoot = makeProjectRoot()
        let sourceDir = (projectRoot as NSString).appendingPathComponent("src")
        try FileManager.default.createDirectory(atPath: sourceDir, withIntermediateDirectories: true)
        let filePath = (sourceDir as NSString).appendingPathComponent("app.ts")
        try "const value: number = 'bad'\n".write(toFile: filePath, atomically: true, encoding: .utf8)

        let manager = RecordingLSPManager()
        manager.diagnosticsByPath[filePath] = [
            LSPDiagnostic(
                range: LSPRange(
                    start: LSPPosition(line: 0, character: 6),
                    end: LSPPosition(line: 0, character: 11)
                ),
                severity: 1,
                message: "Type 'string' is not assignable to type 'number'",
                source: "tsserver"
            )
        ]

        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        env.lspManager = manager
        let delegate = MinimalAgentDelegate()
        let server = HarnHostServer(
            context: AgentContext(projectRoot: projectRoot, task: "test"),
            environment: env,
            delegate: delegate,
            pipelineBridge: HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        )

        guard let result = try await server.dispatchHostCall(
            capability: "lsp",
            operation: "diagnostics",
            params: ["path": "src/app.ts"]
        ) as? [String: Any] else {
            return XCTFail("expected dict result")
        }

        XCTAssertEqual(manager.lastDiagnosticsPath, filePath)
        XCTAssertEqual(result["available"] as? Bool, true)
        XCTAssertEqual(result["error_count"] as? Int, 1)
        XCTAssertEqual(result["warning_count"] as? Int, 0)
        let diagnostics = result["diagnostics"] as? [[String: Any]]
        XCTAssertEqual(diagnostics?.first?["line"] as? Int, 1)
        XCTAssertEqual(diagnostics?.first?["severity_label"] as? String, "ERROR")
        XCTAssertEqual(
            diagnostics?.first?["message"] as? String,
            "Type 'string' is not assignable to type 'number'"
        )
    }

    private func makeServer() -> HarnHostServer {
        let projectRoot = makeProjectRoot()
        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        let delegate = MinimalAgentDelegate()
        let context = AgentContext(projectRoot: projectRoot, task: "test")
        context.hostCallbacks = HostCallbackRegistry()
        return HarnHostServer(
            context: context,
            environment: env,
            delegate: delegate,
            pipelineBridge: HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        )
    }

    private func makeProjectRoot() -> String {
        let projectRoot = NSTemporaryDirectory() + "harn-lsp-dispatch-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: projectRoot) }
        return projectRoot
    }
}

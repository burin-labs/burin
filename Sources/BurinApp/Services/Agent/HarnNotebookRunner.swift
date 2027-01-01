//
//  HarnNotebookRunner.swift
//  BurinApp
//
//  Execution engine for the Harn notebook. Each cell is written to a
//  temporary .harn file and run through the Rust VM via the JSON-RPC
//  bridge. Output is captured via the bridge's notification handlers.
//

import BurinCore
import Foundation
import os

private let logger = Logger(subsystem: "com.burin.app", category: "HarnNotebookRunner")

// MARK: - Notebook agent delegate

/// Captures text output from progress and output notifications
/// instead of routing to the conversation tree.
final class NotebookAgentDelegate: AgentDelegate {
    /// Lock-guarded output buffer. `MutexBox` makes this delegate genuinely
    /// (compiler-checked) `Sendable` so the agent loop can hand it across
    /// executor boundaries without a class-level `@unchecked`.
    private let buffer = MutexBox(initialState: "")

    func reset() {
        buffer.withLock { $0 = "" }
    }

    func append(_ text: String) {
        buffer.withLock { $0 += text }
    }

    var currentOutput: String {
        buffer.withLock { $0 }
    }

    func agentDidReceiveTextDelta(_ delta: String, nodeId: UUID) {
        append(delta)
    }

    func agentDidCreateTextNode() -> UUID { UUID() }
    func agentDidCreateThinkingNode(initialText: String) -> UUID { UUID() }
    func agentDidCreateToolNode(name: String) -> UUID { UUID() }

    func agentDidFinishToolCall(id: String, name: String, result: String, isError: Bool, nodeId: UUID) {
        if isError {
            append("[tool error: \(name)] \(result)\n")
        } else if !result.isEmpty {
            append("[tool: \(name)] \(result)\n")
        }
    }

    func agentDidFail(error: String) {
        append("[error] \(error)\n")
    }

    func agentDidReceiveWarning(_ message: String) {
        append(message)
    }
}

// MARK: - Notebook runner

@MainActor
class HarnNotebookRunner: ObservableObject {
    private var notebookDelegate: NotebookAgentDelegate
    private var agentEnvironment: IDEAgentEnvironment?
    private var currentTask: Task<Void, Never>?
    /// Created on the first cell run: a runner that never runs a cell (and a
    /// process that exits before deinit) leaves nothing in the temp directory.
    private let tmpDir = NSTemporaryDirectory() + "harn-notebook-\(UUID().uuidString)"
    private var activeVMBridge: HarnVMBridge?

    init() {
        self.notebookDelegate = NotebookAgentDelegate()
    }

    deinit {
        Self.removeTemporaryDirectory(tmpDir)
    }

    /// Set up the runner with the current project's environment.
    func configure(from conversationManager: ConversationManager) async {
        self.agentEnvironment = IDEAgentEnvironment(
            from: conversationManager,
            maintenanceEnvironment: await HarnLLMEnvironment.build()
        )
    }

    /// Reset state (fresh notebook session).
    func resetInterpreter() {
        Self.removeTemporaryDirectory(tmpDir)
    }

    private nonisolated static func removeTemporaryDirectory(_ dir: String) {
        guard FileManager.default.fileExists(atPath: dir) else { return }
        do {
            try FileManager.default.removeItem(atPath: dir)
        } catch {
            logger.error("Failed to remove notebook temp directory \(dir, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Execute a single cell, capturing output.
    func runCell(notebook: HarnNotebook, cellId: UUID) {
        guard let index = notebook.cellIndex(id: cellId) else { return }
        let source = notebook.cells[index].source
        guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        notebook.cells[index].status = .running
        notebook.cells[index].output = ""
        notebook.cells[index].duration = nil
        notebook.isRunning = true

        let task = Task { [weak self] in
            guard let self else { return }
            let start = Date()
            notebookDelegate.reset()

            do {
                try await self.executeSource(source)
                let duration = Date().timeIntervalSince(start)
                let output = notebookDelegate.currentOutput
                await MainActor.run {
                    guard let idx = notebook.cellIndex(id: cellId) else { return }
                    notebook.cells[idx].output = output
                    notebook.cells[idx].status = .success
                    notebook.cells[idx].duration = duration
                    notebook.isRunning = false
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard let idx = notebook.cellIndex(id: cellId) else { return }
                    notebook.cells[idx].output = "Cancelled"
                    notebook.cells[idx].status = .error
                    notebook.cells[idx].duration = Date().timeIntervalSince(start)
                    notebook.isRunning = false
                }
            } catch {
                let duration = Date().timeIntervalSince(start)
                let output = notebookDelegate.currentOutput
                let errorText = output.isEmpty ? error.localizedDescription : output + "\n" + error.localizedDescription
                await MainActor.run {
                    guard let idx = notebook.cellIndex(id: cellId) else { return }
                    notebook.cells[idx].output = errorText
                    notebook.cells[idx].status = .error
                    notebook.cells[idx].duration = duration
                    notebook.isRunning = false
                }
            }
        }
        currentTask = task
    }

    /// Execute all cells sequentially.
    func runAll(notebook: HarnNotebook) {
        notebook.isRunning = true
        let cellIds = notebook.cells.map(\.id)

        let task = Task { [weak self] in
            guard let self else { return }
            for cellId in cellIds {
                guard !Task.isCancelled else { break }
                await MainActor.run {
                    self.runCellSync(notebook: notebook, cellId: cellId)
                }
                // Wait for the cell to finish
                while await MainActor.run(body: { notebook.cells.first(where: { $0.id == cellId })?.status == .running }) {
                    try? await Task.sleep(nanoseconds: 50_000_000) // 50ms poll
                }
                // Stop on error
                if await MainActor.run(body: { notebook.cells.first(where: { $0.id == cellId })?.status == .error }) {
                    break
                }
            }
            await MainActor.run {
                notebook.isRunning = false
            }
        }
        currentTask = task
    }

    /// Cancel the current execution.
    func cancel() {
        activeVMBridge?.cancel()
        currentTask?.cancel()
        currentTask = nil
    }

    // MARK: - Private

    /// Wraps source in a pipeline, writes to a temp .harn file, and runs via VM bridge.
    private func executeSource(_ source: String) async throws {
        let dir = tmpDir
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        // A cell is a workflow, so a successful ACP prompt response completes
        // it without requiring an agent's natural-terminal metadata.
        let cellFile = "\(dir)/cell_\(UUID().uuidString).harn"
        let wrapped = """
        pipeline __notebook__(harness: Harness) {
        \(source)
        }
        """
        try wrapped.write(toFile: cellFile, atomically: true, encoding: .utf8)
        defer {
            do {
                try FileManager.default.removeItem(atPath: cellFile)
            } catch {
                logger.error("Failed to remove temporary notebook cell file \(cellFile, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }

        // Build context
        let projectRoot = agentEnvironment?.projectRoot ?? FileManager.default.currentDirectoryPath
        let trustedProject = WorkspaceTrustStore.shared.trustedProject(containing: projectRoot)
        let vmConfig = HarnVMConfig(
            timeoutSeconds: 30,
            extraEnvironment: HarnVMBridge.runtimeEnvironment(projectRoot: projectRoot),
            folderIsTrusted: trustedProject == nil ? false : nil
        )
        guard let binaryPath = HarnVMBridge.findHarnBinary(config: vmConfig) else {
            throw HarnRuntimeError.undefinedBuiltin("Harn VM binary not found")
        }
        let env: any AgentEnvironment = agentEnvironment ?? MinimalAgentEnvironment(projectRoot: projectRoot)
        let context = AgentContext(projectRoot: projectRoot, task: "notebook")
        let callbacks = HostCallbackRegistry()
        let resultSettlement = HarnAgentTurn.ResultSettlement()
        let resultSentinel = "__burin_notebook_complete__"
        callbacks.register("host.runtime.set_result") { [weak self] args in
            let text = args["text"]?.asString ?? ""
            resultSettlement.capture(.string(text))
            if text != resultSentinel, !text.isEmpty {
                self?.notebookDelegate.append(text + "\n")
            }
            return .bool(true)
        }
        context.hostCallbacks = callbacks

        // Set up bridge
        let bridge = HarnPipelineBridge(
            agentDelegate: notebookDelegate,
            startTime: Date(),
            workspaceAnchorProjectRoot: projectRoot
        )
        let turn = HarnAgentTurn(binaryPath: binaryPath, config: vmConfig)
        let vmBridge = turn.bridge
        activeVMBridge = vmBridge
        let hostServer = HarnHostServer(
            context: context,
            environment: env,
            delegate: notebookDelegate,
            pipelineBridge: bridge,
            librarianRegistryFactory: { await LibrarianRegistryBuilder.makeAppRegistry() }
        )
        hostServer.attach(to: vmBridge)

        let sessionId = registerNotebookSession(
            projectRoot: projectRoot,
            cellFile: cellFile,
            hostServer: hostServer
        )

        // Run
        do {
            let receipt = try await turn.run(.init(
                pipelinePath: cellFile, task: "notebook", projectRoot: projectRoot,
                resultSettlement: resultSettlement
            ), whileTrusted: trustedProject)
            activeVMBridge = nil
            hostServer.flushPendingAssistantTranscript()
            try requireCellCompletion(receipt, stderr: vmBridge.stderrOutput)
            HarnSessionRegistry.shared.updateState(id: sessionId, state: .finished)
        } catch {
            hostServer.flushPendingAssistantTranscript()
            HarnSessionRegistry.shared.updateState(id: sessionId, state: .failed, failureReason: error.localizedDescription)
            activeVMBridge = nil
            throw error
        }
    }

    private func requireCellCompletion(_ receipt: HarnAgentTurn.Receipt, stderr: String) throws {
        let completedWorkflow = receipt.terminal == nil && receipt.promptStopReason == "end_turn"
        guard receipt.completedNaturally || completedWorkflow || receipt.hostResult != nil else {
            if !stderr.isEmpty { notebookDelegate.append(stderr) }
            throw HarnRuntimeError.assertionFailed("Cell exited with code \(receipt.exitCode)")
        }
    }

    /// Register a notebook session with the Sessions-pane registry and wire
    /// the host server's transcript routing in one place so `executeSource`
    /// stays under the function-length ceiling.
    private func registerNotebookSession(
        projectRoot: String,
        cellFile: String,
        hostServer: HarnHostServer
    ) -> UUID {
        let sessionId = UUID()
        let label = "notebook, \(URL(fileURLWithPath: projectRoot).lastPathComponent)"
        HarnSessionRegistry.shared.register(HarnSessionEntry(
            id: sessionId,
            kind: .notebookCell,
            label: label,
            projectRoot: projectRoot,
            pipelinePath: cellFile,
            task: "notebook",
            state: .running
        ))
        hostServer.harnSessionId = sessionId
        return sessionId
    }

    /// Synchronous kick-off for runAll sequencing.
    private func runCellSync(notebook: HarnNotebook, cellId: UUID) {
        runCell(notebook: notebook, cellId: cellId)
    }
}

//
//  DebugManager+Harn.swift
//  burin
//
//  Harn-specific DAP session entry point. Builds the DebugAdapterConfig
//  + DebugLaunchConfig for a `.harn` script, wires the IDE-selected
//  model/provider into the harn-dap subprocess environment, and persists
//  breakpoints per-project so they survive restarts.
//

import Foundation
import BurinCore
import LSPClient

extension DebugManager {

    /// Result of attempting to start a Harn debug session.
    enum HarnStartResult: Sendable {
        case started
        case adapterMissing
        case noProviderSelected
        case fileUnreadable(String)
        case privacyConfigurationInvalid
    }

    /// Launch a `.harn` script under harn-dap using the currently selected
    /// model/provider from `ModelRegistry.shared`. Safe to call while another
    /// session is active — it stops the existing one first.
    /// Build a HarnHostServer scoped to a debug session and register it
    /// as the DAP client's reverse-request handler. This is what makes
    /// `host_call("ns.op", ...)` inside a debugged `.harn` script reach
    /// the IDE's full host capability surface (workspace, codeindex, ast,
    /// lsp, project, runtime, session — all 70+ ops) instead of failing.
    ///
    /// Mirrors the agent loop's `HarnHostServer.attach(to: vmBridge)`:
    /// same dispatcher, different transport. Lives here in BurinApp so
    /// IDE-specific session/context construction stays out of BurinCore
    /// and out of harn — both repos remain agnostic of who's hosting.
    ///
    /// When `conversation` is supplied, user-visible assistant text
    /// (`agent_message_chunk` etc.) streams into that conversation tree
    /// via `IDEAgentDelegate` — so the chat sidebar shows what the
    /// debugged script is "saying" as it runs. Otherwise we fall back to
    /// `MinimalAgentDelegate` (silent, useful for tests/headless).
    @MainActor
    func installHarnHostBridge(
        client: DebugAdapterClient,
        projectRoot: String,
        filePath: String,
        task: String,
        conversation: ConversationManager?
    ) async {
        let context = AgentContext(projectRoot: projectRoot, task: task)
        context.hostCallbacks = HostCallbackRegistry()
        // Load existing metadata + scan result from disk so the debugged
        // pipeline sees the current readyState.
        let mm = MetadataManager(projectRoot: projectRoot)
        context.metadataManager = mm
        context.directoryMetadata = mm.metadataStore
        if let scanResult = ScanResultCache.loadCached(projectRoot: projectRoot) {
            context.scanResult = scanResult
        }
        let environment = MinimalAgentEnvironment(projectRoot: projectRoot)
        environment.scanResult = context.scanResult
        let delegate: any AgentDelegate = conversation
            .map { IDEAgentDelegate(manager: $0) }
            ?? MinimalAgentDelegate()
        let pipelineBridge = HarnPipelineBridge(
            agentDelegate: delegate,
            startTime: Date(),
            workspaceAnchorProjectRoot: projectRoot
        )
        let hostServer = HarnHostServer(
            context: context,
            environment: environment,
            delegate: delegate,
            pipelineBridge: pipelineBridge,
            librarianRegistryFactory: { await LibrarianRegistryBuilder.makeAppRegistry() }
        )
        // Route agent events into the registered debug session's transcript
        // so the Sessions pane shows a live conversation view.
        hostServer.harnSessionId = activeDebugSessionId
        self.activeDebugHostServer = hostServer

        await client.setServerRequestHandler { command, arguments in
            await Self.handleReverseRequest(
                command: command,
                arguments: arguments,
                hostServer: hostServer
            )
        }
    }

    /// Translate a single DAP reverse request into a HarnHostServer
    /// dispatch. Lives as a `static` helper so the closure captured by
    /// `setServerRequestHandler` doesn't need to retain self.
    nonisolated private static func handleReverseRequest(
        command: String,
        arguments: SendableJSON?,
        hostServer: HarnHostServer
    ) async -> ServerRequestResult {
        guard command == "harnHostCall" else {
            return .failure(message: "Unknown reverse request '\(command)'")
        }
        guard let args = arguments?.value as? [String: Any],
              let capability = args["capability"] as? String,
              let operation = args["operation"] as? String else {
            return .failure(message: "harnHostCall: missing capability/operation")
        }
        let params = (args["params"] as? [String: Any]) ?? [:]
        do {
            let value = try await hostServer.dispatchHostCall(
                capability: capability,
                operation: operation,
                params: params
            )
            // Wire convention (mirrors ACP `fs/read_text_file` etc.):
            // success body is `{"value": <result>}`. Empty results pass
            // through as `{"value": null}` so the bridge can distinguish
            // "succeeded with no value" from "missing body".
            return .success(body: ["value": value ?? NSNull()])
        } catch {
            return .failure(message: error.localizedDescription)
        }
    }

    @discardableResult
    @MainActor
    func startHarn(
        filePath: String,
        projectRoot: String,
        task: String = "",
        conversation: ConversationManager? = nil,
        stopOnEntry: Bool = false,
        privacyProfilePath: String = PrivacyProfile.configPath()
    ) async -> HarnStartResult {
        guard FileManager.default.isReadableFile(atPath: filePath) else {
            appendOutput(category: "stderr",
                         text: "Cannot read Harn script at \(filePath)")
            return .fileUnreadable(filePath)
        }

        let privacyProfile: PrivacyProfile
        do {
            privacyProfile = try PrivacyProfile.loadValidated(path: privacyProfilePath)
        } catch {
            appendOutput(category: "stderr",
                         text: "Cannot start debugging because the saved privacy settings are invalid.")
            return .privacyConfigurationInvalid
        }

        guard let adapterPath = HarnDebugAdapterLocator.locate() else {
            appendOutput(category: "stderr",
                         text: "harn-dap not found. Run ./scripts/fetch-harn.sh or `cargo install --path crates/harn-dap` in ~/projects/harn.")
            return .adapterMissing
        }

        let harnEnv = await HarnLLMEnvironment.build()
        guard harnEnv["HARN_LLM_PROVIDER"] != nil, harnEnv["HARN_LLM_MODEL"] != nil else {
            appendOutput(category: "stderr",
                         text: "Select a model in Settings → Models before launching Harn debug.")
            return .noProviderSelected
        }

        if isDebugging {
            await stopSession()
        }

        restoreBreakpoints(projectRoot: projectRoot)

        var env = HarnVMBridge.runtimeEnvironment(
            projectRoot: projectRoot,
            baseEnvironment: HarnVMBridge.harnModelProcessEnvironment(
                extra: harnEnv,
                privacyProfile: privacyProfile
            )
        )
        // harn-dap reads TERM for its own framing too; keep it dumb like the VM.
        env["TERM"] = "dumb"
        // Direct debug launches do not always have a pipeline_input host
        // callback, so host_task() reads HARN_TASK as its final fallback.
        if !task.isEmpty {
            env["HARN_TASK"] = task
        }

        registerDebugSession(filePath: filePath, projectRoot: projectRoot, task: task, env: env)

        let adapterConfig = DebugAdapterConfig(
            adapterPath: adapterPath,
            adapterArgs: [],
            type: "harn",
            extraEnvironment: env
        )

        let launchConfig = DebugLaunchConfig(
            program: filePath,
            args: [],
            cwd: projectRoot,
            env: env,
            stopOnEntry: stopOnEntry,
            type: "harn",
            pythonPath: nil,
            runtimeArgs: nil
        )

        // Install the host-bridge handler before the adapter subprocess
        // starts so the very first host_call from harn-dap finds a
        // handler waiting. The hook fires inside startSession, after the
        // DebugAdapterClient is constructed but before `start(...)`.
        let project = projectRoot
        let path = filePath
        let prompt = task
        let conversationRef = conversation
        preLaunchHook = { [weak self] client in
            await self?.installHarnHostBridge(
                client: client,
                projectRoot: project,
                filePath: path,
                task: prompt,
                conversation: conversationRef
            )
        }

        await startSession(
            config: adapterConfig,
            projectRoot: projectRoot,
            launchArgs: launchConfig,
            in: conversation?.windowServices
        )
        preLaunchHook = nil
        return .started
    }

    /// Build a `HarnSessionEntry` for the debug launch, register it with
    /// the Sessions pane, seed its transcript with the user's task, and
    /// stash the id on `activeDebugSessionId`. Extracted from `startHarn`
    /// so that function body stays under the lint ceiling.
    @MainActor
    private func registerDebugSession(
        filePath: String,
        projectRoot: String,
        task: String,
        env: [String: String]
    ) {
        let sessionEntry = HarnSessionEntry(
            kind: .debugLaunch,
            label: URL(fileURLWithPath: filePath).lastPathComponent,
            projectRoot: projectRoot,
            pipelinePath: filePath,
            task: task.isEmpty ? "debug" : task,
            model: env["HARN_LLM_MODEL"],
            provider: env["HARN_LLM_PROVIDER"],
            state: .starting
        )
        HarnSessionRegistry.shared.register(sessionEntry)
        self.activeDebugSessionId = sessionEntry.id
        if !task.isEmpty {
            HarnSessionRegistry.shared.appendTranscript(
                id: sessionEntry.id,
                message: ["role": "user", "content": task]
            )
        }
    }

    // MARK: - Breakpoint persistence

    /// Location of the persisted breakpoints file, relative to a project root.
    private static let breakpointsFileRelative = ".burin/breakpoints.json"

    @MainActor
    func persistBreakpoints(projectRoot: String) {
        let url = breakpointsURL(projectRoot: projectRoot)
        let payload = breakpoints.mapValues { entries -> [[String: Any]] in
            entries.map { bp in
                var dict: [String: Any] = [
                    "line": bp.line,
                    "enabled": bp.enabled,
                    "verified": bp.verified
                ]
                if let condition = bp.condition { dict["condition"] = condition }
                if let hit = bp.hitCondition { dict["hitCondition"] = hit }
                if let log = bp.logMessage { dict["logMessage"] = log }
                return dict
            }
        }

        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONSerialization.data(
                withJSONObject: payload,
                options: [.prettyPrinted, .sortedKeys]
            )
            try data.write(to: url, options: .atomic)
        } catch {
            appendOutput(category: "stderr",
                         text: "Failed to persist breakpoints: \(error.localizedDescription)")
        }
    }

    @MainActor
    func restoreBreakpoints(projectRoot: String) {
        let url = breakpointsURL(projectRoot: projectRoot)
        guard let data = try? Data(contentsOf: url),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: [[String: Any]]] else {
            return
        }

        var restored: [String: [DebugBreakpoint]] = [:]
        for (filePath, entries) in raw {
            restored[filePath] = entries.compactMap { dict in
                guard let line = dict["line"] as? Int else { return nil }
                var bp = DebugBreakpoint(line: line)
                bp.enabled = dict["enabled"] as? Bool ?? true
                bp.verified = dict["verified"] as? Bool ?? false
                bp.condition = dict["condition"] as? String
                bp.hitCondition = dict["hitCondition"] as? String
                bp.logMessage = dict["logMessage"] as? String
                return bp
            }
        }

        // Merge: preserve any in-memory edits that haven't been persisted yet.
        for (path, entries) in restored where breakpoints[path] == nil {
            breakpoints[path] = entries
        }
    }

    private func breakpointsURL(projectRoot: String) -> URL {
        URL(fileURLWithPath: projectRoot)
            .appendingPathComponent(Self.breakpointsFileRelative)
    }

    /// Toggle a breakpoint for a file within a specific project and persist.
    /// Thin wrapper over the existing in-memory toggle so gutter clicks from
    /// the editor can round-trip through `.burin/breakpoints.json`.
    @MainActor
    func toggleBreakpoint(filePath: String, line: Int, projectRoot: String) {
        toggleBreakpoint(filePath: filePath, line: line)
        persistBreakpoints(projectRoot: projectRoot)
    }

    /// Update an existing breakpoint's condition / log message (creates one
    /// if none exists on that line). Pushes to the adapter if a session is live.
    @MainActor
    func updateBreakpoint(
        filePath: String,
        line: Int,
        condition: String?,
        logMessage: String?,
        projectRoot: String? = nil
    ) {
        var bps = breakpoints[filePath] ?? []
        if let idx = bps.firstIndex(where: { $0.line == line }) {
            bps[idx].condition = (condition?.isEmpty ?? true) ? nil : condition
            bps[idx].logMessage = (logMessage?.isEmpty ?? true) ? nil : logMessage
        } else {
            var bp = DebugBreakpoint(line: line)
            bp.condition = (condition?.isEmpty ?? true) ? nil : condition
            bp.logMessage = (logMessage?.isEmpty ?? true) ? nil : logMessage
            bps.append(bp)
        }
        breakpoints[filePath] = bps

        NotificationCenter.default.post(
            name: .debugBreakpointsChanged,
            object: nil,
            userInfo: ["filePath": filePath]
        )

        if let projectRoot {
            persistBreakpoints(projectRoot: projectRoot)
        }

        if isDebugging {
            Task { await syncBreakpoints(filePath: filePath) }
        }
    }
}

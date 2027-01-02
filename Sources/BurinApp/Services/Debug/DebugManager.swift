//
//  DebugManager.swift
//  burin
//
//  Main debug service. Manages DAP sessions, breakpoint state, and publishes
//  reactive state for debug UI panels (variables, stack, watches, console).
//

import Combine
import SwiftUI
import BurinCore
import LSPClient

// MARK: - Launch configuration

struct DebugLaunchConfig {
    let program: String
    let args: [String]
    let cwd: String
    let env: [String: String]
    let stopOnEntry: Bool
    let type: String  // "python", "node", "lldb", "harn", ...

    // Python-specific
    let pythonPath: String?

    // Node-specific
    let runtimeArgs: [String]?

    /// Extra launch args merged verbatim over the defaults. Populated by
    /// the catalog-driven path so per-language defaults (justMyCode for
    /// debugpy, `mode: "auto"` for delve, etc.) flow through without
    /// adding a switch case per language.
    let extraLaunchArgsJSON: Data?

    init(
        program: String,
        args: [String],
        cwd: String,
        env: [String: String],
        stopOnEntry: Bool,
        type: String,
        pythonPath: String? = nil,
        runtimeArgs: [String]? = nil,
        extraLaunchArgsJSON: Data? = nil
    ) {
        self.program = program
        self.args = args
        self.cwd = cwd
        self.env = env
        self.stopOnEntry = stopOnEntry
        self.type = type
        self.pythonPath = pythonPath
        self.runtimeArgs = runtimeArgs
        self.extraLaunchArgsJSON = extraLaunchArgsJSON
    }

    /// Build the launch arguments dictionary for the DAP adapter.
    func toDAPArguments() -> [String: Any] {
        var dict: [String: Any] = [
            "program": program,
            "args": args,
            "cwd": cwd,
            "stopOnEntry": stopOnEntry,
            "console": "internalConsole"
        ]

        if !env.isEmpty {
            dict["env"] = env
        }

        switch type {
        case "python":
            if let python = pythonPath {
                dict["python"] = python
            }
            dict["justMyCode"] = true
        case "node":
            dict["type"] = "pwa-node"
            if let ra = runtimeArgs, !ra.isEmpty {
                dict["runtimeArgs"] = ra
            }
        default:
            break
        }

        if let extraJSON = extraLaunchArgsJSON,
           let extra = try? JSONSerialization.jsonObject(with: extraJSON) as? [String: Any] {
            for (k, v) in extra { dict[k] = v }
        }

        return dict
    }
}

// MARK: - Debug Manager

@MainActor
class DebugManager: ObservableObject {
    static let shared = DebugManager()

    // MARK: - Published state

    @Published var isDebugging = false
    @Published var isPaused = false
    @Published var currentFile: String?
    @Published var currentLine: Int?  // 1-based, the line where execution is paused
    @Published var threads: [DAPThread] = []
    @Published var stackFrames: [DAPStackFrame] = []
    @Published var scopes: [DAPScope] = []
    @Published var variables: [String: [DAPVariable]] = [:]  // scopeName -> vars
    @Published var expandedVariables: [Int: [DAPVariable]] = [:]  // variablesReference -> children
    @Published var outputLog: [DebugOutputEntry] = []
    @Published var breakpoints: [String: [DebugBreakpoint]] = [:]  // filePath -> breakpoints
    @Published var selectedThreadId: Int?
    @Published var selectedFrameId: Int?
    @Published var threadEventDates: [Int: Date] = [:]
    @Published var watchExpressions: [WatchExpression] = []
    /// Harn-lifecycle breakpoint filters currently toggled on. Mapped to
    /// DAP `setExceptionBreakpoints` filter ids by `LifecycleBreakpoint`
    /// (B-06 of epic #940). The set is persisted across IDE restarts and
    /// re-applied to the adapter on session start.
    @Published var lifecycleBreakpoints: Set<LifecycleBreakpoint> = LifecycleBreakpoint.restorePersisted() {
        didSet {
            LifecycleBreakpoint.persist(lifecycleBreakpoints)
            if isDebugging {
                Task { await syncLifecycleBreakpoints() }
            }
        }
    }
    @Published var statusMessage: String = ""
    @Published var llmCallMetadata: [UUID: [LLMCallMetadata]] = [:]
    /// Last host_call operation in flight (e.g. "project.intake_status").
    /// Cleared when the call completes. Used by DebugBarView to show activity.
    @Published var lastHostCallActivity: String = ""
    /// Timestamp of the last host_call start, for timeout detection.
    var lastHostCallStarted: Date?

    var client: DebugAdapterClient?
    private var projectRoot: String = ""
    private var runningProgram: UUID?
    private var trustCancellable: AnyCancellable?
    /// The window the session was started in. There is one debugger for the
    /// whole app, and it stops while another project is in front.
    weak var window: EditorServices?
    private var lastLaunchConfig: DebugLaunchConfig?
    private var lastAdapterConfig: DebugAdapterConfig?
    /// Last human prompt used to launch a debug session, persisted across
    /// IDE restarts. Powers the "Reuse last prompt" affordance in the
    /// prompt sheet and the Rerun button on the debug bar.
    var lastDebugPrompt: String {
        get { UserDefaults.standard.string(forKey: "burin_lastDebugPrompt") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "burin_lastDebugPrompt") }
    }
    /// Optional hook invoked just after the DebugAdapterClient is
    /// constructed but before the adapter subprocess is launched. Used
    /// by `startHarn` to install the host bridge so reverse requests
    /// from harn-dap have a handler in place from the very first frame.
    var preLaunchHook: (@Sendable (DebugAdapterClient) async -> Void)?
    /// When a Harn debug session is running, the HarnSessionRegistry id for
    /// cross-linking the Sessions pane with the debugger state.
    var activeDebugSessionId: UUID?
    /// Host server for the current Harn debug session. Held so we can flush
    /// the final assistant turn into the session's transcript when the
    /// underlying program terminates.
    var activeDebugHostServer: HarnHostServer?

    // MARK: - Types

    struct DebugOutputEntry: Identifiable {
        let id = UUID()
        let timestamp: Date
        let category: String  // "stdout", "stderr", "console", "debug"
        let text: String
    }

    struct DebugBreakpoint: Identifiable {
        let id = UUID()
        var line: Int  // 1-based
        var verified: Bool = false
        var condition: String?
        var hitCondition: String?
        var logMessage: String?
        var enabled: Bool = true
    }

    struct WatchExpression: Identifiable {
        let id = UUID()
        var expression: String
        var value: String?
        var error: String?
    }

    // MARK: - Session lifecycle

    func startSession(
        config: DebugAdapterConfig, projectRoot: String, launchArgs: DebugLaunchConfig, in window: EditorServices? = nil
    ) async {
        guard ProjectPrograms.mayRun(in: projectRoot) else { return }
        trustCancellable = FolderTrustWatcher.shared.changes.sink { [weak self] in MainActor.assumeIsolated { self?.stopIfTrustWasTakenAway() } }
        self.projectRoot = projectRoot
        self.window = window
        self.lastAdapterConfig = config
        self.lastLaunchConfig = launchArgs
        let newClient = DebugAdapterClient()
        self.client = newClient

        // Set up event handlers
        await newClient.setStoppedHandler { [weak self] event in
            Task { @MainActor in
                self?.handleStopped(event)
            }
        }
        await newClient.setOutputHandler { [weak self] event in
            Task { @MainActor in
                self?.handleOutput(event)
            }
        }
        await newClient.setTerminatedHandler { [weak self] in
            Task { @MainActor in
                self?.handleTerminated()
            }
        }
        await newClient.setExitedHandler { [weak self] code in
            Task { @MainActor in
                self?.handleExited(code)
            }
        }
        await newClient.setInitializedHandler { [weak self] in
            Task { @MainActor in
                await self?.handleInitialized(launchArgs: launchArgs)
            }
        }
        await newClient.setThreadHandler { [weak self] event in
            Task { @MainActor in
                self?.handleThreadEvent(event)
            }
        }
        await newClient.setContinuedHandler { [weak self] event in
            Task { @MainActor in
                self?.handleContinued(event)
            }
        }

        if let hook = preLaunchHook {
            await hook(newClient)
        }

        do {
            try await newClient.start(config: config, projectRoot: projectRoot)
            if let adapter = await newClient.processIdentifier {
                let running = RunningProjectPrograms.shared.add(from: projectRoot, child: adapter)
                guard running.mayRun, client === newClient else {
                    RunningProjectPrograms.shared.remove(running.id)
                    await newClient.stop()
                    stopIfTrustWasTakenAway()
                    return
                }
                runningProgram = running.id
            }

            // Initialize
            try await newClient.initialize(
                config: DAPInitializeConfig(
                    adapterID: config.type,
                    clientName: "Burin",
                    linesStartAt1: true,
                    columnsStartAt1: true,
                    supportsVariableType: true,
                    supportsVariablePaging: false
                )
            )

            isDebugging = true
            statusMessage = String(localized: "Initializing debug session...")
            appendOutput(category: "console", text: "Debug session started.")
            if let id = activeDebugSessionId {
                HarnSessionRegistry.shared.updateState(id: id, state: .running)
            }
        } catch {
            guard client === newClient else { return }
            let reason = "Failed to start debug session: \(error.localizedDescription)"
            appendOutput(category: "console", text: reason)
            await stopSession(failureReason: reason)
        }
    }

    // After initialized event, send breakpoints and launch
    private func handleInitialized(launchArgs: DebugLaunchConfig) async {
        guard let client = client else { return }

        // Send all breakpoints
        for (filePath, bps) in breakpoints {
            let eligibility = BreakpointSupportPolicy.eligibility(
                forFilePath: filePath,
                languageId: ProjectStateManager.shared.effectiveLanguageId(forPath: filePath),
                displayName: ProjectStateManager.shared.effectiveDisplayName(forPath: filePath)
            )
            guard eligibility.isAllowed else { continue }
            let enabledBps = bps.filter(\.enabled)
            let lines = enabledBps.map(\.line)
            let conditions = enabledBps.map { $0.condition }
            if !lines.isEmpty {
                do {
                    let verified = try await client.setBreakpoints(
                        source: DAPSource(
                            name: URL(fileURLWithPath: filePath).lastPathComponent,
                            path: filePath
                        ),
                        lines: lines,
                        conditions: conditions
                    )
                    // Update verification status
                    for (i, bp) in verified.enumerated()
                        where i < breakpoints[filePath]?.count ?? 0 {
                        breakpoints[filePath]?[i].verified = bp.verified
                        if let newLine = bp.line {
                            breakpoints[filePath]?[i].line = newLine
                        }
                    }
                } catch {
                    appendOutput(category: "console", text: "Failed to set breakpoints for \(filePath): \(error)")
                }
            }
        }

        // Push Harn-lifecycle breakpoint filters (B-06 / #959). Safe
        // when empty — `syncLifecycleBreakpoints()` no-ops if no filters
        // are selected, so adapters that don't advertise the lifecycle
        // filters still see a well-formed (empty) request.
        await syncLifecycleBreakpoints()

        // Launch
        do {
            try await client.launch(args: launchArgs.toDAPArguments())
            try await client.configurationDone()
            statusMessage = String(localized: "Running")
            isPaused = false
        } catch {
            guard self.client === client else { return }
            let reason = "Failed to launch: \(error.localizedDescription)"
            appendOutput(category: "console", text: reason)
            await stopSession(failureReason: reason)
        }
    }

    /// The debugger and the program it runs have been ended by then. They come
    /// from the folder, so they do not get the time a normal stop gives them.
    private func stopIfTrustWasTakenAway() {
        guard let client, !WorkspaceTrustStore.shared.allowsProjectPrograms(in: projectRoot) else { return }
        self.client = nil
        Task { await client.stop() }
        appendOutput(category: "console", text: Self.stoppedWithoutTrust)
        NotificationManager.shared.addNotification(.warning(Self.stoppedWithoutTrust))
        endSession(failureReason: Self.stoppedWithoutTrust)
    }

    static let stoppedWithoutTrust = String(localized: "Burin stopped debugging because the folder is no longer trusted.")

    func stopSession(failureReason: String? = nil) async {
        guard let client = client else { return }
        do {
            try await client.disconnect()
        } catch {
            // best effort
        }
        await client.stop()
        // The folder can lose its trust, or another session start, meanwhile.
        guard self.client === client else { return }
        self.client = nil
        endSession(failureReason: failureReason)
    }

    private func endSession(failureReason: String?) {
        if let runningProgram { RunningProjectPrograms.shared.remove(runningProgram) }
        runningProgram = nil
        isDebugging = false
        isPaused = false
        currentFile = nil
        currentLine = nil
        stackFrames = []
        scopes = []
        variables = [:]
        expandedVariables = [:]
        threads = []
        selectedThreadId = nil
        selectedFrameId = nil
        threadEventDates = [:]
        statusMessage = ""
        lastHostCallActivity = ""
        lastHostCallStarted = nil
        appendOutput(category: "console", text: "Debug session ended.")
        // Flush any buffered assistant text into the session transcript before
        // we mark the session finished, so the final turn of a run is visible
        // in the Sessions pane rather than being dropped.
        activeDebugHostServer?.flushPendingAssistantTranscript()
        activeDebugHostServer = nil
        if let id = activeDebugSessionId {
            HarnSessionRegistry.shared.updateState(
                id: id, state: failureReason == nil ? .finished : .failed, failureReason: failureReason
            )
        }
        activeDebugSessionId = nil
    }

    // MARK: - Debug actions

    var selectedThread: DAPThread? {
        guard let selectedThreadId else { return nil }
        return threads.first { $0.id == selectedThreadId }
    }

    var selectedThreadIsSuspended: Bool {
        HarnDebugThreadPresenter.isSuspended(selectedThread)
    }

    var canInspectSelectedThread: Bool {
        isPaused || selectedThreadIsSuspended
    }

    func continueExecution() async {
        guard let client = client,
              let threadId = selectedThreadId ?? threads.first?.id else { return }
        do {
            try await client.continueExecution(threadId: threadId)
            isPaused = false
            currentLine = nil
            currentFile = nil
            statusMessage = String(localized: "Running")
            if let id = activeDebugSessionId {
                HarnSessionRegistry.shared.updateState(id: id, state: .running)
            }
        } catch {
            appendOutput(category: "console", text: "Continue failed: \(error)")
        }
    }

    func stepOver() async {
        guard let client = client,
              let threadId = selectedThreadId ?? threads.first?.id else { return }
        do {
            try await client.next(threadId: threadId)
            statusMessage = String(localized: "Stepping...")
        } catch {
            appendOutput(category: "console", text: "Step over failed: \(error)")
        }
    }

    func stepIn() async {
        guard let client = client,
              let threadId = selectedThreadId ?? threads.first?.id else { return }
        do {
            try await client.stepIn(threadId: threadId)
            statusMessage = String(localized: "Stepping in...")
        } catch {
            appendOutput(category: "console", text: "Step in failed: \(error)")
        }
    }

    func stepOut() async {
        guard let client = client,
              let threadId = selectedThreadId ?? threads.first?.id else { return }
        do {
            try await client.stepOut(threadId: threadId)
            statusMessage = String(localized: "Stepping out...")
        } catch {
            appendOutput(category: "console", text: "Step out failed: \(error)")
        }
    }

    func pause() async {
        guard let client = client,
              let threadId = selectedThreadId ?? threads.first?.id else { return }
        do {
            try await client.pause(threadId: threadId)
        } catch {
            appendOutput(category: "console", text: "Pause failed: \(error)")
        }
    }

    func restart() async {
        guard let adapterConfig = lastAdapterConfig,
              let launchConfig = lastLaunchConfig else {
            await stopSession()
            return
        }
        let root = projectRoot

        // For Harn sessions, re-install the host bridge hook so the new
        // DebugAdapterClient gets the harnHostCall handler registered before
        // the subprocess starts. Without this, the restarted session fails
        // with "No client handler registered for reverse request 'harnHostCall'".
        if adapterConfig.type == "harn" {
            let program = launchConfig.program
            let task = launchConfig.env["HARN_TASK"] ?? ""
            preLaunchHook = { [weak self] client in
                await self?.installHarnHostBridge(
                    client: client,
                    projectRoot: root,
                    filePath: program,
                    task: task,
                    conversation: nil
                )
            }
        }

        await stopSession()
        await startSession(config: adapterConfig, projectRoot: root, launchArgs: launchConfig, in: window)
        preLaunchHook = nil
    }

    func evaluate(expression: String) async -> String? {
        await evaluate(expression: expression, context: "repl")
    }

    func evaluate(expression: String, context: String) async -> String? {
        guard let client = client else { return nil }
        do {
            return try await client.evaluate(
                expression: expression,
                frameId: selectedFrameId,
                context: context
            )
        } catch {
            return "Error: \(error.localizedDescription)"
        }
    }

    /// Rebind `name` in the paused scope to the value of `valueExpr`.
    /// On success, refreshes the Locals pane so the user sees the
    /// change without manually re-requesting. Errors propagate to the
    /// caller so the inline-edit field can flash the diagnostic in red.
    func setVariable(
        variablesReference: Int,
        name: String,
        valueExpr: String
    ) async throws {
        guard let client = client else {
            throw DAPError.notRunning
        }
        _ = try await client.setVariable(
            variablesReference: variablesReference,
            name: name,
            value: valueExpr
        )
        // Refresh the changed scope so the UI reflects the new value.
        if let frameId = selectedFrameId {
            await refreshScopes(frameId: frameId)
        }
    }

    /// Rewind a stack frame to its entry point. The IDE prompts for
    /// confirmation before calling this when the user has set
    /// breakpoints inside the frame — replaying can re-hit them with
    /// edited state, which is intentional but deserves a heads-up.
    func restartFrame(frameId: Int) async throws {
        guard let client = client else {
            throw DAPError.notRunning
        }
        try await client.restartFrame(frameId: frameId)
    }
}

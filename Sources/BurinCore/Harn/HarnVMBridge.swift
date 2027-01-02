import Foundation
import LSPClient
import BurinHostCoreBindings
import CollaborationEngine

// MARK: - Bounded waitForExit

extension HarnVMBridge {
    /// Wait for the process to exit, capped at `timeout` seconds.
    ///
    /// If the process is still running at the deadline this method SIGKILLs
    /// the process group and returns -1. This is the bridge-level backstop
    /// for callers that need bounded shutdown even when the child process
    /// does not exit cooperatively.
    public func waitForExit(timeout: TimeInterval) async -> Int32 {
        let proc = process
        // Admission or process launch can fail before a child exists.
        // Foundation raises an exception if terminationStatus is read then.
        guard proc.processIdentifier > 0 else { return -1 }
        let deadlineNs = UInt64(max(timeout, 0) * 1_000_000_000)
        let pollIntervalNs: UInt64 = 50_000_000  // 50ms
        var elapsedNs: UInt64 = 0
        while proc.isRunning, elapsedNs < deadlineNs {
            try? await Task.sleep(nanoseconds: pollIntervalNs)
            elapsedNs &+= pollIntervalNs
        }
        if !proc.isRunning {
            finishReadingAfterExit()
            return proc.terminationStatus
        }
        // SIGKILL the process group first so child subprocesses do not keep
        // inherited pipes open after the direct child exits.
        let pid = proc.processIdentifier
        if pid > 0 {
            kill(-pid, SIGKILL)
            kill(pid, SIGKILL)
        }
        // Brief drain so the kernel reaps the child before we report.
        for _ in 0..<20 {  // up to 1s
            if !proc.isRunning { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        if proc.isRunning {
            return -1
        }
        finishReadingAfterExit()
        return proc.terminationStatus
    }
}

// MARK: - Bridge

/// Spawns the Rust Harn VM as a subprocess and communicates via
/// newline-delimited JSON-RPC 2.0 over stdin/stdout.
public final class HarnVMBridge: @unchecked Sendable {
    let config: HarnVMConfig
    let deadlineClock: HarnDeadlineClock
    /// Carry the resolved runtime kind so launch sites share its argv contract.
    let launcher: HarnRuntimeLauncher
    private var binaryPath: String { launcher.binaryPath }
    private let process: Process, stdinPipe: Pipe, stdoutPipe: Pipe
    let stderrPipe: Pipe
    private let stagedRuntimePackage = HarnBundledPipelineStageOwner()
    public internal(set) var unavailableInheritedEnvironmentNames: [String] = []
    /// Serial queue protecting readBuffer, stderrBuffer, and pendingResponses.
    let serialQueue = DispatchQueue(label: "com.burin.harn-vm-bridge")
    private let serialQueueIdentity = DispatchSpecificKey<UInt8>()
    private var readBuffer = Data()
    var stderrBuffer = Data()
    /// Assembles stderr chunks into lines before default quiet filtering.
    var stderrMirrorBuffer = Data()
    /// Captured at launch from the resolved child environment so verbose
    /// opt-in via `extraEnvironment` is honored for the mirror path.
    var mirrorHarnStderrVerbose = false
    private let encoder = JSONEncoder(), decoder = JSONDecoder()
    private var timeoutTask: Task<Void, Never>?
    private let processStarted = MutexBox<Bool>(initialState: false)
    private var flowAtomStreamReady = false, pendingFlowAtomNotifications: [ACPValue] = []
    public private(set) var supportsAgentEvents = false

    /// `promptCapabilities.delivery` advertised on `initialize`. Absent
    /// advertisements disable mid-turn steering requests.
    public private(set) var promptDeliveryCapability = HarnPromptDeliveryCapability(deliveries: [])
    /// Protected by `serialQueue`. Delivery prompts Harn has not answered yet,
    /// in send order. Harn opens a turn for each one the running turn misses.
    var pendingDeliveries: [PendingPromptDelivery] = []
    /// Protected by `serialQueue`. A turn Harn opened for a delivery prompt is running.
    var deliveredTurnRunning = false
    /// Protected by `serialQueue`. Resumed whenever delivery state may have settled.
    var deliverySettlementWaiters: [CheckedContinuation<Bool, Never>] = []
    public private(set) var sessionReminderCapability = HarnSessionReminderCapability(
        modes: [],
        supportsPendingList: false,
        supportsPendingRevoke: false
    )

    /// Called when the VM sends a JSON-RPC request (has id, expects response).
    public var onRequest: ((ACPRequest) async throws -> ACPValue)?

    /// Called when the VM sends a JSON-RPC notification (no response expected).
    public var onNotification: ((String, ACPValue?) -> Void)?

    /// Launch a specific runtime. `HarnRuntimeLauncher.Kind` decides the ACP
    /// argv, so a caller that resolved Burin's runtime gets `acp-serve` and
    /// one that resolved the bare Harn runtime gets `serve acp`.
    init(creation: HarnAgentTurn.BridgeCreation, launcher: HarnRuntimeLauncher, config: HarnVMConfig,
         keepsRuntimeAlive: Bool = false, preparedAgentInputs: HarnAgentLaunchInputs? = nil,
         deadlineClock: HarnDeadlineClock = .system) {
        self.config = config
        self.deadlineClock = deadlineClock
        self.launcher = launcher
        self.keepsRuntimeAlive = keepsRuntimeAlive
        self.preparedAgentInputs = preparedAgentInputs
        self.process = Process()
        self.stdinPipe = Pipe()
        self.stdoutPipe = Pipe()
        self.stderrPipe = Pipe()

        encoder.outputFormatting = .sortedKeys
        serialQueue.setSpecific(key: serialQueueIdentity, value: 1)
    }

    // MARK: - Lifecycle

    /// ACP session ID from the session/new or session/fork response.
    public internal(set) var sessionId: String?

    var monitorRoots: HarnMonitorRoots? { process.environment.map { HarnMonitorRoots(environment: $0, cwd: process.currentDirectoryURL) } }
    var activePromptMessageId: String?

    /// Producer-owned terminal result returned by `session/prompt`.
    ///
    /// Harn executes the prompt before answering this request. Only a typed
    /// `terminal.kind == natural` is completion evidence; `stopReason` and a
    /// clean process exit are transport facts, not proof that the agent turn
    /// completed successfully.
    public internal(set) var promptResult: HarnACPPromptResult?

    /// Pending responses keyed by request ID for synchronous ACP handshake.
    var pendingResponses: [JsonRpcId: PendingResponse] = [:]
    /// Protected by `serialQueue`. A question that holds up opening the chat is on screen.
    var isPersonAsked = false
    private var nextRequestId: Int = 100
    /// Protected by `serialQueue`. Readiness is valid only while the prompt
    /// request that was actually written still awaits its terminal response.
    var promptRequestID: JsonRpcId?
    /// Protected by `serialQueue`. Set once `close()` has closed the VM's stdin.
    private var stdinClosed = false
    let turnAdmission = HarnTurnAdmission()
    private let preparedAgentInputs: HarnAgentLaunchInputs?
    private var retired: Bool { turnAdmission.isRetired }
    private var launchedSessionPolicy: HarnSessionEnvironmentPolicy?
    let keepsRuntimeAlive: Bool
    let trustedWorkspaceRoot = MutexBox<String?>(initialState: nil)
    public var isReusable: Bool {
        serialQueue.sync { process.isRunning && !stdinClosed && !retired }
    }
    public var isPromptRequestPending: Bool {
        serialQueue.sync { promptRequestID != nil && process.isRunning }
    }
    /// Protected by `serialQueue`: the turn's own prompt has been answered.
    var promptRequestIDIsClear: Bool { promptRequestID == nil }
    private let pipeReadersFinished = MutexBox(initialState: false)
    let loadingParentSession = MutexBox<String?>(initialState: nil)
    /// Protected by `serialQueue`; valid only in this bridge's runtime process.
    var closedSessionContinuation: (sessionId: String, receipt: HarnACPSessionContinuation)?
    /// Owns both child pipe read descriptors and the threads draining them.
    let pipeReaders = HarnPipeReaderSet()

    /// Launch the Harn VM in ACP mode with full protocol handshake.
    ///
    /// Reminders enter through `session/remind` before the prompt, preserving
    /// host context as `system_reminder` lifecycle events in the transcript.
    public func start(
        pipelinePath: String,
        task: String,
        projectRoot: String,
        promptContent: [HarnValue]? = nil,
        promptMessageId: String? = nil,
        cutBeforeMessageId: String? = nil,
        sessionStart: HarnSessionStart = .new,
        preSessionReminders: [ReminderSpec] = [],
        agentMode: String? = nil,
        sessionInputs: HostSessionInputs? = nil,
        onSessionReady: (@Sendable (String) async -> Void)? = nil,
        onHistoryCut: (@MainActor @Sendable () -> Void)? = nil,
        onPromptDispatched: (@Sendable () -> Void)? = nil
    ) async throws {
        let sessionCWD = try Self.agentWorkspaceRoot(projectRoot: projectRoot, environment: config.extraEnvironment)
        promptResult = nil
        try serialQueue.sync {
            try turnAdmission.begin()
            if sessionId != nil {
                pendingFlowAtomNotifications.removeAll()
            }
            sessionId = nil
            // A retry that cuts history changes the stored boundary. Load the
            // full chat before the cut so Harn never resumes a stale snapshot.
            if cutBeforeMessageId != nil { closedSessionContinuation = nil }
            activePromptMessageId = promptMessageId ?? UUID().uuidString
            flowAtomStreamReady = false
        }
        startTimeout()
        // Use projectRoot as CWD so the Harn VM's native metadata builtins
        // (metadata_set, metadata_save) write to the correct project.
        // Import resolution still works because the pipeline path is absolute.
        let sessionEnvironmentPolicy = try await initializeRuntime(
            pipelinePath: pipelinePath, mode: agentMode, workspaceRoot: sessionCWD
        )
        let sessionResult: ACPValue
        do {
            turnLifecycleLog.info("start: runtime ready; opening session (\(sessionStart.traceLabel))")
            switch sessionStart {
            case .fork(let forkRequest):
                sessionResult = try await loadAndForkSession(
                    forkRequest, cwd: sessionCWD, environmentPolicy: sessionEnvironmentPolicy
                )
            case .resume(let sessionId):
                sessionResult = try await resumeSession(sessionId, cwd: sessionCWD, environmentPolicy: sessionEnvironmentPolicy)
            case .new:
                sessionResult = try await createSession(cwd: sessionCWD, environmentPolicy: sessionEnvironmentPolicy)
            }
        } catch {
            cancel()
            throw error
        }
        adoptSession(sessionResult)
        guard let sid = sessionId else { throw HarnVMError.encodingFailed }
        turnLifecycleLog.info("start: session open")
        await onSessionReady?(sid)
        if let cutBeforeMessageId {
            do {
                _ = try await sendRequest(
                    method: ACPAgentMethod.sessionTruncate.rawValue,
                    params: .object(["sessionId": .string(sid), "beforeMessageId": .string(cutBeforeMessageId)])
                )
            } catch HarnVMError.rpcError {
                throw HarnVMError.historyBoundaryUnavailable
            }
            await onHistoryCut?()
        }
        if let sessionInputs {
            try await synchronizeSessionInputs(sessionInputs)
        }
        try await setAcpModeCode(sessionId: sid)
        sendConfiguredSpendingLimits(config.spendingLimits, sessionId: sid)

        // Emit any host-staged reminders before the first prompt so they
        // land in the transcript as `system_reminder` lifecycle events
        // (harn#1816) instead of being concatenated into the user message.
        for reminder in preSessionReminders {
            _ = sendReminder(spec: reminder)
        }

        // Harn executes the turn before returning the terminal prompt result.
        // Streaming output still arrives via notifications and host requests
        // while this request is in flight.
        do {
            let promptBlocks = Self.sessionPromptBlocks(task: task, promptContent: promptContent)
            var promptParams: [String: ACPValue] = [
                "sessionId": .string(sid),
                "prompt": .array(promptBlocks)
            ]
            let correlation = HarnACPPromptCorrelation(messageId: activePromptMessageId)
            let fields = try decoder.decode(ACPValue.self, from: encoder.encode(correlation))
            guard let fields = fields.objectValue else { throw HarnVMError.encodingFailed }
            promptParams.merge(fields) { _, value in value }
            turnLifecycleLog.info("start: sending the prompt after \(preSessionReminders.count) reminder(s)")
            let result = try await sendRequest(method: ACPAgentMethod.sessionPrompt.rawValue,
                                               params: .object(promptParams), onDispatched: onPromptDispatched)
            guard let encoded = try? encoder.encode(result),
                  let decoded = try? decoder.decode(HarnACPPromptResult.self, from: encoded) else {
                throw HarnVMError.encodingFailed
            }
            promptResult = decoded
            if mirrorHarnStderrVerbose {
                let terminal = decoded._meta?.harn.terminal
                let kind = terminal?.kind.rawValue ?? "missing"
                let owner = terminal?.owner.rawValue ?? "missing"
                let reason = terminal?.reason ?? "missing"
                FileHandle.standardError.write(Data(
                    "[harn-vm] session/prompt stop=\(decoded.stopReason) terminal=\(kind) owner=\(owner) reason=\(reason)\n".utf8
                ))
            }
            markFlowAtomStreamReady()
        } catch {
            // A transport/protocol failure retires this process. A later turn
            // must not inherit an incompletely settled session.
            close()
            throw error
        }
    }

    func initializeRuntime(
        pipelinePath: String, mode: String?, workspaceRoot: String
    ) async throws -> HarnSessionEnvironmentPolicy {
        if let policy = launchedSessionPolicy {
            guard keepsRuntimeAlive, isReusable else { throw HarnVMError.cancelled }
            return policy
        }
        let policy = try launchProcessSynchronously(
            args: launcher.acpArguments(pipelinePath: pipelinePath, mode: mode, workspaceRoot: workspaceRoot,
                                        extraWriteRoots: config.extraWriteRoots,
                                        gitHubLoginLanguage: config.gitHubLoginLanguage),
            purpose: .agent, workspaceRoot: workspaceRoot
        )
        turnLifecycleLog.info("start: runtime launched (pid \(process.processIdentifier)); initializing")
        try await initializeAgent()
        turnLifecycleLog.info("start: runtime initialized; refreshing providers")
        try await refreshProviderRegistryFromRuntime()
        launchedSessionPolicy = policy
        return policy
    }

    /// Close the turn while retaining Harn's process-owned preparation.
    func finishSession() async throws {
        guard let sessionId else { return }
        let receipt = try await closeSessionForContinuation(sessionId)
        serialQueue.sync {
            closedSessionContinuation = receipt.map { (sessionId, $0) }
            flowAtomStreamReady = false
            onRequest = nil
            onNotification = nil
        }
    }

    func finishTurn() {
        timeoutTask?.cancel()
        turnAdmission.finish()
    }

    func initializeAgent() async throws {
        let result = try await sendRequest(method: ACPAgentMethod.initialize.rawValue, params: .object([
            "protocolVersion": .int(1),
            "clientInfo": .object(["name": .string("burin"), "version": .string("1.0")]),
            "clientCapabilities": HarnSessionUpdatePayload.clientCapabilities
        ]))
        logProcessConfinement(result, pid: process.processIdentifier)
        supportsAgentEvents = harnCapabilitiesAdvertiseAgentEvents(result)
        promptDeliveryCapability = harnCapabilitiesPromptDelivery(result)
        sessionReminderCapability = harnCapabilitiesSessionRemind(result)
    }

    func launchProcessSynchronously(
        args: [String], purpose: LaunchPurpose, workspaceRoot: String? = nil
    ) throws -> HarnSessionEnvironmentPolicy {
        let launchTurnID = turnAdmission.currentID
        let alreadyStarted = processStarted.withLock { started in
            let previous = started
            started = true
            return previous
        }
        guard !alreadyStarted else { throw HarnVMError.processAlreadyStarted }
        let boundary: String
        let hostEnvironment: [String: String]
        let sessionPolicy: HarnSessionEnvironmentPolicy
        if purpose == .agent {
            let inputs = try preparedAgentInputs ?? HarnAgentLaunchInputs(config: config)
            boundary = inputs.boundary
            hostEnvironment = inputs.environment
            sessionPolicy = inputs.sessionPolicy
        } else {
            let privacy = try PrivacyProfile.loadValidated(path: config.privacyProfilePath)
            boundary = privacy.hostBoundaryJSON
            var environment = Self.inferenceAdmissionEnvironment(extra: config.extraEnvironment, privacy: privacy)
            environment.removeValue(forKey: PrivacyProfile.hostBoundaryEnvironmentKey)
            hostEnvironment = environment
            sessionPolicy = try config.sessionEnvironmentPolicy
                .requiringInferenceBoundary(boundary, environment: environment)
        }
        serialQueue.sync {
            flowAtomStreamReady = false
        }
        let staged = try Self.stageBundledPipelineArguments(args, owner: stagedRuntimePackage)
        let launchArguments = launcher.admittingReadOnlyRoots(
            in: staged.arguments, roots: staged.readOnlyRoots(workspaceRoot: workspaceRoot)
        )
        process.executableURL = URL(fileURLWithPath: binaryPath)
        process.arguments = config.launchArgumentsPrefix + launchArguments
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.terminationHandler = { [weak self] terminatedProcess in
            DispatchQueue.global().async { [weak self] in
                guard let self else { return }
                // What it wrote last, an answer or its reason for ending, can
                // still be in the pipes. After a stop nobody needs that.
                if turnAdmission.accepts(turnAdmission.currentID) {
                    pipeReaders.joinAll(timeout: Self.lastOutputTimeout)
                }
                handleProcessTermination(terminatedProcess)
            }
        }

        // Set CWD to the pipeline's directory so source-relative VM builtins
        // such as render() resolve adjacent pipeline resources correctly.
        if let pipelinePath = launchArguments.last, pipelinePath.hasSuffix(".harn") {
            let dir = (pipelinePath as NSString).deletingLastPathComponent
            if !dir.isEmpty {
                process.currentDirectoryURL = URL(fileURLWithPath: dir)
            }
        }

        // Burin's read-only asset root must match the trusted staged package.
        let launchEnvironment = stagedRuntimePackage.launchEnvironment(
            in: hostEnvironment, sessionPolicy: sessionPolicy
        )
        let (readyEnvironment, admittedPolicy) = launchEnvironment.readingOnlyUntilTrusted(workspaceRoot, isTrusted: config.folderIsTrusted)
        trustedWorkspaceRoot.withLock { $0 = readyEnvironment[ProjectGit.pipelineLimitsVariable] == nil ? workspaceRoot : nil }
        var childEnvironment = readyEnvironment
        if let workspaceRoot {
            // Match Burin's bootstrap root to the ACP session's declared workspace.
            childEnvironment["HARN_PROJECT_ROOT"] = workspaceRoot
        }
        // Harn captures this trusted bootstrap value before serving clients,
        // then withholds it from ordinary children through its environment owner.
        childEnvironment[PrivacyProfile.hostBoundaryEnvironmentKey] = boundary
        process.environment = childEnvironment
        mirrorHarnStderrVerbose = Self.isVerboseHarnStderrMirroringEnabled(environment: childEnvironment)

        // An answer can be written after the program closed its end. That must not end this process.
        ProcessSignalSupport.ignoreSIGPIPE()
        try turnAdmission.perform(for: launchTurnID) { try ChildProcessLaunch.launch(process) }
        ProcessSignalSupport.isolateInOwnProcessGroup(pid: process.processIdentifier)
        startReading()
        startStderrCapture()
        return admittedPolicy
    }

    /// Send a JSON-RPC request and wait for the response.
    func sendRequest(
        method: String,
        params: ACPValue,
        timeout: TimeInterval? = nil,
        delivery: PendingPromptDelivery? = nil,
        onDispatched: (@Sendable () -> Void)? = nil
    ) async throws -> ACPValue {
        let timeoutSeconds = max(timeout ?? config.timeoutSeconds, 1)
        // A delivery prompt is not the turn's prompt: it stays open until Harn
        // inserts its message, possibly in a later turn, so it takes no
        // deadline and never stands in for the turn's own request.
        let turnPrompt = method == ACPAgentMethod.sessionPrompt.rawValue && delivery == nil
        let promptTurnID = turnPrompt ? turnAdmission.currentID : nil
        if turnPrompt {
            guard let promptTurnID, turnAdmission.accepts(promptTurnID) else {
                throw HarnVMError.cancelled
            }
        }

        return try await withCheckedThrowingContinuation { continuation in
            serialQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: HarnVMError.cancelled)
                    return
                }
                guard !self.retired else {
                    continuation.resume(throwing: HarnVMError.cancelled)
                    return
                }
                guard self.process.isRunning, !self.stdinClosed else {
                    continuation.resume(throwing: POSIXError(.EPIPE))
                    return
                }
                // Allocate the request id inside the serial queue so two
                // concurrent `sendRequest` callers cannot observe the same
                // `nextRequestId` value and overwrite each other's pending
                // continuation — leaking one caller forever.
                let requestId = self.nextRequestId
                self.nextRequestId += 1
                let responseId = JsonRpcId.int(requestId)
                let request = ACPRequest(id: requestId, method: method, params: params)
                self.pendingResponses[responseId] = PendingResponse(
                    method: method, continuation: continuation, isOwedTime: self.isPersonAsked
                )
                if var delivery {
                    delivery.requestId = responseId
                    self.pendingDeliveries.append(delivery)
                } else if timeout != nil || !turnPrompt || self.config.turnLifetime == .bounded {
                    self.scheduleExpiry(of: responseId, method: method, after: timeoutSeconds)
                }
                self.writeMessage(request, promptTurnID: promptTurnID, onRefused: { error in
                    self.removePendingDelivery(requestId: responseId)
                    self.pendingResponses.removeValue(forKey: responseId)?.continuation.resume(throwing: error)
                }, onWritten: {
                    guard self.pendingResponses[responseId] != nil else { return }
                    if turnPrompt {
                        self.promptRequestID = responseId
                    }
                    onDispatched?()
                })
            }
        }
    }

    public var isRunning: Bool { process.isRunning }
    var runningPID: Int32? { process.isRunning ? process.processIdentifier : nil }

    /// Stop the turn in flight, then terminate after a grace period.
    ///
    /// `session/cancel` is sent while the original prompt or a delivery-opened
    /// turn is active. An idle session has no turn to stop.
    public func cancel() {
        timeoutTask?.cancel()
        let turnID = turnAdmission.currentID
        guard turnID != nil else {
            close()
            return
        }
        guard turnAdmission.stop(turnID) else { return }
        let proc = process  // capture strong reference to process
        guard proc.isRunning else {
            turnAdmission.retire()
            return
        }
        if keepsRuntimeAlive {
            cancelActivePrompt(turnID: turnID)
            return
        }
        if let sessionId {
            serialQueue.async { [weak self] in
                guard let self else { return }
                // A stop withdraws lined-up messages first, so none opens a turn.
                self.withdrawPendingDeliveries()
                guard self.promptRequestID != nil || self.deliveredTurnRunning else { return }
                self.sendNotification(
                    method: "session/cancel",
                    params: .object(["sessionId": .string(sessionId)])
                )
            }
        }
        terminateAfterGrace(proc)
    }

    private func cancelActivePrompt(turnID: UUID?) {
        serialQueue.async { [weak self] in
            guard let self, let turnID, self.turnAdmission.currentID == turnID else { return }
            self.withdrawPendingDeliveries()
            let requestID = self.promptRequestID
            let messageID = self.activePromptMessageId
            guard let sessionId = self.sessionId,
                  requestID != nil || self.deliveredTurnRunning else {
                // Stop during initialize/session creation must prevent dispatch.
                self.turnAdmission.retire()
                self.close()
                return
            }
            self.sendNotification(method: "session/cancel", params: .object(["sessionId": .string(sessionId)]))
            // Let session/cancel finish its host callback and prompt response
            // before retiring the warm runtime.
            _ = self.deadlineClock.schedule(5, .cancellationGrace) { [weak self] in
                self?.serialQueue.async { [weak self] in
                    guard let self, self.turnAdmission.currentID == turnID,
                          self.process.isRunning else { return }
                    let stillActive = requestID.map { self.promptRequestID == $0 }
                        ?? (self.deliveredTurnRunning && self.activePromptMessageId == messageID)
                    guard stillActive else { return }
                    guard self.turnAdmission.stop(turnID, retire: true) else { return }
                    let pid = self.process.processIdentifier
                    if pid > 0 { kill(-pid, SIGTERM) }
                    self.process.terminate()
                    // Start the hard-kill grace only after termination was sent.
                    _ = self.deadlineClock.schedule(3, .cancellationKill) { [weak self] in
                        guard let self, self.retired, self.process.isRunning else { return }
                        let pid = self.process.processIdentifier
                        if pid > 0 {
                            kill(-pid, SIGKILL)
                            kill(pid, SIGKILL)
                        }
                    }
                }
            }
        }
    }

    /// End a VM whose turn is over. Closing stdin lets the ACP server finish
    /// and exit on its own, without recording a stop; the same bounded
    /// termination as `cancel()` backs it up.
    public func close() {
        timeoutTask?.cancel()
        turnAdmission.retire()
        let proc = process
        serialQueue.async { [weak self] in
            self?.closedSessionContinuation = nil
            guard let self, !self.stdinClosed else { return }
            self.stdinClosed = true
            try? self.stdinPipe.fileHandleForWriting.close()
        }
        guard proc.isRunning else { return }
        terminateAfterGrace(proc)
    }

    private func terminateAfterGrace(_ proc: Process) {
        // Grace period: let the VM shut down cleanly, then SIGTERM the whole
        // process group so the VM's child subprocesses (run(), language
        // servers, …) receive it too — `proc.terminate()` alone only signals
        // the direct child and leaks its grandchildren.
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
            guard proc.isRunning else { return }
            let pid = proc.processIdentifier
            if pid > 0 {
                kill(-pid, SIGTERM)
            }
            proc.terminate()
        }
        // Hard kill if SIGTERM didn't work (Rust may catch SIGTERM). SIGKILL
        // the group first so no descendant outlives the VM, then the child.
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            guard proc.isRunning else { return }
            let pid = proc.processIdentifier
            if pid > 0 {
                kill(-pid, SIGKILL)
                kill(pid, SIGKILL)
            }
        }
    }

    /// Wait for the process to exit and return its exit code.
    public func waitForExit() async -> Int32 {
        guard process.processIdentifier > 0 else { return -1 }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async { [weak self] in
                self?.process.waitUntilExit()
                self?.finishReadingAfterExit()
                let code = self?.process.terminationStatus ?? -1
                continuation.resume(returning: code)
            }
        }
    }

    /// Join the two pipe reader threads once the child has exited.
    ///
    /// Each reader owns its descriptor end to end: it reads until EOF and then
    /// closes the descriptor itself, so nothing else in the bridge closes a
    /// descriptor another thread may still be reading. The join is bounded
    /// because a grandchild that inherited a write end can hold the pipe open
    /// after the direct child is reaped; shutdown must stay bounded there, and
    /// the reader still owns the close whenever its EOF finally arrives.
    private func finishReadingAfterExit() {
        let shouldFinish = pipeReadersFinished.withLock { finished in
            guard !finished else { return false }
            finished = true
            return true
        }
        guard shouldFinish else { return }

        pipeReaders.joinAll(timeout: Self.pipeReaderJoinTimeout)
        serialQueue.sync {}
    }

    /// Bound on joining a pipe reader whose EOF is held open by a grandchild
    /// that inherited the write end. The reader thread stays alive and still
    /// owns its descriptor; only the join gives up.
    static let pipeReaderJoinTimeout: TimeInterval = 5

    /// The same for requests the program left unanswered, which a person may be
    /// waiting for.
    private static let lastOutputTimeout: TimeInterval = 1

    var hasActivePipeReaders: Bool {
        pipeReaders.hasActiveReaders
    }

    /// Collected stderr output (for error reporting after exit).
    public var stderrOutput: String {
        serialQueue.sync {
            String(data: stderrBuffer, encoding: .utf8) ?? ""
        }
    }

    public var terminationSummary: String {
        guard !process.isRunning else { return "ACP runtime retained between turns" }
        let reason: String
        switch process.terminationReason {
        case .exit:
            reason = "exit \(process.terminationStatus)"
        case .uncaughtSignal:
            reason = "signal \(process.terminationStatus)"
        @unknown default:
            reason = "unknown reason \(process.terminationStatus)"
        }
        let stderr = stderrOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        return stderr.isEmpty ? reason : "\(reason): \(stderr)"
    }

}

extension HarnVMBridge {
    // MARK: - NDJSON Reading

    private func startReading() {
        pipeReaders.start(
            handle: stdoutPipe.fileHandleForReading,
            label: "harn-vm-bridge.stdout"
        ) { [weak self] data in
            self?.serialQueue.async { [weak self] in self?.processIncoming(data) }
        }
    }

    /// F21: cap on buffered stdout bytes between newlines. A stuck VM
    /// emitting unbounded bytes without `\n` would otherwise grow
    /// `readBuffer` until the host OOMs. 16 MiB is well above any
    /// reasonable NDJSON frame; anything larger is treated as a runaway
    /// and we kill the VM. Stderr keeps a bounded tail instead.
    static let maxBridgeLineBytes = 16 * 1024 * 1024

    private func processIncoming(_ data: Data) {
        readBuffer.append(data)

        // F21: bound the in-memory buffer so a misbehaving VM can't drive
        // the host OOM with an unbounded line. If we cross the cap with no
        // newline seen, fail all pending responses, kill the VM, and drop
        // the buffer.
        if readBuffer.count > Self.maxBridgeLineBytes,
           !readBuffer.contains(UInt8(ascii: "\n")) {
            writeToStandardError(
                "[harn-vm] stdout exceeded \(Self.maxBridgeLineBytes) bytes without newline — killing VM\n"
            )
            readBuffer = Data()
            let error = HarnVMError.processExitedWithError(
                exitCode: -1,
                stderr: "VM emitted >16MiB without newline"
            )
            for (_, pending) in pendingResponses {
                pending.continuation.resume(throwing: error)
            }
            promptRequestID = nil
            pendingResponses.removeAll()
            DispatchQueue.global().async { [weak self] in self?.cancel() }
            return
        }

        // Process complete NDJSON lines
        while let newlineIndex = readBuffer.firstIndex(of: UInt8(ascii: "\n")) {
            let lineData = readBuffer[readBuffer.startIndex..<newlineIndex]
            readBuffer = Data(readBuffer[readBuffer.index(after: newlineIndex)...])

            guard !lineData.isEmpty else { continue }
            handleIncomingLine(Data(lineData))
        }
    }

    private func handleProcessTermination(_ terminatedProcess: Process) {
        serialQueue.async { [weak self] in
            guard let self else { return }
            self.timeoutTask?.cancel()
            self.deliveredTurnRunning = false
            defer { self.resumeDeliverySettlementWaiters() }

            guard !self.pendingResponses.isEmpty else { return }

            let stderrText = String(data: self.stderrBuffer, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let reason: String
            switch terminatedProcess.terminationReason {
            case .exit:
                reason = "Harn VM exited before responding"
            case .uncaughtSignal:
                reason = "Harn VM terminated by signal \(terminatedProcess.terminationStatus)"
            @unknown default:
                reason = "Harn VM terminated unexpectedly"
            }
            let message = Self.exitFailureText(stderr: stderrText, reason: reason)
            for (_, pending) in self.pendingResponses {
                pending.continuation.resume(throwing: pending.processExit(
                    code: terminatedProcess.terminationStatus, diagnostic: message
                ))
            }
            self.promptRequestID = nil
            self.pendingResponses.removeAll()
            self.pendingDeliveries.removeAll()
        }
    }

    private func handleIncomingLine(_ lineData: Data) {
        switch Self.incomingFrameKind(for: lineData) {
        case .request:
            guard let request = try? decoder.decode(ACPRequest.self, from: lineData) else {
                logUnrecognizedLine(lineData, reason: "request decode failed")
                return
            }
            handleIncomingRequest(request)

        case .notification:
            guard let notification = try? decoder.decode(ACPNotification.self, from: lineData) else {
                logUnrecognizedLine(lineData, reason: "notification decode failed")
                return
            }
            observeDeliveredTurnState(method: notification.method, params: notification.params)
            guard acceptsNotification(method: notification.method, params: notification.params) else { return }
            let isParentReplay = loadingParentSession.withLock { parent in
                guard let parent else { return false }
                return Self.notificationSessionIds(notification.params).contains(parent)
            }
            if !isParentReplay { onNotification?(notification.method, notification.params) }

        case .response:
            guard let response = try? decoder.decode(ACPResponse.self, from: lineData),
                  let continuation = pendingResponses.removeValue(forKey: response.id)?.continuation else {
                logUnrecognizedLine(lineData, reason: "response decode failed or no pending request")
                return
            }
            if response.id == promptRequestID {
                promptRequestID = nil
                correlateNextDeliveredTurn()
            }
            do {
                try settleDelivery(response)
            } catch {
                continuation.resume(throwing: error)
                return
            }
            if let error = response.error {
                continuation.resume(throwing: HarnVMError.rpcError(
                    code: Int32(error.code), message: error.message, data: error.data
                ))
            } else {
                continuation.resume(returning: response.result ?? .null)
            }

        case .invalid(let reason):
            logUnrecognizedLine(lineData, reason: reason)
        }
    }

    private func logUnrecognizedLine(_ lineData: Data, reason: String) {
        if let text = String(data: lineData, encoding: .utf8), !text.isEmpty {
            writeToStandardError("[harn-vm] unrecognized (\(reason)): \(text.prefix(200))\n")
        }
    }

    /// Handle a request from the VM by dispatching to the onRequest handler.
    private func handleIncomingRequest(_ request: ACPRequest) {
        let turnID = turnAdmission.currentID
        guard acceptsRequest(request, turnID: turnID) else {
            sendErrorResponse(id: request.id, code: ACPError.invalidParams, message: "Inactive ACP session")
            return
        }
        // Capture the current turn's binding before scheduling. Looking it up
        // inside the Task can route a delayed request to the next turn's host.
        let handler = onRequest
        let asksPerson = request.method == HarnHostServer.gitHubLoginQuestionMethod
        if asksPerson { holdDeadlinesForPerson() }
        Task {
            defer { if asksPerson { serialQueue.async { self.isPersonAsked = false } } }
            do {
                guard isCurrentTurn(turnID), let handler else {
                    sendErrorResponse(
                        id: request.id,
                        code: ACPError.methodNotFound,
                        message: "No request handler registered"
                    )
                    return
                }
                let result = try await carryOut(request, turnID: turnID, handler: handler)
                sendResponse(id: request.id, result: result)
            } catch {
                sendErrorResponse(
                    id: request.id,
                    code: ACPError.internalError,
                    message: error.localizedDescription
                )
            }
        }
    }

    // MARK: - Writing

    /// Send a JSON-RPC success response to the VM's stdin.
    func sendResponse(id: JsonRpcId, result: ACPValue) {
        let response = ACPResponse.success(id: id, result: result)
        writeMessage(response)
    }

    /// Send a JSON-RPC error response to the VM's stdin.
    func sendErrorResponse(id: JsonRpcId, code: Int, message: String) {
        let response = ACPResponse.error(id: id, code: code, message: message)
        writeMessage(response)
    }

    /// Send a JSON-RPC notification to the VM's stdin.
    func sendNotification(method: String, params: ACPValue?) {
        let notification = ACPNotification(method: method, params: params)
        writeMessage(notification)
    }

    /// Queue a Flow atom notification without blocking the CRDT edit path on
    /// a potentially slow VM stdin pipe. The bridge serial queue preserves the
    /// order in which atoms were emitted by the host.
    public func enqueueFlowAtom(_ event: FlowAtomEvent) {
        guard let params = ACPValue(jsonEncodable: event) else { return }
        serialQueue.async { [weak self] in
            guard let self else { return }
            guard self.process.isRunning, self.flowAtomStreamReady else {
                self.pendingFlowAtomNotifications.append(params)
                return
            }
            self.sendNotification(method: "flow/atom_emitted", params: params)
        }
    }

    private func writeMessage<T: Encodable & Sendable>(
        _ message: T,
        promptTurnID: UUID? = nil,
        onRefused: (@Sendable (Error) -> Void)? = nil,
        onWritten: (@Sendable () -> Void)? = nil
    ) {
        // Serialize every stdin write (and the shared encoder) through
        // serialQueue. Without this, the off-queue callers — response Tasks
        // from handleIncomingRequest, cancel(), and sendReminder — race the
        // already-on-queue sendRequest/flow-atom paths. Pipe writes are atomic
        // only up to PIPE_BUF (512 bytes on macOS); JSON-RPC frames routinely
        // exceed that, so two concurrent write(2) calls can interleave their
        // bytes into a corrupt NDJSON line, breaking request/response
        // correlation. Already-queued emissions must write immediately: a
        // second dispatch would let a later host response overtake Stop.
        let emit: @Sendable () -> Void = { [weak self] in
            guard let self else {
                onRefused?(POSIXError(.EPIPE))
                return
            }
            do {
                var data = try self.encoder.encode(message)
                data.append(UInt8(ascii: "\n"))
                let write = {
                    guard self.process.isRunning, !self.stdinClosed else {
                        throw POSIXError(.EPIPE)
                    }
                    try self.stdinPipe.fileHandleForWriting.write(contentsOf: data)
                }
                if let promptTurnID {
                    try self.turnAdmission.perform(for: promptTurnID, write)
                } else {
                    try write()
                }
                onWritten?()
            } catch {
                onRefused?(error)
                writeToStandardError("[harn-vm] write failed: \(error.localizedDescription)\n")
            }
        }
        if DispatchQueue.getSpecific(key: serialQueueIdentity) != nil {
            emit()
        } else {
            serialQueue.async(execute: emit)
        }
    }

}

// MARK: - Timeout

extension HarnVMBridge {
    private func markFlowAtomStreamReady() {
        serialQueue.async { [weak self] in
            guard let self else { return }
            self.flowAtomStreamReady = true
            guard self.process.isRunning else { return }
            let pending = self.pendingFlowAtomNotifications
            self.pendingFlowAtomNotifications.removeAll()
            for params in pending {
                self.sendNotification(method: "flow/atom_emitted", params: params)
            }
        }
    }

    func startTimeout() {
        guard config.turnLifetime == .bounded else { return }
        let timeout = config.timeoutSeconds
        let turnID = turnAdmission.currentID
        let waitForDeadline = deadlineClock.deadline(timeout, .turn)
        timeoutTask = Task { [weak self] in
            do { try await waitForDeadline() } catch { return }
            guard !Task.isCancelled else { return }
            guard let self else { return }
            // Graceful shutdown: SIGINT → wait → SIGTERM → wait → SIGKILL
            guard self.signalActiveTurn(
                turnID, signal: SIGINT,
                diagnostic: "[harn-vm] timeout after \(Int(timeout))s — sending SIGINT to flush state\n"
            ) else { return }

            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, self.signalActiveTurn(
                turnID, signal: SIGTERM,
                diagnostic: "[harn-vm] still running after SIGINT — sending SIGTERM\n"
            ) else { return }

            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, self.signalActiveTurn(
                turnID, signal: SIGKILL,
                diagnostic: "[harn-vm] still running after SIGTERM — sending SIGKILL\n"
            ) else { return }
        }
    }

    func signalActiveTurn(_ turnID: UUID?, signal: Int32, diagnostic: String? = nil) -> Bool {
        guard turnAdmission.stop(turnID, retire: true), process.isRunning else { return false }
        let pid = process.processIdentifier
        guard pid > 0 else { return false }
        if let diagnostic {
            serialQueue.async { [self] in stderrBuffer.append(Data(diagnostic.utf8)) }
        }
        if signal != SIGINT { kill(-pid, signal) }
        kill(pid, signal)
        if let diagnostic { writeToStandardError(diagnostic) }
        return true
    }
}

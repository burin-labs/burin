import Foundation
import BurinHostCoreBindings

/// One line per step from a turn's runtime launch to its prompt, and from its stop
/// report to its session close, so a turn that never starts names the step it stopped at.
let turnLifecycleLog = BurinLogger(subsystem: "com.burin.code", category: "TurnLifecycle")

/// The ACP turn boundary shared by native and headless agent sessions.
///
/// Hosts attach their own callbacks and presentation to `bridge` before
/// calling `run`. A completed `session/prompt` carries Harn's typed terminal
/// outcome; the child process exit is only a transport fact.
public final class HarnAgentTurn: Sendable {
    /// Only this file can create a bridge, keeping the turn boundary its owner.
    struct BridgeCreation {
        fileprivate init() {}
    }
    /// A one-shot host output, distinct from an agent's natural completion.
    ///
    /// The turn owns stopping after a result: a host callback only captures.
    public final class ResultSettlement: Sendable {
        private let captured = MutexBox<HarnValue?>(initialState: nil)
        private let onFirstCapture = MutexBox<(@Sendable () -> Void)?>(initialState: nil)

        public init() {}

        public func capture(_ value: HarnValue) {
            let first = captured.withLock { stored -> Bool in
                guard stored == nil else { return false }
                stored = value
                return true
            }
            if first, let onFirstCapture = onFirstCapture.withLock({ $0 }) {
                onFirstCapture()
            }
        }

        public var value: HarnValue? { captured.withLock { $0 } }

        fileprivate func beginAttempt(onFirstCapture: @escaping @Sendable () -> Void) {
            captured.withLock { $0 = nil }
            self.onFirstCapture.withLock { $0 = onFirstCapture }
        }
    }

    /// A one-shot pipeline returns right after publishing its result. It gets
    /// this long to finish on its own, so the run is not recorded as a stop;
    /// one still working afterwards is cancelled.
    static let resultSettleGrace: TimeInterval = 2

    public struct Request: Sendable {
        public let pipelinePath: String
        public let task: String
        public let projectRoot: String
        public let promptContent: [HarnValue]?
        public let promptMessageId: String?
        /// The message this turn sends anew. Harn drops it and everything after it first.
        public let cutBeforeMessageId: String?
        public let sessionStart: HarnSessionStart
        public let preSessionReminders: [ReminderSpec]
        public let agentMode: String?
        public let resultSettlement: ResultSettlement?
        public let includeCanonicalRecap: Bool
        public let sessionInputs: HostSessionInputs?
        /// Prepared before the prompt; the host settles it once it has released the runtime.
        public let usageSettlement: HarnInvocationUsage?
        /// Fires once Harn no longer holds the message named by `cutBeforeMessageId`.
        public let onHistoryCut: (@MainActor @Sendable () -> Void)?
        /// Fires once `session/prompt` is written, so a host can accept steering.
        public let onPromptDispatched: (@Sendable () -> Void)?
        /// Closes the host's steering window before waiting for child exit.
        public let onPromptFinished: (@MainActor () -> Void)?
        /// Reports a stopped turn once execution settles, before continuation persistence.
        public let onStoppedTurn: (@MainActor () -> Void)?

        public init(
            pipelinePath: String,
            task: String,
            projectRoot: String,
            promptContent: [HarnValue]? = nil,
            promptMessageId: String? = nil,
            cutBeforeMessageId: String? = nil,
            sessionStart: HarnSessionStart = .new,
            preSessionReminders: [ReminderSpec] = [],
            agentMode: String? = nil,
            resultSettlement: ResultSettlement? = nil,
            includeCanonicalRecap: Bool = false,
            sessionInputs: HostSessionInputs? = nil,
            usageSettlement: HarnInvocationUsage? = nil,
            onHistoryCut: (@MainActor @Sendable () -> Void)? = nil,
            onPromptDispatched: (@Sendable () -> Void)? = nil,
            onPromptFinished: (@MainActor () -> Void)? = nil,
            onStoppedTurn: (@MainActor () -> Void)? = nil
        ) {
            self.pipelinePath = pipelinePath
            self.task = task
            self.projectRoot = projectRoot
            self.promptContent = promptContent
            self.promptMessageId = promptMessageId
            self.cutBeforeMessageId = cutBeforeMessageId
            self.sessionStart = sessionStart
            self.preSessionReminders = preSessionReminders
            self.agentMode = agentMode
            self.resultSettlement = resultSettlement
            self.includeCanonicalRecap = includeCanonicalRecap
            self.sessionInputs = sessionInputs
            self.usageSettlement = usageSettlement
            self.onHistoryCut = onHistoryCut
            self.onPromptDispatched = onPromptDispatched
            self.onPromptFinished = onPromptFinished
            self.onStoppedTurn = onStoppedTurn
        }
    }

    public struct Receipt: Sendable {
        public let terminal: HarnAgentTerminalOutcome?
        public let exitCode: Int32
        public let hostResult: HarnValue?
        public let promptStopReason: String?
        public let canonicalRecap: HarnSessionRecapAvailability?

        public init(
            terminal: HarnAgentTerminalOutcome?, exitCode: Int32,
            hostResult: HarnValue? = nil, promptStopReason: String? = nil,
            canonicalRecap: HarnSessionRecapAvailability? = nil
        ) {
            self.terminal = terminal
            self.exitCode = exitCode
            self.hostResult = hostResult
            self.promptStopReason = promptStopReason
            self.canonicalRecap = canonicalRecap
        }

        public var completedNaturally: Bool { terminal?.kind == .natural }
    }

    public let bridge: HarnVMBridge
    private let activeAttempt = MutexBox<UUID?>(initialState: nil)

    public init(launcher: HarnRuntimeLauncher, config: HarnVMConfig, keepsRuntimeAlive: Bool = false) {
        bridge = HarnVMBridge(creation: BridgeCreation(), launcher: launcher, config: config,
                              keepsRuntimeAlive: keepsRuntimeAlive)
    }

    init(launcher: HarnRuntimeLauncher, config: HarnVMConfig,
         preparedInputs: HarnAgentLaunchInputs, keepsRuntimeAlive: Bool) {
        bridge = HarnVMBridge(creation: BridgeCreation(), launcher: launcher, config: config,
                              keepsRuntimeAlive: keepsRuntimeAlive, preparedAgentInputs: preparedInputs)
    }

    public convenience init(binaryPath: String, config: HarnVMConfig, keepsRuntimeAlive: Bool = false) {
        self.init(launcher: HarnRuntimeLauncher(kind: .harn, binaryPath: binaryPath), config: config,
                  keepsRuntimeAlive: keepsRuntimeAlive)
    }

    init(binaryPath: String, config: HarnVMConfig, keepsRuntimeAlive: Bool,
         deadlineClock: HarnDeadlineClock) {
        bridge = HarnVMBridge(creation: BridgeCreation(),
                              launcher: HarnRuntimeLauncher(kind: .harn, binaryPath: binaryPath),
                              config: config, keepsRuntimeAlive: keepsRuntimeAlive,
                              deadlineClock: deadlineClock)
    }

    public func cancel() {
        bridge.cancel()
    }

    public func run(_ request: Request) async throws -> Receipt {
        try Task.checkCancellation()
        let attempt = UUID()
        let admitted = activeAttempt.withLock { current in
            guard current == nil else { return false }
            current = attempt
            return true
        }
        guard admitted else { throw HarnVMError.cancelled }
        request.usageSettlement?.beginAttempt()
        defer {
            bridge.finishTurn()
            activeAttempt.withLock { $0 = nil }
        }
        let stopReport = StopReport(callback: request.onStoppedTurn)
        return try await withTaskCancellationHandler {
            do {
                let receipt = try await execute(request, attempt: attempt, stopReport: stopReport)
                if !bridge.isRunning {
                    await stopReport.executionSettled(
                        stopped: Task.isCancelled || receipt.terminal?.kind == .userCancelled
                    )
                }
                return receipt
            } catch {
                if !bridge.isRunning {
                    await stopReport.executionSettled(stopped: Task.isCancelled)
                }
                throw error
            }
        } onCancel: {
            stopReport.requestStop()
        }
    }

    private struct StopReport: Sendable {
        let callback: (@MainActor () -> Void)?
        private let state = MutexBox(initialState: HarnAgentTurnStopState())

        init(callback: (@MainActor () -> Void)?) {
            self.callback = callback
        }

        func executionSettled(stopped: Bool) async {
            let report = state.withLock { state in
                state.settled = true
                state.requested = state.requested || stopped
                return state.claim()
            }
            if report { await callback?() }
        }

        func requestStop() {
            let report = state.withLock { state in
                state.requested = true
                return state.claim()
            }
            if report { Task { @MainActor in callback?() } }
        }
    }

    private func execute(_ request: Request, attempt: UUID, stopReport: StopReport) async throws -> Receipt {
        request.resultSettlement?.beginAttempt { [bridge, activeAttempt] in
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.resultSettleGrace) {
                activeAttempt.withLock { current in
                    guard current == attempt, bridge.isPromptRequestPending else { return }
                    bridge.cancel()
                }
            }
        }
        do {
            try await bridge.start(
                pipelinePath: request.pipelinePath,
                task: request.task,
                projectRoot: request.projectRoot,
                promptContent: request.promptContent,
                promptMessageId: request.promptMessageId,
                cutBeforeMessageId: request.cutBeforeMessageId,
                sessionStart: request.sessionStart,
                preSessionReminders: request.preSessionReminders,
                agentMode: request.agentMode,
                sessionInputs: request.sessionInputs,
                onSessionReady: { sessionID in
                    await request.usageSettlement?.prepare(sessionID: sessionID, sessionStart: request.sessionStart)
                },
                onHistoryCut: request.onHistoryCut,
                onPromptDispatched: request.onPromptDispatched
            )
        } catch {
            await finishPrompt(request)
            // Utility callbacks capture their output before stopping ACP. The
            // interrupted prompt reply does not invalidate that output, but it
            // does not establish an agent's natural terminal either.
            if let result = request.resultSettlement?.value {
                bridge.close()
                return Receipt(terminal: nil, exitCode: await bridge.waitForExit(timeout: 10), hostResult: result)
            }
            if bridge.isRunning {
                bridge.close()
                _ = await bridge.waitForExit(timeout: 10)
            }
            throw error
        }
        // A message sent mid-turn that this turn missed opens the next one.
        // This attempt owns those turns too, so it settles only after them.
        await bridge.awaitDeliveredTurns()
        await finishPrompt(request)
        let terminal = bridge.promptResult?._meta?.harn.terminal
        if bridge.keepsRuntimeAlive {
            // The prompt has ended; continuation persistence and recap are
            // observations of that boundary, not more agent execution.
            await stopReport.executionSettled(stopped: Task.isCancelled || terminal?.kind == .userCancelled)
            turnLifecycleLog.info("finish: execution settled (\(terminal?.kind.rawValue ?? "no terminal")); turn reported")
        }
        let recap = request.includeCanonicalRecap ? try? await bridge.canonicalRecap() : nil
        if request.includeCanonicalRecap { turnLifecycleLog.info("finish: recap \(recap == nil ? "unavailable" : "read")") }
        if bridge.keepsRuntimeAlive {
            do {
                turnLifecycleLog.info("finish: closing the session for continuation")
                try await bridge.finishSession()
                turnLifecycleLog.info("finish: session closed")
            } catch {
                bridge.close()
                _ = await bridge.waitForExit(timeout: 10)
                throw error
            }
            // No child exit occurred. Zero is the existing receipt's successful
            // transport disposition; typed terminal facts still decide success.
            return Receipt(terminal: terminal, exitCode: 0,
                           hostResult: request.resultSettlement?.value,
                           promptStopReason: bridge.promptResult?.stopReason, canonicalRecap: recap)
        }
        // `session/prompt` is the turn boundary. The ACP server is otherwise
        // long-lived, so close this attempt's own bridge before awaiting exit.
        bridge.close()
        return Receipt(
            terminal: terminal,
            exitCode: await bridge.waitForExit(timeout: 10),
            hostResult: request.resultSettlement?.value,
            promptStopReason: bridge.promptResult?.stopReason,
            canonicalRecap: recap
        )
    }

    private func finishPrompt(_ request: Request) async {
        if let onPromptFinished = request.onPromptFinished {
            await onPromptFinished()
        }
    }
}

private struct HarnAgentTurnStopState {
    var settled = false
    var requested = false
    var reported = false

    mutating func claim() -> Bool {
        guard settled, requested, !reported else { return false }
        reported = true
        return true
    }
}

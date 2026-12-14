//
//  HarnPipelineBridge.swift
//  BurinCore
//
//  Adapts HarnPipelineDelegate events to the existing AgentDelegate protocol.
//  This is how Harn pipeline execution flows to host and GUI displays.
//

import Foundation

// MARK: - Pipeline Trace

/// Rich execution trace for GUI display. Captures every phase,
/// builtin call, LLM call, and tool call with timing for expandable step lists.
public struct PipelineTrace {
    public typealias DateProvider = @Sendable () -> Date

    public struct WarningMessage: Identifiable {
        // swiftlint:disable:next nesting
        public enum Source: String {
            case pipeline
            case host
            case builtin
        }

        public let id: UUID
        public let text: String
        public let source: Source
        public let timestamp: Date

        public init(text: String, source: Source) {
            self.id = UUID()
            self.text = text
            self.source = source
            self.timestamp = Date()
        }
    }

    public struct WorkerUpdate: Identifiable {
        public let id: UUID
        public let workerId: String
        public let workerName: String
        public let status: String
        public let script: String?
        public let artifactCount: Int?
        public let hasTranscript: Bool?
        public let childRunId: String?
        public let childRunPath: String?
        public let metadata: [String: Any]
        public let timestamp: Date

        public init(
            workerId: String,
            workerName: String,
            status: String,
            script: String?,
            artifactCount: Int?,
            hasTranscript: Bool?,
            childRunId: String?,
            childRunPath: String?,
            metadata: [String: Any]
        ) {
            self.id = UUID()
            self.workerId = workerId
            self.workerName = workerName
            self.status = status
            self.script = script
            self.artifactCount = artifactCount
            self.hasTranscript = hasTranscript
            self.childRunId = childRunId
            self.childRunPath = childRunPath
            self.metadata = metadata
            self.timestamp = Date()
        }
    }

    public struct RunRecordMetadata {
        public let workflow: String
        public let path: String
        public let absolutePath: String?
        public let status: String
        public let fixtureType: String?
        public let hookMatchCount: Int?
        public let hookFireCount: Int?
        public let hookBlockCount: Int?

        public init(
            workflow: String,
            path: String,
            absolutePath: String? = nil,
            status: String,
            fixtureType: String? = nil,
            hookMatchCount: Int? = nil,
            hookFireCount: Int? = nil,
            hookBlockCount: Int? = nil
        ) {
            self.workflow = workflow
            self.path = path
            self.absolutePath = absolutePath
            self.status = status
            self.fixtureType = fixtureType
            self.hookMatchCount = hookMatchCount
            self.hookFireCount = hookFireCount
            self.hookBlockCount = hookBlockCount
        }
    }

    public struct Step: Identifiable {
        public let id: UUID
        public let phase: String
        public var builtinCalls: [(name: String, duration: TimeInterval)]
        public var events: [SpanEvent] = []
        public let startTime: Date
        public var endTime: Date?
        public var status: StepStatus

        public var duration: TimeInterval? {
            endTime.map { $0.timeIntervalSince(startTime) }
        }

        public init(phase: String, startTime: Date = Date()) {
            self.id = UUID()
            self.phase = phase
            self.builtinCalls = []
            self.startTime = startTime
            self.status = .running
        }
    }

    /// A single observed call within a pipeline phase.
    public struct SpanEvent: Identifiable {
        public let id: UUID
        public let callId: String
        public let kind: SpanKind
        public let name: String
        public let script: String?
        public var metadata: [String: Any]
        public let startTime: Date
        public var endTime: Date?
        public var status: StepStatus = .running
        // LLM-specific
        public var model: String?
        public var inputTokens: Int?
        public var outputTokens: Int?
        // Streaming — updated live during LLM calls
        public var streamingTokens: Int = 0
        public var streamingText: String = ""
        // Timing
        public var durationMs: Int?
        public var isError: Bool = false

        public var duration: TimeInterval? {
            durationMs.map { Double($0) / 1000.0 }
        }

        /// Live elapsed time since span started (for in-progress spans).
        public var elapsed: TimeInterval {
            (endTime ?? Date()).timeIntervalSince(startTime)
        }

        public init(
            id: UUID = UUID(),
            callId: String,
            kind: SpanKind,
            name: String,
            script: String?,
            metadata: [String: Any],
            startTime: Date = Date(),
            endTime: Date? = nil,
            status: StepStatus = .running,
            model: String? = nil,
            inputTokens: Int? = nil,
            outputTokens: Int? = nil,
            streamingTokens: Int = 0,
            streamingText: String = "",
            durationMs: Int? = nil,
            isError: Bool = false
        ) {
            self.id = id
            self.callId = callId
            self.kind = kind
            self.name = name
            self.script = script
            self.metadata = metadata
            self.startTime = startTime
            self.endTime = endTime
            self.status = status
            self.model = model
            self.inputTokens = inputTokens
            self.outputTokens = outputTokens
            self.streamingTokens = streamingTokens
            self.streamingText = streamingText
            self.durationMs = durationMs
            self.isError = isError
        }
    }

    public enum SpanKind: String {
        case llm, tool, builtin, hostCall
    }

    public enum StepStatus: String {
        case running, succeeded, failed, skipped, stopped
    }

    public var steps: [Step] = []
    public var workerUpdates: [WorkerUpdate] = []
    public var warnings: [WarningMessage] = []
    public var runRecord: RunRecordMetadata?
    public var contextReadiness: ProjectContextReadiness?
    /// One run's identity, kept across every copy the run publishes, so state
    /// derived from a finished run cannot be shown against a different one.
    public let id = UUID()
    private let now: DateProvider

    public init(now: @escaping DateProvider = Date.init) {
        self.now = now
    }

    /// Total duration of the entire pipeline run.
    public var totalDuration: TimeInterval {
        guard let first = steps.first else { return 0 }
        let end = steps.last?.endTime ?? now()
        return end.timeIntervalSince(first.startTime)
    }

    public mutating func startPhase(name: String) {
        steps.append(Step(phase: name, startTime: now()))
    }

    public mutating func endPhase(name: String, success: Bool) {
        guard let idx = steps.lastIndex(where: { $0.phase == name }) else { return }
        steps[idx].endTime = now()
        steps[idx].status = success ? .succeeded : .failed
    }

    public mutating func recordBuiltin(name: String, duration: TimeInterval) {
        guard var last = steps.last else { return }
        last.builtinCalls.append((name: name, duration: duration))
        steps[steps.count - 1] = last
    }

    public mutating func recordWorkerUpdate(
        workerId: String,
        workerName: String,
        status: String,
        script: String?,
        metadata: [String: Any]
    ) {
        workerUpdates.append(
            WorkerUpdate(
                workerId: workerId,
                workerName: workerName,
                status: status,
                script: script,
                artifactCount: metadata["artifact_count"] as? Int,
                hasTranscript: metadata["has_transcript"] as? Bool,
                childRunId: metadata["child_run_id"] as? String,
                childRunPath: metadata["child_run_path"] as? String,
                metadata: metadata
            )
        )
    }

    /// Start tracking a new span (LLM call, tool call, etc.) within the current phase.
    public mutating func startSpan(callId: String, kind: SpanKind, name: String, script: String?, metadata: [String: Any]) {
        let span = SpanEvent(
            id: UUID(),
            callId: callId,
            kind: kind,
            name: name,
            script: script,
            metadata: metadata,
            startTime: now(),
            model: metadata["model"] as? String
        )
        if steps.isEmpty {
            startPhase(name: "default")
        }
        steps[steps.count - 1].events.append(span)
    }

    /// Update a span with streaming progress (token deltas from an in-flight LLM call).
    public mutating func updateSpanProgress(callId: String, delta: String, accumulatedTokens: Int) {
        for i in stride(from: steps.count - 1, through: 0, by: -1) {
            if let j = steps[i].events.lastIndex(where: { $0.callId == callId }) {
                steps[i].events[j].streamingTokens = accumulatedTokens
                steps[i].events[j].streamingText += delta
                return
            }
        }
    }

    /// Complete a span by its callId with timing and status.
    public mutating func endSpan(callId: String, durationMs: Int, status: String, metadata: [String: Any]) {
        for i in stride(from: steps.count - 1, through: 0, by: -1) {
            if let j = steps[i].events.lastIndex(where: { $0.callId == callId }) {
                steps[i].events[j].endTime = now()
                steps[i].events[j].durationMs = durationMs
                steps[i].events[j].status = status == "ok" ? .succeeded : .failed
                steps[i].events[j].isError = status != "ok"
                steps[i].events[j].inputTokens = metadata["input_tokens"] as? Int
                steps[i].events[j].outputTokens = metadata["output_tokens"] as? Int
                for (key, value) in metadata {
                    steps[i].events[j].metadata[key] = value
                }
                if steps[i].events[j].model == nil {
                    steps[i].events[j].model = metadata["model"] as? String
                }
                return
            }
        }
    }

    public mutating func recordWarning(_ text: String, source: WarningMessage.Source) {
        warnings.append(WarningMessage(text: text, source: source))
    }

    public mutating func recordContextReadiness(_ readiness: ProjectContextReadiness) {
        contextReadiness = readiness
    }
}

// MARK: - Bridge

/// Translates HarnPipelineDelegate events into AgentDelegate calls.
/// Both host (HostAgentDelegate) and GUI (ConversationManager) already
/// implement AgentDelegate — this bridge maps Harn's richer event model
/// to those existing callbacks without requiring protocol changes.
public final class HarnPipelineBridge: HarnPipelineDelegate, Sendable {
    private let startTime: Date
    private let workspaceAnchorTokens: [String]

    // All mutable state lives behind one lock, so `HarnPipelineBridge` is
    // `Sendable` without `@unchecked`. `agentDelegate` is `weak` to break the
    // delegate <-> bridge retain cycle; it is read under the lock and every
    // delegate call-out happens AFTER the lock is released (the lock is
    // non-reentrant, so the delegate must never re-enter the bridge while it is
    // held).
    private struct State {
        var trace = PipelineTrace()
        var currentStep: Int = 0
        var onTraceUpdate: ((PipelineTrace) -> Void)?
        weak var agentDelegate: (any AgentDelegate)?
        /// True while a review window opened by `reviewDidChange` is still
        /// open. Ending a phase that was never started would push a bogus step
        /// into the trace, and on a runtime that emits only verdicts there is
        /// no opening half to pair with.
        var reviewPhaseOpen = false
    }
    private let state = MutexBox(initialState: State())

    public var trace: PipelineTrace {
        state.withLock { $0.trace }
    }

    /// Called after every trace mutation so the UI can display live updates.
    public var onTraceUpdate: ((PipelineTrace) -> Void)? {
        get { state.withLock { $0.onTraceUpdate } }
        set { state.withLock { $0.onTraceUpdate = newValue } }
    }

    public var currentPhaseName: String? {
        state.withLock { $0.trace.steps.last?.phase }
    }

    private func mutateTrace(_ body: (inout PipelineTrace) -> Void) {
        let (snapshot, callback) = state.withLock { st -> (PipelineTrace, ((PipelineTrace) -> Void)?) in
            body(&st.trace)
            return (st.trace, st.onTraceUpdate)
        }
        callback?(snapshot)
    }

    public func mutateWarningFromHost(_ text: String, source: PipelineTrace.WarningMessage.Source) {
        guard !text.isEmpty else { return }
        mutateTrace { $0.recordWarning(text, source: source) }
    }

    public func recordContextReadiness(_ readiness: ProjectContextReadiness) {
        mutateTrace { $0.recordContextReadiness(readiness) }
    }

    public init(
        agentDelegate: (any AgentDelegate)?,
        startTime: Date = Date(),
        workspaceAnchorProjectRoot: String? = nil
    ) {
        self.startTime = startTime
        self.workspaceAnchorTokens = workspaceAnchorProjectRoot.map {
            HarnPromptAnchorAudit.workspaceAnchorTokens(projectRoot: $0)
        } ?? []
        state.withLock { $0.agentDelegate = agentDelegate }
    }

    public func metadataWithCurrentPhase(
        _ metadata: [String: Any],
        callType: String
    ) -> [String: Any] {
        guard callType == "llm" else { return metadata }
        if metadata["phase"] != nil { return metadata }
        guard let phase = currentPhaseName, !phase.isEmpty else { return metadata }
        var enriched = metadata
        enriched["phase"] = phase
        return enriched
    }

    /// Record the beginning of an observed LLM or host-runtime span.
    public func recordCallStart(callId: String, callType: String, name: String, script: String?, metadata: [String: Any]) {
        let kind: PipelineTrace.SpanKind = switch callType {
        case "llm": .llm
        case "tool": .tool
        case "builtin": .builtin
        default: .hostCall
        }
        let enrichedMetadata = metadataWithCurrentPhase(metadata, callType: callType)
        assertNoWorkspaceAnchorInLLMSystemPrompt(callType: callType, metadata: enrichedMetadata)
        mutateTrace {
            $0.startSpan(
                callId: callId,
                kind: kind,
                name: name,
                script: script,
                metadata: enrichedMetadata
            )
        }
    }

    // swiftlint:disable:next function_parameter_count
    public func recordCallEnd(callId: String, callType: String, name: String, script: String?, durationMs: Int, status: String, metadata: [String: Any]) {
        let enrichedMetadata = metadataWithCurrentPhase(metadata, callType: callType)
        assertNoWorkspaceAnchorInLLMSystemPrompt(callType: callType, metadata: enrichedMetadata)
        mutateTrace {
            $0.endSpan(
                callId: callId,
                durationMs: durationMs,
                status: status,
                metadata: enrichedMetadata
            )
        }
    }

    private func assertNoWorkspaceAnchorInLLMSystemPrompt(callType: String, metadata: [String: Any]) {
        #if DEBUG
        guard callType == "llm",
              let token = HarnPromptAnchorAudit.firstSystemPromptViolation(
                metadata: metadata,
                tokens: workspaceAnchorTokens
              )
        else { return }
        assertionFailure("LLM system prompt contains workspace anchor token: \(token)")
        #else
        _ = callType
        _ = metadata
        #endif
    }

    public func recordRunRecord(
        workflow: String,
        path: String,
        absolutePath: String? = nil,
        status: String,
        fixtureType: String?,
        hookMatchCount: Int? = nil,
        hookFireCount: Int? = nil,
        hookBlockCount: Int? = nil
    ) {
        mutateTrace {
            $0.runRecord = .init(
                workflow: workflow,
                path: path,
                absolutePath: absolutePath,
                status: status,
                fixtureType: fixtureType,
                hookMatchCount: hookMatchCount,
                hookFireCount: hookFireCount,
                hookBlockCount: hookBlockCount
            )
        }
    }

    public func recordWorkerUpdate(
        workerId: String,
        workerName: String,
        status: String,
        script: String?,
        metadata: [String: Any]
    ) {
        mutateTrace {
            $0.recordWorkerUpdate(
                workerId: workerId,
                workerName: workerName,
                status: status,
                script: script,
                metadata: metadata
            )
        }
    }

    /// Map Harn phase names to the existing AgentPhase enum.
    private func mapPhase(_ name: String) -> AgentPhase {
        switch name.lowercased() {
        case "preread", "oracle", "context", "preverify":
            return .planning
        case "plan":
            return .planning
        case "scaffold":
            return .scaffolding
        case "fill":
            return .filling
        case "verify":
            return .verifying
        case "autofix", "auto_fix", "targeted_fix", "warm_retry", "fresh_retry", "fix":
            return .fixing
        default:
            return .executing
        }
    }

    public func pipelineDidStart(name: String) {
        let delegate = state.withLock { $0.agentDelegate }
        delegate?.agentDidUpdateProgress(AgentProgress(
            currentStep: 0,
            description: "Starting pipeline: \(name)",
            startTime: startTime
        ))
    }

    public func pipelineDidStartPhase(_ phase: String, metadata: [String: String]) {
        let (step, delegate) = state.withLock { st -> (Int, (any AgentDelegate)?) in
            st.currentStep += 1
            return (st.currentStep, st.agentDelegate)
        }
        mutateTrace { $0.startPhase(name: phase) }

        let detail = metadata["detail"] ?? phase
        var progress = AgentProgress(
            currentStep: step,
            description: detail,
            startTime: startTime
        )
        progress.phase = mapPhase(phase)
        delegate?.agentDidUpdateProgress(progress)
    }

    /// Project one of Harn's review-window transitions onto the agent phase
    /// (bc#6934).
    ///
    /// This is what makes `AgentPhase.verifying` reachable. `mapPhase` has
    /// always mapped `"verify"` to it, but the only two callers of
    /// `pipelineDidStartPhase` pass a transport name, so the case was dead and
    /// the user saw "Thinking…" through the whole verify-and-judge window.
    ///
    /// A closing transition with no opening one is ignored rather than
    /// synthesized: on a runtime that emits only verdicts, the work is already
    /// over by the time the event lands, and flashing "Verifying" after the
    /// fact would be a progress claim about the past.
    public func reviewDidChange(started: Bool, detail: String) {
        if started {
            let alreadyOpen = state.withLock { st -> Bool in
                let was = st.reviewPhaseOpen
                st.reviewPhaseOpen = true
                return was
            }
            guard !alreadyOpen else { return }
            pipelineDidStartPhase("verify", metadata: ["detail": detail])
            return
        }
        let wasOpen = state.withLock { st -> Bool in
            let was = st.reviewPhaseOpen
            st.reviewPhaseOpen = false
            return was
        }
        guard wasOpen else { return }
        pipelineDidEndPhase("verify", duration: 0, success: true)
    }

    public func pipelineDidEndPhase(_ phase: String, duration: TimeInterval, success: Bool) {
        mutateTrace { $0.endPhase(name: phase, success: success) }
    }

    public func pipelineDidCallBuiltin(_ name: String, args: [String]) {
        // Optionally update progress for long-running builtins
    }

    public func pipelineDidFinishBuiltin(_ name: String, duration: TimeInterval) {
        mutateTrace { $0.recordBuiltin(name: name, duration: duration) }
    }

    public func pipelineDidStartRetry(attempt: Int, of total: Int) {
        let (step, delegate) = state.withLock { ($0.currentStep, $0.agentDelegate) }
        var progress = AgentProgress(
            currentStep: step,
            description: "Retry \(attempt)/\(total)",
            startTime: startTime
        )
        progress.phase = .fixing
        progress.fixCycle = attempt
        delegate?.agentDidUpdateProgress(progress)
    }

    public func pipelineDidStartParallel(count: Int, label: String?) {
        let (step, delegate) = state.withLock { ($0.currentStep, $0.agentDelegate) }
        let desc = label.map { "\($0) (\(count) parallel)" } ?? "\(count) parallel tasks"
        delegate?.agentDidUpdateProgress(AgentProgress(
            currentStep: step,
            description: desc,
            startTime: startTime
        ))
    }

    public func pipelineDidFinishParallelItem(index: Int, of total: Int) {
        let (step, delegate) = state.withLock { ($0.currentStep, $0.agentDelegate) }
        var progress = AgentProgress(
            currentStep: step,
            description: "Parallel: \(index)/\(total)",
            startTime: startTime
        )
        progress.fillsCompleted = index
        progress.fillsTotal = total
        delegate?.agentDidUpdateProgress(progress)
    }

    public func pipelineDidProgress(description: String, current: Int?, total: Int?) {
        let (step, delegate) = state.withLock { ($0.currentStep, $0.agentDelegate) }
        var progress = AgentProgress(
            currentStep: step,
            description: description,
            startTime: startTime
        )
        progress.fillsCompleted = current
        progress.fillsTotal = total
        delegate?.agentDidUpdateProgress(progress)
    }

    public func pipelineDidWarn(_ message: String) {
        mutateTrace { $0.recordWarning(message, source: .pipeline) }
        let delegate = state.withLock { $0.agentDelegate }
        delegate?.agentDidReceiveWarning(message)
    }

    public func pipelineDidComplete(success: Bool, summary: String?) {
        let (step, delegate) = state.withLock { ($0.currentStep, $0.agentDelegate) }
        let desc = success ? "Pipeline completed" : "Pipeline failed"
        delegate?.agentDidUpdateProgress(AgentProgress(
            currentStep: step,
            description: summary ?? desc,
            startTime: startTime
        ))
    }

    /// Summary string for completion reporting.
    public func summary() -> String {
        let phases = trace.steps.count
        let builtins = trace.steps.reduce(0) { $0 + $1.builtinCalls.count }
        let workers = trace.workerUpdates.count
        let elapsed = Int(Date().timeIntervalSince(startTime))
        var summary = "\(phases) phases, \(builtins) builtin calls, \(elapsed)s"
        if workers > 0 {
            summary += ", \(workers) worker events"
        }
        if let runRecord = trace.runRecord {
            summary += ", run: \(runRecord.workflow)"
        }
        return summary
    }
}

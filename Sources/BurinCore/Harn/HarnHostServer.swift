//
//  HarnHostServer.swift
//  BurinCore
//
//  Dispatches incoming ACP requests from the Rust Harn VM
//  to Swift infrastructure: file system, builtins, host callbacks,
//  and agent delegate.
//

import Foundation
import CollaborationEngine

struct RuntimeToolGuard: Sendable {
    let mode: String
    let allowedWritePaths: Set<String>
    let denyMessage: String
}

/// Handles JSON-RPC requests and notifications from the Rust Harn VM.
/// Attached to a HarnVMBridge as the onRequest/onNotification handler.
public final class HarnHostServer: Sendable {
    let context: AgentContext
    let environment: any AgentEnvironment
    let delegate: any AgentDelegate
    let pipelineBridge: HarnPipelineBridge
    public static let commandAllowlistDefaultsKey = "burin_cmdAllowedCommands"
    let commandAllowlistProvider: @Sendable () -> [String]
    /// Serializes fallback writes to `context.directoryMetadata` when
    /// `context.metadataManager` is nil (e.g. enrichment sub-VMs sharing a
    /// parent store). The enrichment pipeline's `parallel settle` fires
    /// concurrent `metadata_set` host calls that would otherwise race.
    let metadataFallbackLock = NSLock()
    let fileMutationFallbackLock = MutexBox<Void>(initialState: ())
    private let traceBuiltins = ProcessInfo.processInfo.environment["BURIN_TRACE_HARN_BUILTINS"] == "1"
    let traceACP = ProcessInfo.processInfo.environment["BURIN_TRACE_ACP"] == "1"
    private let agentToolBridge: HarnAgentToolBridge
    let protectedProfileReauthenticator: @Sendable (String) async -> Bool

    // MARK: - Mutual exclusion
    //
    // Every field mutated after init lives in this single `MutexBox`, so
    // `HarnHostServer` is `Sendable` without `@unchecked`. The agent-loop
    // notification path (the VM bridge's serial queue + managed-task streams)
    // and the host-call request path (concurrent `Task`s, plus the
    // background-process and OAuth callbacks) reach this state on different
    // executors. Compound invariants — the assistant/thought streaming buffers
    // with their live text-node id, and the three flow registrations — are read
    // and written inside one `withLock` so they stay consistent. The lock is
    // non-reentrant: a `withLock` block touches only `$0`, never a locked
    // accessor; delegate and flow-hub call-outs happen with a consistent lock
    // order (this lock is always taken before any hub lock, never the reverse).
    private struct State {
        weak var vmBridge: HarnVMBridge?
        var liveAssistantTextNodeId: UUID?
        var liveAssistantHistoryAnchor: HarnHistoryAnchor?
        var transcriptStore: TranscriptStore?
        var onWorkspaceAnchorChanged: (@Sendable (HarnWorkspaceAnchorChange) -> Void)?
        var onMCPCatalogChanged: (@Sendable (String?, String) -> Void)?
        var transcriptRouter: TranscriptACPRouter?
        var harnSessionId: UUID?
        var pendingAssistantText: String = ""
        var pendingThoughtText: String = ""
        var runtimeToolGuard: RuntimeToolGuard?
        var hookSessionID: String = UUID().uuidString
        var hookTranscriptPath: String = ""
        var stopHookActive = false
        var hookTelemetryByEvent: [HookEvent: HookTelemetrySnapshot] = [:]
        var atomHubRegistration: UUID?
        var sliceDecisionRegistration: UUID?
        var conflictDecisionRegistration: UUID?
        var lazyLibrarianRegistry: LibrarianRegistry?
        var librarianRegistryFactory: (@Sendable () async -> LibrarianRegistry)?
        var completionReceipt: HarnCompletionReceiptVerdict?
        var budgetStop: HarnAgentEventBudgetExhausted?
        var pipelineInputKeys: [String]?
    }

    private struct AssistantChunkAppend {
        let nodeId: UUID?
        let created: Bool
        let store: TranscriptStore?
    }

    private struct PendingAssistantTranscript {
        let content: String
        let thought: String
        let textNodeId: UUID?
        let store: TranscriptStore?
    }
    private let state = MutexBox(initialState: State())

    public init(
        context: AgentContext,
        environment: any AgentEnvironment,
        delegate: any AgentDelegate,
        pipelineBridge: HarnPipelineBridge,
        librarianRegistry: LibrarianRegistry? = nil,
        librarianRegistryFactory: (@Sendable () async -> LibrarianRegistry)? = nil,
        protectedProfileReauthenticator: (@Sendable (String) async -> Bool)? = nil,
        commandAllowlistProvider: (@Sendable () -> [String])? = nil
    ) {
        self.context = context
        self.environment = environment
        self.delegate = delegate
        self.pipelineBridge = pipelineBridge
        self.protectedProfileReauthenticator = protectedProfileReauthenticator ?? { _ in false }
        self.commandAllowlistProvider = commandAllowlistProvider ?? {
            UserDefaults.standard.stringArray(forKey: HarnHostServer.commandAllowlistDefaultsKey) ?? []
        }
        self.agentToolBridge = HarnAgentToolBridge(delegate: delegate)
        state.withLock { st in
            st.lazyLibrarianRegistry = librarianRegistry
            st.librarianRegistryFactory = librarianRegistryFactory
        }
    }

    /// The completion gate's latest decision this attempt, from the receipt it
    /// published on the agent stream. `nil` when the gate never decided.
    public var latestCompletionReceipt: HarnCompletionReceiptVerdict? {
        state.withLock { $0.completionReceipt }
    }

    /// The numbers behind the session limit this attempt reached.
    public var latestBudgetStop: HarnAgentEventBudgetExhausted? {
        state.withLock { $0.budgetStop }
    }

    func recordBudgetStop(_ stop: HarnAgentEventBudgetExhausted) {
        state.withLock { $0.budgetStop = stop }
    }

    public var latestPipelineInputKeys: [String]? {
        state.withLock { $0.pipelineInputKeys }
    }

    func recordPipelineInput(_ input: ACPValue) {
        state.withLock { $0.pipelineInputKeys = input.objectValue.map { $0.keys.sorted() } }
    }

    func recordCompletionReceipt(_ receipt: HarnCompletionReceiptVerdict) {
        state.withLock { $0.completionReceipt = receipt }
    }

    /// Wire this server as the request/notification handler on a VM bridge.
    public func attach(to vmBridge: HarnVMBridge) {
        registerDefaultOptionalCallbacks()
        let missingCapabilities = missingDeclaredHostCapabilities()
        precondition(
            missingCapabilities.isEmpty,
            "Missing runtime host capability implementations: \(missingCapabilities.joined(separator: ", "))"
        )

        self.vmBridge = vmBridge
        rebindProjectScopedRegistrations(projectRoot: environment.projectRoot)

        vmBridge.onRequest = { [weak self] request in
            // Without the question, a call could go on after the stop.
            guard let self, HostRequest.isWanted != nil else { throw HarnVMError.cancelled }
            return try await self.handleRequest(request)
        }

        vmBridge.onNotification = { [weak self] method, params in
            self?.handleNotification(method: method, params: params)
        }
    }

    @discardableResult
    func sendReminder(_ reminder: ReminderSpec) -> Bool {
        vmBridge?.sendReminder(spec: reminder) ?? false
    }

    deinit {
        let (atom, slice, conflict) = state.withLock {
            ($0.atomHubRegistration, $0.sliceDecisionRegistration, $0.conflictDecisionRegistration)
        }
        if let atom {
            HarnFlowAtomHub.shared.unregister(atom)
        }
        if let slice {
            HarnFlowSliceHub.shared.unregister(slice)
        }
        if let conflict {
            HarnFlowSliceHub.shared.unregister(conflict)
        }
    }

    /// `crates/burin-tui/protocol/src/method.rs` owns these names.
    static let gitHubLoginQuestionMethod = "burin/githubLoginQuestion"
    public static let gitHubLoginUsedMethod = "$/githubLoginUsed"

    // MARK: - Request Dispatch

    // swiftlint:disable:next cyclomatic_complexity
    public func handleRequest(_ request: ACPRequest) async throws -> ACPValue {
        if traceACP {
            writeToStandardError("[acp-request] method=\(request.method) id=\(request.id)\n")
        }
        switch request.method {
        // ACP builtin delegation (harn v0.2.8+)
        case "builtin_call":
            return try await handleBuiltinCall(params: request.params)
        case "host/call":
            let id = request.params?["_meta"]?["harn"]?["toolCallId"]?.stringValue
            return try await HostRequest.$toolCallID.withValue(id) {
                try await handleHostCall(params: request.params)
            }
        case "host/capabilities":
            return handleHostCapabilities()
        case "host/has":
            return handleHostHas(params: request.params)
        // Tool lifecycle is observed on the session/update stream; interactive
        // approvals route through the canonical ACP permission request.
        case ACPClientMethod.sessionRequestPermission.rawValue:
            return await handleSessionRequestPermission(params: request.params)

        // ACP standard client methods
        case ACPClientMethod.fsReadTextFile.rawValue:
            return handleFSReadFile(params: request.params)
        case ACPClientMethod.fsWriteTextFile.rawValue:
            return handleFSWriteFile(params: request.params)
        case "fs/list_directory":
            return handleFSListDirectory(params: request.params)
        case Self.gitHubLoginQuestionMethod:
            let question = AgentQuestionRequest(arguments: request.params?.objectValue ?? [:])
            return await delegate.agentDidAskQuestion(question).map(ACPValue.string) ?? .null
        case "session/list":
            return .object(["sessions": .array([])])
        case "skill/match":
            return try await handleSkillMatch(params: request.params)

        default:
            throw HarnVMError.unknownMethod(request.method)
        }
    }

    // MARK: - Notification Dispatch

    public func handleNotification(method: String, params: ACPValue?) {
        switch method {
        case ACPAgentNotification.sessionUpdate.rawValue:
            handleSessionUpdate(params: params)
        case HarnProtocolConstants.harnAgentEventMethod:
            handleAgentEvent(params: params)
        case "flow/slice_proposed":
            handleSliceProposed(params: params)
        case "flow/slice_updated":
            handleSliceUpdated(params: params)
        case "flow/slice_withdrawn":
            handleSliceWithdrawn(params: params)
        default:
            break
        }
    }

    private func handleSliceProposed(params: ACPValue?) {
        guard let proposal = decodeSliceProposal(from: params) else {
            writeToStandardError("[harn-vm] flow/slice_proposed: failed to decode proposal\n")
            return
        }
        HarnFlowSliceHub.shared.emitProposed(proposal)
    }

    private func handleSliceUpdated(params: ACPValue?) {
        guard let proposal = decodeSliceProposal(from: params) else {
            writeToStandardError("[harn-vm] flow/slice_updated: failed to decode proposal\n")
            return
        }
        HarnFlowSliceHub.shared.emitUpdated(proposal)
    }

    private func handleSliceWithdrawn(params: ACPValue?) {
        guard let object = params?.objectValue,
              let sliceId = object["slice_id"]?.stringValue ?? object["sliceId"]?.stringValue else {
            return
        }
        let reason = object["reason"]?.stringValue
        HarnFlowSliceHub.shared.emitWithdrawn(sliceId: sliceId, reason: reason)
    }

    private func decodeSliceProposal(from params: ACPValue?) -> FlowSliceProposal? {
        guard let params else { return nil }
        let candidate = params["proposal"] ?? params
        guard let data = try? JSONEncoder().encode(candidate) else { return nil }
        let decoder = JSONDecoder()
        return try? decoder.decode(FlowSliceProposal.self, from: data)
    }

    private static let webToolNames: Set<String> = ["web_search", "web_fetch"]

    func denyReasonForToolUse(name: String, args: [String: ACPValue], annotations: ACPValue? = nil) -> String? {
        if Self.webToolNames.contains(name) && !environment.webToolsEnabled {
            return "Web tools are disabled in settings."
        }
        if let runtimeToolGuard {
            switch ToolPolicy.facts(for: name, annotations: annotations) {
            case .failure:
                return "This tool's workspace access could not be verified for this task."
            case .success(let facts):
                if facts.sideEffect == .workspaceWrite {
                    guard let targets = facts.workspaceTargets(in: args) else {
                        return "This tool's workspace access could not be verified for this task."
                    }
                    for target in targets {
                        let normalizedPath = normalizedRelativeToolPath(target)
                        if !runtimeToolGuard.allowedWritePaths.contains(normalizedPath) {
                            return runtimeToolGuard.denyMessage
                        }
                    }
                }
            }
        }
        if name == "search" {
            let rawPattern = args["pattern"]?.stringValue
                ?? args["query"]?.stringValue
                ?? ""
            let pattern = normalizedSearchPattern(rawPattern)
            let hasAlphaNumeric = pattern.rangeOfCharacter(from: .alphanumerics) != nil
            let punctuationOnly = !pattern.isEmpty && pattern.unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.inverted.contains($0)
            }
            if pattern.isEmpty || pattern == "?" || pattern == "*" || punctuationOnly || !hasAlphaNumeric {
                return "Search pattern is too vague. Provide a concrete identifier or literal text grounded in files already read."
            }
        }
        return nil
    }

    func normalizedRelativeToolPath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("./") {
            return String(trimmed.dropFirst(2))
        }
        return trimmed
    }

    func updateRuntimeToolGuard(params: ACPValue) {
        guard let object = params.objectValue else {
            runtimeToolGuard = nil
            return
        }
        let mode = object["mode"]?.stringValue ?? ""
        guard !mode.isEmpty, mode != "off" else {
            runtimeToolGuard = nil
            return
        }
        let allowedWritePaths: Set<String> = Set(
            (object["allowed_write_paths"]?.arrayValue ?? []).compactMap { value in
                guard let path = value.stringValue else { return nil }
                let normalized = normalizedRelativeToolPath(path)
                return normalized.isEmpty ? nil : normalized
            }
        )
        let denyMessage = object["deny_message"]?.stringValue
            ?? "Path is outside the allowed write set for this task."
        runtimeToolGuard = RuntimeToolGuard(
            mode: mode,
            allowedWritePaths: allowedWritePaths,
            denyMessage: denyMessage
        )
    }

    func cancelAttachedVMBridge() {
        vmBridge?.cancel()
    }

    private func normalizedSearchPattern(_ raw: String) -> String {
        raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'`/"))
    }

    // MARK: - ACP File System Methods

    func handleFSReadFile(params: ACPValue?) -> ACPValue {
        guard let path = params?.objectValue?["path"]?.stringValue else {
            return .object(["error": .string("missing path")])
        }
        let fullPath = HarnHostServer.resolvePath(path, root: environment.projectRoot)
        if let error = validateWorkspaceReadPath(fullPath) {
            return .object([
                "content": .null,
                "error": .string(error),
                "is_error": .bool(true)
            ])
        }
        guard let content = try? String(contentsOfFile: fullPath, encoding: .utf8) else {
            return .object([
                "content": .null,
                "error": .string("file not found: \(path)"),
                "is_error": .bool(true)
            ])
        }
        return .object(["content": .string(content)])
    }

    private func handleFSListDirectory(params: ACPValue?) -> ACPValue {
        let path = params?.objectValue?["path"]?.stringValue ?? "."
        let fullPath = HarnHostServer.resolvePath(path, root: environment.projectRoot)
        if let error = validateWorkspaceReadPath(fullPath) {
            return .object([
                "entries": .array([]),
                "error": .string(error),
                "is_error": .bool(true)
            ])
        }
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: fullPath) else {
            return .object(["entries": .array([])])
        }
        let fm = FileManager.default
        let items = entries.sorted().map { name -> ACPValue in
            let itemPath = (fullPath as NSString).appendingPathComponent(name)
            var isDir: ObjCBool = false
            _ = fm.fileExists(atPath: itemPath, isDirectory: &isDir)
            return .object([
                "name": .string(name),
                "type": .string(isDir.boolValue ? "directory" : "file")
            ])
        }
        return .object(["entries": .array(items)])
    }

    func validateWorkspacePath(_ fullPath: String) -> String? {
        if let toolExecutor = environment.toolExecutor {
            return toolExecutor.validatePathInProject(fullPath)
        }
        return CoreToolExecutor.validateResolvedPath(fullPath, roots: environment.allProjectRoots)
    }

    func validateWorkspaceReadPath(_ fullPath: String) -> String? {
        if let toolExecutor = environment.toolExecutor {
            return toolExecutor.validatePathForRead(fullPath)
        }
        return CoreToolExecutor.validateResolvedPath(fullPath, roots: environment.allProjectRoots)
    }

    // MARK: - builtin_call

    /// Handles delegated builtin calls from the Rust VM.
    private func handleBuiltinCall(params: ACPValue?) async throws -> ACPValue {
        guard let obj = params?.objectValue,
              let name = obj["name"]?.stringValue else {
            writeToStandardError("[acp] builtin_call: missing name in params=\(params.map { "\($0)" }?.prefix(200) ?? "nil")\n")
            return .null
        }
        if traceBuiltins {
            writeToStandardError("[builtin] \(name)\n")
        }
        let args = obj["args"]?.arrayValue ?? []

        // Route host_call back to the host callback system
        if name == "host_call" {
            let callbackName = args.first?.stringValue ?? ""
            let callbackArgs = args.count > 1 ? args[1] : .null
            return try await handleHostCall(params: .object([
                "name": .string(callbackName),
                "args": callbackArgs
            ]))
        }
        if name == "host_capabilities" {
            return handleHostCapabilities()
        }
        if name == "host_has" {
            let capability = args.first?.stringValue ?? ""
            let op = args.count > 1 ? args[1].stringValue : nil
            return .bool(hostOperationExists(capability: capability, op: op))
        }
        if name == "lsp.references" {
            return try await handleHostCall(params: .object([
                "name": .string(name),
                "args": args.first ?? .null
            ]))
        }
        if name == "emit_plan" {
            let acknowledgement = try await handleHostInvoke(capability: "agent", op: "emit_plan", params: args.first ?? .null)
            // Object tool results are executable plan artifacts; the host acknowledgement is text.
            return acknowledgement.objectValue?["message"] ?? .null
        }
        // PreToolUse / PostToolUse hooks are fired centrally inside the Harn
        // VM's tool dispatcher and routed to this host through the
        // `[[hooks]]` entries in `harn.toml`
        // (`burin_code::delegate_pre_tool_use_to_host` and
        // `delegate_post_tool_use_to_host`). That covers every tool dispatch
        // path uniformly — Harn-handled tools and host-bridged tools alike —
        // so this builtin handler no longer needs to fire its own hooks for
        // the host-bridged surface.
        let skipForDebug: Set<String> = ["elapsed", "time_start", "time_end"]
        let startTime = Date().timeIntervalSinceReferenceDate
        let result = try await agentToolBridge.dispatch(name: name, args: args)
        let duration = Date().timeIntervalSinceReferenceDate - startTime

        if !skipForDebug.contains(name) {
            let argsSummary = args.prefix(3).map(\.displayString).joined(separator: ", ")
            let resultStr = String(result.displayString.prefix(1000))
            delegate.agentDidPerformBuiltinCall(
                name: name,
                args: String(argsSummary.prefix(500)),
                result: resultStr,
                durationSeconds: duration
            )
        }

        return result
    }

    // MARK: - host_call

    /// Routes host calls to the HostCallbackRegistry.
    private func handleHostCall(params: ACPValue?) async throws -> ACPValue {
        guard let obj = params?.objectValue,
              let name = obj["name"]?.stringValue else {
            return .null
        }
        if traceBuiltins {
            writeToStandardError("[host-call] \(name)\n")
        }
        let args = obj["args"]?.objectValue ?? [:]
        let harnArgs = args.mapValues { HarnValue.fromACPValue($0) }

        if ToolPolicy.hostToolName(for: name) != nil {
            return try await agentToolBridge.dispatch(name: name, args: [.object(args)])
        }
        if name == "host_capabilities" {
            return handleHostCapabilities()
        }
        if name == "host_has" {
            return handleHostHas(params: obj["args"])
        }
        if let dotIndex = name.firstIndex(of: ".") {
            let capability = String(name[..<dotIndex])
            let op = String(name[name.index(after: dotIndex)...])
            guard hostOperationExists(capability: capability, op: op) else {
                throw HarnVMError.hostCapabilityUnavailable("\(capability).\(op)")
            }
            return try await handleHostInvoke(capability: capability, op: op, params: .object(args))
        }

        guard let callbacks = context.hostCallbacks else {
            throw HarnVMError.hostCapabilityUnavailable(name)
        }
        let callback = callbacks.get(name)
        guard let callback else { throw HarnVMError.hostCapabilityUnavailable(name) }

        let startTime = Date().timeIntervalSinceReferenceDate
        let result = try await callback(harnArgs)
        let duration = Date().timeIntervalSinceReferenceDate - startTime

        let argsStr = String(harnArgs.map { "\($0.key): \($0.value)" }.joined(separator: ", ").prefix(1000))
        let resultStr = String("\(result)".prefix(1000))
        delegate.agentDidPerformHostCall(
            name: name,
            args: argsStr,
            result: resultStr,
            durationSeconds: duration
        )

        return result.toACPValue()
    }

}

extension HarnHostServer {
    // MARK: - ACP session/update notification
    //
    // `handleSessionUpdate` and its helpers live in
    // `HarnHostServer+SessionUpdate.swift` to keep this type body
    // under the SwiftLint 500-line ceiling.

    func appendAssistantMessageChunk(_ chunk: String, historyAnchor: HarnHistoryAnchor? = nil) {
        guard !chunk.isEmpty else { return }
        if state.withLock({
            $0.liveAssistantTextNodeId != nil && $0.liveAssistantHistoryAnchor != historyAnchor
        }) {
            flushPendingAssistantTranscript()
        }
        // Atomically ensure the live text node exists and append the chunk.
        // Minting the node goes through the delegate, which marshals to its own
        // executor (main) and never re-enters this lock, so it is safe inside
        // the critical section — and doing it here stops two concurrent chunks
        // (notification path vs `emit_response` request path) from each minting
        // a separate node.
        let createdAt = Date()
        let append = state.withLock { st in
            let created = st.liveAssistantTextNodeId == nil
            if st.liveAssistantTextNodeId == nil {
                st.liveAssistantTextNodeId = delegate.agentDidCreateTextNode()
            }
            guard let nodeId = st.liveAssistantTextNodeId else {
                return AssistantChunkAppend(nodeId: nil, created: false, store: st.transcriptStore)
            }
            st.pendingAssistantText += chunk
            st.liveAssistantHistoryAnchor = historyAnchor
            return AssistantChunkAppend(nodeId: nodeId, created: created, store: st.transcriptStore)
        }
        guard let nodeId = append.nodeId else { return }
        if append.created {
            append.store?.apply(.beginAssistantText(id: nodeId, initial: "", createdAt: createdAt))
        }
        append.store?.apply(.appendAssistantText(id: nodeId, delta: chunk))
        delegate.agentDidReceiveTextDelta(chunk, nodeId: nodeId)
        if let historyAnchor {
            delegate.agentDidBindHistoryAnchor(historyAnchor, nodeId: nodeId)
        }
    }

    /// Buffer an `agent_thought_chunk` delta. Kept separate from the
    /// user-facing assistant stream so the Harn sessions pane can gate
    /// intermediate reasoning prose behind a debug-mode toggle without
    /// conflating it with final user-visible replies.
    func appendThoughtChunk(_ chunk: String) {
        guard !chunk.isEmpty else { return }
        state.withLock { $0.pendingThoughtText += chunk }
    }

    /// Flush the buffered assistant text (from `agent_message_chunk` events)
    /// as a single `{"role": "assistant", "content": …}` transcript entry.
    /// Called at event boundaries that terminate the assistant turn, and by
    /// owners of a session before they mark it finished/failed so the final
    /// assistant turn is not dropped on the floor.
    public func flushPendingAssistantTranscript() {
        let pending = state.withLock { st in
            let content = st.pendingAssistantText
            st.pendingAssistantText = ""
            let thought = st.pendingThoughtText
            st.pendingThoughtText = ""
            let textNodeId = st.liveAssistantTextNodeId
            st.liveAssistantTextNodeId = nil
            st.liveAssistantHistoryAnchor = nil
            return PendingAssistantTranscript(
                content: content,
                thought: thought,
                textNodeId: textNodeId,
                store: st.transcriptStore
            )
        }
        if let textNodeId = pending.textNodeId {
            delegate.agentDidFinishTextNode(textNodeId)
        }
        if !pending.content.isEmpty {
            if let textNodeId = pending.textNodeId {
                pending.store?.apply(.finishAssistantText(id: textNodeId))
            }
            recordTranscriptEntry(role: "assistant", content: pending.content)
        }
        if !pending.thought.isEmpty {
            recordTranscriptEntry(role: "thought", content: pending.thought)
        }
    }

    // MARK: - Path Resolution

    /// Resolve a relative path against the project root.
    static func resolvePath(_ path: String, root: String) -> String {
        path.hasPrefix("/") ? path : "\(root)/\(path)"
    }

    /// Convert an ACP object to a plain [String: Any] dictionary.
    func acpObjectToDict(_ obj: [String: ACPValue]?) -> [String: Any] {
        guard let obj else { return [:] }
        return obj.mapValues { acpValueToAny($0) }
    }

    func acpValueToAny(_ value: ACPValue) -> Any {
        switch value {
        case .null: return NSNull()
        case .bool(let b): return b
        case .int(let i): return i
        case .double(let d): return d
        case .string(let s): return s
        case .array(let a): return a.map { acpValueToAny($0) }
        case .object(let o): return o.mapValues { acpValueToAny($0) }
        }
    }

}

// MARK: - Locked state accessors
//
// These computed properties and atomic helpers mediate every post-init read
// and write of `state`. Kept in an extension so the main type body stays
// under the SwiftLint `type_body_length` ceiling; same-file `private`
// visibility lets them reach `state` directly.
extension HarnHostServer {
    var vmBridge: HarnVMBridge? {
        get { state.withLock { $0.vmBridge } }
        set { state.withLock { $0.vmBridge = newValue } }
    }
    /// Canonical transcript store for Phase B of epic #339. When set,
    /// `TranscriptACPRouter` maps every canonical `tool_call` /
    /// `tool_call_update` event into mutations applied here; downstream
    /// surfaces (host B5, TUI B6, GUI B7) subscribe to this store instead
    /// of translating raw ACP events themselves.
    public var transcriptStore: TranscriptStore? {
        get { state.withLock { $0.transcriptStore } }
        set { state.withLock { $0.transcriptStore = newValue } }
    }
    /// Invoked when Harn reports that the active session's workspace anchor
    /// changed. Hosts that keep mutable project state can update without
    /// tearing down the running VM.
    public var onWorkspaceAnchorChanged: (@Sendable (HarnWorkspaceAnchorChange) -> Void)? {
        get { state.withLock { $0.onWorkspaceAnchorChanged } }
        set { state.withLock { $0.onWorkspaceAnchorChanged = newValue } }
    }
    /// Invoked when a connected MCP server announces that its tool/resource/
    /// prompt list changed (`notifications/*/list_changed`). Hosts should
    /// re-fetch the MCP catalog so newly added tools become usable this
    /// session without restarting. The first argument is the server name (nil
    /// when Harn could not attribute the change to a single server); the second
    /// is the change reason (e.g. `list_changed`).
    public var onMCPCatalogChanged: (@Sendable (String?, String) -> Void)? {
        get { state.withLock { $0.onMCPCatalogChanged } }
        set { state.withLock { $0.onMCPCatalogChanged = newValue } }
    }
    /// Lazy router wrapping the current `transcriptStore`. Rebuilt if the
    /// store is replaced (unlikely but safe). Built under the lock so a
    /// concurrent first access cannot create two routers.
    var transcriptRouter: TranscriptACPRouter? {
        state.withLock { st in
            guard let store = st.transcriptStore else { return nil }
            if let existing = st.transcriptRouter { return existing }
            let router = TranscriptACPRouter(store: store)
            st.transcriptRouter = router
            return router
        }
    }
    /// Freeze this turn's transcript events while the runtime handles Stop.
    public func requestTranscriptStop() {
        transcriptRouter?.requestStop()
    }

    /// Settle frozen rows after the runtime turn returns.
    public func settleStoppedTranscriptCalls() {
        transcriptRouter?.settleStoppedToolCalls()
    }
    /// When set, session/update events are mirrored into the registered
    /// `HarnSessionEntry.transcriptSnapshot` so the Sessions pane can render a
    /// live conversation view for the session. Debug launches, notebook cells,
    /// and agent-loop runs all set this after registering with
    /// `HarnSessionRegistry`; leaving it `nil` disables transcript recording
    /// (the path used by tests and sub-pipelines).
    public var harnSessionId: UUID? {
        get { state.withLock { $0.harnSessionId } }
        set { state.withLock { $0.harnSessionId = newValue } }
    }
    var runtimeToolGuard: RuntimeToolGuard? {
        get { state.withLock { $0.runtimeToolGuard } }
        set { state.withLock { $0.runtimeToolGuard = newValue } }
    }
    public var hookSessionID: String {
        get { state.withLock { $0.hookSessionID } }
        set { state.withLock { $0.hookSessionID = newValue } }
    }
    public var hookTranscriptPath: String {
        get { state.withLock { $0.hookTranscriptPath } }
        set { state.withLock { $0.hookTranscriptPath = newValue } }
    }
    public var stopHookActive: Bool {
        get { state.withLock { $0.stopHookActive } }
        set { state.withLock { $0.stopHookActive = newValue } }
    }
    /// Snapshot of accumulated per-event hook telemetry. Mutated atomically via
    /// `accumulateHookTelemetry`.
    var hookTelemetryByEvent: [HookEvent: HookTelemetrySnapshot] {
        state.withLock { $0.hookTelemetryByEvent }
    }
    /// Lazy LibrarianRegistry exposing AgentContext lanes behind one typed
    /// query API. Core callers get the Core registry on first access; App
    /// callers can inject a registry that also includes App-owned lanes.
    var lazyLibrarianRegistry: LibrarianRegistry? {
        get { state.withLock { $0.lazyLibrarianRegistry } }
        set { state.withLock { $0.lazyLibrarianRegistry = newValue } }
    }
    var librarianRegistryFactory: (@Sendable () async -> LibrarianRegistry)? {
        get { state.withLock { $0.librarianRegistryFactory } }
        set { state.withLock { $0.librarianRegistryFactory = newValue } }
    }

    /// Atomically fold one event's hook telemetry, reading the prior snapshot
    /// and writing the merged result under a single lock acquisition.
    func foldHookTelemetry(
        event: HookEvent,
        _ transform: (HookTelemetrySnapshot) -> HookTelemetrySnapshot
    ) {
        state.withLock { $0.hookTelemetryByEvent[event] = transform($0.hookTelemetryByEvent[event] ?? .init()) }
    }
}

extension HarnHostServer {
    func rebindProjectScopedRegistrations(projectRoot: String) {
        // Runs under the state lock so the three registration ids stay
        // consistent across concurrent workspace-anchor events. The flow hubs
        // only store the sink closures here (they fire later, off this lock) and
        // never call back into `state`, so holding the lock across the hub
        // register/unregister preserves one consistent lock order: `state` is
        // always taken before any hub lock, never the reverse.
        state.withLock { st in
            guard let vmBridge = st.vmBridge else { return }
            if let old = st.atomHubRegistration {
                HarnFlowAtomHub.shared.unregister(old)
            }
            st.atomHubRegistration = HarnFlowAtomHub.shared.register(
                projectRoot: projectRoot
            ) { [weak vmBridge] event in
                vmBridge?.enqueueFlowAtom(event)
            }

            if let old = st.sliceDecisionRegistration {
                HarnFlowSliceHub.shared.unregister(old)
            }
            st.sliceDecisionRegistration = HarnFlowSliceHub.shared.registerDecisionSink(
                projectRoot: projectRoot
            ) { [weak vmBridge] decision in
                guard let vmBridge,
                      let params = ACPValue(jsonEncodable: decision) else { return }
                vmBridge.sendNotification(method: "flow/slice_decision", params: params)
            }
            if let old = st.conflictDecisionRegistration {
                HarnFlowSliceHub.shared.unregister(old)
            }
            st.conflictDecisionRegistration = HarnFlowSliceHub.shared.registerConflictDecisionSink(
                projectRoot: projectRoot
            ) { [weak vmBridge] decision in
                guard let vmBridge,
                      let params = ACPValue(jsonEncodable: decision) else { return }
                vmBridge.sendNotification(method: "flow/conflict_decision", params: params)
            }
        }
    }
}

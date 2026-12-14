//
//  AgentEnvironment.swift
//  BurinCore
//
//  Protocol providing agent dependencies from the host environment.
//  BurinApp's ConversationManager implements this for GUI sessions.
//

import Foundation

/// Worktree context for prompt injection.
public struct WorktreeContext {
    public let mainRepoPath: String
    public let baseBranch: String?
    public let currentBranch: String

    public init(mainRepoPath: String, baseBranch: String?, currentBranch: String) {
        self.mainRepoPath = mainRepoPath
        self.baseBranch = baseBranch
        self.currentBranch = currentBranch
    }
}

/// What the agent loop needs from its host environment.
public protocol AgentEnvironment: AnyObject, Sendable {
    /// The LLM provider info (name + model ID) for this turn
    var provider: LLMProviderInfo? { get }

    /// The tool executor
    var toolExecutor: CoreToolExecutor? { get }

    /// Path to the project being worked on
    var projectRoot: String { get }

    /// Additional project roots beyond the primary `projectRoot`.
    /// Used for multi-root workspaces (monorepos, sub-projects, submodules).
    var additionalRoots: [String] { get }

    /// All project roots (primary + additional), for convenience.
    var allProjectRoots: [String] { get }

    /// The agent's mode (agent/plan/ask)
    var agentMode: AgentMode { get }

    /// Whether a project is currently open
    var hasProjectOpen: Bool { get }

    /// Whether web tools (search/fetch) are enabled
    var webToolsEnabled: Bool { get }

    /// Dotenv values already loaded by the product configuration boundary.
    /// Host capabilities select only names explicitly declared by Harn.
    var credentialEnvironment: [String: String] { get }

    /// LSP manager for this environment. When nil, LSP tools are omitted from the agent's tool list.
    var lspManager: (any LSPRPCManaging)? { get }

    /// Repo scan result (symbols, dependencies, files). Nil if not scanned.
    var scanResult: ScanResult? { get }

    /// Execute a lifecycle hook request and return the result
    func executeHook(_ request: HookExecutionRequest) async -> HookExecutionResponse

    /// Current parsed snapshot of `.burin/reminders/*.toml` rules.
    func userReminderRulesSnapshot() async -> ReminderRulesSnapshot

    /// Backward-compatible convenience shim for simple string-only contexts.
    func executeHook(event: HookEvent, context: [String: String]) async -> HookResult

    /// Auto-validate files after edits (LSP diagnostics check)
    func validateFiles(_ paths: [String]) async -> [String]

    /// Auto-format files after edits (if enabled)
    func formatFiles(_ paths: [String]) async

    /// Post a notification that files have changed (for editor refresh)
    func notifyFilesChanged(_ paths: [String])

    /// Current conversation message history (Anthropic messages format)
    var messageHistory: [[String: Any]] { get }

    /// Append a message to the conversation history
    func appendMessage(_ message: [String: Any])

    /// Replace a message at a specific index (for observation masking)
    func replaceMessage(at index: Int, with message: [String: Any])

    /// Compress history if approaching context limit
    func compressHistoryIfNeeded()

    /// Called when the agent run starts (for tracking per-run cost)
    func agentRunDidStart()

    /// Called on each loop iteration (for step counting)
    func agentRunDidStep()

    /// Called when the agent run finishes, fails, or is cancelled.
    func agentRunDidFinish()

    /// Worktree context info for prompt injection.
    /// Returns nil when not in a worktree.
    var worktreeInfo: WorktreeContext? { get }
}

// Defaults: single-root, no worktree context
public extension AgentEnvironment {
    var credentialEnvironment: [String: String] { [:] }
    var additionalRoots: [String] { [] }
    var allProjectRoots: [String] { [projectRoot] + additionalRoots }
    var worktreeInfo: WorktreeContext? { nil }

    func userReminderRulesSnapshot() async -> ReminderRulesSnapshot {
        .empty
    }

    func executeHook(event: HookEvent, context: [String: String]) async -> HookResult {
        let response = await executeHook(
            HookExecutionRequest(
                event: event,
                toolName: context["tool_name"] ?? context["tool"],
                candidatePaths: [
                    context["path"],
                    context["file_path"],
                    context["source_path"],
                    context["file"],
                    context["folder"]
                ].compactMap { $0 },
                payload: context
            )
        )
        if let blocked = response.blockedMessage {
            return .blocked(message: blocked)
        }
        var reminders = response.reminders
        if !response.warnings.isEmpty {
            reminders.append(ReminderSpec(
                contentOrigin: .host,
                body: response.warnings.joined(separator: "\n"),
                tags: ["hook", "warning", event.rawValue],
                dedupeKey: "hook/\(event.rawValue)/warnings",
                ttlTurns: 1,
                preserveOnCompact: false,
                propagate: .session,
                roleHint: .ephemeralCache
            ))
        }
        if reminders.isEmpty {
            return .proceed
        }
        return .reminders(reminders)
    }
}

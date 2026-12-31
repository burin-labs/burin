//
//  Strings+AI.swift
//  burin
//

import Foundation

extension L10n {
    enum AgentMode {
        static let productName = String(localized: "BURIN")
        static let title = String(localized: "Agent")
        static let agentMode = String(localized: "Agent Mode")
        static let welcomePrompt = String(localized: "Tell me what to do. I can find files, edit code, and run commands.")
        static let openProject = String(localized: "Open a Project")
        static let modelPicker = String(localized: "Agent model picker")
        static let sendSuggestedPromptHint = String(localized: "Send this suggested prompt to the agent")
        static let switchToIDELayoutHint = String(localized: "Switch to IDE layout")
        static let clearConversationHint = String(localized: "Clear the current agent conversation and open artifacts")
        static let suggestionExplainArchitecture = String(localized: "Open the main config files and explain the architecture")
        static let suggestionFixTypeScript = String(localized: "Find and fix any TypeScript errors in the project")
        static let suggestionAddAuthTests = String(localized: "Add comprehensive test coverage for the auth module")
        static let suggestionShowRoutingFiles = String(localized: "Show me the 2 files that handle API routing")
        static let clearConversation = String(localized: "Clear conversation")
        static let ideLayout = String(localized: "IDE")
        static let thinkingEllipsis = String(localized: "Thinking...")
        static let stop = String(localized: "Stop")
        static let closeAll = String(localized: "Close All")
        /// Heartbeat label once the run has gone quiet, carrying the formatted
        /// quiet age (e.g. "24s" or "2:10"). There is no calm counterpart: while
        /// the agent is active the processing row already says so, and a second
        /// word for the same state reads as a placeholder. Kept in step with the
        /// TUI's `heartbeat_hud_spans`.
        static func heartbeatQuiet(_ age: String) -> String {
            String(localized: "nothing new for \(age)")
        }
        /// Accessibility description for the liveness heartbeat chip.
        static func heartbeatAccessibility(_ detail: String) -> String {
            String(localized: "Agent activity: \(detail)")
        }
    }

    /// Steering chrome: the quick-steer sheet and the panel above the composer.
    ///
    /// Every label here answers a question the user actually has — when the
    /// agent will see the message, and what happens if it never gets there. The
    /// wire-level shape underneath (delivery mode, dedupe key, TTL) stays in
    /// `ReminderSpec` and the pending-reminder diagnostics.
    enum Steering {
        static let steerAgent = String(localized: "Steer the agent")
        static let steerAgentHelp = String(localized: "Send the agent a note while it works")
        static let sendGuidance = String(localized: "Send guidance")
        static let sendGuidanceHelp = String(localized: "Send guidance to the active run")
        static let stopActiveRun = String(localized: "Stop")
        static let waitingToSend = String(localized: "Waiting to send")
        static let pendingReminders = String(localized: "Notes waiting to send")
        static let activeTools = String(localized: "Running now")
        static let title = String(localized: "Quick steer")
        static let messagePrompt = String(localized: "What should the agent do?")
        static let deliveryHeading = String(localized: "When the agent sees this")
        static let quickSteerUnavailable = String(localized: "Quick steering is unavailable for this agent.")
        static let auditNoteUnsupported = String(localized: "Could not save your note: this agent does not support audit notes.")
        static let auditNoteSaved = String(localized: "Saved your note to the session record. The agent will not see it.")
        static let auditNoteUnavailable = String(localized: "Could not save your note: no session is running.")
        static let deliverNow = String(localized: "Right away")
        static let deliverNowDetail = String(localized: "Stops what the agent is doing so it reads this first.")
        static let deliverAfterStep = String(localized: "After this step")
        static let deliverAfterStepDetail = String(localized: "The agent finishes what it started, then reads this.")
        static let deliverNever = String(localized: "Never")
        static let deliverNeverDetail = String(localized: "Kept in the transcript for your own record. The agent will not see it.")
        static let expires = String(localized: "Take it back if unread")
        static let expiresHelp = String(localized: "Withdraw this note if the agent has not read it within the given number of turns.")
        static func expiresAfter(_ turns: Int) -> String {
            turns == 1 ? String(localized: "after one turn") : String(localized: "after \(turns) turns")
        }
        static func expiresAfterTurns(_ turns: Int) -> String {
            turns == 1 ? String(localized: "expires after one turn") : String(localized: "expires after \(turns) turns")
        }
        static let cancel = String(localized: "Cancel")
        static let send = String(localized: "Send")
        static let saveNote = String(localized: "Save note")
    }

    /// Follow-the-agent chrome in the AI sidebar.
    enum AgentFollow {
        static let followLabel = String(localized: "Track agent files")
        static let openInEditorLabel = String(localized: "Open in editor")
        static let waitingForActivity = String(localized: "Waiting for activity…")
        static let followHelp = String(localized: "Track files the agent reads or edits, and review its recent file trail")
        static let openInEditorHelp = String(localized: "Automatically open each file and line the agent touches")
        static let followAccessibilityHint = String(localized: "Tracks files the agent reads or edits. Open in editor is a separate option.")
        static let openInEditorAccessibilityHint = String(localized: "Jumps the editor to files the agent touches while Track agent files is on")
    }

    /// Shared persona copy. Both the chat panel disclosure and the agent-mode
    /// welcome render these, so they live here to stay in sync (the strings
    /// previously drifted between the two copies).
    enum Personas {
        static let title = String(localized: "Personas")
        static let manage = String(localized: "Manage personas...")
        static let disclosureHelp = String(localized: "Saved agent setups — reuse instructions, tools, and a model in one click")
        static let expand = String(localized: "Expand personas")
        static let collapse = String(localized: "Collapse personas")
    }

    enum Canvas {
        static let close = String(localized: "Close canvas")
        static let rename = String(localized: "Double-click to rename")
        static let undo = String(localized: "Undo")
        static let redo = String(localized: "Redo")
        static let export = String(localized: "Export canvas")
        static let copyAsSVG = String(localized: "Copy as SVG")
        static let copyAsASCII = String(localized: "Copy as ASCII art")
        static let copyAsMermaid = String(localized: "Copy as Mermaid")
        static let exportPNG = String(localized: "Export PNG...")
    }

    enum AgentDiff {
        static let accepted = String(localized: "Accepted")
        static let rejected = String(localized: "Rejected")
        static let pending = String(localized: "Pending")
        static let noChanges = String(localized: "No changes")
        static let reject = String(localized: "Reject")
        static let accept = String(localized: "Accept")
        static let changes = String(localized: "Changes")
        static let agentChanges = String(localized: "Agent Changes")
        static let applied = String(localized: "Applied")
        static let resolved = String(localized: "Resolved")
        static let reviewInEditor = String(localized: "Review in editor")
        static let collapseFile = String(localized: "Collapse file diff")
        static let expandFile = String(localized: "Expand file diff")
        static let collapseSummary = String(localized: "Collapse change summary")
        static let expandSummary = String(localized: "Expand change summary")
        static let rejectAll = String(localized: "Reject All")
        static let acceptAll = String(localized: "Accept All")
        static let done = String(localized: "Done")
        static let reviewChanges = String(localized: "Review changes")
        static let review = String(localized: "Review")
        static let undo = String(localized: "Undo")
        static func pendingChanges(_ count: Int) -> String { String(localized: "Pending changes: \(count)") }
        static let reviewCarefullyHint = String(localized: "Review changes carefully before accepting")
        static let editProposed = String(localized: "Edit")
        static let saveEdit = String(localized: "Save edit")
        static let cancelEdit = String(localized: "Cancel")
        static let edited = String(localized: "Edited")
        static let acceptHunk = String(localized: "Accept hunk")
        static let rejectHunk = String(localized: "Reject hunk")
        static let hunks = String(localized: "Hunks")
        static let noPendingChanges = String(localized: "No pending changes")
        static let changeset = String(localized: "Changeset")
        static let noSymbolBehaviorChanges = String(localized: "No symbol-level behavior changes")
        static let nameMatchedCallsHeuristic = String(localized: "name-matched CALLS heuristic")
        static let keyboardHint = String(localized: "n/p move, a accept, r reject")
        static func fileCount(_ count: Int) -> String {
            String(localized: "Files: \(count)")
        }
        static func hunkCount(_ count: Int) -> String {
            String(localized: "Hunks: \(count)")
        }
        static func diagnosticCount(_ count: Int) -> String {
            String(localized: "Diagnostics: \(count)")
        }
        static func hunkLabel(_ fileName: String, _ index: Int, _ total: Int) -> String {
            String(localized: "\(fileName) hunk \(index) of \(total)")
        }
        static func pending(_ count: Int) -> String { String(localized: "\(count) pending") }
        static func accepted(_ count: Int) -> String { String(localized: "\(count) accepted") }
        static func rejected(_ count: Int) -> String { String(localized: "\(count) rejected") }
    }

    enum Chat {
        /// Names for an artifact Harn did not title. The transcript used to
        /// show the render family's wire token instead (#6669).
        static let artifactChart = String(localized: "Chart")
        static let artifactDiagram = String(localized: "Diagram")
        static let artifactTable = String(localized: "Table")
        static let artifactFile = String(localized: "File")
        static let artifactAttachment = String(localized: "Attachment")
        static let cancelOperation = String(localized: "Cancel operation")
        static let thinking = String(localized: "Thinking")
        static let thinkingEllipsis = String(localized: "Thinking...")
        static let captureHypothesis = String(localized: "Capture hypothesis…")
        static let retryFromHere = String(localized: "Retry from here")
        static let copy = String(localized: "Copy")
        static let rollbackToHere = String(localized: "Rollback to here")
        static let previousVariant = String(localized: "Previous response variant")
        static let nextVariant = String(localized: "Next response variant")
        static let collapseThinking = String(localized: "Collapse thinking details")
        static let expandThinking = String(localized: "Expand thinking details")
        /// Read out for a row Burin wrote about the run, so it is not mistaken
        /// for the model's own answer.
        static func noticeAccessibility(_ text: String) -> String {
            String(localized: "Notice: \(text)")
        }
        static func step(_ current: Int) -> String { String(localized: "Step \(current)") }
        static func fill(_ completed: Int, _ total: Int) -> String { String(localized: "Fill \(completed)/\(total)") }
        static func rejected(_ count: Int) -> String { String(localized: "\(count) rejected") }
    }

    enum Reminders {
        static let outsideWorkspace = String(localized: "Outside the workspace")
    }

    /// The three transcript density levels, spelled for a reader. The protocol
    /// spelling (`minimal`/`standard`/`full`) stays in `TranscriptDensity`.
    enum TranscriptDensity {
        static let title = String(localized: "Transcript density")
        static let minimal = String(localized: "Minimal")
        static let standard = String(localized: "Standard")
        static let full = String(localized: "Full")
        static let help = String(localized: "How much of the agent's work is shown before you expand it")
    }

    /// The two status-line detail levels, spelled for a reader. The protocol
    /// spelling (`simplified`/`standard`) stays in `StatusLineDetail`.
    enum StatusLineDetail {
        static let title = String(localized: "Status line")
        static let label = String(localized: "Status line:")
        static let simplified = String(localized: "Simplified")
        static let standard = String(localized: "Standard")
        static let help = String(localized: "Simplified keeps what the session is doing and hides how it is configured")
    }

    enum Checkpoints {
        static let title = String(localized: "Checkpoints")
        static let empty = String(localized: "No checkpoints yet")
        static let emptyHint = String(localized: "Checkpoints are created before agent edits")
        static let restorePrompt = String(localized: "Restore?")
        static let yes = String(localized: "Yes")
        static let no = String(localized: "No")
        static let restore = String(localized: "Restore checkpoint")
        static let delete = String(localized: "Delete checkpoint")
        static func fileCount(_ count: Int) -> String {
            String(localized: "Files: \(count)")
        }
    }

    enum LLMPanel {
        static let aiChat = String(localized: "AI Chat")
        static let pullRequests = String(localized: "PRs")
        static let newChat = String(localized: "New chat")
        static let renameChat = String(localized: "Rename chat")
        static let renameChatMenu = String(localized: "Rename chat...")
        static let switchConversation = String(localized: "Switch conversation")
        static let continueChat = String(localized: "Continue")
        static let configureAPIKey = String(localized: "Configure API key in Settings")
    }

    enum LLMPanelExt {
        static let aiAssistant = String(localized: "AI Assistant")
        static let copyCommand = String(localized: "Copy command")
        static let aiChatPanel = String(localized: "AI Chat panel")
        static let pullRequestsPanel = String(localized: "Pull requests panel")
        static let stopGeneration = String(localized: "Stop Generation")
        static let pasteImage = String(localized: "Paste image from clipboard")
        static let processingAttachment = String(localized: "Processing attachment...")
        static let removeImage = String(localized: "Remove Image")
        static let exportConversation = String(localized: "Export conversation")
        static let clearConversation = String(localized: "Clear conversation")
        static let chatModelPicker = String(localized: "Chat model picker")
        static let exportConversationHint = String(localized: "Export the current conversation to a file")
        static let clearConversationHint = String(localized: "Clear all messages in the current conversation")
        static let removeAttachedResourceHint = String(localized: "Remove the attached MCP resource from this message")
        static let localModelCost = String(localized: "Free/local")
        static func useInstalledModel(_ name: String) -> String { String(localized: "Use \(name)") }
        static func contextUsageFull(_ percent: Int) -> String { String(localized: "Context \(percent)% full") }
        static func contextUsageHelp(_ used: String, _ window: String) -> String {
            String(localized: "This conversation uses \(used) of the model's \(window)-token context window.")
        }
        static func totalTokens(_ count: String) -> String { String(localized: "\(count) tokens") }
        static let attach = String(localized: "Attach an image or mention a file")
        static let mentionFile = String(localized: "Mention a file or folder")
        static let selectModel = String(localized: "Select AI Model")
        static let continueWhereLeftOff = String(localized: "Continue where you left off.")
        static let mcpResourceAttached = String(localized: "MCP Resource attached")
        static let clearCompleted = String(localized: "Clear completed")
        static let placeholderNoFolder = String(localized: "Describe what you'd like to build…")
        static let newProjectFailed = String(localized: "Could not create the new project folder")
        static let placeholderNoKey = String(localized: "Configure API key in Settings...")
        static let placeholderAgent = String(localized: "Ask the agent to edit your code... (@ to attach files)")
        static let placeholderResearch = String(localized: "Ask the agent to investigate your code...")
        static let placeholderPlan = String(localized: "Describe what you want to plan...")
        static let placeholderArchitect = String(localized: "Describe a design question or system to architect...")
        static let placeholderAsk = String(localized: "Ask a question about your code...")
        static let autoModel = String(localized: "Auto (picks best model)")
        static let ollamaNotRunning = String(localized: "Ollama is not running. Install from ollama.com or run `ollama serve` in a terminal.")
        static let llamaServerNotRunning = String(
            localized: "The local llama-server is not running. Start it, or choose a different model."
        )
        static let startLocalServer = String(localized: "Start local server")
        static let startingLocalServer = String(localized: "Starting the local model server. The first launch loads the model and can take a minute.")
        static func localRuntimeUnreadable(_ runtime: String) -> String {
            String(localized: "Burin could not read \(runtime)'s model list. Restart it, then retry.")
        }
        static func localRuntimeCouldNotStart(_ runtime: String) -> String {
            String(localized: "Burin could not start \(runtime). Start it yourself, or choose a different model.")
        }
        static func llamaServerModelNotServed(_ model: String) -> String {
            String(localized: "The local llama-server is not serving \(model). Choose a different model.")
        }
        static func llamaServerModelNotServedWithAlternative(_ model: String, _ available: String) -> String {
            String(localized: "The local llama-server is not serving \(model). It is serving \(available) — choose that instead.")
        }
        static func localRuntimeFallback(_ requested: String, _ substitute: String) -> String {
            String(localized: "\(requested) is not available on this Mac; using \(substitute) instead.")
        }
        static func localRuntimeFallbackNotice(_ requested: String, _ substitute: String) -> String {
            String(localized: "\(requested) could not start on this Mac, so this run uses \(substitute). Start it and reselect \(requested) for the higher-quality local model.")
        }
        static let mlxServerHint = String(
            localized: "The MLX model server is not running. Start it, or choose a different model."
        )
        /// One sentence for every hosted provider, named from the provider's own
        /// display name. Four hand-written variants of this used to sit here
        /// while fourteen other providers got a shell environment variable and a
        /// `.env` file instead (#6669).
        static func addProviderKey(_ provider: String) -> String {
            String(localized: "Add your \(provider) API key in Settings to use this model.")
        }
        /// The same requirement read from inside Settings, where the API keys
        /// section is on screen rather than somewhere to navigate to.
        static func addProviderKeyInPane(_ provider: String) -> String {
            String(localized: "Add your \(provider) API key below to use this model.")
        }
        static func startLocalRuntime(_ provider: String) -> String {
            String(localized: "Start the local runtime for \(provider), then choose this model.")
        }
        static let configureLocalServer = String(localized: "Configure a local server URL and model in Settings")
        static let providerNotConfigured = String(localized: "Provider is not configured in Settings")
        static func modelNotFound(_ id: String) -> String {
            String(localized: "Model not found. Run `ollama pull \(id)` to download it.")
        }
        static func noSupportedLocalModel(_ id: String) -> String {
            String(
                localized: "No supported local model is available. Run `ollama pull \(id)` to download a supported one, or open the offline demo."
            )
        }
        static let openOfflineDemo = String(localized: "Open offline demo")
        static func sendMessage(_ hint: String) -> String {
            String(localized: "Send Message (\(hint))")
        }
        static func resumeChat(_ title: String) -> String {
            String(localized: "Resume: \(title)")
        }
        static let pairProgram = String(localized: "Pair program")
        static let pairProgramHint = String(localized: "Edit files yourself with AI guidance and review")
        static func tokenCount(_ count: String) -> String { String(localized: "\(count) tokens") }
        static func contextWindow(_ count: String) -> String { String(localized: "\(count) window") }
    }
}

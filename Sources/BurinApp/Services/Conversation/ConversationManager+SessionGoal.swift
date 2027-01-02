//
//  ConversationManager+SessionGoal.swift
//  burin
//
//  IDE bridge for the Harn-owned session goal store.
//

import BurinCore
import Foundation

private struct SessionGoalPipelineOutcome {
    var text: String
    var goal: ActiveSessionGoal?
    var goalStateResolved: Bool

    static func parse(_ raw: String?) -> SessionGoalPipelineOutcome {
        let fallback = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let data = fallback.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return SessionGoalPipelineOutcome(text: fallback, goal: nil, goalStateResolved: false)
        }
        let text = (object["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? fallback
        let goal = (object["goal"] as? [String: Any]).flatMap(ActiveSessionGoal.init(payload:))
        let action = object["action"] as? String
        let resolved = goal != nil || action == "show" || action == "clear"
        return SessionGoalPipelineOutcome(text: text, goal: goal, goalStateResolved: resolved)
    }
}

/// A `/goal` command and the chat it was typed in.
struct SessionGoalCommand {
    let args: [String]
    let projectRoot: String
    /// The pane's `draftConversationID` when it was typed.
    let chat: UUID
    /// Where Harn keeps that chat's goal.
    var goalID: String
    /// A write opens the session, and creates one that does not exist.
    var writes: Bool { !["show", "status", nil].contains(args.first?.lowercased()) }

    /// Harn answers every command it ran, also a wrong one.
    fileprivate func failure(_ outcome: SessionGoalPipelineOutcome) -> String? {
        writes && !outcome.goalStateResolved && outcome.text.isEmpty ? L10n.Sessions.goalNotSaved : nil
    }
}

extension ConversationManager {
    /// The turn input naming the goal. Before the first turn opens a session, a goal
    /// saved under the conversation id is handed over for the pipeline to move into
    /// the turn's session.
    func sessionGoalTurnInput() -> (key: String, id: String) {
        let goalID = sessionGoalIdentifier()
        let inSession = goalID == representedSessionID || goalID == currentACPSessionId
        return (inSession ? "session_goal_id" : "pending_session_goal_id", goalID)
    }

    func sessionGoalIdentifier(createIfNeeded: Bool = true) -> String {
        if usesChatHistorySessionGoal {
            // Once the conversation runs in a Harn session, the goal lives there, so
            // Harn's turn lifecycle (a Stop clears the stopped turn's goal) governs it.
            if let representedSessionID, !representedSessionID.isEmpty {
                return representedSessionID
            }
            if let savedChatID { return savedChatID.uuidString }
            // The chat-history conversation id is authoritative for goal state in
            // this mode. In a blank pane a non-creating caller (a banner refresh
            // or `/goal show`) gets "" rather than falling through to the
            // ACP/registry/local id space, so reads and writes never key the
            // goal store off different ids.
            guard createIfNeeded else { return "" }
            let chat = chatHistory.createConversation()
            savedConversationID = chat
            return chat.uuidString
        }
        if let currentACPSessionId, !currentACPSessionId.isEmpty {
            return currentACPSessionId
        }
        // Between turns a side chat's goal is still its session's.
        if let representedSessionID, !representedSessionID.isEmpty {
            return representedSessionID
        }
        if let currentHarnRegistrySessionId {
            return currentHarnRegistrySessionId.uuidString
        }
        return draftConversationID.uuidString
    }

    func handleGoalCommand(_ rawInput: String) {
        let args = goalArgumentTokens(from: rawInput)
        let action = args.first?.lowercased() ?? ""
        let command = sessionGoalCommand(args)
        if command.writes, isBeingDeleted {
            appendSystemConversationMessage("This chat is being deleted.")
            return
        }
        // A running turn holds the session's run, so a goal write waits for it
        // to end. A new goal still reaches the turn now, as a steer carrying the
        // objective; a clear has no steer form and only waits.
        if canSteerActiveRun, ["set", "clear", "unset"].contains(action) {
            if let objective = Self.goalSetObjective(args) {
                sendMidTurnSteering(objective, objective: objective)
            }
            deferredSessionGoalCommands.append(command)
            appendSystemConversationMessage("Queued /goal to run after this turn.")
            return
        }
        run([command])
    }

    private func sessionGoalCommand(_ args: [String]) -> SessionGoalCommand {
        var command = SessionGoalCommand(args: args, projectRoot: projectRoot, chat: draftConversationID, goalID: "")
        // A blank pane has no goal to show or clear, so neither creates a chat.
        let clears = ["clear", "unset"].contains(args.first?.lowercased())
        command.goalID = sessionGoalIdentifier(createIfNeeded: command.writes && !clears)
        return command
    }

    /// Runs the commands in the order they were typed, each for its own chat.
    private func run(_ commands: [SessionGoalCommand], after turn: Task<Void, Never>? = nil) {
        for command in commands {
            let previous = Self.sessionGoalWrites[command.goalID]
            let run = Task { @MainActor in
                await turn?.value
                await previous?.value
                return await runSessionGoalPipeline(
                    projectRoot: command.projectRoot, args: command.args, sessionID: command.goalID
                )
            }
            if command.writes { Self.sessionGoalWrites[command.goalID] = Task { @MainActor in _ = await run.value } }
            answer(from: { await run.value }, show: { [weak self] outcome in
                guard let self else { return }
                // An answer from before a newer goal says nothing about that one.
                let isNewest = command.writes || Self.sessionGoalWrites[command.goalID] == previous
                if outcome.goalStateResolved, isNewest { activeSessionGoal = outcome.goal }
                let failure = command.failure(outcome)
                appendSystemConversationMessage(failure ?? (outcome.text.isEmpty ? "No active goal." : outcome.text))
            }, failure: command.failure)
        }
    }

    func refreshSessionGoalBanner() {
        // Reading a banner must not create a conversation.
        let sessionID = sessionGoalIdentifier(createIfNeeded: false)
        guard !sessionID.isEmpty else { return }
        let root = projectRoot, write = Self.sessionGoalWrites[sessionID]
        answer(from: { [self] in
            await write?.value
            return await runSessionGoalPipeline(projectRoot: root, args: ["show"], sessionID: sessionID)
        }, show: { [weak self] outcome in
            // A goal written meanwhile is newer than this answer.
            guard write == Self.sessionGoalWrites[sessionID] else { self?.refreshSessionGoalBanner(); return }
            // The chat's goal moves into its session with the first turn.
            guard let self, outcome.goalStateResolved,
                  sessionID == sessionGoalIdentifier(createIfNeeded: false) else { return }
            activeSessionGoal = outcome.goal
        })
    }

    private func runSessionGoalPipeline(
        projectRoot: String, args: [String], sessionID: String
    ) async -> SessionGoalPipelineOutcome {
        guard !sessionID.isEmpty || projectRoot.isEmpty else {
            return SessionGoalPipelineOutcome(text: "", goal: nil, goalStateResolved: true)
        }
        guard !projectRoot.isEmpty else {
            return SessionGoalPipelineOutcome(text: "No active project or session.", goal: nil, goalStateResolved: true)
        }
        // Most chats have no goal. The store says so without starting Harn.
        if args == ["show"], await !Self.hasGoal(projectRoot: projectRoot, sessionID: sessionID) {
            return SessionGoalPipelineOutcome(text: "", goal: nil, goalStateResolved: true)
        }
        return SessionGoalPipelineOutcome.parse(await sessionGoalRun(projectRoot, args, sessionID))
    }

    /// A store that can't be read is left to Harn.
    private nonisolated static func hasGoal(projectRoot: String, sessionID: String) async -> Bool {
        (try? HarnCanonicalSessionStore(projectRoot: URL(fileURLWithPath: projectRoot)).hasGoal(sessionID: sessionID)) ?? true
    }

    static func runSessionGoal(projectRoot: String, args: [String], sessionID: String) async -> String? {
        try? await LightweightPipelineRunner(projectRoot: projectRoot).run(
            pipeline: "session/goal",
            input: .dict([
                "session_goal_id": .string(sessionID),
                "args": .list(args.map { HarnValue.string($0) }),
                "source": .string("ide"),
                "output_format": .string("json")
            ]),
            timeout: 20
        )
    }

    /// Write the goal commands a turn held. Called while the pane still shows the
    /// turn's chat, which may only now have a session.
    func runDeferredSessionGoalCommands() {
        guard !deferredSessionGoalCommands.isEmpty else { return }
        let commands = deferredSessionGoalCommands.map { held in
            var command = held
            if held.chat == draftConversationID { command.goalID = sessionGoalIdentifier() }
            return command
        }
        deferredSessionGoalCommands = []
        // A stopped turn still holds the session for a moment, and then clears
        // the goal it was working on.
        run(commands, after: isCancelling ? agentTask : nil)
    }

    /// The objective of a well-formed `/goal set`, without its `--verify` command.
    static func goalSetObjective(_ args: [String]) -> String? {
        guard let action = args.first, action.lowercased() == "set" else { return nil }
        let objective = args.dropFirst()
            .prefix { $0 != "--verify" && !$0.hasPrefix("--verify=") }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return objective.isEmpty ? nil : objective
    }

    private func goalArgumentTokens(from rawInput: String) -> [String] {
        let (_, args) = SlashCommandRegistry.splitCommand(rawInput)
        return args.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
    }
}

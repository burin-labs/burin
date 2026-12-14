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

extension ConversationManager {
    var localSessionGoalID: String { draftConversationID.uuidString }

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
            if let activeConversationId = ChatHistoryService.shared.activeConversationId {
                return activeConversationId.uuidString
            }
            // The chat-history conversation id is authoritative for goal state in
            // this mode. With no active conversation a non-creating caller (a
            // banner refresh / clear) gets "" rather than falling through to the
            // ACP/registry/local id space, so reads and writes never key the
            // goal store off different ids.
            return createIfNeeded ? ChatHistoryService.shared.createConversation().uuidString : ""
        }
        if let currentACPSessionId, !currentACPSessionId.isEmpty {
            return currentACPSessionId
        }
        if let currentHarnRegistrySessionId {
            return currentHarnRegistrySessionId.uuidString
        }
        return localSessionGoalID
    }

    func handleGoalCommand(_ rawInput: String) {
        let args = goalArgumentTokens(from: rawInput)
        let action = args.first?.lowercased() ?? ""
        // A running turn holds the session's run, so a goal write waits for it
        // to end. A new goal still reaches the turn now, as a steer carrying the
        // objective; a clear has no steer form and only waits.
        if canSteerActiveRun, ["set", "clear", "unset"].contains(action) {
            if let objective = Self.goalSetObjective(args) {
                sendMidTurnSteering(objective, objective: objective)
            }
            deferredSessionGoalCommands.append(args)
            appendSystemConversationMessage("Queued /goal to run after this turn.")
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.runSessionGoalPipeline(args: args)
            if outcome.goalStateResolved {
                self.activeSessionGoal = outcome.goal
            }
            self.appendSystemConversationMessage(outcome.text.isEmpty ? "No active goal." : outcome.text)
        }
    }

    func refreshSessionGoalBanner() {
        // Reading a banner must not create a conversation.
        let sessionID = sessionGoalIdentifier(createIfNeeded: false)
        guard !sessionID.isEmpty else { return }
        Task { @MainActor [weak self, projectRoot] in
            guard let self else { return }
            let outcome = await Self.runSessionGoalPipeline(
                projectRoot: projectRoot,
                args: ["show"],
                sessionID: sessionID
            )
            if outcome.goalStateResolved {
                self.activeSessionGoal = outcome.goal
            }
        }
    }

    func clearSessionGoalForCurrentConversation() {
        let sessionID = sessionGoalIdentifier(createIfNeeded: false)
        activeSessionGoal = nil
        Task { [projectRoot] in
            _ = await Self.runSessionGoalPipeline(
                projectRoot: projectRoot,
                args: ["clear"],
                sessionID: sessionID
            )
        }
    }

    private func runSessionGoalPipeline(args: [String]) async -> SessionGoalPipelineOutcome {
        await Self.runSessionGoalPipeline(
            projectRoot: projectRoot,
            args: args,
            sessionID: sessionGoalIdentifier()
        )
    }

    private static func runSessionGoalPipeline(
        projectRoot: String,
        args: [String],
        sessionID: String
    ) async -> SessionGoalPipelineOutcome {
        guard !projectRoot.isEmpty, !sessionID.isEmpty else {
            return SessionGoalPipelineOutcome(text: "No active project or session.", goal: nil, goalStateResolved: true)
        }
        let runner = LightweightPipelineRunner(projectRoot: projectRoot)
        let response = try? await runner.run(
            pipeline: "session/goal",
            input: .dict([
                "session_goal_id": .string(sessionID),
                "args": .list(args.map { HarnValue.string($0) }),
                "source": .string("ide"),
                "output_format": .string("json")
            ]),
            timeout: 20
        )
        return SessionGoalPipelineOutcome.parse(response)
    }

    /// Write the goal commands a turn held, in the order they were typed.
    func runDeferredSessionGoalCommands() {
        guard !deferredSessionGoalCommands.isEmpty else { return }
        let commands = deferredSessionGoalCommands
        deferredSessionGoalCommands = []
        Task { @MainActor [weak self] in
            for args in commands {
                guard let self else { return }
                let outcome = await self.runSessionGoalPipeline(args: args)
                if outcome.goalStateResolved {
                    self.activeSessionGoal = outcome.goal
                }
                self.appendSystemConversationMessage(outcome.text.isEmpty ? "No active goal." : outcome.text)
            }
        }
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

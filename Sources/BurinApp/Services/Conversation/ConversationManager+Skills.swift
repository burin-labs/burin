//
//  ConversationManager+Skills.swift
//  burin
//
//  Command-palette skill loading for the current conversation.
//

import Foundation
import BurinCore

extension ConversationManager {
    func loadSkill(named name: String) async throws {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw ConversationSkillLoadError("Missing skill name")
        }
        guard !projectRoot.isEmpty else {
            throw ConversationSkillLoadError("Open a project before loading a skill")
        }

        let chat = draftConversationID
        let context = AgentContext(projectRoot: projectRoot, task: "load skill \(trimmedName)")
        let callbacks = HostCallbackRegistry()
        let projectRoot = self.projectRoot
        callbacks.register("host.project.skills") { [weak self] _ in
            guard let self else { return .list([]) }
            let entries = await MainActor.run { self.skillCatalogEntries(for: projectRoot) }
            return .list(entries)
        }
        context.hostCallbacks = callbacks

        let environment = MinimalAgentEnvironment(projectRoot: projectRoot)
        let delegate = MinimalAgentDelegate()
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

        guard let result = try await hostServer.dispatchHostCall(
            capability: "session",
            operation: "load_skill",
            params: ["name": trimmedName]
        ) as? [String: Any] else {
            throw ConversationSkillLoadError("Failed to load skill '\(trimmedName)'")
        }

        guard let loadedName = result["name"] as? String,
              let body = result["body"] as? String else {
            throw ConversationSkillLoadError("Invalid skill payload returned for '\(trimmedName)'")
        }

        // A skill goes to the model with the chat it was loaded in, not with another.
        guard chat == draftConversationID else { return }
        let renderedPrompt = renderLoadedSkillPrompt(name: loadedName, body: body)
        if let index = loadedSkillNames.firstIndex(of: loadedName) {
            loadedSkillPrompts[index] = renderedPrompt
        } else {
            loadedSkillNames.append(loadedName)
            loadedSkillPrompts.append(renderedPrompt)
        }
    }

    func skillCatalogEntries(for projectRoot: String, includeBody: Bool = true) -> [HarnValue] {
        let workspaceTrust = workspaceTrustResolver(projectRoot)
        let skills = SkillCatalog.shared.snapshot(
            projectRoot: projectRoot,
            workspaceTrust: workspaceTrust,
            includeBody: includeBody
        )
        return skills.map { skill in
            var entry: [String: HarnValue] = [
                "name": .string(skill.name),
                "description": .string(skill.description),
                "user_invocable": .bool(skill.userInvocable),
                "disable_model_invocation": .bool(skill.disableModelInvocation),
                "allowed_tools": .list(skill.allowedTools.map { .string($0) })
            ]
            if includeBody {
                entry["body"] = .string(skill.body)
            }
            if let license = skill.license {
                entry["license"] = .string(license)
            }
            if !skill.compatibility.isEmpty {
                entry["compatibility"] = .list(skill.compatibility.map { .string($0) })
            }
            if !skill.metadata.isEmpty {
                entry["metadata"] = .dict(skill.metadata.mapValues { Self.harnValue(from: $0) })
            }
            if let whenToUse = skill.whenToUse {
                entry["when_to_use"] = .string(whenToUse)
            }
            if !skill.paths.isEmpty {
                entry["paths"] = .list(skill.paths.map { .string($0) })
            }
            if !skill.mcp.isEmpty {
                entry["mcp"] = .list(skill.mcp.map { .string($0) })
            }
            if !skill.requiresMCP.isEmpty {
                entry["requires_mcp"] = .list(skill.requiresMCP.map { .string($0) })
            }
            if let dir = skill.skillDirectory?.path {
                entry["skill_dir"] = .string(dir)
                entry["skill_file"] = .string((dir as NSString).appendingPathComponent("SKILL.md"))
            }
            return .dict(entry)
        }
    }

    func automaticSkillCatalogEntries(for projectRoot: String) -> [HarnValue] {
        guard projectSkillsEnabled else { return [] }
        return skillCatalogEntries(for: projectRoot)
    }

    private func renderLoadedSkillPrompt(name: String, body: String) -> String {
        "## Loaded skill `\(name)`\n\n\(body)"
    }

    private static func harnValue(from value: BurinCore.JSONValue) -> HarnValue {
        switch value {
        case .null:
            return .nilValue
        case .bool(let bool):
            return .bool(bool)
        case .number(let number):
            if number.rounded() == number,
               number >= Double(Int.min),
               number <= Double(Int.max) {
                return .int(Int(number))
            }
            return .float(number)
        case .string(let string):
            return .string(string)
        case .array(let items):
            return .list(items.map { Self.harnValue(from: $0) })
        case .object(let object):
            return .dict(object.mapValues { Self.harnValue(from: $0) })
        }
    }
}

private struct ConversationSkillLoadError: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}

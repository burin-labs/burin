//
//  ConversationManager+SkillSlashCommands.swift
//  burin
//
//  IDE chat slash commands for skill catalog inspection, activation toggles,
//  and canonical Harn skill browsing.
//

import Foundation
import BurinCore

extension ConversationManager {
    private static var skillUsage: String {
        "Usage: /skill list | show <id-or-name> | load <id-or-name>"
    }

    nonisolated static var skillsUsage: String {
        [
            "Usage: /skills [status|on|off|explain [--task <text>|<text>]|dogfood ",
            "[--headless-probe] [--live-headless --model <id>] [--headless-binary <path>] ",
            "[--fixture <id>] [--skill <name>] [--repeat <n>] [--timeout-seconds <n>]]"
        ].joined()
    }

    private static var harnSkillsUsage: String {
        "Usage: /harn-skills [list|get <name>]"
    }

    func handleSkillSlashCommand(_ trimmed: String) -> Bool {
        if trimmed == "/skill" || trimmed.hasPrefix("/skill ") {
            handleSkillCommand(trimmed)
            return true
        }
        if trimmed == "/skills" || trimmed.hasPrefix("/skills ") {
            handleSkillsCommand(trimmed)
            return true
        }
        if trimmed == "/harn-skills" || trimmed.hasPrefix("/harn-skills ") {
            handleHarnSkillsCommand(trimmed)
            return true
        }
        return false
    }

    func handleSkillCommand(_ trimmed: String) {
        let tokens = Self.slashTokens(trimmed)
        let action = (tokens.dropFirst().first ?? "list").lowercased()

        switch action {
        case "list", "ls":
            appendSystemConversationMessage(renderSkillList())
        case "show", "cat", "inspect":
            guard let target = tokens.dropFirst(2).first else {
                appendSystemConversationMessage(Self.skillUsage)
                return
            }
            appendSystemConversationMessage(renderSkillShow(target: target))
        case "load", "use":
            guard let target = tokens.dropFirst(2).first else {
                appendSystemConversationMessage(Self.skillUsage)
                return
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    try await loadSkill(named: target)
                    appendSystemConversationMessage(
                        "Loaded skill `\(target)`. It will apply on future turns in this conversation."
                    )
                } catch {
                    appendSystemConversationMessage("skill load failed: \(error.localizedDescription)")
                }
            }
        case "run", "create":
            appendSystemConversationMessage(
                """
                The IDE supports `/skill list`, `/skill show <id-or-name>`, \
                and `/skill load <id-or-name>`. Use the TUI for `/skill \(action)`.
                """
            )
        case "help", "-h", "--help":
            appendSystemConversationMessage(Self.skillUsage)
        default:
            appendSystemConversationMessage(Self.skillUsage)
        }
    }

    func handleSkillsCommand(_ trimmed: String) {
        let tokens = Self.slashTokens(trimmed)
        let action = (tokens.dropFirst().first ?? "status").lowercased()

        switch action {
        case "status", "":
            appendSystemConversationMessage(renderSkillsStatus())
        case "on", "enable", "enabled", "true":
            projectSkillsEnabled = true
            appendSystemConversationMessage(renderSkillsStatus())
        case "off", "disable", "disabled", "false":
            projectSkillsEnabled = false
            appendSystemConversationMessage(renderSkillsStatus())
        case "explain", "why", "diagnose", "doctor":
            let taskText = Self.skillsExplainTask(from: tokens)
            let projectRoot = projectRoot
            let skillsEnabled = projectSkillsEnabled
            let skillEntries = skillCatalogEntries(for: projectRoot, includeBody: false)
            Task { [weak self] in
                let response = await Self.runSkillsExplainPipeline(
                    projectRoot: projectRoot,
                    skillsEnabled: skillsEnabled,
                    skillEntries: skillEntries,
                    taskText: taskText
                )
                await MainActor.run {
                    self?.appendSystemConversationMessage(response)
                }
            }
        case "dogfood", "audit", "test":
            do {
                let request = try Self.skillsDogfoodRequest(from: tokens)
                let projectRoot = projectRoot
                Task { [weak self] in
                    let response = await Self.runSkillsDogfoodPipeline(
                        projectRoot: projectRoot,
                        request: request
                    )
                    await MainActor.run {
                        self?.appendSystemConversationMessage(response)
                    }
                }
            } catch {
                appendSystemConversationMessage(error.localizedDescription)
            }
        case "help", "-h", "--help":
            appendSystemConversationMessage(Self.skillsUsage)
        default:
            appendSystemConversationMessage(Self.skillsUsage)
        }
    }

    func handleHarnSkillsCommand(_ trimmed: String) {
        Task { [weak self] in
            let response = Self.renderHarnSkillsCommand(trimmed)
            await MainActor.run {
                self?.appendSystemConversationMessage(response)
            }
        }
    }

    func renderSkillList() -> String {
        let skills = resolvedSkillCatalog()
        guard !skills.isEmpty else {
            return "No skills resolved. Add a SKILL.md under .burin/skills/<name>/ or install a user skill."
        }

        var lines = ["Skills: \(skills.count) resolved."]
        lines.append(
            """
            Use /skill show <id-or-name> to inspect, or /skill load <id-or-name> \
            to pin one to this conversation.
            """
        )
        lines.append("")
        for skill in skills {
            let description = skill.description.isEmpty ? "No summary in SKILL.md." : skill.description
            lines.append("- \(skill.name): \(description)")
        }
        return lines.joined(separator: "\n")
    }

    func renderSkillShow(target: String) -> String {
        let skills = resolvedSkillCatalog()
        guard let skill = resolveSkill(target, in: skills) else {
            return "No skill found for `\(target)`. Use /skill list to see resolved skill ids."
        }

        var lines = ["Skill: \(skill.name)"]
        if let path = skill.skillDirectory?.appendingPathComponent("SKILL.md").path {
            lines.append("Path: \(path)")
        }
        if !skill.description.isEmpty {
            lines.append("Summary: \(skill.description)")
        }
        if let whenToUse = skill.whenToUse, !whenToUse.isEmpty {
            lines.append("When to use: \(whenToUse)")
        }
        if !skill.allowedTools.isEmpty {
            lines.append("Allowed tools: \(skill.allowedTools.joined(separator: ", "))")
        }
        lines.append("")
        lines.append(skill.body.trimmingCharacters(in: .whitespacesAndNewlines))
        return lines.joined(separator: "\n")
    }

    func renderSkillsStatus() -> String {
        let count = resolvedSkillCatalog().count
        let state = projectSkillsEnabled ? "ON" : "OFF"
        let toggleHint = projectSkillsEnabled
            ? "Use /skills off to omit project/user SKILL.md entries from future automatic activation."
            : "Use /skills on to include project/user SKILL.md entries again."
        return """
        Project/user SKILL.md catalog injection is \(state). \(count) resolved skill(s).
        \(toggleHint)
        Use /skills explain to inspect activation provenance, or /skill load <id-or-name> to pin a skill manually.
        """
    }

    static func runSkillsExplainPipeline(
        projectRoot: String,
        skillsEnabled: Bool,
        skillEntries: [HarnValue],
        taskText: String?
    ) async -> String {
        guard !projectRoot.isEmpty else {
            return "Open a project before explaining skill activation."
        }
        let runner = LightweightPipelineRunner(projectRoot: projectRoot)
        var input: [String: HarnValue] = [
            "action": .string("explain"),
            "output_format": .string("text"),
            "project_root": .string(projectRoot),
            "skills_enabled": .bool(skillsEnabled),
            "local_skill_catalog_total": .int(skillEntries.count),
            "skills": .list(skillEntries)
        ]
        if let taskText, !taskText.isEmpty {
            input["task_text"] = .string(taskText)
        }
        let response = try? await runner.run(
            pipeline: "workspace/skills",
            input: .dict(input),
            timeout: 20
        )
        let trimmed = response?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            return "skills: Harn pipeline did not return a result."
        }
        return trimmed
    }

    static func renderHarnSkillsCommand(_ trimmed: String) -> String {
        let tokens = slashTokens(trimmed)
        let action = (tokens.dropFirst().first ?? "list").lowercased()

        do {
            switch action {
            case "list", "ls":
                let skills = try HarnSkillsCLI.shared.canonicalList()
                guard !skills.isEmpty else {
                    return "No canonical Harn skills reported by the active Harn binary."
                }
                var lines = ["Harn skills: \(skills.count) canonical."]
                lines.append("Use /harn-skills get <name> to inspect the full SKILL.md.")
                lines.append("")
                for skill in skills {
                    lines.append("- \(skill.name): \(skill.short)")
                }
                return lines.joined(separator: "\n")
            case "get", "show", "cat", "inspect":
                guard let name = tokens.dropFirst(2).first else {
                    return harnSkillsUsage
                }
                let skill = try HarnSkillsCLI.shared.canonicalGet(name: name, full: true)
                var lines = ["Harn skill: \(skill.name)"]
                lines.append("Summary: \(skill.short)")
                if let whenToUse = skill.whenToUse, !whenToUse.isEmpty {
                    lines.append("When to use: \(whenToUse)")
                }
                if let body = skill.body?.trimmingCharacters(in: .whitespacesAndNewlines), !body.isEmpty {
                    lines.append("")
                    lines.append(body)
                }
                return lines.joined(separator: "\n")
            case "help", "-h", "--help":
                return harnSkillsUsage
            default:
                return harnSkillsUsage
            }
        } catch {
            return "harn-skills: \(error.localizedDescription)"
        }
    }

    private func resolvedSkillCatalog() -> [BurinSkill] {
        let trimmedRoot = projectRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        let root = trimmedRoot.isEmpty ? nil : trimmedRoot
        let trustLevel = root.map { workspaceTrustResolver($0) }
        return SkillCatalog.shared.snapshot(projectRoot: root, workspaceTrust: trustLevel)
    }

    private func resolveSkill(_ target: String, in skills: [BurinSkill]) -> BurinSkill? {
        let normalized = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return nil }
        if let exact = skills.first(where: { $0.name.lowercased() == normalized }) {
            return exact
        }
        return skills.first {
            $0.name.lowercased().contains(normalized)
                || $0.description.lowercased().contains(normalized)
        }
    }

    private static func skillsExplainTask(from tokens: [String]) -> String? {
        guard tokens.count > 2 else { return nil }
        let rest = Array(tokens.dropFirst(2))
        guard let first = rest.first else { return nil }
        if first == "--task" || first == "-t" {
            let task = rest.dropFirst().joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            return task.isEmpty ? nil : task
        }
        let task = rest.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return task.isEmpty ? nil : task
    }
}

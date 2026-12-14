//
//  CustomCommandService.swift
//  burin
//
//  Slash-command autocomplete surface. Reads user-authored skills from
//  `.burin/skills/<name>/SKILL.md` (project-scoped) and
//  `~/.burin/skills/<name>/SKILL.md` (global) via SkillCatalog and
//  exposes the `user-invocable` subset as slash commands.
//

import Foundation
import BurinCore
import os

private let customCommandLog = Logger(subsystem: "com.burin.code", category: "CustomCommand")

@MainActor
class CustomCommandService: ObservableObject {
    static let shared = CustomCommandService()

    @Published var commands: [BurinSkill] = []

    private init() {}

    /// Re-scan the bundle, `~/.burin/skills/`, and trusted `<projectRoot>/.burin/skills/`
    /// and refresh the published command list.
    func loadCommands(projectRoot: String, workspaceTrust: WorkspaceTrustLevel? = nil) {
        SkillCatalog.shared.refresh(projectRoot: projectRoot, workspaceTrust: workspaceTrust)
        commands = SkillCatalog.shared.commandSkills().sorted { $0.name < $1.name }
        customCommandLog.info("Loaded \(self.commands.count) user-invocable skill(s)")
    }

    /// Render the skill body with Harn-style positional substitutions so
    /// `/deploy prod us-east-1` expands `$ARGUMENTS` / `$1` / `$2`.
    func resolve(command: BurinSkill, arguments: [String]) -> String {
        var body = command.body
        body = body.replacingOccurrences(of: "$ARGUMENTS", with: arguments.joined(separator: " "))
        for (offset, value) in arguments.enumerated() {
            body = body.replacingOccurrences(of: "$\(offset + 1)", with: value)
        }
        body = body.replacingOccurrences(of: "$$", with: "$")
        return body
    }

    func command(named name: String) -> BurinSkill? {
        commands.first { $0.name == name }
    }
}

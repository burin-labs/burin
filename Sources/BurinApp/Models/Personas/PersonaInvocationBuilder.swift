//
//  PersonaInvocationBuilder.swift
//  BurinApp
//
//  Builds the AgentPersonaInvocation that ConversationManager hands to the
//  agent loop when the user launches a persona from the manager UI or the
//  agent-mode header. The factory pulls everything off the manifest so we
//  do not have to enumerate personas in Swift code anymore.
//

import Foundation
import BurinCore
import os

private let personaLog = Logger(subsystem: "com.burin.code", category: "Personas")

struct AgentPersonaInvocation: Equatable {
    let manifestId: String
    let displayName: String
    let pipelineName: String
    let harnPackage: PersonaHarnPackage?
    let pipelineInput: [String: HarnValue]
    let extraEnvironment: [String: String]
    let launchPrompt: String
    let scopeRoot: String?
}

enum PersonaInvocationBuilder {
    /// Build a launch invocation from a manifest. When `fixtureName` is non-nil,
    /// the matching fixture's payload is used; otherwise the manifest's first
    /// fixture is used (or an empty payload when none are bundled).
    static func invocation(
        for manifest: PersonaManifest,
        fixtureName: String? = nil,
        githubToken: String? = nil
    ) -> AgentPersonaInvocation {
        let fixture: PersonaFixture? = {
            if let name = fixtureName {
                return manifest.fixtures.first(where: { $0.name == name })
            }
            return manifest.fixtures.first
        }()

        var pipelineInput: [String: HarnValue] = [:]
        if case .dict(let dict) = fixture?.payload ?? .nilValue {
            pipelineInput = dict
        }
        // The agent settings are the person's, resolved from ~/.burin/config.json;
        // a fixture cannot switch them. Drop them here, at the persona boundary,
        // and say so, so the persona's author learns the key is host-owned.
        let hostOwned = Set(pipelineInput.keys).intersection(AgentSettings.pipelineInputKeys)
        if !hostOwned.isEmpty {
            personaLog.notice(
                "Persona \(manifest.id, privacy: .public) fixture sets host-owned pipeline input \(hostOwned.sorted().joined(separator: ", "), privacy: .public); ignored, the agent settings come from config.json"
            )
            for key in hostOwned {
                pipelineInput.removeValue(forKey: key)
            }
        }
        let scopeRoot = pipelineInput["repo_agent"]?.asDict?["scope_root"]?.asString.trimmedNonEmpty

        var environment: [String: String] = [:]
        if let token = githubToken, !token.isEmpty {
            environment["GITHUB_TOKEN"] = token
        }

        let prompt = fixture.map {
            $0.name == RepoAgentDefinition.fixtureName
                ? "Run \(manifest.name)."
                : "Run \(manifest.name) using fixture '\($0.name)'."
        } ?? "Run \(manifest.name)."

        return AgentPersonaInvocation(
            manifestId: manifest.id,
            displayName: manifest.name,
            pipelineName: manifest.pipeline,
            harnPackage: manifest.harnPackage,
            pipelineInput: pipelineInput,
            extraEnvironment: environment,
            launchPrompt: prompt,
            scopeRoot: scopeRoot
        )
    }

}

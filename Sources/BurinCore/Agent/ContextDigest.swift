//
//  ContextDigest.swift
//  BurinCore
//
//  A context digest is a learned, markdown-formatted recipe for a
//  specific language/task/directory combination. Digests unify every
//  context-side knowledge system (LanguageConfig, DirectoryMetadata,
//  BehaviorNotes) into a single document that's both human-readable
//  and LLM-injectable.
//
//  Digests are written to `.burin/context-digests/` as markdown files
//  and form the primary context injected into agent prompts.
//
//  Not to be confused with `BurinSkill` (SKILL.md + YAML frontmatter)
//  which lives at `.burin/skills/<name>/SKILL.md` and drives Harn's
//  user-invocable skill lifecycle. The two systems share a root but
//  nothing else — the rename from the old `Skill` type to
//  `ContextDigest` ends the terminology overload.
//

import Foundation

public struct ContextDigest: Codable, Identifiable, Sendable {
    public let id: String
    public var name: String
    public var language: String
    public var taskType: String
    public var directory: String?
    /// The folders a summary shared by several folders was built from.
    public var sourceDirectories: [String]?

    /// The markdown body — this IS the context injected into the agent prompt.
    /// Contains: imports, patterns, validation commands, known gotchas, etc.
    public var body: String

    /// Structured fields for programmatic access (extracted from body at generation time).
    public var testCommand: String?
    public var pipelineName: String?

    public init(
        id: String, name: String, language: String, taskType: String,
        directory: String? = nil, sourceDirectories: [String]? = nil, body: String = "",
        testCommand: String? = nil, pipelineName: String? = nil
    ) {
        self.id = id
        self.name = name
        self.language = language
        self.taskType = taskType
        self.directory = directory
        self.sourceDirectories = sourceDirectories
        self.body = body
        self.testCommand = testCommand
        self.pipelineName = pipelineName
    }

    // Custom decoding to handle legacy digests without `body` field
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        language = try container.decode(String.self, forKey: .language)
        taskType = try container.decode(String.self, forKey: .taskType)
        directory = try container.decodeIfPresent(String.self, forKey: .directory)
        sourceDirectories = try container.decodeIfPresent([String].self, forKey: .sourceDirectories)
        body = try container.decodeIfPresent(String.self, forKey: .body) ?? ""
        testCommand = try container.decodeIfPresent(String.self, forKey: .testCommand)
        pipelineName = try container.decodeIfPresent(String.self, forKey: .pipelineName)
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, language, taskType, directory, sourceDirectories, body, testCommand, pipelineName
    }
}

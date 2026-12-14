//
//  AgentDataTypes.swift
//  BurinCore
//
//  Shared data types used by the agent pipeline and Harn builtins.
//

import Foundation

// MARK: - Plan/execute data types

public struct PlanResult: Sendable {
    public var steps: [String] = []
    public var rawPlanText: String = ""
    public var fileContents: [String: String] = [:]
    public var testFile: String?
    public var distilledContext: String?
    public var structural: StructuralHints = StructuralHints()
    public init() {}
}

/// Harness-determined structural context — injected as hard constraints into prompts.
/// The model MUST follow these; it should never guess file paths or test commands.
public struct StructuralHints: Sendable {
    public var testDir: String = ""
    public var packageDir: String = ""
    public var testFilePattern: String = ""
    public var testCommand: String = ""
    public var siblingTestNames: [String] = []
    public var analogousSourceFiles: [String] = []

    public init() {}

    public init(
        testDir: String = "", packageDir: String = "",
        testFilePattern: String = "", testCommand: String = "",
        siblingTestNames: [String] = [], analogousSourceFiles: [String] = []
    ) {
        self.testDir = testDir
        self.packageDir = packageDir
        self.testFilePattern = testFilePattern
        self.testCommand = testCommand
        self.siblingTestNames = siblingTestNames
        self.analogousSourceFiles = analogousSourceFiles
    }
}

public struct ExecutionResult {
    public var filesCreated: Int = 0
    public var filesModified: Int = 0
    public var errors: [String] = []
    public var rejectedEdits: [(file: String, reason: String)] = []

    public init() {}
}

//
//  HarnWorkspaceGuidanceClient.swift
//  BurinCore
//
//  Reads the workspace guidance available to the live prompt, from the one
//  place that decides it. Available is not delivered: a turn's Project Rules
//  ceiling and focus paths pick which available files it receives, and the
//  context-assembly receipt records that per turn.
//
//  This replaces `ProjectRuleFileDiscovery`, a Swift restatement of the
//  filename tiers and both walk caps. Restating them meant the IDE rules panel
//  and the model's Project Rules block could name different files with neither
//  labelled as the authority, and the Swift copy silently omitted whole tiers —
//  editor packs such as `.github/copilot-instructions.md` among them.
//
//  The pipeline behind this calls `gather_agent_instruction_blocks`, the same
//  function the prompt path calls, so the panel cannot disagree with the
//  prompt about either discovery or Burin's workspace boundary.
//

import Foundation

/// One available guidance file, as Harn labelled it.
public struct WorkspaceGuidanceSource: Decodable, Equatable, Sendable {
    /// Project-relative path or absolute personal instruction path, in prompt order.
    public let path: String
    /// Directory depth below the workspace root; 0 for a root-level file.
    public let depth: Int

    public init(path: String, depth: Int) {
        self.path = path
        self.depth = depth
    }
}

/// A path the resolver read or attempted, including unresolved imports.
public struct WorkspaceGuidanceDependency: Decodable, Equatable, Sendable {
    public let path: String
    public let state: String
}

/// The resolver's answer for one workspace.
///
/// `ok` is separate from an empty `sources` list on purpose. A workspace with
/// no guidance files and a run that could not ask are different facts, and
/// collapsing them would let a failed invocation render as a confident "no
/// rules here" — the shape this whole change exists to remove.
public struct WorkspaceGuidanceResolution: Decodable, Equatable, Sendable {
    public let ok: Bool
    public let sources: [WorkspaceGuidanceSource]
    public let dependencies: [WorkspaceGuidanceDependency]?

    public init(ok: Bool, sources: [WorkspaceGuidanceSource], dependencies: [WorkspaceGuidanceDependency]? = nil) {
        self.ok = ok
        self.sources = sources
        self.dependencies = dependencies
    }

    /// Source labels in prompt order.
    public var paths: [String] { sources.map(\.path) }

    /// Missing dependency measurements remain unknown; all reported states are watched.
    public func watchPaths(workspaceRoot: String) -> [String]? {
        guard ok, let dependencies else { return nil }
        return absolutePaths(dependencies.map(\.path), workspaceRoot: workspaceRoot)
    }

    /// Absolute paths in prompt order, preserving personal sources outside the workspace.
    public func absolutePaths(workspaceRoot: String) -> [String] {
        absolutePaths(paths, workspaceRoot: workspaceRoot)
    }

    private func absolutePaths(_ paths: [String], workspaceRoot: String) -> [String] {
        paths.map {
            ($0 as NSString).isAbsolutePath
                ? $0
                : (workspaceRoot as NSString).appendingPathComponent($0)
        }
    }
}

public enum HarnWorkspaceGuidanceClient {
    public typealias BinaryResolver = @Sendable (HarnVMConfig) -> String?

    static let resultPrefix = "BURIN_WORKSPACE_GUIDANCE_RESULT:"

    /// Resolve the guidance files loaded for `workspaceRoot`.
    ///
    /// Returns `nil` when the question could not be asked at all — no binary,
    /// no staging directory, a non-zero exit, or an undecodable answer. A
    /// caller must render that differently from an empty result.
    public static func resolve(
        workspaceRoot: String,
        timeout: TimeInterval = 30,
        agentSettings: AgentSettings = .load(),
        binaryResolver: BinaryResolver = { HarnVMBridge.findHarnBinary(config: $0) }
    ) async -> WorkspaceGuidanceResolution? {
        guard !workspaceRoot.isEmpty else { return nil }
        var runtimeEnvironment = HarnVMBridge.runtimeEnvironment(projectRoot: workspaceRoot)
        guard let inputData = try? JSONSerialization.data(withJSONObject: agentSettings.pipelineInputFields),
              let inputJSON = String(data: inputData, encoding: .utf8) else { return nil }
        runtimeEnvironment["BURIN_PIPELINE_INPUT_JSON"] = inputJSON
        let vmConfig = HarnVMConfig(
            timeoutSeconds: timeout,
            extraEnvironment: runtimeEnvironment
        )
        guard let binaryPath = binaryResolver(vmConfig),
              let pipelinePath = HarnVMBridge.resolvePipeline(
                  named: "internal/workspace-guidance",
                  projectRoot: "",
                  workspaceTrust: .untrusted
              )
        else {
            return nil
        }

        do {
            // Preserve the prompt imports and their declared host grant in
            // the same process-owned package used by native turns.
            let stage = try HarnBundledRuntimePackage.shared.stage(pipelineAt: pipelinePath)
            var environment = HarnVMBridge.harnProcessEnvironment(extra: vmConfig.extraEnvironment)
            environment["PWD"] = workspaceRoot
            // `--no-sandbox` because the package is outside the workspace.
            // It reads resolver-selected personal and project guidance files.
            let arguments = ["run", "--no-sandbox", stage.pipelinePath]
            let result = try SubprocessDrain.run(
                executable: binaryPath,
                arguments: arguments,
                currentDirectory: workspaceRoot,
                environment: environment,
                timeout: timeout,
                drainQueueLabel: "burin.harn-workspace-guidance.drain"
            )
            guard result.exitCode == 0,
                  let json = extractResult(from: result.stdout),
                  let data = json.data(using: .utf8) else {
                return nil
            }
            let decoded = try JSONDecoder().decode(WorkspaceGuidanceResolution.self, from: data)
            return decoded.ok ? decoded : nil
        } catch {
            return nil
        }
    }

    static func extractResult(from stdout: String) -> String? {
        stdout.components(separatedBy: .newlines)
            .last { $0.hasPrefix(resultPrefix) }
            .map { String($0.dropFirst(resultPrefix.count)) }
    }
}

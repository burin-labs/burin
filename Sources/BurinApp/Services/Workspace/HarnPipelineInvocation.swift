//
//  HarnPipelineInvocation.swift
//  burin
//
//  Small BurinApp helper for IDE actions that need a one-shot Harn
//  pipeline result without going through a separate host executable.
//

import Foundation
import BurinCore

struct HarnPipelineInvocationError: Error, LocalizedError, Equatable {
    let message: String

    var errorDescription: String? { message }
}

enum HarnPipelineInvocation {
    /// Whether Burin may start a run of its own beside a turn, such as naming
    /// the chat or wording a notification. Those ask the live model, so they
    /// don't start in a project whose turns are answered from a script or a
    /// recording.
    @MainActor
    static func mayStartBesideTurn(in projectRoot: String) -> Bool {
        TestbenchRunSettingsStore.shared.mode(of: projectRoot) == .live
    }

    static func runText(
        pipeline: String,
        projectRoot: String?,
        input: [String: HarnValue],
        timeout: TimeInterval = 120
    ) async -> Result<String, HarnPipelineInvocationError> {
        guard let root = projectRoot, !root.isEmpty else {
            return .failure(HarnPipelineInvocationError(message: "No project root is available."))
        }
        // Resolve the selected provider credential outside the Harn sandbox.
        // LightweightPipelineRunner turns this exact overlay into ACP session
        // grants, so GUI-launched one-shots can call the selected provider
        // without inheriting unrelated credentials.
        let llmEnvironment = await HarnLLMEnvironment.build()
        let runner = LightweightPipelineRunner(projectRoot: root, extraEnvironment: llmEnvironment)
        guard let output = try? await runner.run(
            pipeline: pipeline,
            input: .dict(input),
            timeout: timeout
        ) else {
            return .failure(HarnPipelineInvocationError(
                message: "Harn pipeline '\(pipeline)' did not produce a result."
            ))
        }
        return .success(output)
    }

    static func runJSONData(
        pipeline: String,
        projectRoot: String?,
        input: [String: HarnValue],
        timeout: TimeInterval = 120
    ) async -> Result<Data, HarnPipelineInvocationError> {
        switch await runText(
            pipeline: pipeline,
            projectRoot: projectRoot,
            input: input,
            timeout: timeout
        ) {
        case .success(let output):
            return .success(Data(output.utf8))
        case .failure(let error):
            return .failure(error)
        }
    }
}

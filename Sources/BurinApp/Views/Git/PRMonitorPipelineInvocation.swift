//
//  PRMonitorPipelineInvocation.swift
//  BurinApp
//
//  Thin wrapper around `pipelines/pr/monitor.harn` used by the GitHub
//  PR detail view. The IDE only needs the JSON envelope back so it can
//  render a status banner.
//

import Foundation
import BurinCore

enum PRMonitorPipelineInvocation {
    typealias Invoker = (
        _ pipeline: String,
        _ projectRoot: String?,
        _ input: [String: HarnValue],
        _ timeout: TimeInterval
    ) async -> Result<Data, HarnPipelineInvocationError>

    enum Outcome {
        case succeeded(String)
        case blocked(String)
        case failed(String)
    }

    static func run(
        projectRoot: String,
        repository: String,
        prNumber: Int,
        invoke: Invoker = defaultInvoke
    ) async -> Outcome {
        guard !repository.isEmpty else {
            return .failed(String(localized: "No GitHub repository detected."))
        }

        let result = await invoke(
            "pr/monitor",
            projectRoot,
            [
                "pr_number": .int(prNumber),
                "repository": .string(repository),
                "project_root": .string(projectRoot),
                "output_format": .string("json")
            ],
            300
        )

        let data: Data
        switch result {
        case .success(let value):
            data = value
        case .failure(let error):
            return .failed(error.message)
        }

        guard let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let status = payload["status"] as? String else {
            return .failed(String(localized: "PR monitor produced an invalid JSON payload."))
        }
        let summary = String(localized: "PR monitor status: \(status).")
        if status == "blocked" {
            return .blocked(String(localized: "PR monitor blocked."))
        }
        if let errorMessage = payload["error"] as? String, !errorMessage.isEmpty {
            return .failed(errorMessage)
        }
        return .succeeded(summary)
    }

    private static func defaultInvoke(
        pipeline: String,
        projectRoot: String?,
        input: [String: HarnValue],
        timeout: TimeInterval
    ) async -> Result<Data, HarnPipelineInvocationError> {
        await HarnPipelineInvocation.runJSONData(
            pipeline: pipeline,
            projectRoot: projectRoot,
            input: input,
            timeout: timeout
        )
    }
}

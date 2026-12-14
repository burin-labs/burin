import Foundation

public struct HarnPersonaPipelineResolution: Equatable, Sendable {
    public let pipelinePath: String
    public let manifestPath: String
    public let entryWorkflow: String
    public let stepNames: [String]
}

public enum HarnPersonaPipelineResolutionError: Error, LocalizedError, Equatable {
    case binaryNotFound
    case manifestNotFound(String)
    case inspectFailed(String)
    case invalidInspectPayload(String)
    case missingEntryWorkflow(String)
    case pipelineNotFound(String)

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            return "Harn VM binary not found."
        case .manifestNotFound(let path):
            return "Harn persona manifest not found: \(path)"
        case .inspectFailed(let output):
            return "harn persona inspect failed: \(output)"
        case .invalidInspectPayload(let output):
            return "harn persona inspect returned invalid JSON: \(output)"
        case .missingEntryWorkflow(let persona):
            return "harn persona inspect did not report an entry workflow for \(persona)."
        case .pipelineNotFound(let path):
            return "Harn persona entry workflow not found: \(path)"
        }
    }
}

extension HarnVMBridge {
    public static func resolvePersonaPipeline(
        package: PersonaHarnPackage,
        projectRoot: String,
        config: HarnVMConfig
    ) -> Result<HarnPersonaPipelineResolution, HarnPersonaPipelineResolutionError> {
        guard let binaryPath = findHarnBinary(config: config) else {
            return .failure(.binaryNotFound)
        }
        guard let manifestPath = resolvePersonaManifestPath(
            package.manifest,
            projectRoot: projectRoot
        ) else {
            return .failure(.manifestNotFound(package.manifest))
        }

        let inspect = runPersonaInspect(
            binaryPath: binaryPath,
            manifestPath: manifestPath,
            personaName: package.persona,
            launchArgumentsPrefix: config.launchArgumentsPrefix,
            extraEnvironment: config.extraEnvironment
        )
        guard inspect.exitCode == 0 else {
            return .failure(.inspectFailed(inspect.output))
        }
        guard let payload = inspectPayload(from: inspect.output) else {
            return .failure(.invalidInspectPayload(inspect.output))
        }
        guard let entryWorkflow = payload["entry_workflow"] as? String,
              !entryWorkflow.isEmpty else {
            return .failure(.missingEntryWorkflow(package.persona))
        }
        let entryPath = entryWorkflow.split(separator: "#", maxSplits: 1).first.map(String.init) ?? entryWorkflow
        let manifestDir = URL(fileURLWithPath: manifestPath).deletingLastPathComponent().path
        let pipelinePath = (manifestDir as NSString).appendingPathComponent(entryPath)
        guard FileManager.default.fileExists(atPath: pipelinePath) else {
            return .failure(.pipelineNotFound(pipelinePath))
        }
        return .success(HarnPersonaPipelineResolution(
            pipelinePath: pipelinePath,
            manifestPath: manifestPath,
            entryWorkflow: entryWorkflow,
            stepNames: stepNames(from: payload)
        ))
    }

    private static func resolvePersonaManifestPath(
        _ rawPath: String,
        projectRoot: String
    ) -> String? {
        let expanded = (rawPath as NSString).expandingTildeInPath
        let fileManager = FileManager.default
        if (expanded as NSString).isAbsolutePath, fileManager.fileExists(atPath: expanded) {
            return expanded
        }

        var candidates: [String] = [
            (projectRoot as NSString).appendingPathComponent(expanded)
        ]
        let projectURL = URL(fileURLWithPath: projectRoot)
        candidates.append(
            projectURL.deletingLastPathComponent()
                .appendingPathComponent("harn")
                .appendingPathComponent(expanded)
                .path
        )
        if let repoRoot = ProcessInfo.processInfo.environment["BURIN_HARN_REPO_ROOT"],
           !repoRoot.isEmpty {
            candidates.append((repoRoot as NSString).appendingPathComponent(expanded))
        }
        candidates.append((BurinPlatformPaths.homeDirectory as NSString)
            .appendingPathComponent("projects/harn/\(expanded)"))

        return candidates.first { fileManager.fileExists(atPath: $0) }
    }

    private static func runPersonaInspect(
        binaryPath: String,
        manifestPath: String,
        personaName: String,
        launchArgumentsPrefix: [String],
        extraEnvironment: [String: String]
    ) -> (exitCode: Int32, output: String) {
        do {
            let result = try SubprocessDrain.run(
                executable: binaryPath,
                arguments: launchArgumentsPrefix + [
                    "persona",
                    "--manifest",
                    manifestPath,
                    "inspect",
                    personaName,
                    "--json"
                ],
                currentDirectory: URL(fileURLWithPath: manifestPath).deletingLastPathComponent().path,
                environment: harnProcessEnvironment(extra: extraEnvironment),
                timeout: 20,
                drainQueueLabel: "burin.persona.resolver.drain"
            )
            return (result.exitCode, result.combinedOutput)
        } catch SubprocessDrainError.timedOut(_, let command) {
            return (-1, "Timed out running \(command)")
        } catch {
            return (-1, String(describing: error))
        }
    }

    private static func inspectPayload(from output: String) -> [String: Any]? {
        let trimmedOutput = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let jsonString: String
        if let start = trimmedOutput.firstIndex(of: "{"),
           let end = trimmedOutput.lastIndex(of: "}"),
           start <= end {
            jsonString = String(trimmedOutput[start...end])
        } else {
            jsonString = trimmedOutput
        }
        guard let data = jsonString.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let payload = object as? [String: Any] else {
            return nil
        }
        return payload
    }

    private static func stepNames(from payload: [String: Any]) -> [String] {
        guard let steps = payload["steps"] as? [[String: Any]] else { return [] }
        return steps.compactMap { $0["name"] as? String }
    }
}

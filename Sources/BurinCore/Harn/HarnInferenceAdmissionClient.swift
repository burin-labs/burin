import Foundation

/// A policy preview, not credential resolution or a model readiness probe.
public struct HarnInferenceAdmissionClient: Sendable {
    public typealias Runner = @Sendable (String, [String], String, [String: String], TimeInterval) throws -> SubprocessDrainResult
    private let binaryResolver: @Sendable () -> String?
    private let runner: Runner

    public init(
        binaryResolver: @escaping @Sendable () -> String? = {
            HarnVMBridge.findHarnBinary(config: HarnVMConfig())
        },
        runner: @escaping Runner = { binary, arguments, directory, environment, timeout in
            try SubprocessDrain.run(
                executable: binary, arguments: arguments, currentDirectory: directory,
                environment: environment, timeout: timeout
            )
        }
    ) {
        self.binaryResolver = binaryResolver
        self.runner = runner
    }

    public func preview(
        provider: String, model: String, privacy: PrivacyProfile,
        environment: [String: String], directory: String
    ) async throws -> HarnInferenceAdmissionSnapshot {
        try await Task.detached(priority: .utility) {
            guard let binary = binaryResolver() else { throw AdmissionError.unavailable }
            let boundary = try JSONDecoder().decode(
                HarnInferenceAdmissionBoundary.self, from: Data(privacy.hostBoundaryJSON.utf8)
            )
            let request = HarnInferenceAdmissionRequest(
                provider: provider, model: model, boundary: boundary, dataControls: nil
            )
            let encoded = try JSONEncoder().encode(request)
            guard let requestJSON = String(data: encoded, encoding: .utf8) else {
                throw AdmissionError.invalidResponse
            }
            let result = try runner(
                binary, ["provider", "admission", "--request", requestJSON],
                directory, environment, 5
            )
            guard result.exitCode == 0 else { throw AdmissionError.unavailable }
            let snapshot = try JSONDecoder().decode(
                HarnInferenceAdmissionSnapshot.self, from: Data(result.stdout.utf8)
            )
            guard snapshot.schema == "harn.llm.inference-admission/v1",
                  snapshot.provider == provider, snapshot.model == model else {
                throw AdmissionError.invalidResponse
            }
            guard snapshot.status != .admitted || snapshot.effectiveBoundary != nil else {
                throw AdmissionError.invalidResponse
            }
            return snapshot
        }.value
    }

    public enum AdmissionError: Error {
        case unavailable
        case invalidResponse
    }
}

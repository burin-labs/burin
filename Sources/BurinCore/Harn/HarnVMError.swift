import Foundation

public enum HarnVMError: LocalizedError {
    case binaryNotFound
    case pipelineNotFound(String)
    case processExitedWithError(exitCode: Int32, stderr: String)
    case rpcError(code: Int32, message: String, data: ACPValue?)
    case encodingFailed
    case cancelled
    /// The project lost its trust while the run was going on. Burin ended it, so it did not fail.
    case trustTakenAway
    case hostCapabilityUnavailable(String)
    /// The bundled Harn runtime was never installed into this build. Distinct
    /// from `runtimePackagePreparationFailed` so hosts can present the setup
    /// remedy by matching a case instead of the failure prose.
    case bundledRuntimeMissing
    case runtimePackagePreparationFailed(String)
    case unknownMethod(String)
    case processAlreadyStarted
    case workspaceRootRequired
    case burinAgentRuntimeRequired
    case historyBoundaryUnavailable
    case sessionInputTransferFailed

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            return "Harn VM binary not found (searched PATH, ~/.cargo/bin, bundled)"
        case .pipelineNotFound(let pipeline):
            return "Harn pipeline \(pipeline).harn not found"
        case .processExitedWithError(let code, let stderr):
            return "Harn VM exited with code \(code): \(stderr.prefix(500))"
        case .rpcError(let code, let message, _):
            return "Harn VM request failed [\(code)]: \(message.prefix(500))"
        case .encodingFailed:
            return "Failed to encode JSON-RPC message"
        case .cancelled:
            return "Harn VM bridge cancelled"
        case .trustTakenAway:
            return "Stopped because the folder is no longer trusted."
        case .hostCapabilityUnavailable(let name):
            return "Required host capability is unavailable: \(name)"
        case .bundledRuntimeMissing:
            return """
                Bundled Harn runtime package is absent \
                (Resources/harn-package-state holds no installed generation)
                """
        case .runtimePackagePreparationFailed(let reason):
            return "Failed to prepare bundled Harn runtime package: \(reason)"
        case .unknownMethod(let method):
            return "Unknown Harn host method: \(method)"
        case .processAlreadyStarted:
            return "Harn bridge has already started; create a new bridge"
        case .workspaceRootRequired:
            return "An agent session requires an explicit project root."
        case .burinAgentRuntimeRequired:
            return HarnPromptFailureNotice.ownProgramMissingMessage
        case .historyBoundaryUnavailable:
            return "The selected message is not available in saved history."
        case .sessionInputTransferFailed:
            return "Could not share the secrets and variables with this run. Try again before sending a message."
        }
    }

    /// Versioned structured terminal facts attached by Harn to a failed
    /// `session/prompt` response. Unknown/unversioned payloads fail closed.
    public var promptErrorData: HarnACPPromptErrorData? {
        guard case .rpcError(_, _, let data?) = self,
              let encoded = try? JSONEncoder().encode(data) else {
            return nil
        }
        return try? JSONDecoder().decode(HarnACPPromptErrorData.self, from: encoded)
    }
}

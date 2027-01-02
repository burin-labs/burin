import Foundation

/// Trusted host inputs for one process, retained without recapturing ambient state.
/// This value can contain credential payloads and must not be logged or serialized.
struct HarnAgentLaunchInputs: Sendable {
    let privacy: PrivacyProfile
    var boundary: String { privacy.hostBoundaryJSON }
    let environment: [String: String]
    let sessionPolicy: HarnSessionEnvironmentPolicy

    init(config: HarnVMConfig) throws {
        privacy = try PrivacyProfile.loadValidated(path: config.privacyProfilePath)
        var environment = HarnVMBridge.harnProcessEnvironment(extra: config.extraEnvironment)
        environment.removeValue(forKey: PrivacyProfile.hostBoundaryEnvironmentKey)
        self.environment = environment
        sessionPolicy = try config.sessionEnvironmentPolicy
            .requiringInferenceBoundary(privacy.hostBoundaryJSON, environment: environment)
    }
}

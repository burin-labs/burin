extension HarnVMBridge {
    /// Whether this process still has access its folder has since lost.
    /// `trustedWorkspaceRoot` is the folder it was launched in with full access, if any.
    public var outlivesFolderTrust: Bool {
        trustedWorkspaceRoot.withLock { $0 }
            .map { !WorkspaceTrustStore.shared.allowsProjectPrograms(in: $0) } == true
    }

    /// Harn's checkpoints write to the folder's Git store through its own Git
    /// calls, which `ProjectGit` does not reach.
    func mayTrackCheckpoints(in cwd: String) -> Bool {
        config.folderIsTrusted ?? WorkspaceTrustStore.shared.allowsProjectPrograms(in: cwd)
    }

    /// OS loaders may strip names from an inherited launcher snapshot. Harn's
    /// structured launch refusal owns availability; do not guess an OS denylist
    /// or literalize stripped values. No prompt runs until this succeeds.
    func createSession(cwd: String, environmentPolicy: HarnSessionEnvironmentPolicy) async throws -> ACPValue {
        var policy = environmentPolicy
        var lastError: Error = HarnVMError.encodingFailed
        unavailableInheritedEnvironmentNames = []
        for _ in 0...environmentPolicy.optionalInheritedSourceCount {
            do {
                return try await sendRequest(
                    method: ACPAgentMethod.sessionNew.rawValue,
                    params: Self.sessionNewParams(
                        cwd: cwd, environmentPolicy: policy, workspaceCheckpoint: config.tracksWorkspaceCheckpoints && mayTrackCheckpoints(in: cwd)
                    )
                )
            } catch {
                lastError = error
                guard case HarnVMError.rpcError(let code, _, let data) = error,
                      code == -32602,
                      data?["code"]?.stringValue == "environment_policy.source_variable_missing",
                      let variable = data?["sourceVariable"]?.stringValue,
                      let grantName = data?["grant"]?.stringValue,
                      let narrowed = policy.omittingUnavailableInheritedSource(variable, grantName: grantName),
                      narrowed.optionalInheritedSourceCount < policy.optionalInheritedSourceCount else { throw error }
                policy = narrowed
                unavailableInheritedEnvironmentNames.append(variable)
            }
        }
        throw lastError
    }
}

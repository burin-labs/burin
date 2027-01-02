import Foundation

extension HarnAgentTurn {
    /// Runs like `run`, and ends when `project` is no longer trusted. That throws
    /// `HarnVMError.trustTakenAway`, whatever the run has returned by then.
    ///
    /// `project` comes from `WorkspaceTrustStore.trustedProject`, read before the
    /// pipeline is chosen. Nil is a run without trust, which has none to lose.
    public func run(_ request: Request, whileTrusted project: String?) async throws -> Receipt {
        let programs = RunningProjectPrograms.shared
        let running = project.map { programs.add(from: $0) { self.end() } }
        // False once the project lost its trust.
        let mayGoOn = { running.map { programs.remove($0.id) } ?? true }
        guard running?.mayRun != false else { throw HarnVMError.trustTakenAway }
        do {
            let receipt = try await run(request)
            guard mayGoOn() else { throw HarnVMError.trustTakenAway }
            return receipt
        } catch {
            guard mayGoOn() else {
                cancel()
                _ = await bridge.waitForExit(timeout: 5)
                throw HarnVMError.trustTakenAway
            }
            throw error
        }
    }

    /// The commands end at once; the run itself gets its usual time to finish.
    private func end() {
        cancel()
        #if canImport(Darwin)
        bridge.endPrograms()
        #endif
    }
}

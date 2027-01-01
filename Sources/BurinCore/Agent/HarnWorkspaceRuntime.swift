import Foundation

private let workspaceRuntimeLog = BurinLogger(subsystem: "com.burin.code", category: "WorkspaceRuntime")

/// One warm ACP process for a native workspace. Harn owns module preparation;
/// this owner only retains compatible launch authority between settled turns.
/// Each turn still installs its own host and creates/releases an ACP session.
@MainActor
public final class HarnWorkspaceRuntime {
    private struct LaunchIdentity: Equatable {
        let launcher: HarnRuntimeLauncher
        let config: HarnVMConfig
        let pipelinePath: String
        let projectRoot: String
        let mode: String?
        let privacyBoundary: String
        let environment: [String: String]
        let gitLimits: [String: String]
        let executableModified: Date?
        let executableSize: UInt64?
        let executableDevice: UInt64?
        let executableInode: UInt64?

        /// The inputs that differ from `other`, named without their values: environment
        /// entries can hold credentials, so only their keys are listed.
        func changes(from other: Self) -> [String] {
            var changed: [String] = []
            if launcher != other.launcher { changed.append("launcher") }
            if config != other.config { changed.append("config") }
            if pipelinePath != other.pipelinePath { changed.append("pipeline") }
            if projectRoot != other.projectRoot { changed.append("project root") }
            if mode != other.mode { changed.append("mode") }
            if privacyBoundary != other.privacyBoundary { changed.append("privacy boundary") }
            let keys = Set(environment.keys).union(other.environment.keys)
                .filter { environment[$0] != other.environment[$0] }.sorted()
            if !keys.isEmpty { changed.append("environment \(keys.joined(separator: ","))") }
            if gitLimits != other.gitLimits { changed.append("folder trust") }
            if executableModified != other.executableModified || executableSize != other.executableSize
                || executableDevice != other.executableDevice || executableInode != other.executableInode {
                changed.append("runtime executable")
            }
            return changed
        }
    }

    private var identity: LaunchIdentity?
    private var retainedTurn: HarnAgentTurn?
    private var activeLease: UUID?
    private var retiresOnRelease = false

    public struct Lease: Sendable {
        public let turn: HarnAgentTurn
        fileprivate let id: UUID
    }

    public init() {}

    public func acquire(launcher: HarnRuntimeLauncher, config: HarnVMConfig,
                        pipelinePath: String, projectRoot: String, mode: String?) async throws -> Lease {
        guard launcher.kind == .burin else { throw HarnVMError.burinAgentRuntimeRequired }
        // Stop opens the composer before ACP has returned its terminal reply.
        // Never let a new host rebind the old turn while it is still settling.
        var waits = 0
        if activeLease != nil {
            workspaceRuntimeLog.info("acquire: waiting for the previous turn to settle and release the runtime")
        }
        // Read last: trust can change while an earlier turn settles.
        var gitLimits: [String: String] = [:]
        repeat {
            while activeLease != nil, waits < 300 {
                waits += 1
                try await Task.sleep(for: .milliseconds(50))
            }
            let root = (try? HarnVMBridge.agentWorkspaceRoot(projectRoot: projectRoot, environment: config.extraEnvironment))
                ?? projectRoot
            gitLimits = await Task.detached(priority: .userInitiated) {
                HarnPipelineLaunchEnvironment.gitLimits(
                    at: root, over: ProcessInfo.processInfo.environment, isTrusted: config.folderIsTrusted
                )
            }.value
        } while activeLease != nil && waits < 300
        guard activeLease == nil else {
            workspaceRuntimeLog.info("acquire: previous turn still holds the runtime after 15 s; retiring it")
            retireNow()
            throw HarnVMError.cancelled
        }
        if waits > 0 { workspaceRuntimeLog.info("acquire: waited \(waits * 50) ms for the previous turn to release the runtime") }
        try Task.checkCancellation()
        let inputs: HarnAgentLaunchInputs
        do {
            inputs = try HarnAgentLaunchInputs(config: config)
        } catch {
            retire()
            throw error
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: launcher.binaryPath)
        let next = LaunchIdentity(
            launcher: launcher, config: config, pipelinePath: pipelinePath,
            projectRoot: projectRoot, mode: mode, privacyBoundary: inputs.boundary,
            environment: inputs.environment, gitLimits: gitLimits,
            executableModified: attributes?[.modificationDate] as? Date,
            executableSize: attributes?[.size] as? UInt64,
            executableDevice: attributes?[.systemNumber] as? UInt64,
            executableInode: attributes?[.systemFileNumber] as? UInt64
        )
        if identity == next, let retainedTurn, retainedTurn.bridge.isReusable {
            workspaceRuntimeLog.info("acquire: reusing the warm runtime")
            return lease(for: retainedTurn)
        }
        let reason = if let retainedTurn, let identity {
            identity != next ? "changed: \(next.changes(from: identity).joined(separator: "; "))"
                : "runtime not reusable; process running=\(retainedTurn.bridge.isRunning)"
        } else {
            "none retained"
        }
        workspaceRuntimeLog.info("acquire: launching a runtime (\(reason))")
        retire()
        let turn = HarnAgentTurn(launcher: launcher, config: config,
                                 preparedInputs: inputs, keepsRuntimeAlive: true)
        identity = next
        retainedTurn = turn
        return lease(for: turn)
    }

    private func lease(for turn: HarnAgentTurn) -> Lease {
        let id = UUID()
        activeLease = id
        return Lease(turn: turn, id: id)
    }

    public func release(_ lease: Lease) {
        guard activeLease == lease.id else { return }
        workspaceRuntimeLog.info("release: turn released the runtime")
        activeLease = nil
        if retiresOnRelease { retireNow() }
    }

    /// A workspace or model change while a turn holds the runtime must not
    /// kill that turn's process; it retires when the turn releases it.
    public func retire() {
        guard activeLease == nil else {
            workspaceRuntimeLog.info("retire deferred until the active turn releases the runtime")
            retiresOnRelease = true
            return
        }
        retireNow()
    }

    /// A runtime that had full access ends, and what it started ends at once.
    public func retireIfTrustWasTakenAway() {
        guard let bridge = retainedTurn?.bridge, bridge.outlivesFolderTrust else { return }
        bridge.endPrograms()
        retire()
    }

    private func retireNow() {
        retiresOnRelease = false
        retainedTurn?.bridge.close()
        retainedTurn = nil
        identity = nil
    }

    deinit { retainedTurn?.bridge.close() }
}

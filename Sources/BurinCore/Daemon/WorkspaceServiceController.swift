//
//  WorkspaceServiceController.swift
//  BurinCore
//
//  Inspects and stops workspace service processes.
//

import Foundation

public final class WorkspaceServiceController {
    public enum StopOutcome: Equatable {
        case notRunning
        case stoppedGracefully
        case killed(Int32)
    }

    public struct StatusSnapshot {
        public let state: DaemonState
        public let reachable: Bool
    }

    private let ping: () -> Bool
    private let shutdownDaemon: () -> Bool
    private let readState: () -> DaemonState?
    private let readLockOwnerPID: () -> Int32?
    private let cleanupState: () -> Void
    private let killProcess: (Int32, Int32) -> Int32
    private let sleepForNanoseconds: (UInt64) async -> Void

    public init(
        projectRoot: String,
        ping: (() -> Bool)? = nil,
        shutdownDaemon: (() -> Bool)? = nil,
        readState: (() -> DaemonState?)? = nil,
        cleanupState: (() -> Void)? = nil,
        killProcess: ((Int32, Int32) -> Int32)? = nil,
        sleepForNanoseconds: ((UInt64) async -> Void)? = nil
    ) {
        let client = DaemonClient(projectRoot: projectRoot)
        let paths = DaemonPaths(projectRoot: projectRoot)

        self.ping = ping ?? { client.ping() }
        self.shutdownDaemon = shutdownDaemon ?? { client.shutdown() }
        self.readState = readState ?? { client.state }
        self.readLockOwnerPID = {
            guard let raw = try? String(contentsOfFile: paths.lockFile, encoding: .utf8) else {
                return nil
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return Int32(trimmed)
        }
        self.cleanupState = cleanupState ?? { paths.cleanup() }
        self.killProcess = killProcess ?? { pid, signal in
            #if canImport(Darwin)
            return Darwin.kill(pid, signal)
            #elseif canImport(Glibc)
            return Glibc.kill(pid, signal)
            #else
            return -1
            #endif
        }
        self.sleepForNanoseconds = sleepForNanoseconds ?? { nanoseconds in
            try? await Task.sleep(nanoseconds: nanoseconds)
        }
    }

    public func statusSnapshot() -> StatusSnapshot? {
        guard let state = readState() else {
            return nil
        }
        return StatusSnapshot(state: state, reachable: ping())
    }

    private func processIsAlive(_ pid: Int32) -> Bool {
        killProcess(pid, 0) == 0
    }

    @discardableResult
    public func stopIfRunning(gracePeriodNanoseconds: UInt64 = 300_000_000) async -> StopOutcome {
        if ping() && shutdownDaemon() {
            await sleepForNanoseconds(gracePeriodNanoseconds)
            cleanupState()
            return .stoppedGracefully
        }

        if let state = readState(), processIsAlive(state.pid) {
            _ = killProcess(state.pid, SIGTERM)
            cleanupState()
            return .killed(state.pid)
        }

        if let lockOwnerPID = readLockOwnerPID(), processIsAlive(lockOwnerPID) {
            _ = killProcess(lockOwnerPID, SIGTERM)
            cleanupState()
            return .killed(lockOwnerPID)
        }

        cleanupState()
        return .notRunning
    }
}

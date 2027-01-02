import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The one place a child is started, and the one record of which children a
/// host must stop when it exits.
///
/// On Linux, Foundation hands the child the calling thread's signal mask, and
/// Dispatch worker threads block nearly every signal, so a child launched from
/// a queue could never see SIGTERM.
public enum ChildProcessLaunch {
    /// Whether the host's exit should stop the child.
    public enum Lifetime: Sendable {
        /// Stopped by `terminateLiveChildren` when the host exits.
        case boundToHost
        /// A daemon or server meant to keep running after the host exits.
        case outlivesHost
    }

    /// A `.boundToHost` launch requested after `terminateLiveChildren` began.
    public struct HostIsExiting: Error, CustomStringConvertible {
        public var description: String { "the host is exiting, so no new child process starts" }
    }

    public static func launch(_ process: Process, lifetime: Lifetime = .boundToHost) throws {
        switch lifetime {
        case .outlivesHost: try run(process)
        // Registration shares the reap's lock, so a child either starts before
        // the reap's snapshot and is in it, or is refused.
        case .boundToHost: try liveChildren.launch(process, start: run)
        }
    }

    private static func run(_ process: Process) throws {
        #if canImport(Glibc)
        var empty = sigset_t()
        var previous = sigset_t()
        sigemptyset(&empty)
        pthread_sigmask(SIG_SETMASK, &empty, &previous)
        defer { pthread_sigmask(SIG_SETMASK, &previous, nil) }
        #endif
        try process.run()
    }

    /// Children launched as `.boundToHost` that have not been reaped yet.
    public static var liveChildPIDs: [Int32] { liveChildren.running().map(\.processIdentifier) }

    /// Stop every `.boundToHost` child that is still running: SIGTERM, a
    /// bounded wait, then SIGKILL. A child that leads its own process group is
    /// signalled as a group so its descendants stop too.
    ///
    /// A child does not reliably exit when the host's end of its stdin closes,
    /// and a child in its own process group gets no signal from the host's exit.
    /// Once called, later `.boundToHost` launches throw `HostIsExiting`.
    /// Returns the PIDs that needed SIGKILL.
    @discardableResult
    public static func terminateLiveChildren(grace: TimeInterval = 1.5) -> [Int32] {
        let children = liveChildren.beginHostExit()
        guard !children.isEmpty else { return [] }
        let groupLeaders = Set(children.compactMap { leadsOwnGroup($0) ? $0.processIdentifier : nil })
        for child in children {
            signal(child, SIGTERM, group: groupLeaders.contains(child.processIdentifier))
        }
        waitForExit(children, timeout: grace)
        let survivors = children.filter(\.isRunning)
        for child in survivors {
            signal(child, SIGKILL, group: groupLeaders.contains(child.processIdentifier))
        }
        #if canImport(Darwin) || canImport(Glibc)
        // A leader that exited on SIGTERM can leave descendants that ignored
        // it; its group id stays reserved while any member is alive.
        for pid in groupLeaders where kill(-pid, 0) == 0 {
            kill(-pid, SIGKILL)
        }
        #endif
        waitForExit(survivors, timeout: 0.5)
        return survivors.map(\.processIdentifier)
    }

    private static let liveChildren = LiveChildren()

    /// Stop one child, and everything in its process group when it leads one:
    /// SIGTERM, then SIGKILL after `grace`. Returns at once.
    public static func stop(_ process: Process, grace: TimeInterval) {
        guard process.isRunning else { return }
        let group = leadsOwnGroup(process)
        let pid = process.processIdentifier
        signal(process, SIGTERM, group: group)
        DispatchQueue.global(qos: .utility).async {
            waitForExit([process], timeout: grace)
            signal(process, SIGKILL, group: group)
            #if canImport(Darwin) || canImport(Glibc)
            // The group id stays reserved while any member is alive.
            if group, kill(-pid, 0) == 0 { kill(-pid, SIGKILL) }
            #endif
        }
    }

    /// Undo `terminateLiveChildren`'s refusal, for a test process that keeps running.
    static func resumeLaunchesForTesting() { liveChildren.resumeLaunchesForTesting() }

    private static func leadsOwnGroup(_ process: Process) -> Bool {
        #if canImport(Darwin) || canImport(Glibc)
        let pid = process.processIdentifier
        return pid > 0 && getpgid(pid) == pid && pid != getpgrp()
        #else
        return false
        #endif
    }

    // Only a child Foundation has not reaped is signalled, so its PID cannot
    // have been reused by an unrelated process.
    private static func signal(_ process: Process, _ signal: Int32, group: Bool) {
        guard process.isRunning else { return }
        #if canImport(Darwin) || canImport(Glibc)
        let pid = process.processIdentifier
        guard pid > 0 else { return }
        if group { kill(-pid, signal) }
        kill(pid, signal)
        #else
        process.terminate()
        #endif
    }

    private static func waitForExit(_ processes: [Process], timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while processes.contains(where: \.isRunning), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
    }
}

private final class LiveChildren: @unchecked Sendable {
    private let lock = NSLock()
    private var processes: [Process] = []
    private var hostExiting = false

    func launch(_ process: Process, start: (Process) throws -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !hostExiting else { throw ChildProcessLaunch.HostIsExiting() }
        try start(process)
        processes.removeAll { !$0.isRunning }
        processes.append(process)
    }

    func running() -> [Process] {
        lock.lock()
        defer { lock.unlock() }
        processes.removeAll { !$0.isRunning }
        return processes
    }

    /// Refuse later launches and return every child still running.
    func beginHostExit() -> [Process] {
        lock.lock()
        defer { lock.unlock() }
        hostExiting = true
        processes.removeAll { !$0.isRunning }
        return processes
    }

    func resumeLaunchesForTesting() {
        lock.lock()
        defer { lock.unlock() }
        hostExiting = false
    }
}

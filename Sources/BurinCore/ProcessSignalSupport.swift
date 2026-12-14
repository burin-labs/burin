//
//  ProcessSignalSupport.swift
//  BurinCore
//

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum ProcessSignalSupport {
    // Linux sockets have no SO_NOSIGPIPE; writing to a peer that has closed
    // delivers SIGPIPE to the whole process, which terminates the daemon. We
    // install SIG_IGN once per process so writes return EPIPE instead. Darwin
    // keeps SO_NOSIGPIPE per-socket but we still ignore the signal in case a
    // caller uses a generic fd API (`write(2)` on non-socket pipes, etc.).
    private static let sigPipeIgnored: Void = {
        #if canImport(Darwin)
        Darwin.signal(SIGPIPE, SIG_IGN)
        #elseif canImport(Glibc)
        _ = Glibc.signal(SIGPIPE, SIG_IGN)
        #endif
    }()

    public static func ignoreSIGPIPE() {
        _ = sigPipeIgnored
    }

    /// Place a freshly launched child into its own process group so that a
    /// later `kill(-pid, …)` (process-group signal) is always scoped to that
    /// child and its descendants — and can never escape upward to our own
    /// process group or sideways to a sibling.
    ///
    /// Foundation's `Process` does NOT start the child in a new process group,
    /// so by default the child inherits ours. Every `kill(-pid, …)` site in
    /// BurinCore implicitly assumes the child is a process-group *leader*
    /// (`pgid == pid`); without that, the negative-pid form is undefined
    /// against the inherited group and can signal unrelated processes. Under
    /// the Linux XCTest runner — where the test bundle itself is a group
    /// leader and shards run in parallel — that stray signal can SIGTERM the
    /// bundle runner (the intermittent bare `Terminated` flake) instead of the
    /// intended child.
    ///
    /// We call `setpgid(pid, pid)` from the parent immediately after launch.
    /// POSIX permits this from the parent until the child `exec`s; the child
    /// racing ahead just yields a benign `EACCES`/`ESRCH`, which we ignore.
    /// `setpgid` is idempotent, so a child that also relocates itself is fine.
    /// On the only platforms BurinCore runs on this is sufficient to guarantee
    /// `kill(-pid, …)` stays inside the child's own group.
    @discardableResult
    public static func isolateInOwnProcessGroup(pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        #if canImport(Darwin) || canImport(Glibc)
        // setpgid(pid, pid) makes `pid` a new process-group leader.
        return setpgid(pid, pid) == 0
        #else
        return false
        #endif
    }
}

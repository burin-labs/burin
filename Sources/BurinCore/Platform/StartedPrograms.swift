//
//  StartedPrograms.swift
//  BurinCore
//
//  A command often runs in a process group or session of its own, so a signal
//  to the program that started it does not reach it.
//

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Ends what a program started, and nothing else.
///
/// Only programs below it count, and those in a process group one of them
/// created. They are looked up again each time. A program that left both its
/// parent and its group is not found.
enum StartedPrograms {
    #if canImport(Darwin)
    /// A number is given to another program once its first one is gone, so the
    /// start time belongs to it.
    struct Program: Hashable {
        let pid: Int32
        let started: UInt64
        fileprivate let parent: Int32
        fileprivate let group: Int32

        init?(_ pid: Int32) {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
            self.init(
                pid: pid, started: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec,
                parent: Int32(info.pbi_ppid), group: Int32(info.pbi_pgid)
            )
        }

        init(pid: Int32, started: UInt64, parent: Int32 = 0, group: Int32 = 0) {
            (self.pid, self.started, self.parent, self.group) = (pid, started, parent, group)
        }

        static func == (one: Self, other: Self) -> Bool { one.pid == other.pid && one.started == other.started }
        func hash(into hasher: inout Hasher) { hasher.combine(pid) }

        var isRunning: Bool { Program(pid) == self }

        /// A paused program cannot start another one, and keeps its number.
        fileprivate func pause() -> Bool {
            guard pid != getpid(), isRunning else { return false }
            kill(pid, SIGSTOP)
            if isRunning { return true }
            // Its number went to another program in between.
            kill(pid, SIGCONT)
            return false
        }
    }

    /// Ends everything `root` started, but not `root`.
    static func end(startedBy root: Program) {
        var seen: Set<Program> = [root]
        var next = [root]
        var paused: [Program] = []
        while let program = next.popLast() {
            // One that ended on its own must not keep the others from being looked at.
            guard program.isRunning else { continue }
            var related = pids(UInt32(PROC_PPID_ONLY), program.pid).compactMap(Program.init)
                .filter { $0.parent == program.pid }
            if program.group == program.pid {
                related += pids(UInt32(PROC_PGRP_ONLY), program.pid).compactMap(Program.init)
                    .filter { $0.group == program.pid }
            }
            for other in related where seen.insert(other).inserted && other.pause() {
                paused.append(other)
                next.append(other)
            }
        }
        for program in paused { end(program) }
    }

    static func end(_ program: Program) {
        if program.pid != getpid(), program.isRunning { kill(program.pid, SIGKILL) }
    }

    private static func pids(_ kind: UInt32, _ id: Int32) -> [Int32] {
        let size = MemoryLayout<Int32>.size
        var pids = [Int32](repeating: 0, count: Int(max(proc_listpids(kind, UInt32(id), nil, 0), 0)) / size + 64)
        let filled = proc_listpids(kind, UInt32(id), &pids, Int32(pids.count * size))
        return Array(pids.prefix(Int(max(filled, 0)) / size))
    }
    #endif

    /// Ends a child of this program, and everything below it. The number is
    /// looked up now, so a later program with the same one is left alone.
    static func endingChild(_ pid: Int32) -> @Sendable () -> Void {
        #if canImport(Darwin)
        guard let program = Program(pid), program.parent == getpid() else { return {} }
        return {
            end(startedBy: program)
            end(program)
        }
        #elseif os(Windows)
        return {}
        #else
        return { kill(pid, SIGTERM) }
        #endif
    }
}

#if canImport(Darwin)
extension HarnVMBridge {
    /// The runtime is ended after 8 seconds at the latest.
    private static let longestEnd: TimeInterval = 15

    /// Ends what the runtime started, at once and until the runtime is gone. For
    /// use after a stop: the runtime itself still gets its time to finish.
    public func endPrograms() {
        serialQueue.async {
            guard let runtime = self.runningPID.flatMap(StartedPrograms.Program.init) else { return }
            self.endPrograms(startedBy: runtime, until: Date().addingTimeInterval(Self.longestEnd))
        }
    }

    private func endPrograms(startedBy runtime: StartedPrograms.Program, until end: Date) {
        guard runtime.isRunning, Date() < end else { return }
        StartedPrograms.end(startedBy: runtime)
        serialQueue.asyncAfter(deadline: .now() + 0.1) { self.endPrograms(startedBy: runtime, until: end) }
    }
}
#endif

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

enum StartedPrograms {
    /// Ends `process` and everything below it.
    static func end(_ process: Process) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        end(startedBy: pid)
        kill(-pid, SIGKILL)
        kill(pid, SIGKILL)
    }

    /// Ends everything `root` started, but not `root`. Each program is paused
    /// when it is found, so it cannot start another one meanwhile. One that left
    /// both its parent and its group is not found.
    static func end(startedBy root: Int32) {
        #if canImport(Darwin)
        var (seen, groups): (Set<Int32>, Set<Int32>) = ([0, 1, getpid(), root], [getpgrp()])
        var (found, next): ([Int32], [Int32]) = ([], [root])
        while let pid = next.popLast() {
            var related = processes(UInt32(PROC_PPID_ONLY), pid)
            let group = getpgid(pid)
            if group > 1, groups.insert(group).inserted { related += processes(UInt32(PROC_PGRP_ONLY), group) }
            for pid in related where seen.insert(pid).inserted {
                kill(pid, SIGSTOP)
                found.append(pid)
                next.append(pid)
            }
        }
        for pid in found { kill(pid, SIGKILL) }
        #endif
    }

    #if canImport(Darwin)
    private static func processes(_ kind: UInt32, _ id: Int32) -> [Int32] {
        let size = MemoryLayout<Int32>.size
        var pids = [Int32](repeating: 0, count: Int(max(proc_listpids(kind, UInt32(id), nil, 0), 0)) / size + 64)
        let filled = proc_listpids(kind, UInt32(id), &pids, Int32(pids.count * size))
        return Array(pids.prefix(Int(max(filled, 0)) / size))
    }
    #endif
}

extension HarnVMBridge {
    /// Ends what the runtime started, at once and until the runtime is gone. For
    /// use after a stop: the runtime itself still gets its time to finish.
    public func endPrograms() {
        serialQueue.async { self.endProgramsUntilExit() }
    }

    private func endProgramsUntilExit() {
        guard let runningPID else { return }
        StartedPrograms.end(startedBy: runningPID)
        serialQueue.asyncAfter(deadline: .now() + 0.1) { self.endProgramsUntilExit() }
    }
}

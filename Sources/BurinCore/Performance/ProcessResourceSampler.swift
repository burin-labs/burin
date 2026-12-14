//
//  ProcessResourceSampler.swift
//  BurinCore
//
//  Cross-platform RSS/CPU sampling for the IDE's developer performance
//  overlay (issue #66). The sampler is stateless on Apple platforms (mach
//  task info is a single syscall); on Linux it parses /proc/self/{statm,stat}.
//
//  CPU is reported as the percent of one wall-clock CPU-second the process
//  consumed since the last sample. The first sample after construction
//  always reports 0.0 because there is no prior tick to diff against.
//

import Foundation

#if canImport(Darwin)
import Darwin
import MachO
#elseif canImport(Glibc)
import Glibc
#endif

public struct ProcessResourceSnapshot: Sendable, Equatable {
    /// Resident bytes the process is currently consuming (RSS).
    public let residentBytes: UInt64
    /// CPU percent since the previous sample, as a fraction of one core
    /// (so values can exceed 100% for multi-threaded use). Zero on the
    /// first call after the sampler is constructed.
    public let cpuPercent: Double
    /// Wall-clock time the snapshot was captured.
    public let sampledAt: Date

    public init(residentBytes: UInt64, cpuPercent: Double, sampledAt: Date = Date()) {
        self.residentBytes = residentBytes
        self.cpuPercent = cpuPercent
        self.sampledAt = sampledAt
    }
}

/// Stateful process-resource sampler. Holds the previous CPU tick so it
/// can compute a delta on each call to `sample()`. Thread-safe.
public final class ProcessResourceSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var previousCPUSeconds: Double?
    private var previousWallClock: Date?

    public init() {}

    public func sample() -> ProcessResourceSnapshot {
        let now = Date()
        let resident = currentResidentBytes()
        let cpuSeconds = currentCPUSeconds()

        lock.lock()
        let prevCPU = previousCPUSeconds
        let prevWall = previousWallClock
        previousCPUSeconds = cpuSeconds
        previousWallClock = now
        lock.unlock()

        let cpuPercent: Double
        if let prevCPU, let prevWall {
            let cpuDelta = max(0, cpuSeconds - prevCPU)
            let wallDelta = now.timeIntervalSince(prevWall)
            cpuPercent = wallDelta > 0 ? (cpuDelta / wallDelta) * 100.0 : 0
        } else {
            cpuPercent = 0
        }

        return ProcessResourceSnapshot(residentBytes: resident, cpuPercent: cpuPercent, sampledAt: now)
    }

    // MARK: - Apple backend

    #if canImport(Darwin)

    private func currentResidentBytes() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { ptr -> kern_return_t in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { reboundPtr in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), reboundPtr, &count)
            }
        }
        return result == KERN_SUCCESS ? info.resident_size : 0
    }

    private func currentCPUSeconds() -> Double {
        // Sum the running time across all threads. task_thread_times_info
        // covers terminated threads; thread_info(thread, THREAD_BASIC_INFO)
        // covers live ones. Combine both for an accurate total.
        var ttInfo = task_thread_times_info()
        var ttCount = mach_msg_type_number_t(MemoryLayout<task_thread_times_info_data_t>.size / MemoryLayout<integer_t>.size)
        let ttResult = withUnsafeMutablePointer(to: &ttInfo) { ptr -> kern_return_t in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(ttCount)) { reboundPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_THREAD_TIMES_INFO), reboundPtr, &ttCount)
            }
        }
        var total: Double = 0
        if ttResult == KERN_SUCCESS {
            total += Double(ttInfo.user_time.seconds) + Double(ttInfo.user_time.microseconds) / 1_000_000.0
            total += Double(ttInfo.system_time.seconds) + Double(ttInfo.system_time.microseconds) / 1_000_000.0
        }

        var threadList: thread_act_array_t?
        var threadCount: mach_msg_type_number_t = 0
        let listResult = task_threads(mach_task_self_, &threadList, &threadCount)
        if listResult == KERN_SUCCESS, let threadList {
            for i in 0..<Int(threadCount) {
                var tInfo = thread_basic_info()
                var tCount = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<natural_t>.size)
                let tRes = withUnsafeMutablePointer(to: &tInfo) { ptr -> kern_return_t in
                    ptr.withMemoryRebound(to: integer_t.self, capacity: Int(tCount)) { reboundPtr in
                        thread_info(threadList[i], thread_flavor_t(THREAD_BASIC_INFO), reboundPtr, &tCount)
                    }
                }
                if tRes == KERN_SUCCESS, (tInfo.flags & TH_FLAGS_IDLE) == 0 {
                    total += Double(tInfo.user_time.seconds) + Double(tInfo.user_time.microseconds) / 1_000_000.0
                    total += Double(tInfo.system_time.seconds) + Double(tInfo.system_time.microseconds) / 1_000_000.0
                }
            }
            // Free the thread port list returned by task_threads.
            let size = vm_size_t(MemoryLayout<thread_t>.stride * Int(threadCount))
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: threadList)), size)
        }
        return total
    }

    #elseif canImport(Glibc)

    // ── Linux backend (proc) ──────────────────────────────────────────────

    private func currentResidentBytes() -> UInt64 {
        guard let contents = try? String(contentsOfFile: "/proc/self/statm", encoding: .utf8) else { return 0 }
        let parts = contents.split(separator: " ")
        // Fields: size resident shared text lib data dt — all in pages.
        guard parts.count >= 2, let pages = UInt64(parts[1]) else { return 0 }
        let pageSize = UInt64(sysconf(Int32(_SC_PAGESIZE)))
        return pages * pageSize
    }

    private func currentCPUSeconds() -> Double {
        guard let contents = try? String(contentsOfFile: "/proc/self/stat", encoding: .utf8) else { return 0 }
        // The comm field can contain spaces and parens. Walk to the closing
        // ")" then split the rest.
        guard let end = contents.lastIndex(of: ")") else { return 0 }
        let rest = contents[contents.index(after: end)...]
            .split(separator: " ", omittingEmptySubsequences: true)
        // After comm, fields start at index 0 = state. utime is field 11
        // (0-indexed in our split: state=0, ppid=1, ..., utime=11, stime=12).
        guard rest.count > 13,
              let utime = UInt64(rest[11]),
              let stime = UInt64(rest[12]) else { return 0 }
        let ticks = Double(sysconf(Int32(_SC_CLK_TCK)))
        guard ticks > 0 else { return 0 }
        return Double(utime + stime) / ticks
    }

    #else

    private func currentResidentBytes() -> UInt64 { 0 }
    private func currentCPUSeconds() -> Double { 0 }

    #endif
}

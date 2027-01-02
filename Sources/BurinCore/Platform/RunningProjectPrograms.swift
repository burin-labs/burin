//
//  RunningProjectPrograms.swift
//  BurinCore
//
//  A project's own code runs only in a trusted folder. These are the programs
//  Burin itself started from a project, so they can end when that trust goes.
//

import Foundation

public final class RunningProjectPrograms: Sendable {
    public static let shared = RunningProjectPrograms()

    private struct Running {
        let folder: String
        let timeToFinish: TimeInterval
        let end: @Sendable () -> Void
    }

    private let trust: WorkspaceTrustStore
    private let programs = MutexBox<[UUID: Running]>(initialState: [:])

    public init(trust: WorkspaceTrustStore = .shared) { self.trust = trust }

    /// For a child of Burin and everything it started. Call right after the start,
    /// and `remove` once it has ended. `mayRun` is false if the folder is not
    /// trusted any more; the program has been ended then. One that may be changing
    /// a file of the person needs `timeToFinish`, or the file can be left incomplete.
    public func add(from folder: String, child: Int32, timeToFinish: TimeInterval = 0) -> (id: UUID, mayRun: Bool) {
        add(from: folder, timeToFinish: timeToFinish, end: StartedPrograms.endingChild(child))
    }

    /// For what has its own way to end. It may be added before it starts.
    public func add(
        from folder: String, timeToFinish: TimeInterval = 0, end: @escaping @Sendable () -> Void
    ) -> (id: UUID, mayRun: Bool) {
        let id = UUID()
        programs.withLock { $0[id] = Running(folder: folder, timeToFinish: timeToFinish, end: end) }
        // The folder can lose its trust between the check and the start.
        return (id, trust.allowsProjectPrograms(in: folder) || !endIfRunning(id))
    }

    /// False if the program was ended because of its folder.
    @discardableResult
    public func remove(_ id: UUID) -> Bool { programs.withLock { $0.removeValue(forKey: id) } != nil }

    public func endWhereTrustIsGone() {
        for (id, program) in whereTrustIsGone() {
            guard program.timeToFinish > 0 else { endIfRunning(id); continue }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + program.timeToFinish) {
                if self.whereTrustIsGone()[id] != nil { self.endIfRunning(id) }
            }
        }
    }

    private func whereTrustIsGone() -> [UUID: Running] {
        let running = programs.withLock { $0 }
        let lost = Set(running.values.map(\.folder)).filter { !trust.allowsProjectPrograms(in: $0) }
        return running.filter { lost.contains($0.value.folder) }
    }

    /// End a program and its children when a normal stop cannot reach them.
    @discardableResult
    public func endIfRunning(_ id: UUID) -> Bool {
        guard let program = programs.withLock({ $0.removeValue(forKey: id) }) else { return false }
        program.end()
        return true
    }
}

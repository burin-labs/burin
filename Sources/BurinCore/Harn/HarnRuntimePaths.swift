//
//  HarnRuntimePaths.swift
//  BurinCore
//

import Foundation

func normalizedHarnPath(_ path: String) -> String {
    (path as NSString).standardizingPath
}

public struct HarnRuntimePaths: Equatable, Sendable {
    public let projectRoot: String
    public let stateRoot: String
    public let runRoot: String
    public let worktreeRoot: String

    public init(
        projectRoot: String,
        stateRoot: String? = nil,
        runRoot: String? = nil,
        worktreeRoot: String? = nil
    ) {
        let normalizedProjectRoot = normalizedHarnPath(projectRoot)
        let resolvedStateRoot = normalizedHarnPath(
            stateRoot ?? (normalizedProjectRoot as NSString).appendingPathComponent(".harn")
        )
        self.projectRoot = normalizedProjectRoot
        self.stateRoot = resolvedStateRoot
        self.runRoot = normalizedHarnPath(
            runRoot ?? (normalizedProjectRoot as NSString).appendingPathComponent(".harn-runs")
        )
        self.worktreeRoot = normalizedHarnPath(
            worktreeRoot ?? (resolvedStateRoot as NSString).appendingPathComponent("worktrees")
        )
    }

    public var activeRunsRoot: String {
        statePath("active-runs")
    }

    public var metadataRoot: String {
        statePath("metadata")
    }

    public func statePath(_ component: String) -> String {
        (stateRoot as NSString).appendingPathComponent(component)
    }
}

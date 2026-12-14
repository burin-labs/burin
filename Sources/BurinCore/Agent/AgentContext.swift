//
//  AgentContext.swift
//  BurinCore
//
//  Runtime bridge context for Harn-backed agent execution.
//  Swift owns host state and typed capabilities; orchestration lives in pipelines.
//

import Foundation
import BurinHostCoreBindings

public enum TaskType: String, CaseIterable, Sendable {
    case writeTests
    case bugFix
    case refactor
    case newFeature
    case setup
    case unknown
}

/// `Sendable` is satisfied without `@unchecked`: every mutable field lives in the
/// `MutexBox`-protected `State`, and the four identity fields are immutable `let`s.
/// Compound reads that span multiple fields (`isDryRun`, `maxDurationSeconds`) hold
/// the lock for the whole read so the values stay consistent.
public final class AgentContext: Sendable {
    public let projectRoot: String
    public let task: String
    public let taskType: TaskType
    public let startTime: Date

    private struct State {
        var scanResult: ScanResult?
        var templateLibrary: TemplateLibrary?
        var structuralHints = StructuralHints()
        var preReadFiles: [String: String] = [:]
        var hostCallbacks: HostCallbackRegistry?
        var secretProvider: (any SecretProvider)?
        var sessionInputs: HostSessionInputs?
        var onSessionInputsChanged: (@Sendable () -> Void)?
        var onSessionInputRequested: (@Sendable (String) -> Void)?
        var directoryMetadata: DirectoryMetadataStore?
        var metadataManager: MetadataManager?
        var config: AgentPipelineConfig?
        var dryRunOverride: Bool?
    }
    private let state = MutexBox(initialState: State())

    public var scanResult: ScanResult? {
        get { state.withLock { $0.scanResult } }
        set { state.withLock { $0.scanResult = newValue } }
    }
    public var templateLibrary: TemplateLibrary? {
        get { state.withLock { $0.templateLibrary } }
        set { state.withLock { $0.templateLibrary = newValue } }
    }
    public var structuralHints: StructuralHints {
        get { state.withLock { $0.structuralHints } }
        set { state.withLock { $0.structuralHints = newValue } }
    }
    public var preReadFiles: [String: String] {
        get { state.withLock { $0.preReadFiles } }
        set { state.withLock { $0.preReadFiles = newValue } }
    }
    public var hostCallbacks: HostCallbackRegistry? {
        get { state.withLock { $0.hostCallbacks } }
        set { state.withLock { $0.hostCallbacks = newValue } }
    }
    public var secretProvider: (any SecretProvider)? {
        get { state.withLock { $0.secretProvider } }
        set { state.withLock { $0.secretProvider = newValue } }
    }
    public var sessionInputs: HostSessionInputs? {
        get { state.withLock { $0.sessionInputs } }
        set { state.withLock { $0.sessionInputs = newValue } }
    }
    public var onSessionInputsChanged: (@Sendable () -> Void)? {
        get { state.withLock { $0.onSessionInputsChanged } }
        set { state.withLock { $0.onSessionInputsChanged = newValue } }
    }
    public var onSessionInputRequested: (@Sendable (String) -> Void)? {
        get { state.withLock { $0.onSessionInputRequested } }
        set { state.withLock { $0.onSessionInputRequested = newValue } }
    }
    public var directoryMetadata: DirectoryMetadataStore? {
        get { state.withLock { $0.directoryMetadata } }
        set { state.withLock { $0.directoryMetadata = newValue } }
    }
    public var metadataManager: MetadataManager? {
        get { state.withLock { $0.metadataManager } }
        set { state.withLock { $0.metadataManager = newValue } }
    }
    public var config: AgentPipelineConfig? {
        get { state.withLock { $0.config } }
        set { state.withLock { $0.config = newValue } }
    }

    public var maxDurationSeconds: TimeInterval {
        state.withLock { $0.config?.maxDurationSeconds ?? 300 }
    }

    /// Settable override so callers without a full AgentPipelineConfig (e.g.
    /// LightweightPipelineRunner) can still propagate dry-run state.
    public var isDryRun: Bool {
        get { state.withLock { $0.dryRunOverride ?? $0.config?.dryRun ?? false } }
        set { state.withLock { $0.dryRunOverride = newValue } }
    }

    /// Atomically insert/replace one pre-read file. Used by the host
    /// `read_file` capability, which mutates the shared dictionary in place;
    /// a plain `preReadFiles[path] = …` through the computed property would be
    /// a non-atomic get-modify-set.
    public func setPreReadFile(_ path: String, content: String) {
        state.withLock { $0.preReadFiles[path] = content }
    }

    public init(
        projectRoot: String,
        task: String,
        config: AgentPipelineConfig,
        taskType: TaskType? = nil,
        startTime: Date = Date()
    ) {
        self.projectRoot = projectRoot
        self.task = task
        self.taskType = taskType ?? .unknown
        self.startTime = startTime
        state.withLock { $0.config = config }
    }

    public init(
        projectRoot: String,
        task: String,
        taskType: TaskType? = nil,
        startTime: Date = Date()
    ) {
        self.projectRoot = projectRoot
        self.task = task
        self.taskType = taskType ?? .unknown
        self.startTime = startTime
    }
}

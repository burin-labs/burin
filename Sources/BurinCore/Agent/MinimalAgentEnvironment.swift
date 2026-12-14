//
//  MinimalAgentEnvironment.swift
//  BurinCore
//
//  Shared no-op implementations of AgentEnvironment and AgentDelegate.
//  Used by DirectoryMetadataEnricher (enrichment pipeline) and
//  HarnSmokeTests (test pipeline execution).
//

import Foundation

/// No-op environment for running Harn pipelines outside the full agent context
/// (enrichment, smoke tests, metaprogramming). Override specific methods as needed.
///
/// `Sendable` is satisfied without `@unchecked`: every mutable property lives in
/// the `MutexBox`-protected `State`, and `projectRoot` is an immutable `let`. All
/// other access is mediated by the lock.
public final class MinimalAgentEnvironment: AgentEnvironment {
    public let projectRoot: String

    private struct State {
        var provider: LLMProviderInfo?
        var toolExecutor: CoreToolExecutor?
        var agentMode: AgentMode = .agent
        var hasProjectOpen: Bool = true
        var webToolsEnabled: Bool = false
        var credentialEnvironment: [String: String] = [:]
        var messageHistory: [[String: Any]] = []
        var scanResult: ScanResult?
        var lspManager: (any LSPRPCManaging)?
    }
    private let state = MutexBox(initialState: State())

    public var provider: LLMProviderInfo? {
        get { state.withLock { $0.provider } }
        set { state.withLock { $0.provider = newValue } }
    }
    public var toolExecutor: CoreToolExecutor? {
        get { state.withLock { $0.toolExecutor } }
        set { state.withLock { $0.toolExecutor = newValue } }
    }
    public var agentMode: AgentMode {
        get { state.withLock { $0.agentMode } }
        set { state.withLock { $0.agentMode = newValue } }
    }
    public var hasProjectOpen: Bool {
        get { state.withLock { $0.hasProjectOpen } }
        set { state.withLock { $0.hasProjectOpen = newValue } }
    }
    public var webToolsEnabled: Bool {
        get { state.withLock { $0.webToolsEnabled } }
        set { state.withLock { $0.webToolsEnabled = newValue } }
    }
    public var credentialEnvironment: [String: String] {
        get { state.withLock { $0.credentialEnvironment } }
        set { state.withLock { $0.credentialEnvironment = newValue } }
    }
    public var messageHistory: [[String: Any]] {
        get { state.withLock { $0.messageHistory } }
        set { state.withLock { $0.messageHistory = newValue } }
    }
    public var scanResult: ScanResult? {
        get { state.withLock { $0.scanResult } }
        set { state.withLock { $0.scanResult = newValue } }
    }
    public var lspManager: (any LSPRPCManaging)? {
        get { state.withLock { $0.lspManager } }
        set { state.withLock { $0.lspManager = newValue } }
    }

    public init(projectRoot: String) {
        self.projectRoot = projectRoot
    }

    public func appendMessage(_ message: [String: Any]) {}
    public func replaceMessage(at index: Int, with message: [String: Any]) {}
    public func compressHistoryIfNeeded() {}
    public func agentRunDidStart() {}
    public func agentRunDidStep() {}
    public func agentRunDidFinish() {}
    public func executeHook(_ request: HookExecutionRequest) async -> HookExecutionResponse { .init() }
    public func validateFiles(_ paths: [String]) async -> [String] { [] }
    public func formatFiles(_ paths: [String]) async {}
    public func notifyFilesChanged(_ paths: [String]) {}
}

/// No-op delegate for running Harn pipelines without UI. Stateless, so it relies
/// entirely on `AgentDelegate`'s default no-op implementations and is trivially
/// `Sendable` as a `final` class with no stored state.
public final class MinimalAgentDelegate: AgentDelegate {
    public init() {}
}

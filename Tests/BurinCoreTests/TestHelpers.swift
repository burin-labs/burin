//
//  TestHelpers.swift
//  BurinCoreTests
//
//  Shared test utilities used across Harn and agent test files.
//

import Foundation
@testable import BurinCore

final class MockAgentEnvironment: AgentEnvironment {
    // All mutable and non-Sendable stored state is confined to a single
    // MutexBox so the class is genuinely (checked) Sendable under Swift 6,
    // matching the `NotebookAgentDelegate` idiom in production.
    private struct State {
        var provider: LLMProviderInfo?
        var toolExecutor: CoreToolExecutor?
        var agentMode: AgentMode = .agent
        var hasProjectOpen: Bool = true
        var webToolsEnabled: Bool = false
        var lspManager: (any LSPRPCManaging)?
        var scanResult: ScanResult?
        var messageHistory: [[String: Any]] = []
        var hookRequests: [HookExecutionRequest] = []
    }

    private let state: MutexBox<State>
    let projectRoot: String

    var provider: LLMProviderInfo? {
        get { state.withLock { $0.provider } }
        set { state.withLock { $0.provider = newValue } }
    }
    var toolExecutor: CoreToolExecutor? {
        get { state.withLock { $0.toolExecutor } }
        set { state.withLock { $0.toolExecutor = newValue } }
    }
    var agentMode: AgentMode {
        get { state.withLock { $0.agentMode } }
        set { state.withLock { $0.agentMode = newValue } }
    }
    var hasProjectOpen: Bool {
        get { state.withLock { $0.hasProjectOpen } }
        set { state.withLock { $0.hasProjectOpen = newValue } }
    }
    var webToolsEnabled: Bool {
        get { state.withLock { $0.webToolsEnabled } }
        set { state.withLock { $0.webToolsEnabled = newValue } }
    }
    var lspManager: (any LSPRPCManaging)? {
        get { state.withLock { $0.lspManager } }
        set { state.withLock { $0.lspManager = newValue } }
    }
    var scanResult: ScanResult? {
        get { state.withLock { $0.scanResult } }
        set { state.withLock { $0.scanResult = newValue } }
    }
    var messageHistory: [[String: Any]] {
        get { state.withLock { $0.messageHistory } }
        set { state.withLock { $0.messageHistory = newValue } }
    }
    init(projectRoot: String) {
        self.projectRoot = projectRoot
        self.state = MutexBox(initialState: State(
            toolExecutor: CoreToolExecutor(projectRoot: projectRoot)
        ))
    }

    var hookRequests: [HookExecutionRequest] { state.withLock { $0.hookRequests } }
    func executeHook(_ request: HookExecutionRequest) async -> HookExecutionResponse {
        state.withLock { $0.hookRequests.append(request) }
        return .init()
    }
    func executeHook(event: HookEvent, context: [String: String]) async -> HookResult { .proceed }
    func validateFiles(_ paths: [String]) async -> [String] { [] }
    func formatFiles(_ paths: [String]) async {}
    func notifyFilesChanged(_ paths: [String]) {}
    func appendMessage(_ message: [String: Any]) { state.withLock { $0.messageHistory.append(message) } }
    func replaceMessage(at index: Int, with message: [String: Any]) {
        state.withLock {
            guard index >= 0 && index < $0.messageHistory.count else { return }
            $0.messageHistory[index] = message
        }
    }
    func compressHistoryIfNeeded() {}
    func agentRunDidStart() {}
    func agentRunDidStep() {}
    func agentRunDidFinish() {}
}

final class MockAgentDelegate: AgentDelegate {}

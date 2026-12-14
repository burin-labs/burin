//
//  FirstRunGauntletRecorder.swift
//  BurinCore
//
//  The delegate a gauntlet turn runs against. It records whether the run
//  completed and the exact text of any failure — the latter because "did the
//  failure name its cause" is itself one of the checks.
//
//  It deliberately does NOT try to observe tool calls. The Harn VM path
//  now delivers `tool_call` and `tool_call_audit` to the delegate even
//  without a `TranscriptStore`, but a gauntlet turn still prefers the
//  artifact the tool wrote: counting events would prove liveness, not
//  that the tool did what the stage asked. Tool effects come from the
//  workspace.
//

import Foundation

/// Thread-safe record of one agent turn.
public final class FirstRunGauntletRecorder: AgentDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var state = State()

    private struct State {
        var warnings: [String] = []
        var failures: [String] = []
        var completionSummary: String?
        var didComplete = false
        var didCancel = false
        var iterations = 0
        var pipelineInputKeys: [String]?
        var completionAccepted: Bool?
    }

    public init() {}

    // MARK: - Recorded facts

    public var warnings: [String] { lock.withLock { state.warnings } }
    public var failures: [String] { lock.withLock { state.failures } }
    public var didComplete: Bool { lock.withLock { state.didComplete } }
    public var didCancel: Bool { lock.withLock { state.didCancel } }
    public var iterations: Int { lock.withLock { state.iterations } }
    public var pipelineInputKeys: [String]? { lock.withLock { state.pipelineInputKeys } }
    public var completionAccepted: Bool? { lock.withLock { state.completionAccepted } }

    func recordSessionInput(keys: [String]?, receipt: HarnCompletionReceiptVerdict?) {
        lock.withLock {
            state.pipelineInputKeys = keys
            state.completionAccepted = receipt.flatMap { $0.stopDecisionReported ? !$0.rejected : nil }
        }
    }

    /// Every message the run offered as an explanation, failures first.
    public var explanations: [String] {
        lock.withLock { state.failures + state.warnings }
    }

    /// True when the workspace-trust guard refused the turn's tools.
    ///
    /// This denial is badly disguised: it arrives as a tool-level permission
    /// result, so the visible symptom is a mutating tool that changed nothing,
    /// which reads as "the model never called the tool" (bc#6599). Naming it
    /// keeps the gauntlet from reporting a trust misconfiguration as a product
    /// failure.
    ///
    /// Callers must also check the transcript: the denial reaches this recorder
    /// only if it was surfaced as a warning or failure, and a tool-result-level
    /// denial is not.
    public var sawWorkspaceTrustDenial: Bool {
        lock.withLock {
            (state.failures + state.warnings).contains { message in
                message.contains("workspace-untrusted-read-only")
                    || message.contains("Workspace is untrusted")
            }
        }
    }

    // MARK: - AgentDelegate

    public func agentDidStartIteration(_ iteration: Int) {
        lock.withLock { state.iterations = max(state.iterations, iteration) }
    }

    public func agentDidComplete(summary: String?) {
        lock.withLock {
            state.didComplete = true
            state.completionSummary = summary
        }
    }

    public func agentDidCancel() {
        lock.withLock { state.didCancel = true }
    }

    public func agentDidFail(error: String) {
        lock.withLock { state.failures.append(error) }
    }

    public func agentDidReceiveWarning(_ message: String) {
        lock.withLock { state.warnings.append(message) }
    }
}

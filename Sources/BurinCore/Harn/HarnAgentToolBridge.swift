//
//  HarnAgentToolBridge.swift
//  BurinCore
//
//  Handles `builtin_call` JSON-RPC requests from the Rust VM.
//  The bridge is intentionally narrow: agent tool dispatch and any
//  remaining host-owned builtin compatibility shims.
//

/// Dispatches delegated builtin calls from the Rust VM to BurinCore services.
public final class HarnAgentToolBridge: Sendable {
    let delegate: any AgentDelegate

    public init(delegate: any AgentDelegate) {
        self.delegate = delegate
    }

    /// Dispatch a builtin call by name. Returns the result as ACPValue.
    public func dispatch(name: String, args: [ACPValue]) async throws -> ACPValue {
        if ToolPolicy.hostToolName(for: name) == "ask_user" {
            let params = args.first?.objectValue ?? [:]
            let answer = await delegate.agentDidAskQuestion(AgentQuestionRequest(arguments: params))
            return answer.map(ACPValue.string) ?? .null
        }

        // No host handler claimed this delegated builtin. Fail loudly — exactly
        // like `HarnHostServer.handleHostCall` does for an unknown `host.*`
        // capability — instead of returning `.null`, which the VM reads as a
        // *successful* null result. A silent success turns a mis-wired builtin
        // (one the VM delegates but the host never registered) into a no-op the
        // agent loop marches past, which is precisely the recurring
        // "undefined builtin swallowed" footgun.
        throw HarnVMError.hostCapabilityUnavailable(name)
    }
}

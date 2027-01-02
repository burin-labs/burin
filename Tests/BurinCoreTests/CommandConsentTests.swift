//
//  CommandConsentTests.swift
//  BurinCoreTests
//
//  Coverage for the `permission.request` host handler that backs the harn
//  `command_policy` consent gate (`burin_command_consent`). Proves the user
//  command allowlist is a real PRE-APPROVAL fast-path: an allowlisted command
//  is approved without consulting the (here, denying) approval delegate, while
//  a non-allowlisted command falls through to the delegate's decision.
//

import Foundation
import XCTest
@testable import BurinCore
import AcceptanceSupport

/// A delegate that denies every approval — proves the allowlist fast-path
/// approves WITHOUT consulting it. All other AgentDelegate methods use the
/// protocol defaults.
private final class DenyingDelegate: AgentDelegate {
    func agentShouldExecuteTool(
        _ request: PermissionApprovalRequest
    ) async -> AgentToolApprovalDecision {
        AgentToolApprovalDecision(approved: false, reason: "delegate denied")
    }
}

/// A delegate backed by a real approval queue, denying anything it is asked.
private final class CardQueueDelegate: AgentDelegate {
    let queue = ApprovalQueue()

    func agentShowsCard(for request: PermissionApprovalRequest) async -> Bool {
        await queue.sessionCachedAction(for: request) == nil
    }

    func agentShouldExecuteTool(
        _ request: PermissionApprovalRequest
    ) async -> AgentToolApprovalDecision {
        AgentToolApprovalDecision(approved: false, reason: "delegate denied")
    }

    func agentConsumeCardApproval(tool: String, command: String) async -> Bool {
        await queue.consumeCardApproval(tool: tool, command: command)
    }
}

final class CommandConsentTests: XCTestCase {
    private static let allowlistKey = HarnHostServer.commandAllowlistDefaultsKey

    /// One decision shows one card: a yes on the tool call's card answers its
    /// command gate once, and answers no other command.
    func testACardApprovalAnswersOnlyThatCommandsGateOnce() async {
        let delegate = CardQueueDelegate()
        let server = makeServer(delegate: delegate)
        let command = "printf x >> first.txt"
        let card = PermissionApprovalRequest(
            toolCallId: "call-1",
            toolName: "run",
            rawArguments: ["command": .string(command)]
        )
        let id = await delegate.queue.enqueue(card)
        await delegate.queue.resolve(id: id, decision: AgentToolApprovalDecision(approved: true))

        func gate(_ command: String) async -> Bool? {
            await server.handleCommandPermissionRequest(
                params: .object(["tool": .string("run"), "command": .string(command)])
            ).objectValue?["approved"]?.boolValue
        }
        let other = await gate("\(command); sudo -n true")
        XCTAssertEqual(other, false, "a longer command must not use the card's answer")
        let same = await gate(command)
        XCTAssertEqual(same, true, "the card's answer covers its own gate")
        let again = await gate(command)
        XCTAssertEqual(again, false, "the card's answer is used once")
    }

    /// The no-change guard skips its own question only for a call that brings a
    /// card, so a choice the app remembers has to answer no.
    func testARememberedChoiceShowsNoCard() async {
        let delegate = CardQueueDelegate()
        let server = makeServer(delegate: delegate)
        await delegate.queue.setPolicyStore(
            PermissionPolicyStore(projectRoot: server.environment.projectRoot, workspaceTrust: .trusted)
        )
        func showsCard(_ path: String, decision: ACPValue = .object([:])) async -> Bool {
            await server.permissionShowsCard(params: .object(["toolCall": .object([
                "title": .string("edit"), "rawInput": .object(["path": .string(path)]),
                "_meta": .object(["harn": .object(["policyDecision": decision])])
            ])]))
        }
        let before = await showsCard("first.py")
        XCTAssertTrue(before, "control")
        let trust = await showsCard("first.py", decision: .object(["required_approval": .object(["metadata": .object([
            "authority": .string(PermissionPolicyStore.workspaceTrustAuthority)
        ])])]))
        XCTAssertFalse(trust, "the card would be about the folder")

        let id = await delegate.queue.enqueue(
            PermissionApprovalRequest(toolName: "edit", rawArguments: ["path": .string("first.py")])
        )
        await delegate.queue.resolve(id: id, decision: AgentToolApprovalDecision(approved: true), scope: .session)
        let after = await showsCard("first.py")
        XCTAssertFalse(after)
        let other = await showsCard("second.py")
        XCTAssertTrue(other)
    }

    /// Approving two identical pending calls together leaves one answer for each.
    func testBulkApprovingIdenticalCallsAnswersEachGate() async {
        let queue = ApprovalQueue()
        let command = "printf x >> first.txt"
        var ids: [String] = []
        for callId in ["call-1", "call-2"] {
            let card = PermissionApprovalRequest(
                toolCallId: callId,
                toolName: "run",
                rawArguments: ["command": .string(command)]
            )
            ids.append(await queue.enqueue(card))
        }
        await queue.bulkResolve(ids: ids, decision: AgentToolApprovalDecision(approved: true))

        let first = await queue.consumeCardApproval(tool: "run", command: command)
        let second = await queue.consumeCardApproval(tool: "run", command: command)
        let third = await queue.consumeCardApproval(tool: "run", command: command)
        XCTAssertEqual([first, second, third], [true, true, false])
    }

    /// A yes spends only on its own tool, and never outlives its call or a stop.
    func testACardApprovalEndsWithItsCallAndNeverCrossesTools() async {
        let queue = ApprovalQueue()
        let command = "printf x >> first.txt"
        func approveCard(call: String, tool: String) async {
            let id = await queue.enqueue(PermissionApprovalRequest(
                toolCallId: call,
                toolName: tool,
                rawArguments: ["command": .string(command)]
            ))
            await queue.resolve(id: id, decision: AgentToolApprovalDecision(approved: true))
        }

        await approveCard(call: "call-1", tool: "deploy")
        let crossed = await queue.consumeCardApproval(tool: "run", command: command)
        XCTAssertFalse(crossed, "another tool's card approves no run gate")

        await approveCard(call: "call-2", tool: "run")
        await queue.releaseCardApproval(toolCallId: "call-2")
        let afterCall = await queue.consumeCardApproval(tool: "run", command: command)
        XCTAssertFalse(afterCall, "a finished call leaves no yes behind")

        await approveCard(call: "call-3", tool: "run")
        await queue.clearAll(reason: "Agent cancelled")
        let afterStop = await queue.consumeCardApproval(tool: "run", command: command)
        XCTAssertFalse(afterStop, "a stop leaves no yes behind")
    }

    private func makeServer(
        delegate: any AgentDelegate,
        allowedCommands: [String] = []
    ) -> HarnHostServer {
        let projectRoot = NSTemporaryDirectory() + "burin-consent-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: projectRoot) }
        let suiteName = "burin-consent-\(UUID().uuidString)"
        let defaults = TestUserDefaults.suite(suiteName)
        defaults?.removePersistentDomain(forName: suiteName)
        defaults?.set(allowedCommands, forKey: Self.allowlistKey)
        addTeardownBlock { defaults?.removePersistentDomain(forName: suiteName) }
        let env = MinimalAgentEnvironment(projectRoot: projectRoot)
        let ctx = AgentContext(projectRoot: projectRoot, task: "test")
        ctx.hostCallbacks = HostCallbackRegistry()
        let bridge = HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        return HarnHostServer(
            context: ctx,
            environment: env,
            delegate: delegate,
            pipelineBridge: bridge,
            commandAllowlistProvider: {
                TestUserDefaults.suite(suiteName)?.stringArray(forKey: Self.allowlistKey) ?? []
            }
        )
    }

    private func request(_ server: HarnHostServer, command: String) async -> (approved: Bool, reason: String) {
        let result = await server.handleCommandPermissionRequest(params: .object([
            "tool": .string("run"),
            "command": .string(command),
            "risk_labels": .array([.string("package_install")]),
            "reason": .string("requires approval")
        ]))
        let obj = result.objectValue ?? [:]
        return (obj["approved"]?.boolValue ?? false, obj["reason"]?.stringValue ?? "")
    }

    /// ADVERSARIAL PROOF (d): an allowlisted command is approved WITHOUT
    /// prompting, even when the approval delegate would deny.
    func testAllowlistedCommandIsPreApprovedWithoutPrompt() async {
        let server = makeServer(delegate: DenyingDelegate(), allowedCommands: ["npm"])
        let outcome = await request(server, command: "npm install left-pad")
        XCTAssertTrue(outcome.approved, "allowlisted command must be pre-approved")
        XCTAssertTrue(
            outcome.reason.contains("allowlist"),
            "approval must come from the allowlist fast-path, not the delegate — got: \(outcome.reason)"
        )
    }

    /// A command NOT on the allowlist falls through to the delegate; a denying
    /// delegate denies it (the fast-path did not blanket-approve).
    func testNonAllowlistedCommandFallsThroughToDelegate() async {
        let server = makeServer(delegate: DenyingDelegate(), allowedCommands: ["npm"])
        let outcome = await request(server, command: "cargo publish")
        XCTAssertFalse(outcome.approved, "non-allowlisted command must defer to the (denying) delegate")
    }

    func testAmpersandFileRedirectionDoesNotBypassConsent() async {
        let server = makeServer(delegate: DenyingDelegate(), allowedCommands: ["printf"])
        let outcome = await request(server, command: "printf pwned 1>&/tmp/target")
        XCTAssertFalse(outcome.approved)
        XCTAssertEqual(outcome.reason, "delegate denied")
    }

    /// bc#9634: a deny rule the user wrote wins over the allowlist. The
    /// allowlist fast-path used to run first, so deny rules never ran for an
    /// allowlisted command.
    func testADenyRuleWinsOverTheAllowlist() async throws {
        let server = makeServer(delegate: MinimalAgentDelegate(), allowedCommands: ["rm"])
        // A user-layer rule, which applies whatever the folder's trust. The
        // test process resolves the user policy under its own isolated Burin
        // home; the command is unique so no other test can match it.
        let policyPath = PermissionPolicyStore.userPolicyPath()
        let url = URL(fileURLWithPath: policyPath)
        let previous = try? Data(contentsOf: url)
        addTeardownBlock {
            if let previous { try? previous.write(to: url) } else { try? FileManager.default.removeItem(at: url) }
        }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let target = "rm -rf build-\(UUID().uuidString)"
        try Data("""
        {"version": 1, "rules": [
          {"id": "no-rm-build", "action": "deny", "match": {"tool": "run", "command": "\(target)"}}
        ]}
        """.utf8).write(to: url)
        let outcome = await request(server, command: target)
        XCTAssertFalse(outcome.approved, "the deny rule must win — got: \(outcome.reason)")
    }

    /// An empty command is never approvable (fail closed on malformed input).
    func testEmptyCommandFailsClosed() async {
        let server = makeServer(delegate: MinimalAgentDelegate())
        let outcome = await request(server, command: "   ")
        XCTAssertFalse(outcome.approved, "empty command must fail closed")
    }
}

import BurinHostCoreBindings
import Foundation
import XCTest
@testable import BurinCore

private final class ApprovingNativePermissionDelegate: AgentDelegate {
    func agentShouldExecuteTool(_ request: PermissionApprovalRequest) async -> AgentToolApprovalDecision {
        AgentToolApprovalDecision(approved: true, reason: "delegate approved")
    }
}

private final class TrustingNativePermissionDelegate: AgentDelegate {
    func agentShouldExecuteTool(_ request: PermissionApprovalRequest) async -> AgentToolApprovalDecision {
        AgentToolApprovalDecision(approved: false, reason: "per-call approver must not answer a folder question")
    }
    func agentShouldTrustWorkspace(for request: PermissionApprovalRequest) async -> AgentToolApprovalDecision {
        AgentToolApprovalDecision(approved: true, reason: "folder trusted")
    }
}

private final class AnsweringNativeQuestionDelegate: AgentDelegate {
    private let asked = MutexBox(initialState: [AgentQuestionRequest]())
    private let answer: String?
    var questions: Int { asked.withLock { $0.count } }
    var lastQuestion: AgentQuestionRequest? { asked.withLock { $0.last } }
    init(answer: String? = "fixture answer") { self.answer = answer }
    func agentDidAskQuestion(_ question: AgentQuestionRequest) async -> String? {
        asked.withLock { $0.append(question) }
        return answer
    }
}

final class PermissionPolicyNativeCallbackTests: XCTestCase {
    func testNativeQuestionAliasesRemainExactAtTheBridge() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("burin-question-alias-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let delegate = AnsweringNativeQuestionDelegate()
        let context = AgentContext(projectRoot: root.path, task: "native aliases")
        context.hostCallbacks = HostCallbackRegistry()
        let server = HarnHostServer(
            context: context, environment: MinimalAgentEnvironment(projectRoot: root.path), delegate: delegate,
            pipelineBridge: HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        )
        func invoke(_ name: String, method: String) async throws -> ACPValue {
            let arguments: ACPValue = .object(["question": .string("Continue?")])
            return try await server.handleRequest(ACPRequest(id: 1, method: method, params: .object([
                "name": .string(name), "args": method == "builtin_call" ? .array([arguments]) : arguments
            ])))
        }
        for method in ["builtin_call", "host/call"] {
            for name in ["ask_user", "ask", "ask_user_question"] {
                let answer = try await invoke(name, method: method)
                XCTAssertEqual(answer.stringValue, "fixture answer")
            }
        }
        XCTAssertEqual(delegate.questions, 6)
        for method in ["builtin_call", "host/call"] {
            for name in ["Tool.ask_user", "ASK_USER", " ask_user ", "tool.ask", "ask_question"] {
                do {
                    _ = try await invoke(name, method: method)
                    XCTFail("unexpected native dispatch for \(name)")
                } catch HarnVMError.hostCapabilityUnavailable(let rejected) {
                    XCTAssertEqual(rejected, name)
                }
            }
        }
        XCTAssertEqual(delegate.questions, 6, "unknown names must not ask a question")
    }

    func testAQuestionWithoutAnAnswerTellsTheModelThatItIsNoPermission() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("burin-question-skip-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        // This delegate has no question card, so it returns no answer.
        let delegate = TrustingNativePermissionDelegate()
        let context = AgentContext(projectRoot: root.path, task: "skipped question")
        context.hostCallbacks = HostCallbackRegistry()
        let server = HarnHostServer(
            context: context, environment: MinimalAgentEnvironment(projectRoot: root.path), delegate: delegate,
            pipelineBridge: HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        )
        let question: ACPValue = .object(["question": .string("Delete the folder?")])
        for (method, name) in [("builtin_call", "ask_user"), ("host/call", "ask_user"), ("host/call", "interaction.ask")] {
            let answer = try await server.handleRequest(ACPRequest(id: 1, method: method, params: .object([
                "name": .string(name), "args": method == "builtin_call" ? .array([question]) : question
            ])))
            XCTAssertEqual(answer.stringValue, questionNoAnswer(), "\(method) \(name)")
        }
        XCTAssertTrue(questionNoAnswer().contains("This is not permission."))
    }

    /// The fields `ask_with_choices` in change-consent.harn sends, which its own
    /// test pins word for word.
    func testTheQuestionBeforeAFileChangeKeepsItsTextAndChoices() {
        let choices = ["Change files", "Only answer", "Always change files in this chat"]
        let text = "Your message doesn't say whether files should change. May I change them?"
        let question = AgentQuestionRequest(arguments: [
            "question": .string(text), "type": .string("approval"),
            "options": .array(choices.map(ACPValue.string)),
            "yes_options": .array([.string(choices[0]), .string(choices[2])]),
            "multiple": .bool(false)
        ])
        XCTAssertEqual(question, AgentQuestionRequest(
            question: text, type: "approval", options: choices, yesOptions: [choices[0], choices[2]]
        ))
    }

    /// Burin's program asks about the GitHub login while a chat opens. The app
    /// shows its words and hands back the answer, or null when there is none.
    func testTheGitHubLoginQuestionReachesThePersonAndTheirAnswerGoesBack() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("burin-login-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        for answer in ["Allow", nil] {
            let delegate = AnsweringNativeQuestionDelegate(answer: answer)
            let context = AgentContext(projectRoot: root.path, task: "login question")
            context.hostCallbacks = HostCallbackRegistry()
            let server = HarnHostServer(
                context: context, environment: MinimalAgentEnvironment(projectRoot: root.path), delegate: delegate,
                pipelineBridge: HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
            )
            let reply = try await server.handleRequest(ACPRequest(
                id: 1, method: "burin/githubLoginQuestion", params: .object([
                    "question": .string("Use it?"), "type": .string("approval"),
                    "options": .array([.string("Allow"), .string("Not now")]),
                    "yes_options": .array([.string("Allow")])
                ])
            ))
            XCTAssertEqual(reply, answer.map(ACPValue.string) ?? .null)
            XCTAssertEqual(delegate.lastQuestion, AgentQuestionRequest(
                question: "Use it?", type: "approval", options: ["Allow", "Not now"], yesOptions: ["Allow"]
            ))
        }
    }

    /// The question arrives before the chat has a session, so the usual rule
    /// that a request names its session cannot apply to it.
    func testTheGitHubLoginQuestionIsAdmittedOnlyWhileTheChatOpens() throws {
        let bridge = HarnAgentTurn(
            binaryPath: "/usr/bin/true", config: HarnVMConfig(), keepsRuntimeAlive: true
        ).bridge
        try bridge.turnAdmission.begin()
        let turnID = bridge.turnAdmission.currentID
        let question = ACPRequest(id: 1, method: "burin/githubLoginQuestion", params: nil)
        XCTAssertTrue(bridge.acceptsRequest(question, turnID: turnID))
        bridge.sessionId = "open"
        XCTAssertFalse(bridge.acceptsRequest(question, turnID: turnID))
    }

    func testHookRequestConsumesTheSameDeclaredEffects() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("burin-hook-effects-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let environment = MockAgentEnvironment(projectRoot: root.path)
        let delegate = ApprovingNativePermissionDelegate()
        let context = AgentContext(projectRoot: root.path, task: "hook effects")
        context.hostCallbacks = HostCallbackRegistry()
        let server = HarnHostServer(
            context: context, environment: environment, delegate: delegate,
            pipelineBridge: HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        )
        for (name, expected) in [("web_fetch", "network"), ("rename_symbol", "workspace_write"), ("ask_user", "read_only")] {
            _ = await server.executeLifecycleHook(event: .preToolUse, toolName: name)
            XCTAssertEqual(environment.hookRequests.last?.restrictions?.sideEffectLevel, expected)
        }
        _ = await server.executeLifecycleHook(event: .preToolUse, toolName: "unknown_tool")
        XCTAssertNil(environment.hookRequests.last?.restrictions?.sideEffectLevel)
        _ = await server.executeLifecycleHook(
            event: .preToolUse, toolName: "unknown_tool",
            restrictions: HookCommandRestrictions(sideEffectLevel: "workspace_write")
        )
        XCTAssertEqual(environment.hookRequests.last?.restrictions?.sideEffectLevel, "workspace_write")
    }

    func testRestrictedCallbackUsesAnnotationsInsteadOfDisplayClassification() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("burin-annotated-guard-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let delegate = ApprovingNativePermissionDelegate()
        let context = AgentContext(projectRoot: root.path, task: "restricted annotated tool")
        context.hostCallbacks = HostCallbackRegistry()
        let server = HarnHostServer(
            context: context, environment: MinimalAgentEnvironment(projectRoot: root.path), delegate: delegate,
            pipelineBridge: HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        )
        server.updateRuntimeToolGuard(params: .object([
            "mode": .string("restricted"), "allowed_write_paths": .array([.string("allowed.txt")]),
            "deny_message": .string("outside task write set")
        ]))
        // The presentation fallback has no knowledge of this dynamically annotated tool.
        XCTAssertEqual(ToolPresentation.info(for: "custom_writer").displayLabel, "custom_writer")

        func answer(name: String, arguments: [String: ACPValue], annotations: ACPValue?) async -> ACPValue {
            var metadata: [String: ACPValue] = ["toolName": .string(name)]
            if let annotations { metadata["toolAnnotations"] = annotations }
            return await server.handleSessionRequestPermission(params: .object([
                "toolCall": .object([
                    "toolCallId": .string(UUID().uuidString), "title": .string(name),
                    "rawInput": .object(arguments),
                    "_meta": .object(["harn": .object(metadata)])
                ]),
                "options": .array([
                    .object(["optionId": .string("allow_once"), "kind": .string("allow_once"), "name": .string("Allow")]),
                    .object(["optionId": .string("reject"), "kind": .string("reject_once"), "name": .string("Reject")])
                ])
            ]))
        }
        let write = annotations("edit", "workspace_write")
        let allowedArguments: [String: ACPValue] = ["path": .string("allowed.txt")]
        let untrusted = await answer(name: "custom_writer", arguments: allowedArguments, annotations: write)
        let evaluation = try XCTUnwrap(PermissionPolicyStore(projectRoot: root.path).evaluation(for: PermissionApprovalRequest(
            toolName: "custom_writer", rawArguments: allowedArguments, toolAnnotations: write
        )))
        XCTAssertEqual(evaluation.action, .deny)
        XCTAssertEqual(evaluation.ruleID, "workspace-untrusted-read-only")
        XCTAssertEqual(untrusted.objectValue?["outcome"]?.objectValue?["optionId"]?.stringValue, "reject")
        XCTAssertEqual(untrusted.objectValue?["reason"]?.stringValue, evaluation.reason)
        let trust = WorkspaceTrustStore.shared
        addTeardownBlock { XCTAssertTrue(trust.forget(projectRoot: root.path)) }
        _ = try XCTUnwrap(trust.setTrustLevel(.trusted, forProjectRoot: root.path))
        XCTAssertEqual(trust.trustLevel(forProjectRoot: root.path), .trusted)
        let denied = await answer(name: "custom_writer", arguments: ["path": .string("other.txt")], annotations: write)
        XCTAssertEqual(denied.objectValue?["outcome"]?.objectValue?["optionId"]?.stringValue, "reject")
        XCTAssertEqual(denied.objectValue?["reason"]?.stringValue, "outside task write set")
        let allowed = await answer(name: "custom_writer", arguments: ["path": .string("allowed.txt")], annotations: write)
        XCTAssertEqual(allowed.objectValue?["outcome"]?.objectValue?["optionId"]?.stringValue, "allow_once")
        for name in ["custom_writer", "edit"] {
            let read = await answer(name: name, arguments: ["path": .string("other.txt")], annotations: annotations("read", "read_only"))
            XCTAssertEqual(read.objectValue?["outcome"]?.objectValue?["optionId"]?.stringValue, "allow_once")
        }
        let known = await answer(name: "edit", arguments: ["path": .string("other.txt")], annotations: nil)
        XCTAssertEqual(known.objectValue?["outcome"]?.objectValue?["optionId"]?.stringValue, "reject")
        let malformedCases: [ACPValue?] = [nil, .null, .object(["kind": .string("edit")]), annotations("edit", "invented")]
        for malformed in malformedCases {
            let unknown = await answer(name: "custom_writer", arguments: ["path": .string("other.txt")], annotations: malformed)
            XCTAssertEqual(unknown.objectValue?["outcome"]?.objectValue?["optionId"]?.stringValue, "reject")
            XCTAssertEqual(unknown.objectValue?["reason"]?.stringValue, "This tool's workspace access could not be verified for this task.")
        }
        let invalidTargets: [[String: ACPValue]] = [
            [:], ["path": .string("")], ["path": .string(" \n")], ["path": .null],
            ["path": .array([])], ["path": .array([.string("allowed.txt"), .int(1)])]
        ]
        for arguments in invalidTargets {
            let refused = await answer(name: "custom_writer", arguments: arguments, annotations: write)
            XCTAssertEqual(refused.objectValue?["outcome"]?.objectValue?["optionId"]?.stringValue, "reject")
            XCTAssertEqual(refused.objectValue?["reason"]?.stringValue, "This tool's workspace access could not be verified for this task.")
        }
        let multi = annotations("edit", "workspace_write", paths: ["path", "destination"])
        let inside = await answer(name: "custom_writer", arguments: ["path": .array([.string("allowed.txt"), .string("./allowed.txt")])], annotations: multi)
        XCTAssertEqual(inside.objectValue?["outcome"]?.objectValue?["optionId"]?.stringValue, "allow_once")
        for name in ["custom_writer", "move_symbol"] {
            let targetKey = name == "move_symbol" ? "to_path" : "destination"
            let arguments: [String: ACPValue] = ["path": .string("allowed.txt"), targetKey: .string("other.txt")]
            let outside = await answer(name: name, arguments: arguments, annotations: name == "move_symbol" ? nil : multi)
            XCTAssertEqual(outside.objectValue?["outcome"]?.objectValue?["optionId"]?.stringValue, "reject")
            XCTAssertEqual(outside.objectValue?["reason"]?.stringValue, "outside task write set")
        }
    }

    private func annotations(_ kind: String, _ effect: String, paths: [String] = ["path"]) -> ACPValue {
        .object([
            "kind": .string(kind), "side_effect_level": .string(effect),
            "arg_schema": .object(["path_params": .array(paths.map(ACPValue.string))])
        ])
    }

    /// A call Harn held only on folder trust is a question about the folder.
    /// A host with a person asks it and carries on; a host without one refuses
    /// in plain words. Neither the per-call approver nor the untrusted deny
    /// the host would replay may answer it.
    func testAFolderTrustHoldAsksAboutTheFolderNotTheCall() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("burin-trust-ask-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let params: ACPValue = .object([
            "sessionId": .string("trust-ask"),
            "toolCall": .object([
                "toolCallId": .string("call"), "title": .string("edit"),
                "rawInput": .object(["path": .string("README.md")]),
                "_meta": .object(["harn": .object([
                    "toolName": .string("edit"),
                    "policyDecision": .object([
                        "action": .string("ask"),
                        "required_approval": .object(["metadata": .object(["authority": .string("workspace_trust")])])
                    ])
                ])])
            ]),
            "options": .array([
                .object(["optionId": .string("allow_once"), "kind": .string("allow_once"), "name": .string("Allow")]),
                .object(["optionId": .string("reject"), "kind": .string("reject_once"), "name": .string("Reject")])
            ])
        ])
        func answer(_ delegate: AgentDelegate) async -> ACPValue {
            let context = AgentContext(projectRoot: root.path, task: "trust ask")
            context.hostCallbacks = HostCallbackRegistry()
            let server = HarnHostServer(
                context: context,
                environment: MinimalAgentEnvironment(projectRoot: root.path),
                delegate: delegate,
                pipelineBridge: HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
            )
            return await server.handleSessionRequestPermission(params: params)
        }

        let trusted = await answer(TrustingNativePermissionDelegate())
        XCTAssertEqual(trusted.objectValue?["outcome"]?.objectValue?["optionId"]?.stringValue, "allow_once")

        let headless = await answer(ApprovingNativePermissionDelegate())
        XCTAssertEqual(headless.objectValue?["outcome"]?.objectValue?["optionId"]?.stringValue, "reject")
        XCTAssertEqual(headless.objectValue?["reason"]?.stringValue, PermissionPolicyStore.untrustedFolderRefusal)
    }

    func testCanonicalCallbackRefusesAnnotatedExternalPathBeforeAnApprovingDelegate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("burin-native-permission-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let delegate = ApprovingNativePermissionDelegate()
        let context = AgentContext(projectRoot: root.path, task: "permission contract")
        context.hostCallbacks = HostCallbackRegistry()
        let server = HarnHostServer(
            context: context,
            environment: MinimalAgentEnvironment(projectRoot: root.path),
            delegate: delegate,
            pipelineBridge: HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        )

        func callback(_ path: String) -> ACPValue {
            .object([
                "sessionId": .string("permission-contract"),
                "toolCall": .object([
                    "toolCallId": .string("call"), "title": .string("custom_reader"),
                    "rawInput": .object(["resource": .string(path)]),
                    "_meta": .object(["harn": .object([
                        "toolName": .string("custom_reader"),
                        "toolAnnotations": .object([
                            "kind": .string("read"), "side_effect_level": .string("read_only"),
                            "arg_schema": .object(["path_params": .array([.string("resource")])])
                        ])
                    ])])
                ]),
                "options": .array([
                    .object(["optionId": .string("allow_once"), "kind": .string("allow_once"), "name": .string("Allow")]),
                    .object(["optionId": .string("reject"), "kind": .string("reject_once"), "name": .string("Reject")])
                ])
            ])
        }

        let inside = await server.handleSessionRequestPermission(params: callback("allowed.txt"))
        XCTAssertEqual(inside.objectValue?["outcome"]?.objectValue?["optionId"]?.stringValue, "allow_once")
        XCTAssertEqual(inside.objectValue?["reason"]?.stringValue, "delegate approved")

        let outside = await server.handleSessionRequestPermission(params: callback(root.deletingLastPathComponent().appendingPathComponent("outside.txt").path))
        XCTAssertEqual(outside.objectValue?["outcome"]?.objectValue?["optionId"]?.stringValue, "reject")
        XCTAssertTrue(outside.objectValue?["reason"]?.stringValue?.contains("workspace") == true)
    }
}

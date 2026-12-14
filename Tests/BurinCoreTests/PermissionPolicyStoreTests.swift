import XCTest

@testable import BurinCore

final class PermissionPolicyStoreTests: XCTestCase {
    func testDeleteReportsTheRuleActuallyRemovedByTheSharedStore() throws {
        let fixture = try makeTempFixture()
        let store = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .trusted
        )
        let rule = try store.remember(
            request: PermissionApprovalRequest(toolName: "read", rawArguments: [:]),
            action: .ask,
            layer: .user
        )
        XCTAssertTrue(try store.deleteRule(id: rule.id, layer: .user))
        XCTAssertFalse(try store.deleteRule(id: rule.id, layer: .user))
        XCTAssertFalse(try store.storedRules(layer: .user).contains { $0.id == rule.id })
    }

    func testDeleteRefusesAnUntrustedWorkspaceWithoutChangingItsPolicy() throws {
        let fixture = try makeTempFixture()
        let store = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .untrusted
        )
        let path = store.policyPath(for: .workspace)
        let before = Data(#"{"version":1,"rules":[{"id":"retained","action":"deny","match":{"tool":"edit"}}]}"#.utf8)
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try before.write(to: URL(fileURLWithPath: path))
        XCTAssertThrowsError(try store.deleteRule(id: "retained", layer: .workspace)) { error in
            XCTAssertEqual(error as? PermissionPolicyError, .workspaceUntrusted)
        }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), before)
    }

    func testWorkspaceAllowRulesAreExcludedFromEffectivePolicy() throws {
        let fixture = try makeTempFixture()
        let userPolicyPath = fixture.userPolicyPath
        let workspacePolicyPath = PermissionPolicyStore.workspacePolicyPath(projectRoot: fixture.projectRoot)
        try FileManager.default.createDirectory(
            atPath: (userPolicyPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            atPath: (workspacePolicyPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try """
        {"version":1,"rules":[{"id":"user-allow","action":"allow","match":{"tool":"edit"}}]}
        """.write(toFile: userPolicyPath, atomically: true, encoding: .utf8)
        try """
        {"version":1,"rules":[
          {"id":"workspace-allow","action":"allow","match":{"tool":"edit"}},
          {"id":"workspace-ask","action":"ask","match":{"tool":"run"}},
          {"id":"workspace-deny","action":"deny","match":{"tool":"web_fetch"}}
        ],
        "auto_approve":["edit"],
        "write_path_allowlist":["**/*"],
        "allow_sensitive_paths":true,
        "repeat_action":"allow",
        "repeat_limit":1}
        """.write(toFile: workspacePolicyPath, atomically: true, encoding: .utf8)

        let policy = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .trusted
        ).effectiveApprovalPolicy(mode: .auto).asDict
        let ruleIDs = Set((policy?["rules"]?.asList ?? []).compactMap { $0.asDict?["id"]?.asString })

        XCTAssertTrue(ruleIDs.contains("user-allow"))
        XCTAssertTrue(ruleIDs.contains("workspace-ask"))
        XCTAssertTrue(ruleIDs.contains("workspace-deny"))
        XCTAssertFalse(ruleIDs.contains("workspace-allow"))
        XCTAssertNil(policy?["auto_approve"])
        XCTAssertNil(policy?["write_path_allowlist"])
        XCTAssertFalse(policy?["allow_sensitive_paths"]?.asBool ?? false)
        XCTAssertNil(policy?["repeat_action"])
        XCTAssertNil(policy?["repeat_limit"])
    }

    func testWorkspaceAllowRuleDoesNotAutoGrantFutureRequest() throws {
        let fixture = try makeTempFixture()
        let policyPath = PermissionPolicyStore.workspacePolicyPath(projectRoot: fixture.projectRoot)
        try FileManager.default.createDirectory(
            atPath: (policyPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try """
        {"version":1,"rules":[{"id":"workspace-allow","action":"allow","match":{"tool":"edit"}}]}
        """.write(toFile: policyPath, atomically: true, encoding: .utf8)

        let store = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .trusted
        )
        let request = PermissionApprovalRequest(toolName: "edit", rawArguments: [:])

        XCTAssertNil(store.decision(for: request))
    }

    func testWorkspaceDenyRuleStillDeniesFutureRequest() throws {
        let fixture = try makeTempFixture()
        let policyPath = PermissionPolicyStore.workspacePolicyPath(projectRoot: fixture.projectRoot)
        try FileManager.default.createDirectory(
            atPath: (policyPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try """
        {"version":1,"rules":[{"id":"workspace-deny","action":"deny","match":{"tool":"edit"}}]}
        """.write(toFile: policyPath, atomically: true, encoding: .utf8)

        let store = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .trusted
        )
        let request = PermissionApprovalRequest(toolName: "edit", rawArguments: [:])

        XCTAssertEqual(store.decision(for: request)?.approved, false)
    }

    func testUntrustedWorkspaceIgnoresWorkspacePolicyAndDeniesSideEffects() throws {
        let fixture = try makeTempFixture()
        let policyPath = PermissionPolicyStore.workspacePolicyPath(projectRoot: fixture.projectRoot)
        try FileManager.default.createDirectory(
            atPath: (policyPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try """
        {"version":1,"rules":[{"id":"workspace-deny","action":"deny","match":{"tool":"read_file"}}]}
        """.write(toFile: policyPath, atomically: true, encoding: .utf8)

        let store = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .untrusted
        )
        let readRequest = PermissionApprovalRequest(toolName: "read_file", rawArguments: [:])
        let writeRequest = PermissionApprovalRequest(
            toolName: "edit",
            rawArguments: ["path": .string("Sources/App.swift")],
            policyDecision: [
                "context": .object([
                    "tool_name": .string("edit"),
                    "side_effect": .string("workspace_write")
                ])
            ]
        )

        XCTAssertNil(store.decision(for: readRequest))
        XCTAssertEqual(store.decision(for: writeRequest)?.approved, false)
    }

    func testUntrustedWorkspaceRejectsWorkspacePolicyMemory() throws {
        let fixture = try makeTempFixture()
        let store = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .untrusted
        )
        let request = PermissionApprovalRequest(toolName: "edit", rawArguments: [:])

        XCTAssertThrowsError(try store.remember(request: request, action: .deny)) { error in
            XCTAssertEqual(error as? PermissionPolicyError, .workspaceUntrusted)
        }
    }

    func testRememberRejectsWorkspaceAllowRules() throws {
        let fixture = try makeTempFixture()
        let store = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .trusted
        )
        let request = PermissionApprovalRequest(toolName: "edit", rawArguments: [:])

        XCTAssertThrowsError(try store.remember(request: request, action: .allow)) { error in
            XCTAssertEqual(error as? PermissionPolicyError, .workspaceAllowUnsupported)
        }
    }

    func testRememberedAllowDecisionAutoGrantsMatchingFutureRequest() throws {
        let fixture = try makeTempFixture()
        let store = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .trusted
        )
        let request = PermissionApprovalRequest(
            toolName: "edit",
            rawArguments: ["path": .string("Sources/App.swift")],
            policyDecision: [
                "context": .object([
                    "tool_name": .string("edit"),
                    "tool_kind": .string("edit"),
                    "side_effect": .string("workspace_write"),
                    "paths": .array([.object(["workspace_path": .string("Sources/App.swift")])])
                ])
            ]
        )

        try store.remember(request: request, action: .allow, layer: .user)

        XCTAssertEqual(store.decision(for: request)?.approved, true)
    }

    func testRememberReplacementPreservesExistingCreationTimestamp() throws {
        let fixture = try makeTempFixture()
        let store = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .trusted
        )
        let request = PermissionApprovalRequest(toolName: "read", rawArguments: [:])
        let proposed = try store.remember(request: request, action: .ask, layer: .user)
        try FileManager.default.createDirectory(
            atPath: (fixture.userPolicyPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try """
        {"version":1,"rules":[{"id":"\(proposed.id)","action":"ask","match":{"tool":"read"},"created_at":"2026-08-25T00:00:00Z"}]}
        """.write(toFile: fixture.userPolicyPath, atomically: true, encoding: .utf8)

        let replaced = try store.remember(request: request, action: .ask, layer: .user)

        XCTAssertEqual(replaced.createdAt, "2026-08-25T00:00:00Z")
        let object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: fixture.userPolicyPath)))
                as? [String: Any]
        )
        let rules = try XCTUnwrap(object["rules"] as? [[String: Any]])
        XCTAssertEqual(rules.first?["created_at"] as? String, "2026-08-25T00:00:00Z")
    }

    func testRememberedProcessExecRuleScopesEnvMode() throws {
        let fixture = try makeTempFixture()
        let store = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .trusted
        )
        let approvedRequest = processExecRequest(envMode: "patch")
        let replaceRequest = processExecRequest(envMode: "replace")

        let rule = try store.remember(request: approvedRequest, action: .allow, layer: .user)

        XCTAssertEqual(rule.match.fields["env_mode"], .list([.string("patch")]))
        XCTAssertEqual(store.decision(for: approvedRequest)?.approved, true)
        XCTAssertNil(store.decision(for: replaceRequest))
        XCTAssertTrue(approvedRequest.scopeDetails.contains("Environment: patch"))
    }

    func testLegacyProcessExecAllowRuleDoesNotAutoGrantSensitiveEnvModes() throws {
        let fixture = try makeTempFixture()
        let policyPath = fixture.userPolicyPath
        try FileManager.default.createDirectory(
            atPath: (policyPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try """
        {
          "version": 1,
          "rules": [{
            "id": "legacy-process",
            "action": "allow",
            "match": {"tool": "process.exec", "command": "swift test", "mode": "argv"}
          }]
        }
        """.write(toFile: policyPath, atomically: true, encoding: .utf8)
        let store = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .trusted
        )

        XCTAssertEqual(
            store.decision(for: processExecRequest(envMode: "inherit_clean"))?.approved,
            true
        )
        XCTAssertNil(store.decision(for: processExecRequest(envMode: "patch")))
        XCTAssertNil(
            store.decision(
                for: processExecRequest(
                    envMode: "patch",
                    policyEnvMode: "inherit_clean"
                )
            )
        )
        XCTAssertNil(store.decision(for: processExecRequest(envMode: "replace")))
    }

    func testManagedWorkspacePolicyRejectsLocalEdits() throws {
        let fixture = try makeTempFixture()
        let path = PermissionPolicyStore.workspacePolicyPath(projectRoot: fixture.projectRoot)
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try #"{"version":1,"managed":true,"rules":[]}"#.write(toFile: path, atomically: true, encoding: .utf8)

        let request = PermissionApprovalRequest(
            toolName: "run",
            rawArguments: ["command": .string("swift test")]
        )

        XCTAssertThrowsError(
            try PermissionPolicyStore(
                projectRoot: fixture.projectRoot,
                userPolicyPath: fixture.userPolicyPath,
                workspaceTrust: .trusted
            )
                .remember(request: request, action: .deny)
        )
    }

    func testRememberedMCPToolRuleMatchesHarnContext() throws {
        let fixture = try makeTempFixture()
        let store = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .trusted
        )
        let request = PermissionApprovalRequest(
            toolName: "mcp.github.issue.view",
            rawArguments: ["issue": .int(682)],
            policyDecision: [
                "context": .object([
                    "tool_name": .string("mcp.github.issue.view"),
                    "mcp_server": .string("github"),
                    "mcp_tool": .string("issue.view")
                ])
            ]
        )

        try store.remember(request: request, action: .allow, layer: .user)

        XCTAssertEqual(store.decision(for: request)?.approved, true)
    }

    func testReadOnlyCompositionChildCanUseExistingReadPolicy() throws {
        let fixture = try makeTempFixture()
        let policyPath = fixture.userPolicyPath
        try FileManager.default.createDirectory(
            atPath: (policyPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try """
        {"version":1,"rules":[{"id":"allow-read-only","action":"allow","match":{"side_effect":"read_only"}}]}
        """.write(toFile: policyPath, atomically: true, encoding: .utf8)

        let request = PermissionApprovalRequest(
            toolName: "code_bundle",
            rawArguments: ["path": .string("README.md")],
            policyDecision: [
                "context": .object([
                    "source_kind": .string("composition_child_call"),
                    "tool_name": .string("read_file"),
                    "tool_kind": .string("read"),
                    "requested_side_effect_level": .string("read_only"),
                    "paths": .array([.object(["workspace_path": .string("README.md")])]),
                    "policy_context": .object([
                        "disposition": .string("allowed"),
                        "ceiling": .string("read_only")
                    ])
                ])
            ],
            toolAnnotations: .object([
                "kind": .string("read"),
                "side_effect_level": .string("read_only"),
                "arg_schema": .object(["path_params": .array([.string("path")])])
            ])
        )

        let store = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .trusted
        )
        XCTAssertEqual(store.decision(for: request)?.approved, true)
        XCTAssertTrue(request.displaySummary.contains("Composition child read_file"))
        XCTAssertTrue(request.scopeDetails.contains("Composition binding: read-only allowed under read_only ceiling"))
    }

    func testCompositionChildAskRuleUsesChildWriteScope() throws {
        let fixture = try makeTempFixture()
        let store = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .trusted
        )
        let request = compositionRequest(
            path: "Sources/App.swift",
            sideEffect: "workspace_write",
            toolName: "edit",
            toolKind: "edit"
        )

        let rule = try store.remember(request: request, action: .ask, layer: .user)

        XCTAssertEqual(rule.match.fields["tool"], .string("edit"))
        XCTAssertEqual(rule.match.fields["path"], .string("Sources/App.swift"))
        XCTAssertEqual(rule.match.fields["side_effect"], .string("workspace_write"))
        XCTAssertTrue(request.scopeDetails.contains("Composition binding: approval-gated under read_only ceiling"))
    }

    func testCompositionChildNetworkCanUseExistingDenyPolicy() throws {
        let fixture = try makeTempFixture()
        let policyPath = PermissionPolicyStore.workspacePolicyPath(projectRoot: fixture.projectRoot)
        try FileManager.default.createDirectory(
            atPath: (policyPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try """
        {"version":1,"rules":[{"id":"deny-network","action":"deny","match":{"side_effect":"network"}}]}
        """.write(toFile: policyPath, atomically: true, encoding: .utf8)
        let request = PermissionApprovalRequest(
            toolName: "code_bundle",
            rawArguments: ["url": .string("https://api.example.com/data")],
            policyDecision: [
                "context": .object([
                    "source_kind": .string("composition_child_call"),
                    "tool_name": .string("web_fetch"),
                    "tool_kind": .string("fetch"),
                    "requested_side_effect_level": .string("network"),
                    "policy_context": .object([
                        "disposition": .string("denied"),
                        "ceiling": .string("read_only")
                    ])
                ])
            ]
        )

        let store = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .trusted
        )
        XCTAssertEqual(store.decision(for: request)?.approved, false)
        XCTAssertTrue(request.scopeDetails.contains("Composition binding: denied under read_only ceiling"))
        XCTAssertTrue(request.scopeDetails.contains("URL: https://api.example.com/data"))
    }

    func testDeniedUnknownCompositionBindingShowsDeniedScope() {
        let request = PermissionApprovalRequest(
            toolName: "code_bundle",
            rawArguments: [:],
            policyDecision: [
                "context": .object([
                    "source_kind": .string("composition_child_call"),
                    "tool_name": .string("unknown_binding"),
                    "policy_context": .object([
                        "disposition": .string("denied"),
                        "ceiling": .string("read_only")
                    ])
                ])
            ]
        )

        XCTAssertTrue(request.displaySummary.contains("(denied)"))
        XCTAssertTrue(request.scopeDetails.contains("Composition binding: denied under read_only ceiling"))
        XCTAssertTrue(request.scopeDetails.contains("Tool: unknown_binding"))
    }

    func testRememberedCompositionApprovalStaysScopedToChildPathAndSideEffect() throws {
        let fixture = try makeTempFixture()
        let store = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .trusted
        )
        let approvedRequest = compositionRequest(path: "Sources/App.swift", sideEffect: "read_only")
        let differentPath = compositionRequest(path: "Sources/Other.swift", sideEffect: "read_only")
        let differentSideEffect = compositionRequest(path: "Sources/App.swift", sideEffect: "network")

        try store.remember(request: approvedRequest, action: .allow, layer: .user)

        XCTAssertEqual(store.decision(for: approvedRequest)?.approved, true)
        XCTAssertNil(store.decision(for: differentPath))
        XCTAssertNil(store.decision(for: differentSideEffect))
    }

    func testPluralMCPContextFieldsScopeApprovalMemory() throws {
        let fixture = try makeTempFixture()
        let store = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .trusted
        )
        let request = PermissionApprovalRequest(
            toolName: "mcp.github.issue.view",
            rawArguments: ["issue": .int(746)],
            policyDecision: [
                "context": .object([
                    "tool_name": .string("mcp.github.issue.view"),
                    "mcp_servers": .array([.string("github")]),
                    "mcp_tools": .array([.string("issue.view")])
                ])
            ]
        )
        let futureRequest = PermissionApprovalRequest(
            toolName: "mcp.github.issue.view",
            rawArguments: ["issue": .int(746)]
        )

        try store.remember(request: request, action: .allow, layer: .user)

        XCTAssertEqual(store.decision(for: futureRequest)?.approved, true)
    }

}

extension PermissionPolicyStoreTests {
    private func makeTempFixture() throws -> (projectRoot: String, userPolicyPath: String) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-permission-policy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("workspace"), withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return (
            projectRoot: url.appendingPathComponent("workspace", isDirectory: true).path,
            userPolicyPath: url.appendingPathComponent("home/.burin/permission-policy.json").path
        )
    }

    private func compositionRequest(
        path: String,
        sideEffect: String,
        toolName: String = "read_file",
        toolKind: String = "read"
    ) -> PermissionApprovalRequest {
        PermissionApprovalRequest(
            toolName: "code_bundle",
            rawArguments: ["path": .string(path)],
            policyDecision: [
                "context": .object([
                    "source_kind": .string("composition_child_call"),
                    "tool_name": .string(toolName),
                    "tool_kind": .string(toolKind),
                    "requested_side_effect_level": .string(sideEffect),
                    "paths": .array([.object(["workspace_path": .string(path)])]),
                    "policy_context": .object([
                        "disposition": .string(sideEffect == "read_only" ? "allowed" : "gated"),
                        "ceiling": .string("read_only")
                    ])
                ])
            ],
            toolAnnotations: .object([
                "kind": .string(toolKind),
                "side_effect_level": .string(sideEffect),
                "arg_schema": .object(["path_params": .array([.string("path")])])
            ])
        )
    }

    private func processExecRequest(
        envMode: String,
        policyEnvMode: String? = nil
    ) -> PermissionApprovalRequest {
        var context: [String: ACPValue] = [
            "tool_name": .string("process.exec"),
            "tool_kind": .string("execute"),
            "side_effect": .string("process_exec"),
            "mode": .string("argv"),
            "command": .string("swift test")
        ]
        if let policyEnvMode {
            context["env_mode"] = .string(policyEnvMode)
        }
        return PermissionApprovalRequest(
            toolName: "process.exec",
            rawArguments: [
                "mode": .string("argv"),
                "argv": .array([.string("swift"), .string("test")]),
                "env_mode": .string(envMode)
            ],
            policyDecision: [
                "context": .object(context)
            ]
        )
    }
}

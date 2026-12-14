//
//  PermissionPolicyApprovalMemoryLiteralTests.swift
//  BurinCoreTests
//
//  Approval-memory rules are captured verbatim from one concrete user
//  approval, so their identity fields (command / mcp_server / mcp_tool /
//  method / capability) must match by EXACT string equality. A literal `*`
//  the user typed in a globby command (e.g. `git diff HEAD~*`) must NOT be
//  re-interpreted as a glob wildcard, which would silently auto-approve
//  arbitrary commands sharing the prefix/suffix (a permission-gate bypass).
//

import XCTest
@testable import BurinCore

final class PermissionPolicyApprovalMemoryLiteralTests: XCTestCase {

    func testPortablePathMemoryRoundTripsWithoutBecomingAnIDEGlob() throws {
        let fixture = try makeTempFixture()
        let policyURL = URL(fileURLWithPath: fixture.userPolicyPath)
        try FileManager.default.createDirectory(
            at: policyURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let family = "sha256:" + String(repeating: "a", count: 64)
        let portableRule: [String: Any] = [
            "id": "portable-path",
            "action": "allow",
            "match": ["tool": "fs_write", "path": "src/report[2024]*.md"],
            "source": "burin-approval-memory",
            "approval_memory_family": family
        ]
        let seed: [String: Any] = ["version": 1, "rules": [portableRule]]
        try JSONSerialization.data(withJSONObject: seed).write(to: policyURL)
        let store = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .trusted
        )
        XCTAssertEqual(try store.storedRules(layer: .user).first?.approvalMemoryFamily, family)
        let forged = PermissionApprovalRequest(
            toolName: "fs_write",
            rawArguments: ["path": .string("src/report2A.md")],
            policyDecision: ["context": .object([
                "tool_name": .string("fs_write"),
                "path": .string("src/report2A.md")
            ])]
        )
        XCTAssertEqual(PermissionRequestContext(request: forged).paths, ["src/report2A.md"])
        XCTAssertNil(store.rememberedDecision(for: forged))
        XCTAssertFalse(
            store.harnApprovalPolicy(mode: .prompt).asDict?["rules"]?.asList?.contains {
                $0.asDict?["id"] == .string("portable-path")
            } ?? false
        )
        try store.remember(request: processExecRequest(command: "echo safe"), action: .allow, layer: .user)
        let rewritten = try JSONSerialization.jsonObject(with: Data(contentsOf: policyURL)) as? [String: Any]
        let rules = try XCTUnwrap(rewritten?["rules"] as? [[String: Any]])
        XCTAssertEqual(rules.first { $0["id"] as? String == "portable-path" }?["approval_memory_family"] as? String, family)
    }

    func testPortablePathMemoryRejectsTraversalAndForgedSource() throws {
        let fixture = try makeTempFixture()
        let policyURL = URL(fileURLWithPath: fixture.userPolicyPath)
        try FileManager.default.createDirectory(
            at: policyURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let store = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .trusted
        )
        for (path, source) in [
            ("../outside", "burin-approval-memory"),
            ("src/../../outside", "burin-approval-memory"),
            ("/absolute/outside", "burin-approval-memory"),
            ("src/file", "user-authored")
        ] {
            let seed: [String: Any] = [
                "version": 1,
                "rules": [[
                    "id": "forged", "action": "allow",
                    "match": ["tool": "fs_write", "path": path],
                    "source": source,
                    "approval_memory_family": "sha256:" + String(repeating: "a", count: 64)
                ]]
            ]
            try JSONSerialization.data(withJSONObject: seed).write(to: policyURL)
            XCTAssertThrowsError(try store.storedRules(layer: .user), "accepted \(path) / \(source)")
        }
    }

    func testRememberedGlobbyCommandDoesNotAutoApproveArbitraryCommand() throws {
        let fixture = try makeTempFixture()
        let store = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .trusted
        )

        // User approves the literal globby command and picks always-allow.
        let approvedRequest = processExecRequest(command: "git diff HEAD~*")
        let rememberedRule = try store.remember(request: approvedRequest, action: .allow, layer: .user)

        // The exact same command is still auto-approved.
        XCTAssertEqual(store.decision(for: approvedRequest)?.approved, true)
        XCTAssertEqual(store.rememberedDecision(for: approvedRequest)?.approved, true)

        // A malicious command that the OLD glob (`[^/]*`) would have matched
        // must now require a fresh prompt (decision == nil).
        let exploit = processExecRequest(command: "git diff HEAD~5; rm -rf .")
        XCTAssertNil(store.decision(for: exploit))
        XCTAssertNil(store.rememberedDecision(for: exploit))

        let persistedRules = store.effectiveApprovalPolicy(mode: .prompt).asDict?["rules"]?.asList ?? []
        XCTAssertTrue(persistedRules.contains { $0.asDict?["id"] == .string(rememberedRule.id) })
        let wireRules = store.harnApprovalPolicy(mode: .prompt).asDict?["rules"]?.asList ?? []
        XCTAssertTrue(
            wireRules.contains { $0.asDict?["id"] == .string(rememberedRule.id) },
            "Harn evaluates the captured invocation directly"
        )
        XCTAssertTrue(
            wireRules.contains { $0.asDict?["id"] == .string("mode-prompt-all") },
            "Harn still owns the authored and mode policy"
        )
    }

    func testRememberedTrailingStarCommandDoesNotAutoApproveSuffixInjection() throws {
        let fixture = try makeTempFixture()
        let store = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .trusted
        )

        let approvedRequest = processExecRequest(command: "npm run test-*")
        try store.remember(request: approvedRequest, action: .allow, layer: .user)

        XCTAssertEqual(store.decision(for: approvedRequest)?.approved, true)
        XCTAssertNil(
            store.decision(for: processExecRequest(command: "npm run test-; rm -rf ~"))
        )
    }

    func testRememberedDoubleStarCommandDoesNotAutoApproveSlashCrossingInjection() throws {
        let fixture = try makeTempFixture()
        let store = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .trusted
        )

        // `**` previously expanded to `.*`, which even crosses `/`.
        let approvedRequest = processExecRequest(command: "cp dist/**")
        try store.remember(request: approvedRequest, action: .allow, layer: .user)

        XCTAssertEqual(store.decision(for: approvedRequest)?.approved, true)
        XCTAssertNil(
            store.decision(for: processExecRequest(command: "cp dist/x; rm -rf /"))
        )
    }

    func testRememberedLiteralCommandStillAutoApprovesIdenticalCommand() throws {
        // Regression guard: the exact-match path must not break the common
        // case of a plain remembered command auto-approving itself.
        let fixture = try makeTempFixture()
        let store = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .trusted
        )

        let request = processExecRequest(command: "swift test")
        try store.remember(request: request, action: .allow, layer: .user)

        XCTAssertEqual(store.decision(for: request)?.approved, true)
        XCTAssertEqual(store.rememberedDecision(for: request)?.approved, true)
        XCTAssertNil(store.decision(for: processExecRequest(command: "swift build")))
        let wireRules = store.harnApprovalPolicy(mode: .prompt).asDict?["rules"]?.asList ?? []
        XCTAssertFalse(
            wireRules.contains { $0.asDict?["match"]?.asDict?["command"] == .string("swift test") },
            "Harn's command-fragment matcher would broaden even a pattern without a glob"
        )
    }

    func testHandAuthoredPromptModeWildcardStillGlobs() throws {
        // The mode-prompt-all rule (source != burin-approval-memory) uses
        // tool:"*" and must keep its glob semantics: prompt mode still asks
        // for every tool. This proves the fix is scoped to approval memory.
        let fixture = try makeTempFixture()
        let store = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .trusted
        )
        let policy = store.effectiveApprovalPolicy(mode: .prompt).asDict
        let rules = policy?["rules"]?.asList ?? []
        XCTAssertTrue(
            rules.contains { rule in
                rule.asDict?["id"] == .string("mode-prompt-all")
                    && rule.asDict?["match"]?.asDict?["tool"] == .string("*")
            }
        )
    }

    func testHostDoesNotReevaluateAnAuthoredAllowAfterHarnAsked() throws {
        let fixture = try makeTempFixture()
        let policyURL = URL(fileURLWithPath: fixture.userPolicyPath)
        try FileManager.default.createDirectory(
            at: policyURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data(#"{"version":1,"rules":[{"id":"authored-allow","action":"allow","match":{"tool":"process.exec","command":"git diff"}}]}"#.utf8)
            .write(to: policyURL)
        let store = PermissionPolicyStore(
            projectRoot: fixture.projectRoot,
            userPolicyPath: fixture.userPolicyPath,
            workspaceTrust: .trusted
        )
        let request = processExecRequest(command: "git diff")

        XCTAssertEqual(store.decision(for: request)?.approved, true)
        XCTAssertNil(store.rememberedDecision(for: request))
        let wireRules = store.harnApprovalPolicy(mode: .auto).asDict?["rules"]?.asList ?? []
        XCTAssertTrue(wireRules.contains { $0.asDict?["id"] == .string("authored-allow") })
    }

    private func makeTempFixture() throws -> (projectRoot: String, userPolicyPath: String) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-approval-memory-literal-\(UUID().uuidString)", isDirectory: true)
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

    private func processExecRequest(command: String) -> PermissionApprovalRequest {
        PermissionApprovalRequest(
            toolName: "process.exec",
            rawArguments: [
                "mode": .string("shell"),
                "command": .string(command)
            ],
            policyDecision: [
                "context": .object([
                    "tool_name": .string("process.exec"),
                    "tool_kind": .string("execute"),
                    "side_effect": .string("process_exec"),
                    "mode": .string("shell"),
                    "command": .string(command)
                ])
            ]
        )
    }
}

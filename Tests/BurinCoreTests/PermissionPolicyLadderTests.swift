//
//  PermissionPolicyLadderTests.swift
//  BurinCoreTests
//
//  bc#6485. The untrusted-workspace guard and the prompt-writes mode rule are
//  built from "the mutating half of Harn's side-effect ladder". That list used
//  to be three string literals, so `desktop_control` — which joined the ladder
//  later — was silently absent, and an untrusted workspace did not gate
//  desktop control in the IDE while the TUI did.
//
//  The list is now derived from the generated `HarnSideEffectLevel`. These
//  tests pin the derivation, because its failure mode is to yield an EMPTY
//  list, and an empty `side_effect` matcher matches nothing — the guard would
//  fail open rather than loudly.
//

import XCTest
@testable import BurinCore

final class PermissionPolicyLadderTests: XCTestCase {

    func testMutatingLevelsAreTheLadderFromWorkspaceWriteUp() {
        XCTAssertEqual(
            PermissionPolicyStore.mutatingSideEffectLevels,
            ["workspace_write", "process_exec", "network_read", "network", "desktop_control"]
        )
    }

    /// The derivation must never silently empty out. `drop(while:)` returns an
    /// empty slice if `workspaceWrite` ever leaves the generated enum, and an
    /// empty matcher list would disarm the untrusted-workspace guard entirely.
    func testMutatingLevelsAreNeverEmptyAndExcludeReadOnlyLevels() throws {
        let levels = PermissionPolicyStore.mutatingSideEffectLevels
        XCTAssertFalse(levels.isEmpty, "an empty ladder would disarm the guard")
        XCTAssertFalse(levels.contains("none"))
        XCTAssertFalse(levels.contains("read_only"))
        XCTAssertEqual(levels.first, "workspace_write", "the ladder starts at the mutating rung")

        // Every mutating level must come from the generated projection, in the
        // generator's own order — this is a projection, not a parallel list.
        let ladder = HarnSideEffectLevel.allCases.map(\.rawValue)
        XCTAssertEqual(levels, Array(ladder.drop(while: { $0 != "workspace_write" })))
    }

    /// The guard is only real if the derived levels actually reach the rule an
    /// untrusted workspace evaluates. Assert through the policy, not just the
    /// constant.
    func testUntrustedWorkspaceGuardCarriesEveryMutatingLevel() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("burin-ladder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let userPolicy = root.appendingPathComponent("user-policy.json")
        try Data("{\"version\":1,\"rules\":[]}".utf8).write(to: userPolicy)

        let store = PermissionPolicyStore(
            projectRoot: root.path,
            userPolicyPath: userPolicy.path,
            workspaceTrust: .untrusted
        )
        let rules = store.effectiveApprovalPolicy(mode: .auto).asDict?["rules"]?.asList ?? []
        let guardRule = try XCTUnwrap(
            rules.first { $0.asDict?["id"]?.asString == "workspace-untrusted-read-only" },
            "an untrusted workspace must contribute its read-only guard"
        )
        let levels = guardRule.asDict?["match"]?.asDict?["side_effect"]?.asList?
            .compactMap(\.stringValue) ?? []
        XCTAssertEqual(levels, PermissionPolicyStore.mutatingSideEffectLevels)
        XCTAssertTrue(
            levels.contains("network_read"),
            "an untrusted folder must gate declared network reads too"
        )
        XCTAssertTrue(
            levels.contains("desktop_control"),
            "bc#6485: an untrusted folder must gate desktop control too"
        )
    }
}

//
//  PermissionPolicyExternalRootsTests.swift
//  BurinCoreTests
//
//  The TUI owns the external read root grant (bc#9380). Harn's workspace
//  boundary admits every tool under an external root, writes included, so the
//  IDE must not ship the list to Harn until it also ships the rule that keeps
//  the root read-only.
//

import XCTest
@testable import BurinCore

final class PermissionPolicyExternalRootsTests: XCTestCase {

    func testExternalRootsStayOnDiskButNeverReachHarn() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-external-roots-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        let policyURL = base.appendingPathComponent("home/.burin/permission-policy.json")
        try FileManager.default.createDirectory(
            at: policyURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let seed: [String: Any] = ["version": 1, "rules": [], "external_roots": ["/opt/fixtures"]]
        try JSONSerialization.data(withJSONObject: seed).write(to: policyURL)
        let store = PermissionPolicyStore(
            projectRoot: base.appendingPathComponent("workspace", isDirectory: true).path,
            userPolicyPath: policyURL.path,
            workspaceTrust: .trusted
        )

        XCTAssertEqual(
            store.effectiveApprovalPolicy(mode: .prompt).asDict?["external_roots"],
            .list([.string("/opt/fixtures")]),
            "the persisted document keeps the TUI's declaration"
        )
        XCTAssertNil(store.harnApprovalPolicy(mode: .prompt).asDict?["external_roots"])
    }
}

//
//  PermissionPolicyWildcardTests.swift
//  BurinCoreTests
//
//  Broad allow-rules are removed at the layer merge. A constrained location
//  survives; an empty matcher or universal location-only matcher does not.
//

import XCTest
@testable import BurinCore

final class PermissionPolicyWildcardTests: XCTestCase {

    func testAllowWildcardOnToolIsRefused() {
        let match: [String: HarnValue] = ["tool": .string("*")]
        XCTAssertTrue(PermissionPolicyStore.isBroadAllowMatch(match))
    }

    func testAllowWildcardOnCommandIsRefused() {
        let match: [String: HarnValue] = ["command": .string("*")]
        XCTAssertTrue(PermissionPolicyStore.isBroadAllowMatch(match))
    }

    func testAllowWildcardOnMcpServerIsRefused() {
        let match: [String: HarnValue] = ["mcp_server": .string("*")]
        XCTAssertTrue(PermissionPolicyStore.isBroadAllowMatch(match))
    }

    func testAllowWildcardOnEnvModeIsRefused() {
        let match: [String: HarnValue] = ["env_mode": .string("*")]
        XCTAssertTrue(PermissionPolicyStore.isBroadAllowMatch(match))
    }

    func testDoubleStarOnToolIsRefused() {
        let match: [String: HarnValue] = ["tool": .string("**")]
        XCTAssertTrue(PermissionPolicyStore.isBroadAllowMatch(match))
    }

    func testListContainingWildcardOnToolIsRefused() {
        let match: [String: HarnValue] = [
            "tool": .list([.string("git"), .string("*")])
        ]
        XCTAssertTrue(PermissionPolicyStore.isBroadAllowMatch(match))
    }

    func testLiteralToolIsAllowed() {
        let match: [String: HarnValue] = ["tool": .string("git")]
        XCTAssertFalse(PermissionPolicyStore.isBroadAllowMatch(match))
    }

    func testWildcardOnPathIsAllowed() {
        // A subtree is a real constraint even without an identity field.
        let match: [String: HarnValue] = ["path": .string("**/*.swift")]
        XCTAssertFalse(PermissionPolicyStore.isBroadAllowMatch(match))
    }

    func testUniversalUrlAloneIsGated() {
        let match: [String: HarnValue] = ["url": .string("*")]
        XCTAssertTrue(PermissionPolicyStore.isBroadAllowMatch(match))
    }

    func testEmptyToolStringIsRefused() {
        // Empty string is just as dangerous as "*" — refuse it.
        let match: [String: HarnValue] = ["tool": .string("")]
        XCTAssertTrue(PermissionPolicyStore.isBroadAllowMatch(match))
    }

    func testEmptyAndUniversalPathMatchersAreGated() {
        XCTAssertTrue(PermissionPolicyStore.isBroadAllowMatch([:]))
        XCTAssertTrue(PermissionPolicyStore.isBroadAllowMatch(["path": .string("*")]))
        XCTAssertTrue(PermissionPolicyStore.isBroadAllowMatch(["path": .string("**")]))
        XCTAssertFalse(PermissionPolicyStore.isBroadAllowMatch([
            "tool": .string("edit"), "path": .string("*")
        ]))
        XCTAssertTrue(PermissionPolicyStore.isBroadAllowMatch([
            "tool": .string("*"), "path": .string("src/**")
        ]))
    }
}

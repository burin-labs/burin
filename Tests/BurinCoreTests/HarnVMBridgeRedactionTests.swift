//
//  HarnVMBridgeRedactionTests.swift
//  BurinCoreTests
//
//  F26: any Authorization / Bearer header text mirrored to host stderr
//  must be redacted before it reaches Console.app or crash reports.
//

import XCTest
@testable import BurinCore

final class HarnVMBridgeRedactionTests: XCTestCase {

    func testRedactsAuthorizationHeader() {
        let dirty = "Authorization: sk-ant-secret-token request done"
        let clean = HarnVMBridge.redactSensitiveHeaders(dirty)
        XCTAssertFalse(clean.contains("sk-ant-secret-token"))
        XCTAssertTrue(clean.contains("[REDACTED]"))
    }

    func testRedactsBearerToken() {
        let dirty = "calling Bearer ghp_abcDEF1234567890ABCDEFGHIJKLMNOPQRST with method POST"
        let clean = HarnVMBridge.redactSensitiveHeaders(dirty)
        XCTAssertFalse(clean.contains("ghp_abcDEF1234567890ABCDEFGHIJKLMNOPQRST"))
        XCTAssertTrue(clean.contains("[REDACTED]"))
    }

    func testRedactsProviderTokenValueOutsideHeader() {
        let dirty = "stderr leaked token ghs_abcdefghijklmnopqrstuvwxyzABCDEFGHIJ and aws AKIAABCDEFGHIJKLMNOP"
        let clean = HarnVMBridge.redactSensitiveHeaders(dirty)
        XCTAssertFalse(clean.contains("ghs_abcdefghijklmnopqrstuvwxyzABCDEFGHIJ"))
        XCTAssertFalse(clean.contains("AKIAABCDEFGHIJKLMNOP"))
        XCTAssertTrue(clean.contains("[REDACTED]"))
    }

    func testRedactsProviderCredentialAssignmentOutsideHeader() {
        let dirty = "stderr leaked FIREWORKS_API_KEY=fireworks-dotenv-secret"
        let clean = HarnVMBridge.redactSensitiveHeaders(dirty)
        XCTAssertFalse(clean.contains("fireworks-dotenv-secret"))
        XCTAssertTrue(clean.contains("FIREWORKS_API_KEY=[REDACTED]"))
    }

    func testLeavesBranchLikeSkTextAloneOutsideHeader() {
        let dirty = "git checkout sk-feature-branch"
        XCTAssertEqual(HarnVMBridge.redactSensitiveHeaders(dirty), dirty)
    }

    func testCaseInsensitiveMatch() {
        let dirty = "authorization: SECRET"
        let clean = HarnVMBridge.redactSensitiveHeaders(dirty)
        XCTAssertFalse(clean.contains("SECRET"))
    }

    func testLeavesNonSecretTextAlone() {
        let dirty = "[harn-vm] init done"
        let clean = HarnVMBridge.redactSensitiveHeaders(dirty)
        XCTAssertEqual(clean, dirty)
    }
}

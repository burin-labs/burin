//
//  AgentHandoffRedactorTests.swift
//  BurinCoreTests
//

import XCTest
@testable import BurinCore

final class AgentHandoffRedactorTests: XCTestCase {
    func testRedactsSharedProviderTokenShapes() {
        let dirty = [
            "handoff github_pat_abcdefghijklmnopqrst",
            "handoff glpat-ABCDEFGHIJKLMNOPQRSTUV",
            "handoff hf_abcdefghijklmnopqrstuvwxyz",
            "handoff AKIAABCDEFGHIJKLMNOP"
        ].joined(separator: "\n")

        let clean = AgentHandoffRedactor.redacted(dirty)

        XCTAssertFalse(clean.contains("github_pat_abcdefghijklmnopqrst"))
        XCTAssertFalse(clean.contains("glpat-ABCDEFGHIJKLMNOPQRSTUV"))
        XCTAssertFalse(clean.contains("hf_abcdefghijklmnopqrstuvwxyz"))
        XCTAssertFalse(clean.contains("AKIAABCDEFGHIJKLMNOP"))
        XCTAssertTrue(clean.contains("[redacted]"))
    }

    func testRedactsProviderCredentialAssignmentsWithoutKnownValuePrefix() {
        let dirty = "handoff FIREWORKS_API_KEY=fireworks-dotenv-secret"
        let clean = AgentHandoffRedactor.redacted(dirty)
        XCTAssertFalse(clean.contains("fireworks-dotenv-secret"))
        XCTAssertTrue(clean.contains("FIREWORKS_API_KEY=[redacted]"))
    }

    func testRedactsAuthorizationAndEscapedNewlineProviderCredentials() {
        let dirty = [
            #"handoff FIREWORKS_API_KEY=fireworks-escaped-secret\nx-api-key: provider-secret-key"#,
            "handoff Authorization: Bearer provider-secret-key",
            "handoff mentions FIREWORKS_API_KEY without a value"
        ].joined(separator: "\n")

        let clean = AgentHandoffRedactor.redacted(dirty)

        XCTAssertFalse(clean.contains("fireworks-escaped-secret"))
        XCTAssertFalse(clean.contains("provider-secret-key"))
        XCTAssertTrue(clean.contains(#"FIREWORKS_API_KEY=[redacted]\nx-api-key: [redacted]"#))
        XCTAssertTrue(clean.contains("Authorization: Bearer [redacted]"))
        XCTAssertTrue(clean.contains("mentions FIREWORKS_API_KEY without a value"))
    }

    func testLeavesBranchLikeSkTextAlone() {
        let dirty = "handoff references branch sk-feature-branch"
        XCTAssertEqual(AgentHandoffRedactor.redacted(dirty), dirty)
    }

    func testKeepsLegacySyntheticGitHubFixtureCoverage() {
        let dirty = "fixture token ghp_REDACTMEPLEASE0123456789abcdefghijkl"
        let clean = AgentHandoffRedactor.redacted(dirty)
        XCTAssertFalse(clean.contains("ghp_REDACTMEPLEASE0123456789abcdefghijkl"))
        XCTAssertTrue(clean.contains("[redacted]"))
    }
}

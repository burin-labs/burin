//
//  CredentialSecretValueRedactorTests.swift
//  BurinCoreTests
//

import XCTest
@testable import BurinCore

final class CredentialSecretValueRedactorTests: XCTestCase {
    func testRedactsHighConfidenceProviderCredentialValues() {
        // Token lengths match the canonical catalog (and real provider tokens):
        // a GitHub token carries 36+ post-prefix chars and a Google API key
        // exactly 35, so these fixtures use realistic lengths rather than the
        // short lookalikes the retired hand-list accepted.
        let secrets = [
            "sk-ant-api03-ABCDEFGHIJKLMNOPQRSTUV",
            "ghs_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789ab",
            "github_pat_abcdefghijklmnopqrst",
            "AKIAABCDEFGHIJKLMNOP",
            "glpat-ABCDEFGHIJKLMNOPQRSTUV",
            "hf_abcdefghijklmnopqrstuvwxyz",
            "xoxb-1234567890",
            "rk_live_abcdefghijklmnop",
            "AIzaABCDEFGHIJKLMNOPQRSTUVWXYZ012345678"
        ]
        let clean = CredentialSecretValueRedactor.redactValues(in: secrets.joined(separator: "\n"))

        for secret in secrets {
            XCTAssertFalse(clean.contains(secret))
        }
        XCTAssertTrue(clean.contains("[redacted]"))
    }

    // These self-identifying token shapes were leaking: the retired hand-list
    // had no bare-JWT, PEM private-key-block, npm, or AWS STS (ASIA/…) detector.
    // The canonical catalog carries all four, so the redactor must now mask them.
    func testRedactsBareJWT() {
        let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NSJ9.abcdef_signature"
        let clean = CredentialSecretValueRedactor.redactValues(in: "log token \(jwt) done")

        XCTAssertFalse(clean.contains("eyJzdWIiOiIxMjM0NSJ9"))
        XCTAssertTrue(clean.contains("[redacted]"))
    }

    func testRedactsPEMPrivateKeyBlock() {
        let pem = [
            "-----BEGIN OPENSSH PRIVATE KEY-----",
            "b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAA",
            "-----END OPENSSH PRIVATE KEY-----"
        ].joined(separator: "\n")
        let clean = CredentialSecretValueRedactor.redactValues(in: "key:\n\(pem)\ntail")

        XCTAssertFalse(clean.contains("b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAA"))
        XCTAssertTrue(clean.contains("[redacted]"))
    }

    func testRedactsNpmToken() {
        let npm = "npm_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
        let clean = CredentialSecretValueRedactor.redactValues(in: "publish with \(npm) now")

        XCTAssertFalse(clean.contains(npm))
        XCTAssertTrue(clean.contains("with [redacted] now"))
    }

    func testRedactsAWSSecurityTokenServiceKey() {
        let asia = "ASIAABCDEFGHIJKLMNOP"
        let clean = CredentialSecretValueRedactor.redactValues(in: "aws key \(asia) here")

        XCTAssertFalse(clean.contains(asia))
        XCTAssertTrue(clean.contains("[redacted]"))
    }

    func testLeavesOrdinarySkPrefixedTextAlone() {
        let text = [
            "git checkout sk-feature-branch",
            "curl https://example.com/sk-1234.json -o out.json",
            "docker push registry/skopeo:latest"
        ].joined(separator: "\n")

        XCTAssertEqual(CredentialSecretValueRedactor.redactValues(in: text), text)
    }

    func testRedactsProviderCredentialAssignmentsWithoutKnownValuePrefix() {
        let text = [
            "FIREWORKS_API_KEY=fireworks-dotenv-secret",
            "x-api-key: provider-secret-key",
            "Set FIREWORKS_API_KEY in your environment"
        ].joined(separator: "\n")

        let clean = CredentialSecretValueRedactor.redactValues(in: text)

        XCTAssertFalse(clean.contains("fireworks-dotenv-secret"))
        XCTAssertFalse(clean.contains("provider-secret-key"))
        XCTAssertTrue(clean.contains("FIREWORKS_API_KEY=[redacted]"))
        XCTAssertTrue(clean.contains("x-api-key: [redacted]"))
        XCTAssertTrue(clean.contains("Set FIREWORKS_API_KEY in your environment"))
    }

    func testRedactsAuthorizationHeaderCredentialWithoutKnownValuePrefix() {
        let text = "Authorization: Bearer provider-secret-key"

        let clean = CredentialSecretValueRedactor.redactValues(in: text)

        XCTAssertEqual(clean, "Authorization: Bearer [redacted]")
        XCTAssertFalse(clean.contains("provider-secret-key"))
    }

    func testRedactsJSONAuthorizationHeaderValues() {
        let text = #"""
        {"Authorization":"Basic provider-json-basic-secret","authorization":"Bearer provider-json-bearer-secret"}
        """#

        let clean = CredentialSecretValueRedactor.redactValues(in: text)

        XCTAssertTrue(clean.contains(#""Authorization":"Basic [redacted]""#))
        XCTAssertTrue(clean.contains(#""authorization":"Bearer [redacted]""#))
        XCTAssertFalse(clean.contains("provider-json-basic-secret"))
        XCTAssertFalse(clean.contains("provider-json-bearer-secret"))
    }

    func testRedactsJSONSecretFieldValuesWithoutKnownValuePrefix() {
        let text = #"{"api_key":"provider-json-api-secret","model":"qwen"}"#

        let clean = CredentialSecretValueRedactor.redactValues(in: text)

        XCTAssertTrue(clean.contains(#""api_key":"[redacted]""#))
        XCTAssertTrue(clean.contains(#""model":"qwen""#))
        XCTAssertFalse(clean.contains("provider-json-api-secret"))
    }

    func testEscapedNewlineDoesNotConsumeNextSecretKeyPrefix() {
        let text = #"FIREWORKS_API_KEY=fireworks-escaped-secret\nx-api-key: provider-secret-key"#

        let clean = CredentialSecretValueRedactor.redactValues(in: text)

        XCTAssertFalse(clean.contains("fireworks-escaped-secret"))
        XCTAssertFalse(clean.contains("provider-secret-key"))
        XCTAssertEqual(clean, #"FIREWORKS_API_KEY=[redacted]\nx-api-key: [redacted]"#)
    }
}

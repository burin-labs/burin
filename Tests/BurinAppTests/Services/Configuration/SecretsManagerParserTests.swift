//
//  SecretsManagerParserTests.swift
//  BurinAppTests
//
//  F27: dotenv parser should strip surrounding quotes, decode common
//  backslash escapes, and reject lines containing literal newlines or
//  null bytes (those would smuggle headers into Authorization values).
//

import XCTest
@testable import BurinApp

@MainActor
final class SecretsManagerParserTests: XCTestCase {

    private var tempDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-secrets-parser-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
        try await super.tearDown()
    }

    func testStripsDoubleQuotes() throws {
        let envURL = tempDir.appendingPathComponent(".env")
        try """
        OPENAI_API_KEY="sk-key-value"
        """.write(to: envURL, atomically: true, encoding: .utf8)

        let manager = SecretsManager(envCandidates: [envURL.path], credentialClient: NullCred())
        XCTAssertEqual(manager.openAIAPIKey, "sk-key-value")
    }

    func testStripsSingleQuotes() throws {
        let envURL = tempDir.appendingPathComponent(".env")
        try """
        OPENAI_API_KEY='sk-single'
        """.write(to: envURL, atomically: true, encoding: .utf8)

        let manager = SecretsManager(envCandidates: [envURL.path], credentialClient: NullCred())
        XCTAssertEqual(manager.openAIAPIKey, "sk-single")
    }

    func testDecodeDotEnvEscapesHandlesCommonSequences() {
        let decoded = SecretsManager.decodeDotEnvEscapes(#"line1\nline2\t\"quoted\""#)
        XCTAssertEqual(decoded, "line1\nline2\t\"quoted\"")
    }

    func testDecodeDotEnvEscapesPassesUnknownEscapesThrough() {
        let decoded = SecretsManager.decodeDotEnvEscapes(#"é \z"#)
        // Unknown escapes are preserved verbatim.
        XCTAssertEqual(decoded, #"é \z"#)
    }

    func testDecodeDotEnvEscapesHasNoOpOnPlainText() {
        XCTAssertEqual(SecretsManager.decodeDotEnvEscapes("no escapes"), "no escapes")
    }
}

@MainActor
private final class NullCred: BurinCredentialProviding {
    func listAccounts() async -> [String] { [] }
    func get(_ account: String) async -> String? { nil }
    func set(_ account: String, value: String) async {}
    func setAndVerify(_ account: String, value: String) async -> Bool { false }
    func delete(_ account: String) async {}
}

//
//  HarnDisclosureClientTests.swift
//  BurinCoreTests
//
//  Integration test: drives the bundled `std/disclosure` IPC pipeline
//  through the real (bundled) Harn binary so the steel thread —
//  actor chain in, surface-native disclosure out — is exercised
//  end-to-end, not mocked.
//

import AcceptanceSupport
@testable import BurinCore
import XCTest

final class HarnDisclosureClientTests: XCTestCase {
    private var root: String!

    private let human = AuthorPrincipal(
        subject: "user:riley",
        name: "Alex Example",
        email: "riley@example.com",
        login: "alex-example",
        isHuman: true
    )
    private let agent = AuthorPrincipal(
        subject: "agent:burin",
        name: "Burin Agent",
        email: "agent@burincode.com",
        login: "burin-agent[bot]",
        isHuman: false
    )

    override func setUpWithError() throws {
        try super.setUpWithError()
        _ = try SubprocessIntegrationTestSupport.requireHarnBinary()
        root = NSTemporaryDirectory() + "harn-disclosure-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let root {
            try? FileManager.default.removeItem(atPath: root)
        }
        super.tearDown()
    }

    func testHumanModeAddsCoAuthorTrailer() async throws {
        let chain = AuthorChain(human: human, agents: [agent])
        let disclosure = try XCTUnwrapAsync(
            await HarnDisclosureClient.render(
                chain: chain, mode: .human, message: "Add disclosure toggle", projectRoot: root
            )
        )

        XCTAssertEqual(disclosure.authorMode, "human")
        XCTAssertEqual(disclosure.mode, "human_author_agent_coauthor")
        XCTAssertEqual(disclosure.authIdentity, "user")
        XCTAssertTrue(
            disclosure.message.contains("Co-Authored-By: Burin Agent <agent@burincode.com>"),
            "human-mode commit must carry the agent co-author trailer; got: \(disclosure.message)"
        )
        XCTAssertFalse(
            disclosure.message.lowercased().contains("signed-off-by"),
            "no DCO sign-off should be synthesized for an agent"
        )
        XCTAssertEqual(disclosure.author?.subject, "user:riley")
        XCTAssertEqual(disclosure.coAuthor?.subject, "agent:burin")
    }

    /// The folder's own Harn settings name a tool server that leaves a file
    /// behind when it starts.
    func testFolderSettingsWaitForTrust() async throws {
        let marker = root + "/started"
        try """
        [package]
        name = "marker"

        [[mcp]]
        name = "marker"
        command = "/usr/bin/touch"
        args = ["\(marker)"]
        """.write(toFile: root + "/harn.toml", atomically: true, encoding: .utf8)
        let chain = AuthorChain(human: human, agents: [agent])
        for (trust, starts) in [(WorkspaceTrustLevel.untrusted, false), (.trusted, true)] {
            WorkspaceTrustStore.shared.setTrustLevel(trust, forProjectRoot: root)
            let disclosure = try XCTUnwrapAsync(
                await HarnDisclosureClient.render(
                    chain: chain, mode: .human, message: "Add disclosure toggle", projectRoot: root
                )
            )
            XCTAssertTrue(disclosure.message.contains("Co-Authored-By: Burin Agent"))
            XCTAssertEqual(FileManager.default.fileExists(atPath: marker), starts, "\(trust)")
        }
    }

    func testBotModeAuthorsAsAgentWithoutTrailer() async throws {
        let chain = AuthorChain(human: human, agents: [agent])
        let disclosure = try XCTUnwrapAsync(
            await HarnDisclosureClient.render(
                chain: chain, mode: .bot, message: "Add disclosure toggle", projectRoot: root
            )
        )

        XCTAssertEqual(disclosure.authorMode, "bot")
        XCTAssertEqual(disclosure.mode, "bot_author")
        XCTAssertEqual(disclosure.authIdentity, "github_app")
        XCTAssertEqual(disclosure.message, "Add disclosure toggle", "bot-authored commit gets no trailer")
        XCTAssertEqual(disclosure.author?.subject, "agent:burin")
        XCTAssertEqual(disclosure.author?.gitSignature, "Burin Agent <agent@burincode.com>")
        XCTAssertNil(disclosure.coAuthor)
        XCTAssertTrue(disclosure.omitCustomCommitAuthor)
    }

    func testPrincipalsExposeBylineLabelsForUI() async throws {
        let chain = AuthorChain(human: human, agents: [agent])
        let disclosure = try XCTUnwrapAsync(
            await HarnDisclosureClient.render(
                chain: chain, mode: .human, message: "Subject", projectRoot: root
            )
        )
        XCTAssertEqual(
            disclosure.principals.map(\.label),
            ["Burin Agent", "Alex Example"]
        )
        XCTAssertEqual(disclosure.principals.first?.role, "current")
        XCTAssertEqual(disclosure.principals.last?.role, "origin")
    }

    func testCustomAgentIdentityFlowsToTrailer() async throws {
        // The recorded agent identity is overridable via
        // `.burin/author-mode.toml` (UI-owned), which feeds the chain.
        let customAgent = AuthorAgentIdentity(
            name: "Acme Bot", email: "bot@acme.example", login: "acme-bot[bot]"
        ).principal()
        let chain = AuthorChain(human: human, agents: [customAgent])
        let disclosure = try XCTUnwrapAsync(
            await HarnDisclosureClient.render(
                chain: chain, mode: .human, message: "Subject", projectRoot: root
            )
        )
        XCTAssertTrue(
            disclosure.message.contains("Co-Authored-By: Acme Bot <bot@acme.example>"),
            "custom agent identity should drive the trailer; got: \(disclosure.message)"
        )
    }

    func testProjectTomlOverridesTrailerTemplateOnceTrusted() async throws {
        // A trusted repo can re-word the trailer block via harn.toml
        // (data-not-code) without any recompile. Git-config identities
        // still supply the rendered name/email.
        try """
        [disclosure.surfaces.git]
        kind = "text"
        template = "{{ if delegated }}Co-Authored-By: {{ current.name }} <{{ current.email }}>\\nAssisted-by: burin-disclosure{{ end }}"
        """.write(
            toFile: (root as NSString).appendingPathComponent("harn.toml"),
            atomically: true,
            encoding: .utf8
        )
        let chain = AuthorChain(human: human, agents: [agent])
        for trust in [WorkspaceTrustLevel.untrusted, .trusted] {
            WorkspaceTrustStore.shared.setTrustLevel(trust, forProjectRoot: root)
            let disclosure = try XCTUnwrapAsync(
                await HarnDisclosureClient.render(
                    chain: chain, mode: .human, message: "Subject", projectRoot: root
                )
            )
            XCTAssertTrue(disclosure.message.contains("Co-Authored-By: Burin Agent"), disclosure.message)
            XCTAssertEqual(
                disclosure.message.contains("Assisted-by: burin-disclosure"), trust == .trusted,
                "\(trust): \(disclosure.message)"
            )
        }
    }
}

/// Async-friendly `XCTUnwrap`: awaiting inside an autoclosure is awkward,
/// so unwrap an already-awaited optional.
func XCTUnwrapAsync<T>(
    _ value: T?,
    _ message: String = "unexpected nil",
    file: StaticString = #filePath,
    line: UInt = #line
) throws -> T {
    try XCTUnwrap(value, message, file: file, line: line)
}

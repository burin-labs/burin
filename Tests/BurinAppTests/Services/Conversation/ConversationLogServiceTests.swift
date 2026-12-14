import XCTest
@testable import BurinApp

@MainActor
final class ConversationLogServiceTests: XCTestCase {
    func testStartConversationAndAppendEntryWritesLogFile() throws {
        let service = ConversationLogService()
        let projectRoot = "/tmp/burin-conversation-log-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: projectRoot) }

        let conversationID = UUID()
        let context = try XCTUnwrap(service.bindConversation(
            id: conversationID.uuidString, projectRoot: projectRoot,
            initialMessage: "Fix failing tests in workspace state"
        ))
        service.appendEntry(ChatEntry(kind: .assistantText, text: "I found the regression and patched it."), to: context)

        let logsDir = projectRoot + "/.burin/logs"
        let files = try FileManager.default.contentsOfDirectory(atPath: logsDir)
        XCTAssertEqual(files.count, 1)

        let logPath = logsDir + "/" + files[0]
        let contents = try String(contentsOfFile: logPath, encoding: .utf8)
        XCTAssertTrue(contents.contains("# Fix failing tests in workspace state"))
        XCTAssertTrue(contents.contains("## Assistant"))
        XCTAssertTrue(contents.contains("I found the regression and patched it."))
        XCTAssertTrue(files[0].hasPrefix(String(conversationID.uuidString.prefix(8)).lowercased()))
    }

    func testConversationLogRedactsSecretsFromHeaderSlugAndEntries() throws {
        let service = ConversationLogService()
        let projectRoot = "/tmp/burin-conversation-log-redaction-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: projectRoot) }

        let conversationID = UUID()
        let context = try XCTUnwrap(service.bindConversation(
            id: conversationID.uuidString, projectRoot: projectRoot,
            initialMessage: "Use API_KEY=sk-secret-token in the setup"
        ))
        service.appendEntry(ChatEntry(kind: .userMessage, text: "Bearer sk-bearer-token"), to: context)
        service.appendEntry(ChatEntry(
            kind: .assistantText,
            text: #"Config: {"api_key": "fw-secret-value-12345", "github_token": "ghs_REDACT_ME_TOO"}"#
        ), to: context)
        service.appendEntry(ChatEntry(
            kind: .assistantText,
            text: "Keep branch sk-feature-branch visible, redact glpat-ABCDEFGHIJKLMNOPQRSTUV and xoxb-1234567890"
        ), to: context)
        service.appendEntry(ChatEntry(
            kind: .assistantText,
            text: "Set FIREWORKS_API_KEY in your environment, but redact FIREWORKS_API_KEY=fireworks-dotenv-secret"
        ), to: context)
        service.appendEntry(ChatEntry(
            kind: .assistantText,
            text: #"Escaped newline FIREWORKS_API_KEY=fireworks-escaped-secret\nAuthorization:Bearer provider-secret-key"#
        ), to: context)
        service.appendEntry(ChatEntry(
            kind: .assistantText,
            text: #"Auth variants Authorization: Basic provider-basic-secret and {"Authorization":"Token provider-token-secret"}"#
        ), to: context)
        service.appendEntry(ChatEntry(
            kind: .toolCall,
            text: "",
            toolName: "run",
            toolInput: "Authorization: Bearer ghp_REDACT_ME_PLEASE",
            toolResult: """
            -----BEGIN PRIVATE KEY-----
            abc123
            -----END PRIVATE KEY-----
            """
        ), to: context)

        let logsDir = projectRoot + "/.burin/logs"
        let files = try FileManager.default.contentsOfDirectory(atPath: logsDir)
        XCTAssertEqual(files.count, 1)
        XCTAssertFalse(files[0].contains("sk-secret-token"))

        let contents = try String(contentsOfFile: logsDir + "/" + files[0], encoding: .utf8)
        // The shared canonical redactor masks with `[redacted]`; the PEM block is
        // replaced whole (markers included), so assert the private-key body and
        // its BEGIN/END markers are gone rather than a bespoke placeholder.
        XCTAssertTrue(contents.contains("API_KEY=[redacted]"))
        XCTAssertTrue(contents.contains("Bearer [redacted]"))
        XCTAssertFalse(contents.contains("BEGIN PRIVATE KEY"))
        XCTAssertFalse(contents.contains("sk-secret-token"))
        XCTAssertFalse(contents.contains("sk-bearer-token"))
        XCTAssertFalse(contents.contains("ghp_REDACT_ME_PLEASE"))
        XCTAssertFalse(contents.contains("fw-secret-value-12345"))
        XCTAssertFalse(contents.contains("ghs_REDACT_ME_TOO"))
        XCTAssertTrue(contents.contains("sk-feature-branch"))
        XCTAssertTrue(contents.contains("Set FIREWORKS_API_KEY in your environment"))
        XCTAssertFalse(contents.contains("fireworks-dotenv-secret"))
        XCTAssertFalse(contents.contains("fireworks-escaped-secret"))
        XCTAssertFalse(contents.contains("provider-secret-key"))
        XCTAssertFalse(contents.contains("provider-basic-secret"))
        XCTAssertFalse(contents.contains("provider-token-secret"))
        XCTAssertTrue(contents.contains("Authorization: Basic [redacted]"))
        XCTAssertTrue(contents.contains(#""Authorization":"Token [redacted]""#))
        XCTAssertTrue(contents.contains(#"FIREWORKS_API_KEY=[redacted]\nAuthorization:Bearer [redacted]"#))
        XCTAssertTrue(contents.contains("FIREWORKS_API_KEY=[redacted]"))
        XCTAssertFalse(contents.contains("glpat-ABCDEFGHIJKLMNOPQRSTUV"))
        XCTAssertFalse(contents.contains("xoxb-1234567890"))
        XCTAssertFalse(contents.contains("abc123"))
    }

}

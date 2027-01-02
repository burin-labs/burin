import AppKit
import XCTest
@testable import BurinApp

/// Scratch branch only: a reply that grows after 300 messages, in either list.
@MainActor
final class ReplyProfile: XCTestCase {
    func testReplies() throws {
        for messages in [20, 300, 1_000] {
            let pane = try MountedAssistantPane(messageCount: messages)
            let replies = ProcessInfo.processInfo.environment["PROFILE"] == nil ? 10 : (messages == 300 ? 120 : 0)
            if replies > 20 { say("RECORD") }
            for reply in 0..<replies {
                let tag = "r\(messages)x\(reply)x"
                pane.beginReply()
                pane.settle()
                ConversationRenderDiagnostics.reset()
                let flushes = AssistantPaneFixture.chunks(of: AssistantPaneFixture.longReply(tag: tag), count: 200).map { chunk in
                    pane.mainThreadMilliseconds { pane.stream(chunk) }
                }.sorted()
                let parsed = ConversationRenderDiagnostics.count(.markdownParse)
                pane.settle()
                var seen = "-"
                if replies <= 20 {
                    let words = try MountedAssistantPane.words(in: pane.host)
                    seen = words.contains("early when the input is empty") ? "onscreen" : "MISSING"
                }
                ConversationRenderDiagnostics.reset()
                let end = pane.mainThreadMilliseconds { pane.finishReply() }
                say("REPLY messages=\(messages) flush=\(text(flushes[100])) p95=\(text(flushes[190])) max=\(text(flushes[199])) finish=\(text(end)) "
                    + "parsed=\(parsed)/\(ConversationRenderDiagnostics.count(.markdownParse)) reply=\(seen)")
                pane.settle()
            }
            pane.close()
        }
    }

    private func text(_ value: Double) -> String { String(format: "%.2f", value) }
    private func say(_ line: String) { FileHandle.standardError.write(Data("\(line)\n".utf8)) }
}

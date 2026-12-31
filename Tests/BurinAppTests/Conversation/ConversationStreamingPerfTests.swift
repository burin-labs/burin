//
//  ConversationStreamingPerfTests.swift
//  BurinAppTests
//
//  Times one streaming flush, and one typed letter, through the mounted
//  assistant pane. Opt-in: timings are only meaningful in a release build.
//

import AppKit
import SwiftUI
import XCTest
@testable import BurinApp

@MainActor
final class ConversationStreamingPerfTests: XCTestCase {
    func testStreamingFlushCost() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["BURIN_RUN_PERF_TESTS"] == "1",
            "Set BURIN_RUN_PERF_TESTS=1 to time the assistant pane."
        )
        for messageCount in [20, 300, 1_000] {
            try measure(messageCount: messageCount)
        }
    }

    private func measure(messageCount: Int) throws {
        let pane = try MountedAssistantPane(messageCount: messageCount)
        defer { pane.close() }
        var publications = 0
        let observation = pane.manager.objectWillChange.sink { publications += 1 }
        defer { observation.cancel() }

        let chunks = AssistantPaneFixture.chunks(of: AssistantPaneFixture.longReply, count: 200)
        pane.beginReply()
        pane.settle()
        ConversationRenderDiagnostics.reset()
        publications = 0
        var flushes: [Double] = []
        for chunk in chunks {
            flushes.append(pane.mainThreadMilliseconds { pane.stream(chunk) })
        }
        report("flush messages=\(messageCount)", flushes, publications: publications)
        XCTAssertEqual(pane.replyText, AssistantPaneFixture.longReply)

        ConversationRenderDiagnostics.reset()
        publications = 0
        let finish = pane.mainThreadMilliseconds { pane.finishReply() }
        report("finish messages=\(messageCount)", [finish], publications: publications)

        ConversationRenderDiagnostics.reset()
        publications = 0
        var letters: [Double] = []
        for _ in 0..<40 {
            letters.append(pane.mainThreadMilliseconds { pane.type("a") })
        }
        report("letter messages=\(messageCount)", letters, publications: publications)
    }

    private func report(_ label: String, _ samples: [Double], publications: Int) {
        let sorted = samples.sorted()
        let count = Double(samples.count)
        let tail = samples.suffix(max(1, samples.count / 5)).sorted()
        let sites = ConversationRenderDiagnostics.Site.allCases.map {
            "\($0.rawValue)=\(String(format: "%.2f", Double(ConversationRenderDiagnostics.count($0)) / count))"
        }.joined(separator: " ")
        let line = "PERF \(label) median=\(format(sorted[sorted.count / 2])) p95=\(format(sorted[Int(count * 0.95)])) "
            + "max=\(format(sorted[sorted.count - 1])) lastFifthMedian=\(format(tail[tail.count / 2])) ms | "
            + "per step: windowPublishes=\(String(format: "%.2f", Double(publications) / count)) \(sites)"
        FileHandle.standardError.write(Data("\(line)\n".utf8))
    }

    private func format(_ value: Double) -> String { String(format: "%.2f", value) }
}

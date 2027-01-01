import Foundation
import AcceptanceSupport
import XCTest
@testable import BurinCore

final class OllamaCaptionSmokeTests: XCTestCase {
    /// Opt-in local inference through the same service the IDE calls. Run alone
    /// with BURIN_HOME set to a fresh temporary directory so usage is isolated.
    func testNativeCaptionPersistsTextAndTerminalUsage() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["BURIN_RUN_OLLAMA_CAPTION_SMOKE"] == "1")
        _ = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")
        let home = try XCTUnwrap(ProcessInfo.processInfo.environment["BURIN_HOME"])
        let model = try XCTUnwrap(ProcessInfo.processInfo.environment["LOCAL_LLM_MODEL"])
        guard home.hasPrefix(FileManager.default.temporaryDirectory.path),
              !FileManager.default.fileExists(atPath: (home as NSString).appendingPathComponent("usage.sqlite")) else {
            XCTFail("Run the smoke alone with a fresh BURIN_HOME below the system temporary directory")
            return
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ollama-caption-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try """
        struct Router {
            func destination(for path: String) -> String {
                path == "/settings" ? "SettingsView" : "HomeView"
            }
        }
        """.write(to: root.appendingPathComponent("Router.swift"), atomically: true, encoding: .utf8)
        for arguments in [["git", "init", "--quiet"], ["git", "add", "Router.swift"]] {
            let result = try TestProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/env"),
                arguments: arguments,
                currentDirectoryURL: root
            )
            XCTAssertEqual(result.exitCode, 0, result.stderr)
        }
        try FileBlurbSettings.update { settings in
            settings.enabled = true
            settings.model = "auto"
            settings.dailySpendCapUSD = 0
        }
        XCTAssertNotNil(WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: root.path))
        let output = await FileBlurbGenerationService.run(projectRoot: root.path, visiblePaths: ["Router.swift"])
        let data = try XCTUnwrap(output?.data(using: .utf8), "native caption service must return its result")
        let report = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let records = try XCTUnwrap(report["records"] as? [[String: Any]])
        let caption = try XCTUnwrap(
            records.first { $0["path"] as? String == "Router.swift" },
            "expected a generated caption: \(output ?? "<missing>")"
        )
        XCTAssertEqual(caption["provenance"] as? String, "model")
        XCTAssertEqual(caption["source"] as? String, "ollama:\(model)")
        let text = try XCTUnwrap(caption["blurb"] as? String)
        XCTAssertFalse(text.isEmpty)
        let metadata = root.appendingPathComponent(".harn/metadata/burin_3Apath_blurb/entries.json")
        let stored = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: metadata)) as? [String: Any])
        let files = try XCTUnwrap(stored["files"] as? [String: [String: Any]])
        XCTAssertEqual(files["Router.swift"]?["blurb"] as? String, text)
        let recorder = try UsageRecorder(path: URL(fileURLWithPath: home).appendingPathComponent("usage.sqlite"))
        let usage = try XCTUnwrap(recorder.summary(window: .all).first { $0.provider == "ollama" })
        XCTAssertGreaterThan(usage.inputTokens, 0)
        XCTAssertGreaterThan(usage.outputTokens, 0)
        XCTAssertEqual(usage.costUsd, 0)
    }
}

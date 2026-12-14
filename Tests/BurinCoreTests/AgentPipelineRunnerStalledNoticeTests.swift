//
//  AgentPipelineRunnerStalledNoticeTests.swift
//  BurinCoreTests
//
//  bc#8911: the stalled-watcher notice is live UI, shown once to whoever is
//  watching. The transcript is what survives the session, so the same line
//  must be recorded there, exactly once, and never for a healthy watcher.
//

import XCTest
@testable import BurinCore

final class AgentPipelineRunnerStalledNoticeTests: XCTestCase {
    private let notice = "instruction-file watching stalled; checking files each turn. "
        + "A newly created nested instruction file may take up to "
        + "60 seconds to take effect."

    func testStalledNoticeIsRecordedInTheTranscriptOnce() async throws {
        let root = try makeProjectRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        // Attached and silent: the injected liveness source never advances,
        // which is the bc#8875 shape of a starved file-event daemon.
        let watcher = ProjectConfigWatcher(projectRoot: root.path, livenessSource: { 0 })
        watcher.start()
        defer { watcher.stop() }
        try await waitUntil(timeout: 30) { watcher.watchHealth != .live }

        let delegate = CapturingVMDelegate()
        let (runner, sessionId) = await makeRegisteredRunner(root: root, delegate: delegate)
        defer { Task { await HarnSessionRegistryAccess.remove(id: sessionId) } }

        // Three turns' worth of pipeline input: the notice is taken on the first.
        for _ in 0..<3 {
            runner.deliverStalledWatchNotice(from: watcher, sessionId: sessionId)
        }

        try await waitUntil(timeout: 5) { await self.transcript(sessionId).contains(self.notice) }
        let recorded = await transcript(sessionId).filter { $0 == notice }
        XCTAssertEqual(recorded.count, 1, "the stalled notice is recorded once per session")
        XCTAssertEqual(delegate.warnings, [notice], "and still shown once as a live warning")
    }

    // The control: a writer that appended unconditionally would pass the test
    // above. A healthy watcher has nothing to say, so nothing about watching
    // may reach the transcript.
    func testHealthyWatcherLeavesTheTranscriptAlone() async throws {
        let root = try makeProjectRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let delegate = CapturingVMDelegate()
        let (runner, sessionId) = await makeRegisteredRunner(root: root, delegate: delegate)
        defer { Task { await HarnSessionRegistryAccess.remove(id: sessionId) } }

        runner.deliverStalledWatchNotice(from: nil, sessionId: sessionId)
        // Let any enqueued main-actor append land before reading.
        await MainActor.run {}
        try await Task.sleep(nanoseconds: 200_000_000)

        let mentions = await transcript(sessionId).filter { $0.contains("watching") }
        XCTAssertEqual(mentions, [], "a healthy session's transcript does not mention watching")
        XCTAssertEqual(delegate.warnings, [])
    }

    private func makeProjectRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-stalled-notice-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "rules".write(to: root.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        return root
    }

    private func makeRegisteredRunner(
        root: URL,
        delegate: CapturingVMDelegate
    ) async -> (AgentPipelineRunner, UUID) {
        let runner = AgentPipelineRunner(
            config: AgentPipelineConfig(selectedModelId: "gpt-5.4-mini", selectedProvider: "openai"),
            environment: MockAgentEnvironment(projectRoot: root.path),
            delegate: delegate
        )
        let sessionId = UUID()
        await HarnSessionRegistryAccess.register(HarnSessionEntry(
            id: sessionId,
            kind: .agentLoop,
            label: "stalled notice",
            projectRoot: root.path,
            task: "",
            state: .running
        ))
        return (runner, sessionId)
    }

    private func transcript(_ sessionId: UUID) async -> [String] {
        await MainActor.run {
            HarnSessionRegistry.shared.entry(id: sessionId)?.transcriptSnapshot.compactMap { $0["content"] } ?? []
        }
    }

    private func waitUntil(timeout: TimeInterval, _ condition: @escaping () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("condition not met within \(timeout)s")
    }
}

//
//  HarnLSPApplyRepairIntegrationTests.swift
//  BurinCoreTests
//
//  End-to-end coverage for the `workspace/executeCommand` → `harn.applyRepair`
//  pipeline: a repair-backed diagnostic's `repair_id`
//  resolves to a `WorkspaceEdit` through the real bundled harn-lsp binary,
//  and that edit applies cleanly via the shared applier.
//
//  Skips only when the bundled harn-lsp is missing (no `Resources/bin` in dev
//  checkouts). Once a binary is present, startup, diagnostic, and repair
//  contract failures are real test failures.
//

import AcceptanceSupport
import XCTest
@testable import BurinCore
@testable import LSPClient

final class HarnLSPApplyRepairIntegrationTests: XCTestCase {

    private final class DiagnosticCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var byPath: [String: [LSPDiagnostic]] = [:]

        func record(_ publish: LSPPublishDiagnostics) {
            lock.lock(); defer { lock.unlock() }
            byPath[publish.filePath] = publish.diagnostics
        }

        func repairIds(in path: String) -> [String] {
            lock.lock(); defer { lock.unlock() }
            return (byPath[path] ?? []).compactMap { $0.repairId }
        }
    }

    func testApplyRepairResolvesAndAppliesWorkspaceEdit() async throws {
        // Drives a live harn-lsp child over stdio; an environmental crash of
        // that subprocess (observed SIGBUS under shared-runner load) would kill
        // the whole `swift test` worker, so it runs only in the dedicated,
        // non-required integration lane.
        let binary = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn-lsp")

        let projectRoot = NSTemporaryDirectory() + "harn-lsp-repair-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: projectRoot) }

        let filePath = (projectRoot as NSString).appendingPathComponent("repair.harn")
        // `let x` is read but never reassigned → `mutable-never-reassigned`,
        // whose behavior-preserving repair rewrites `let` to `const`.
        let source = "fn main() {\n  let x = 1\n  let y = x\n}\n"
        try source.write(toFile: filePath, atomically: true, encoding: .utf8)

        let client = LanguageServerClient(config: LanguageServerConfig(
            languageId: "harn",
            executablePath: binary,
            arguments: [],
            fileExtensions: ["harn"]
        ))

        // Start the server BEFORE registering the expectation. `start()` can
        // throw when harn-lsp is unavailable in the CI environment (the test
        // skips gracefully then) — creating the expectation first leaks an
        // unwaited expectation on that XCTSkip path, turning an intended skip
        // into a spurious failure. The diagnostics handler is registered after
        // start() but before openDocument(), so no diagnostics are missed.
        do {
            try await client.start(projectRoot: projectRoot)
        } catch {
            throw testFailure("harn-lsp was present but failed to start: \(error.localizedDescription)")
        }
        defer { Task { await client.stop() } }

        let collector = DiagnosticCollector()
        let gotDiagnostics = expectation(description: "repair-bearing diagnostic published")
        await client.setDiagnosticsHandler { publish in
            collector.record(publish)
            if publish.diagnostics.contains(where: { $0.repairId != nil }) {
                gotDiagnostics.fulfill()
            }
        }

        let uri = LSPFileURI.uri(forPath: filePath)
        try await client.openDocument(uri: uri, content: source, languageId: "harn")

        await fulfillment(of: [gotDiagnostics], timeout: 15)

        let repairIds = collector.repairIds(in: filePath)
        guard !repairIds.isEmpty else {
            throw testFailure("harn-lsp was present but produced no repair-backed diagnostic")
        }

        // Some repairs (e.g. `needs-human` surface changes) intentionally carry
        // no precomputed fix, so resolve every repair_id and require that at
        // least one yields an edit.
        var resolved: (repairId: String, edit: LSPWorkspaceEdit)?
        for repairId in repairIds {
            do {
                if let edit = try await client.applyRepair(uri: uri, repairId: repairId) {
                    resolved = (repairId, edit)
                    break
                }
            } catch {
                throw testFailure("harn-lsp repair command failed: \(error.localizedDescription)")
            }
        }

        guard let resolved else {
            throw testFailure("harn-lsp repair diagnostics resolved to no workspace edit")
        }

        let textEdits = try XCTUnwrap(resolved.edit.changes[uri], "edit should target the opened document")
        XCTAssertFalse(textEdits.isEmpty)

        let applied = LSPWorkspaceEditApplier.apply(textEdits, to: source)
        XCTAssertNotEqual(applied, source, "applying the repair must change the buffer")
    }

    private func testFailure(_ message: String) -> NSError {
        NSError(domain: "HarnLSPApplyRepairIntegrationTests", code: 1, userInfo: [
            NSLocalizedDescriptionKey: message
        ])
    }
}

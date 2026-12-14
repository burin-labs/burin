//
//  CoreLSPManagerDiagnosticsCacheTests.swift
//  BurinCoreTests
//
//  Regression tests for the thread-safety of CoreLSPManager.cachedDiagnostics.
//
//  The diagnostics cache is written from the LanguageServerClient actor's
//  executor (via the diagnostics handler) and read concurrently from
//  daemon/agent caller threads. Before the fix it was an unsynchronized Swift
//  Dictionary; the hammer test below exercises that exact write/read overlap.
//  Run under the Thread Sanitizer (`swift test --sanitize=thread`) to get a
//  deterministic fail-before / pass-after signal; the assertions also catch
//  crashes and torn state without TSAN under load.
//

import XCTest
@testable import BurinCore
@testable import LSPClient

final class CoreLSPManagerDiagnosticsCacheTests: XCTestCase {

    private func manager() -> CoreLSPManager {
        CoreLSPManager(projectRoot: NSTemporaryDirectory(), registry: LSPServerRegistry(configs: []))
    }

    private static func diagnostic(_ message: String) -> LSPDiagnostic {
        LSPDiagnostic(
            range: LSPRange(
                start: LSPPosition(line: 0, character: 0),
                end: LSPPosition(line: 0, character: 1)
            ),
            severity: 1,
            message: message,
            source: "test"
        )
    }

    // MARK: - Functional round-trip through the locked seam

    func testSetAndReadDiagnosticsRoundTrips() {
        let mgr = manager()
        XCTAssertTrue(mgr.diagnosticsForFile(path: "/tmp/a.swift").isEmpty)

        mgr.setCachedDiagnostics([Self.diagnostic("boom")], for: "/tmp/a.swift")

        let read = mgr.diagnosticsForFile(path: "/tmp/a.swift")
        XCTAssertEqual(read.count, 1)
        XCTAssertEqual(read.first?.message, "boom")
        // Unrelated path stays empty.
        XCTAssertTrue(mgr.diagnosticsForFile(path: "/tmp/b.swift").isEmpty)
    }

    // MARK: - Concurrent writers + readers (data-race regression)

    func testConcurrentWritesAndReadsAreThreadSafe() {
        let mgr = manager()
        let paths = (0..<16).map { "/tmp/file-\($0).swift" }
        // Seed every path so readers always observe a stable, known-good value.
        for path in paths {
            mgr.setCachedDiagnostics([Self.diagnostic("seed")], for: path)
        }

        // Hammer the cache from many threads: half writing, half reading the
        // same keys. Pre-fix this is an unsynchronized Dictionary mutate+read
        // (UB: crash / heap corruption / torn read). Post-fix every access is
        // serialized by the MutexBox, so this completes cleanly and every read
        // returns exactly one diagnostic.
        let iterations = 2_000
        DispatchQueue.concurrentPerform(iterations: iterations) { i in
            let path = paths[i % paths.count]
            if i.isMultiple(of: 2) {
                mgr.setCachedDiagnostics([Self.diagnostic("iter-\(i)")], for: path)
            } else {
                let read = mgr.diagnosticsForFile(path: path)
                // Each key always holds exactly one diagnostic from some writer;
                // a torn read would surface as a wrong count or a crash.
                XCTAssertEqual(read.count, 1)
            }
        }

        for path in paths {
            XCTAssertEqual(mgr.diagnosticsForFile(path: path).count, 1)
        }
    }
}

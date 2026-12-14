import Foundation
import XCTest

public protocol XCTestExecutionEvidenceProviding {
    var executionEvidence: [String: String] { get }
}

/// SwiftPM's parallel JUnit report omits XCTest skips. Observe the actual test
/// run, then reconcile its complete, per-process receipt with that report.
private final class XCTestReceiptObserver: NSObject, XCTestObservation {
    private struct Case: Encodable {
        let classname: String
        let name: String
        let status: String
        let evidence: [String: String]?
    }

    private struct Receipt: Encodable {
        let schema = "burin.xctest-execution.v1"
        let complete: Bool
        let cases: [Case]
    }

    private let file: URL
    private let lock = NSLock()
    private var cases: [Case] = []

    init(directory: String) {
        file = URL(fileURLWithPath: directory, isDirectory: true)
            .appendingPathComponent("\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString).json")
        super.init()
    }

    func testCaseDidFinish(_ testCase: XCTestCase) {
        lock.lock()
        defer { lock.unlock() }
        guard let run = testCase.testRun else {
            fatalError("XCTest completed without a test run")
        }
        let raw = testCase.name
        let method: String
        if raw.hasPrefix("-["), raw.hasSuffix("]"), let separator = raw.firstIndex(of: " ") {
            method = String(raw[raw.index(after: separator)..<raw.index(before: raw.endIndex)])
        } else if let separator = raw.lastIndex(of: ".") {
            method = String(raw[raw.index(after: separator)...])
        } else {
            fatalError("Unrecognized XCTest identity: \(raw)")
        }
        let evidence = (testCase as? XCTestExecutionEvidenceProviding)?.executionEvidence ?? [:]
        cases.append(Case(
            classname: String(reflecting: type(of: testCase)), name: method,
            status: run.hasBeenSkipped ? "skipped" : (run.hasSucceeded ? "passed" : "failed"),
            evidence: evidence.isEmpty ? nil : evidence
        ))
        write(complete: false)
    }

    func testBundleDidFinish(_ testBundle: Bundle) {
        lock.lock()
        defer { lock.unlock() }
        write(complete: true)
    }

    private func write(complete: Bool) {
        do {
            let data = try JSONEncoder().encode(Receipt(complete: complete, cases: cases))
            try data.write(to: file, options: .atomic)
        } catch {
            fatalError("Could not retain XCTest execution receipt: \(error)")
        }
    }
}

@_cdecl("burin_install_xctest_receipts")
public func installXCTestReceipts() {
    guard let directory = ProcessInfo.processInfo.environment["BURIN_XCTEST_RECEIPTS_DIR"] else { return }
    guard !directory.isEmpty else { fatalError("XCTest receipt directory is empty") }
    XCTestObservationCenter.shared.addTestObserver(XCTestReceiptObserver(directory: directory))
}

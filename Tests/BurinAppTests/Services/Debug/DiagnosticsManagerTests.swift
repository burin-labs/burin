import XCTest
import LSPClient
@testable import BurinApp

@MainActor
final class DiagnosticsManagerTests: XCTestCase {
    func testUpdateDiagnostics() {
        let manager = DiagnosticsManager()
        let entries = [
            DiagnosticEntry(filePath: "test.swift", line: 0, startCharacter: 0, endCharacter: 5,
                          message: "error here", severity: .error, source: "swift"),
            DiagnosticEntry(filePath: "test.swift", line: 2, startCharacter: 0, endCharacter: 10,
                          message: "warning here", severity: .warning, source: "swift")
        ]
        manager.updateDiagnostics(forFile: "test.swift", entries: entries)

        XCTAssertEqual(manager.errorCount, 1)
        XCTAssertEqual(manager.warningCount, 1)
        XCTAssertEqual(manager.diagnostics(forFile: "test.swift").count, 2)
    }

    func testClearDiagnostics() {
        let manager = DiagnosticsManager()
        let entry = DiagnosticEntry(filePath: "a.swift", line: 0, startCharacter: 0, endCharacter: 5,
                                    message: "err", severity: .error, source: nil)
        manager.updateDiagnostics(forFile: "a.swift", entries: [entry])
        XCTAssertEqual(manager.errorCount, 1)

        manager.clearDiagnostics(forFile: "a.swift")
        XCTAssertEqual(manager.errorCount, 0)
        XCTAssertTrue(manager.diagnostics(forFile: "a.swift").isEmpty)
    }

    func testClearAll() {
        let manager = DiagnosticsManager()
        manager.updateDiagnostics(forFile: "a.swift", entries: [
            DiagnosticEntry(filePath: "a.swift", line: 0, startCharacter: 0, endCharacter: 5,
                          message: "err", severity: .error, source: nil)
        ])
        manager.updateDiagnostics(forFile: "b.swift", entries: [
            DiagnosticEntry(filePath: "b.swift", line: 0, startCharacter: 0, endCharacter: 5,
                          message: "warn", severity: .warning, source: nil)
        ])
        XCTAssertEqual(manager.diagnostics.count, 2)

        manager.clearAll()
        XCTAssertTrue(manager.diagnostics.isEmpty)
    }

    func testSeverityOrdering() {
        XCTAssertTrue(DiagnosticEntry.Severity.error < DiagnosticEntry.Severity.warning)
        XCTAssertTrue(DiagnosticEntry.Severity.warning < DiagnosticEntry.Severity.info)
        XCTAssertTrue(DiagnosticEntry.Severity.info < DiagnosticEntry.Severity.hint)
    }

    func testSeverityLabels() {
        XCTAssertEqual(DiagnosticEntry.Severity.error.label, "error")
        XCTAssertEqual(DiagnosticEntry.Severity.warning.label, "warning")
        XCTAssertEqual(DiagnosticEntry.Severity.info.label, "info")
        XCTAssertEqual(DiagnosticEntry.Severity.hint.label, "hint")
    }

    func testGutterMarks() {
        let entries = [
            DiagnosticEntry(filePath: "t.swift", line: 5, startCharacter: 0, endCharacter: 5,
                          message: "error 1", severity: .error, source: nil),
            DiagnosticEntry(filePath: "t.swift", line: 5, startCharacter: 10, endCharacter: 15,
                          message: "warning on same line", severity: .warning, source: nil),
            DiagnosticEntry(filePath: "t.swift", line: 10, startCharacter: 0, endCharacter: 3,
                          message: "info", severity: .info, source: nil)
        ]

        let marks = entries.gutterMarks()
        XCTAssertEqual(marks.count, 2)  // 2 distinct lines

        let line5 = marks.first { $0.id == 5 }
        XCTAssertNotNil(line5)
        XCTAssertEqual(line5?.severity, .error)  // worst severity wins
        XCTAssertEqual(line5?.count, 2)
        XCTAssertEqual(line5?.messages.count, 2)

        let line10 = marks.first { $0.id == 10 }
        XCTAssertNotNil(line10)
        XCTAssertEqual(line10?.severity, .info)
    }

    func testDiagnosticsForNonexistentFile() {
        let manager = DiagnosticsManager()
        XCTAssertTrue(manager.diagnostics(forFile: "nonexistent.swift").isEmpty)
    }

    func testHarnDiagnosticCarriesCodeAndSafety() {
        let entry = DiagnosticEntry(
            filePath: "x.harn",
            line: 0,
            startCharacter: 0,
            endCharacter: 5,
            message: "cannot infer",
            severity: .error,
            source: "harn",
            code: "HARN-TYP-014",
            repairId: "type/infer-annotation",
            safety: .behaviorPreserving
        )
        XCTAssertTrue(entry.isHarnDiagnostic)
        XCTAssertEqual(entry.code, "HARN-TYP-014")
        XCTAssertEqual(entry.safety, .behaviorPreserving)
    }

    func testNonHarnDiagnosticIsNotMarkedAsHarn() {
        let entry = DiagnosticEntry(
            filePath: "x.swift",
            line: 0,
            startCharacter: 0,
            endCharacter: 5,
            message: "use of undeclared identifier",
            severity: .error,
            source: "swiftc",
            code: "E0425"
        )
        XCTAssertFalse(entry.isHarnDiagnostic)
        XCTAssertNil(entry.safety)
    }

    func testHarnSafetyStyleMapsEveryClassToDistinctIcon() {
        let icons = Set(HarnDiagnosticSafety.allCases.map(HarnSafetyStyle.icon(for:)))
        XCTAssertEqual(icons.count, HarnDiagnosticSafety.allCases.count,
                       "Each safety class should map to a distinct SF Symbol")
    }

    func testHarnSafetyStyleLabelEchoesWireValue() {
        // The chip label intentionally echoes the wire string so users
        // can grep / cross-reference against harn-lsp output.
        for safety in HarnDiagnosticSafety.allCases {
            XCTAssertEqual(HarnSafetyStyle.label(for: safety), safety.rawValue)
        }
    }

    func testMultipleFilesDiagnostics() {
        let manager = DiagnosticsManager()
        manager.updateDiagnostics(forFile: "a.swift", entries: [
            DiagnosticEntry(filePath: "a.swift", line: 0, startCharacter: 0, endCharacter: 5,
                          message: "err1", severity: .error, source: nil),
            DiagnosticEntry(filePath: "a.swift", line: 1, startCharacter: 0, endCharacter: 5,
                          message: "err2", severity: .error, source: nil)
        ])
        manager.updateDiagnostics(forFile: "b.swift", entries: [
            DiagnosticEntry(filePath: "b.swift", line: 0, startCharacter: 0, endCharacter: 5,
                          message: "warn1", severity: .warning, source: nil)
        ])

        XCTAssertEqual(manager.errorCount, 2)
        XCTAssertEqual(manager.warningCount, 1)
    }
}

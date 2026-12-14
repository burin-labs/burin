import XCTest
@testable import BurinApp
@testable import LSPClient

final class LSPContextProviderTests: XCTestCase {

    // MARK: - Symbol Outline Formatting

    @MainActor
    func testFormatSymbolOutlineEmpty() {
        let provider = LSPContextProvider.shared
        let result = provider.formatSymbolOutline(symbols: [], fileName: "test.swift")
        XCTAssertEqual(result, "")
    }

    @MainActor
    func testFormatSymbolOutlineWithSymbols() {
        let provider = LSPContextProvider.shared
        let symbols: [LSPSymbolInfo] = [
            LSPSymbolInfo(
                name: "AppConfig",
                kind: 23, // struct
                location: LSPLocation(
                    uri: "file:///test.swift",
                    range: LSPRange(
                        start: LSPPosition(line: 5, character: 0),
                        end: LSPPosition(line: 20, character: 1)
                    )
                )
            ),
            LSPSymbolInfo(
                name: "loadConfig",
                kind: 12, // function
                location: LSPLocation(
                    uri: "file:///test.swift",
                    range: LSPRange(
                        start: LSPPosition(line: 22, character: 0),
                        end: LSPPosition(line: 30, character: 1)
                    )
                )
            ),
            LSPSymbolInfo(
                name: "NetworkService",
                kind: 5, // class
                location: LSPLocation(
                    uri: "file:///test.swift",
                    range: LSPRange(
                        start: LSPPosition(line: 32, character: 0),
                        end: LSPPosition(line: 80, character: 1)
                    )
                )
            )
        ]

        let result = provider.formatSymbolOutline(symbols: symbols, fileName: "test.swift")
        XCTAssertTrue(result.contains("Document outline (test.swift)"), "result: \(result)")
        XCTAssertTrue(result.contains("AppConfig"), "Should include struct name")
        XCTAssertTrue(result.contains("loadConfig"), "Should include function name")
        XCTAssertTrue(result.contains("NetworkService"), "Should include class name")
        XCTAssertTrue(result.contains("[class]"), "Should group by kind")
        XCTAssertTrue(result.contains("[struct]"), "Should group by kind")
        XCTAssertTrue(result.contains("[function]"), "Should group by kind")
        XCTAssertTrue(result.contains("L6"), "Should show 1-based line numbers")
        XCTAssertTrue(result.contains("L23"), "Should show 1-based line numbers")
        XCTAssertTrue(result.contains("L33"), "Should show 1-based line numbers")
    }

    @MainActor
    func testFormatSymbolOutlineRespectsLimit() {
        let provider = LSPContextProvider.shared
        // Create more symbols than the limit
        let symbols = (0..<60).map { i in
            LSPSymbolInfo(
                name: "symbol_\(i)",
                kind: 12, // function
                location: LSPLocation(
                    uri: "file:///test.swift",
                    range: LSPRange(
                        start: LSPPosition(line: i, character: 0),
                        end: LSPPosition(line: i + 5, character: 1)
                    )
                )
            )
        }

        let result = provider.formatSymbolOutline(symbols: symbols, fileName: "test.swift")
        // Should not contain symbols beyond the limit
        let symbolCount = result.components(separatedBy: "symbol_").count - 1
        XCTAssertLessThanOrEqual(symbolCount, LSPContextProvider.maxSymbolsInPrompt,
                                  "Should respect max symbols limit; got \(symbolCount)")
    }

    // MARK: - Diagnostics Formatting

    @MainActor
    func testFormatDiagnosticsEmpty() {
        let provider = LSPContextProvider.shared
        let result = provider.formatDiagnostics(diagnostics: [], fileName: "test.swift")
        XCTAssertEqual(result, "")
    }

    @MainActor
    func testFormatDiagnosticsWithErrors() {
        let provider = LSPContextProvider.shared
        let diagnostics = [
            DiagnosticEntry(
                filePath: "/test.swift",
                line: 10,
                startCharacter: 0,
                endCharacter: 5,
                message: "Use of undeclared type 'Foo'",
                severity: .error,
                source: "swift"
            ),
            DiagnosticEntry(
                filePath: "/test.swift",
                line: 20,
                startCharacter: 0,
                endCharacter: 10,
                message: "Variable 'x' was never used",
                severity: .warning,
                source: "swift"
            )
        ]

        let result = provider.formatDiagnostics(diagnostics: diagnostics, fileName: "test.swift")
        XCTAssertTrue(result.contains("Diagnostics (test.swift)"), "result: \(result)")
        XCTAssertTrue(result.contains("[ERR]"), "Should mark errors")
        XCTAssertTrue(result.contains("[WARN]"), "Should mark warnings")
        XCTAssertTrue(result.contains("L11"), "Should show 1-based line: \(result)")
        XCTAssertTrue(result.contains("L21"), "Should show 1-based line: \(result)")
        XCTAssertTrue(result.contains("undeclared type"), "Should include message")
        XCTAssertTrue(result.contains("never used"), "Should include message")
    }

    @MainActor
    func testFormatDiagnosticsErrorsBeforeWarnings() {
        let provider = LSPContextProvider.shared
        let diagnostics = [
            DiagnosticEntry(
                filePath: "/test.swift",
                line: 20,
                startCharacter: 0,
                endCharacter: 5,
                message: "Warning message",
                severity: .warning,
                source: "swift"
            ),
            DiagnosticEntry(
                filePath: "/test.swift",
                line: 10,
                startCharacter: 0,
                endCharacter: 5,
                message: "Error message",
                severity: .error,
                source: "swift"
            )
        ]

        let result = provider.formatDiagnostics(diagnostics: diagnostics, fileName: "test.swift")
        let errIndex = result.range(of: "[ERR]")?.lowerBound
        let warnIndex = result.range(of: "[WARN]")?.lowerBound
        XCTAssertNotNil(errIndex)
        XCTAssertNotNil(warnIndex)
        if let errIdx = errIndex, let warnIdx = warnIndex {
            XCTAssertTrue(errIdx < warnIdx, "Errors should appear before warnings")
        }
    }

    @MainActor
    func testFormatDiagnosticsRespectsLimit() {
        let provider = LSPContextProvider.shared
        let diagnostics = (0..<20).map { i in
            DiagnosticEntry(
                filePath: "/test.swift",
                line: i,
                startCharacter: 0,
                endCharacter: 5,
                message: "Error \(i)",
                severity: .error,
                source: "swift"
            )
        }

        let result = provider.formatDiagnostics(diagnostics: diagnostics, fileName: "test.swift")
        let errorCount = result.components(separatedBy: "[ERR]").count - 1
        XCTAssertLessThanOrEqual(errorCount, LSPContextProvider.maxDiagnosticsInPrompt,
                                  "Should respect max diagnostics limit; got \(errorCount)")
    }

    @MainActor
    func testFormatDiagnosticsIgnoresInfoAndHints() {
        let provider = LSPContextProvider.shared
        let diagnostics = [
            DiagnosticEntry(
                filePath: "/test.swift",
                line: 1,
                startCharacter: 0,
                endCharacter: 5,
                message: "Info message",
                severity: .info,
                source: "swift"
            ),
            DiagnosticEntry(
                filePath: "/test.swift",
                line: 2,
                startCharacter: 0,
                endCharacter: 5,
                message: "Hint message",
                severity: .hint,
                source: "swift"
            )
        ]

        let result = provider.formatDiagnostics(diagnostics: diagnostics, fileName: "test.swift")
        XCTAssertEqual(result, "", "Should not include info/hint diagnostics")
    }

    // MARK: - Full Context Formatting

    @MainActor
    func testFormatContextCombinesSymbolsAndDiagnostics() {
        let provider = LSPContextProvider.shared
        let symbols = [
            LSPSymbolInfo(
                name: "MyClass",
                kind: 5,
                location: LSPLocation(
                    uri: "file:///test.swift",
                    range: LSPRange(
                        start: LSPPosition(line: 0, character: 0),
                        end: LSPPosition(line: 10, character: 1)
                    )
                )
            )
        ]
        let diagnostics = [
            DiagnosticEntry(
                filePath: "/test.swift",
                line: 5,
                startCharacter: 0,
                endCharacter: 10,
                message: "Type mismatch",
                severity: .error,
                source: "swift"
            )
        ]

        let result = provider.formatContext(
            filePath: "/test.swift",
            symbols: symbols,
            diagnostics: diagnostics
        )

        XCTAssertTrue(result.contains("Document outline"))
        XCTAssertTrue(result.contains("MyClass"))
        XCTAssertTrue(result.contains("Diagnostics"))
        XCTAssertTrue(result.contains("Type mismatch"))
    }

    @MainActor
    func testFormatContextEmptyWhenNoData() {
        let provider = LSPContextProvider.shared
        let result = provider.formatContext(
            filePath: "/test.swift",
            symbols: [],
            diagnostics: []
        )
        XCTAssertEqual(result, "")
    }

    // MARK: - Symbol Kind Mapping

    @MainActor
    func testSymbolKindNameMapping() {
        let provider = LSPContextProvider.shared
        XCTAssertEqual(provider.symbolKindName(5), "class")
        XCTAssertEqual(provider.symbolKindName(6), "method")
        XCTAssertEqual(provider.symbolKindName(7), "property")
        XCTAssertEqual(provider.symbolKindName(10), "enum")
        XCTAssertEqual(provider.symbolKindName(11), "interface")
        XCTAssertEqual(provider.symbolKindName(12), "function")
        XCTAssertEqual(provider.symbolKindName(13), "variable")
        XCTAssertEqual(provider.symbolKindName(23), "struct")
        XCTAssertEqual(provider.symbolKindName(999), "other")
    }

    // MARK: - Clear

    @MainActor
    func testClearResetsContext() {
        let provider = LSPContextProvider.shared
        // Set some state by formatting directly
        provider.clear()
        XCTAssertEqual(provider.currentContext, "")
    }
}

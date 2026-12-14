import XCTest
@testable import BurinApp

@MainActor
final class SmartContextTests: XCTestCase {

    func testContainingScopeDetection() throws {
        let provider = EditorStateProvider.shared
        let original = (provider.activeFilePath, provider.cursorLine, provider.visibleLineRange, provider.projectRoot)
        defer {
            provider.activeFilePath = original.0
            provider.cursorLine = original.1
            provider.visibleLineRange = original.2
            provider.projectRoot = original.3
        }

        let tempFile = NSTemporaryDirectory() + "smart-ctx-test.swift"
        let code = """
        import Foundation

        func greet(name: String) -> String {
            let greeting = "Hello, \\(name)!"
            return greeting
        }

        func farewell(name: String) -> String {
            return "Goodbye, \\(name)!"
        }
        """
        try code.write(toFile: tempFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: tempFile) }

        provider.activeFilePath = tempFile
        provider.projectRoot = NSTemporaryDirectory()
        provider.cursorLine = 4  // Inside greet function
        provider.visibleLineRange = 1...10

        let context = provider.visibleFileContext()
        XCTAssertNotNil(context)
        // Should mention the containing scope
        XCTAssertTrue(context!.contains("func greet"), "Should detect containing function")
        // Should include the import
        XCTAssertTrue(context!.contains("import Foundation") || context!.contains("Import"), "Should include imports")
    }

    func testFallbackToVisibleLines() throws {
        let provider = EditorStateProvider.shared
        let original = (provider.activeFilePath, provider.cursorLine, provider.visibleLineRange, provider.projectRoot)
        defer {
            provider.activeFilePath = original.0
            provider.cursorLine = original.1
            provider.visibleLineRange = original.2
            provider.projectRoot = original.3
        }

        let tempFile = NSTemporaryDirectory() + "smart-ctx-test2.txt"
        // Plain text file with no function declarations
        let code = "line 1\nline 2\nline 3\nline 4\nline 5\n"
        try code.write(toFile: tempFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: tempFile) }

        provider.activeFilePath = tempFile
        provider.projectRoot = NSTemporaryDirectory()
        provider.cursorLine = 3
        provider.visibleLineRange = 1...5

        let context = provider.visibleFileContext()
        XCTAssertNotNil(context)
        // Should fall back to visible lines
        XCTAssertTrue(context!.contains("line 1"))
        XCTAssertTrue(context!.contains("line 5"))
    }

    func testPythonScopeDetection() throws {
        let provider = EditorStateProvider.shared
        let original = (provider.activeFilePath, provider.cursorLine, provider.visibleLineRange, provider.projectRoot)
        defer {
            provider.activeFilePath = original.0
            provider.cursorLine = original.1
            provider.visibleLineRange = original.2
            provider.projectRoot = original.3
        }

        let tempFile = NSTemporaryDirectory() + "smart-ctx-test.py"
        let code = """
        import os

        def process_file(path):
            with open(path) as f:
                content = f.read()
            return content

        def main():
            print("hello")
        """
        try code.write(toFile: tempFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: tempFile) }

        provider.activeFilePath = tempFile
        provider.projectRoot = NSTemporaryDirectory()
        provider.cursorLine = 5  // Inside process_file
        provider.visibleLineRange = 1...10

        let context = provider.visibleFileContext()
        XCTAssertNotNil(context)
        XCTAssertTrue(context!.contains("def process_file"), "Should detect Python function scope")
    }

    func testImportExtraction() throws {
        let provider = EditorStateProvider.shared
        let original = (provider.activeFilePath, provider.cursorLine, provider.visibleLineRange, provider.projectRoot)
        defer {
            provider.activeFilePath = original.0
            provider.cursorLine = original.1
            provider.visibleLineRange = original.2
            provider.projectRoot = original.3
        }

        let tempFile = NSTemporaryDirectory() + "smart-ctx-imports.ts"
        let code = """
        import React from 'react'
        import { useState } from 'react'

        function App() {
            const [count, setCount] = useState(0)
            return <div>{count}</div>
        }
        """
        try code.write(toFile: tempFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: tempFile) }

        provider.activeFilePath = tempFile
        provider.projectRoot = NSTemporaryDirectory()
        provider.cursorLine = 5
        provider.visibleLineRange = 1...7

        let context = provider.visibleFileContext()
        XCTAssertNotNil(context)
        XCTAssertTrue(context!.contains("import React") || context!.contains("Imports:"), "Should extract imports")
    }
}

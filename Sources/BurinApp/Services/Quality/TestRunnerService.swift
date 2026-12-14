//
//  TestRunnerService.swift
//  burin
//
//  Detects test frameworks, discovers test functions in source files, and runs
//  tests via configurable shell commands. Supports Swift (XCTest), JavaScript/
//  TypeScript (jest/vitest/mocha), Python (pytest), Go, and Rust.
//

import Foundation
import Combine
import BurinCore
import os
import LSPClient

private let testRunnerLog = Logger(subsystem: "com.burin.code", category: "TestRunner")

// MARK: - Test item

struct TestItem: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let line: Int        // 0-based
    let kind: TestKind

    enum TestKind: Equatable, Sendable {
        case testFunction
        case testClass
        case testSuite
    }
}

// MARK: - Test run result

enum TestRunStatus {
    case idle
    case running
    case passed
    case failed(String)
}

// MARK: - Test runner config

struct TestRunnerConfig: Codable, Equatable {
    /// Shell command to run all tests (e.g. "swift test", "npm test", "pytest")
    var testAllCommand: String
    /// Shell command to run a single test file. Use {file} as placeholder.
    var testFileCommand: String
    /// Shell command to run a single test. Use {file} and {test} as placeholders.
    var testSingleCommand: String
    /// Whether this config was auto-detected or manually set
    var isAutoDetected: Bool = true
}

// MARK: - Test runner service

@MainActor
final class TestRunnerService: ObservableObject {
    static let shared = TestRunnerService()

    @Published var config: TestRunnerConfig?
    @Published var testItems: [String: [TestItem]] = [:]  // filePath → items
    @Published var runStatus: TestRunStatus = .idle
    @Published var lastOutput: String = ""

    // MARK: - Auto-detection

    /// Detect the test runner for a project by checking for config files.
    func detectTestRunner(projectRoot: String) {
        let fm = FileManager.default

        // Check for custom config first
        if let saved = loadSavedConfig(projectRoot: projectRoot) {
            config = saved
            return
        }

        // Swift (Package.swift)
        if fm.fileExists(atPath: projectRoot + "/Package.swift") {
            config = TestRunnerConfig(
                testAllCommand: "swift test",
                testFileCommand: "swift test --filter {test}",
                testSingleCommand: "swift test --filter {test}"
            )
            return
        }

        // Node.js — check package.json for test script and framework
        if let detected = detectNodeTestRunner(projectRoot: projectRoot, fm: fm) {
            config = detected
            return
        }

        // Python
        if fm.fileExists(atPath: projectRoot + "/pytest.ini") ||
           fm.fileExists(atPath: projectRoot + "/setup.cfg") ||
           fm.fileExists(atPath: projectRoot + "/pyproject.toml") {
            config = TestRunnerConfig(
                testAllCommand: "pytest",
                testFileCommand: "pytest {file}",
                testSingleCommand: "pytest {file}::{test}"
            )
            return
        }

        // Go
        if fm.fileExists(atPath: projectRoot + "/go.mod") {
            config = TestRunnerConfig(
                testAllCommand: "go test ./...",
                testFileCommand: "go test -run . {file}",
                testSingleCommand: "go test -run {test} ./..."
            )
            return
        }

        // Rust
        if fm.fileExists(atPath: projectRoot + "/Cargo.toml") {
            config = TestRunnerConfig(
                testAllCommand: "cargo test",
                testFileCommand: "cargo test",
                testSingleCommand: "cargo test {test}"
            )
            return
        }

        config = nil
    }

    private func detectNodeTestRunner(projectRoot: String, fm: FileManager) -> TestRunnerConfig? {
        let packageJsonPath = projectRoot + "/package.json"
        guard fm.fileExists(atPath: packageJsonPath) else { return nil }

        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: packageJsonPath))
        } catch {
            testRunnerLog.error("Failed to read package.json for test runner detection at \(packageJsonPath, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return nil
        }

        let json: [String: Any]
        do {
            guard let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                testRunnerLog.error("package.json for test runner detection was not a JSON object at \(packageJsonPath, privacy: .private(mask: .hash))")
                return nil
            }
            json = parsed
        } catch {
            testRunnerLog.error("Failed to parse package.json for test runner detection at \(packageJsonPath, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return nil
        }

        let deps = (json["devDependencies"] as? [String: Any]) ?? [:]
        let allDeps = deps.merging((json["dependencies"] as? [String: Any]) ?? [:]) { a, _ in a }

        if allDeps["vitest"] != nil {
            return TestRunnerConfig(testAllCommand: "npx vitest run", testFileCommand: "npx vitest run {file}", testSingleCommand: "npx vitest run -t '{test}'")
        }
        if allDeps["jest"] != nil {
            return TestRunnerConfig(testAllCommand: "npx jest", testFileCommand: "npx jest {file}", testSingleCommand: "npx jest -t '{test}'")
        }
        if allDeps["mocha"] != nil {
            return TestRunnerConfig(testAllCommand: "npx mocha", testFileCommand: "npx mocha {file}", testSingleCommand: "npx mocha --grep '{test}'")
        }
        if let scripts = json["scripts"] as? [String: Any], scripts["test"] != nil {
            return TestRunnerConfig(testAllCommand: "npm test", testFileCommand: "npm test -- {file}", testSingleCommand: "npm test -- -t '{test}'")
        }
        return nil
    }

    // MARK: - Test discovery from source

    /// Scan file content for test functions/classes. Returns test items with line numbers.
    nonisolated func discoverTests(in content: String, language: String, filePath: String) -> [TestItem] {
        let lines = content.components(separatedBy: "\n")
        switch language {
        case "swift": return discoverSwiftTests(lines: lines, filePath: filePath)
        case "typescript", "javascript", "typescriptreact", "javascriptreact":
            return discoverJSTests(lines: lines, filePath: filePath)
        case "python": return discoverPythonTests(lines: lines, filePath: filePath)
        case "go": return discoverGoTests(lines: lines, filePath: filePath)
        case "rust": return discoverRustTests(lines: lines, filePath: filePath)
        default: return []
        }
    }

    private nonisolated func discoverSwiftTests(lines: [String], filePath: String) -> [TestItem] {
        var items: [TestItem] = []
        for (i, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("func test") && trimmed.contains("()"),
               let name = extractFunctionName(from: trimmed) {
                items.append(TestItem(id: "\(filePath):\(name)", name: name, line: i, kind: .testFunction))
            }
            if trimmed.contains("XCTestCase") && (trimmed.hasPrefix("class ") || trimmed.hasPrefix("final class ")),
               let className = extractClassName(from: trimmed) {
                items.append(TestItem(id: "\(filePath):\(className)", name: className, line: i, kind: .testClass))
            }
        }
        return items
    }

    private nonisolated func discoverJSTests(lines: [String], filePath: String) -> [TestItem] {
        let testPrefixes = ["it(", "it.only(", "test(", "test.only("]
        let suitePrefixes = ["describe(", "describe.only("]
        var items: [TestItem] = []
        for (i, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let name = testPrefixes.lazy.compactMap({ self.extractJSTestName(from: trimmed, prefix: $0) }).first {
                items.append(TestItem(id: "\(filePath):\(i):\(name)", name: name, line: i, kind: .testFunction))
            }
            if let name = suitePrefixes.lazy.compactMap({ self.extractJSTestName(from: trimmed, prefix: $0) }).first {
                items.append(TestItem(id: "\(filePath):\(i):\(name)", name: name, line: i, kind: .testSuite))
            }
        }
        return items
    }

    private nonisolated func discoverPythonTests(lines: [String], filePath: String) -> [TestItem] {
        var items: [TestItem] = []
        for (i, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("def test_") || trimmed.hasPrefix("def test "),
               let name = extractPythonFuncName(from: trimmed) {
                items.append(TestItem(id: "\(filePath):\(name)", name: name, line: i, kind: .testFunction))
            }
            if trimmed.hasPrefix("class Test"), let className = extractPythonClassName(from: trimmed) {
                items.append(TestItem(id: "\(filePath):\(className)", name: className, line: i, kind: .testClass))
            }
        }
        return items
    }

    private nonisolated func discoverGoTests(lines: [String], filePath: String) -> [TestItem] {
        var items: [TestItem] = []
        for (i, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("func Test") && trimmed.contains("*testing.T"),
               let name = extractFunctionName(from: trimmed) {
                items.append(TestItem(id: "\(filePath):\(name)", name: name, line: i, kind: .testFunction))
            }
        }
        return items
    }

    private nonisolated func discoverRustTests(lines: [String], filePath: String) -> [TestItem] {
        var items: [TestItem] = []
        for (i, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "#[test]" && i + 1 < lines.count {
                let nextLine = lines[i + 1].trimmingCharacters(in: .whitespaces)
                if nextLine.hasPrefix("fn "), let name = extractRustFuncName(from: nextLine) {
                    items.append(TestItem(id: "\(filePath):\(name)", name: name, line: i + 1, kind: .testFunction))
                }
            }
        }
        return items
    }

    // MARK: - Run tests

    func runAllTests(projectRoot: String) {
        guard let config else { return }
        runCommand(config.testAllCommand, projectRoot: projectRoot)
    }

    func runTestFile(filePath: String, projectRoot: String) {
        guard let config else { return }
        let relativePath = filePath.hasPrefix(projectRoot)
            ? String(filePath.dropFirst(projectRoot.count + 1))
            : filePath
        let cmd = config.testFileCommand
            .replacingOccurrences(of: "{file}", with: relativePath)
        runCommand(cmd, projectRoot: projectRoot)
    }

    func runSingleTest(testName: String, filePath: String, projectRoot: String) {
        guard let config else { return }
        let relativePath = filePath.hasPrefix(projectRoot)
            ? String(filePath.dropFirst(projectRoot.count + 1))
            : filePath
        let cmd = config.testSingleCommand
            .replacingOccurrences(of: "{test}", with: testName)
            .replacingOccurrences(of: "{file}", with: relativePath)
        runCommand(cmd, projectRoot: projectRoot)
    }

    private func runCommand(_ command: String, projectRoot: String) {
        runStatus = .running
        lastOutput = ""

        Task {
            do {
                let result = try await executeProcess(command: command, workingDirectory: projectRoot)
                lastOutput = result.output
                runStatus = result.exitCode == 0 ? .passed : .failed(result.output)
            } catch {
                lastOutput = error.localizedDescription
                runStatus = .failed(error.localizedDescription)
            }

            // After test run completes, refresh coverage data
            CoverageService.shared.collect()
        }
    }

    private func executeProcess(command: String, workingDirectory: String) async throws -> (output: String, exitCode: Int32) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                let pipe = Pipe()
                let errPipe = Pipe()

                process.executableURL = URL(fileURLWithPath: ShellPathResolver.preferredShell())
                process.arguments = ["-c", command]
                process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)
                process.standardOutput = pipe
                process.standardError = errPipe

                var env = ProcessInfo.processInfo.environment
                env["TERM"] = "xterm-256color"
                process.environment = env

                do {
                    try ChildProcessLaunch.launch(process)
                    process.waitUntilExit()
                    let outData = pipe.fileHandleForReading.readDataToEndOfFile()
                    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    var output = String(data: outData, encoding: .utf8) ?? ""
                    let errOutput = String(data: errData, encoding: .utf8) ?? ""
                    if !errOutput.isEmpty { output += errOutput }
                    continuation.resume(returning: (output, process.terminationStatus))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Config persistence

    private func configPath(projectRoot: String) -> String {
        projectRoot + "/.burin/test-runner.json"
    }

    func saveConfig(projectRoot: String) {
        guard let config else { return }
        let path = configPath(projectRoot: projectRoot)
        do {
            try BurinGitignoreManager.ensureProjectBurinDirectory(projectRoot: projectRoot)
            let data = try JSONEncoder().encode(config)
            try data.write(to: URL(fileURLWithPath: path))
        } catch {
            testRunnerLog.error("Failed to save test runner config at \(path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
        }
    }

    private func loadSavedConfig(projectRoot: String) -> TestRunnerConfig? {
        let path = configPath(projectRoot: projectRoot)
        guard let data = FileManager.default.contents(atPath: path) else {
            return nil
        }
        do {
            return try JSONDecoder().decode(TestRunnerConfig.self, from: data)
        } catch {
            testRunnerLog.error("Failed to load test runner config at \(path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - String parsing helpers

    private nonisolated func extractFunctionName(from line: String) -> String? {
        guard let funcStart = line.range(of: "func ")?.upperBound else { return nil }
        let rest = line[funcStart...]
        guard let parenIdx = rest.firstIndex(of: "(") else { return nil }
        let name = String(rest[..<parenIdx]).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    private nonisolated func extractClassName(from line: String) -> String? {
        guard let classStart = line.range(of: "class ")?.upperBound else { return nil }
        let rest = line[classStart...]
        let end = rest.firstIndex(where: { $0 == ":" || $0 == " " || $0 == "{" }) ?? rest.endIndex
        let name = String(rest[..<end]).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    private nonisolated func extractJSTestName(from line: String, prefix: String) -> String? {
        guard line.hasPrefix(prefix) else { return nil }
        let rest = line.dropFirst(prefix.count)
        // Extract string between quotes: "name" or 'name'
        guard let quoteChar = rest.first, quoteChar == "\"" || quoteChar == "'" || quoteChar == "`" else { return nil }
        let afterQuote = rest.dropFirst()
        guard let closeIdx = afterQuote.firstIndex(of: quoteChar) else { return nil }
        return String(afterQuote[..<closeIdx])
    }

    private nonisolated func extractPythonFuncName(from line: String) -> String? {
        guard let defStart = line.range(of: "def ")?.upperBound else { return nil }
        let rest = line[defStart...]
        guard let parenIdx = rest.firstIndex(of: "(") else { return nil }
        let name = String(rest[..<parenIdx]).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    private nonisolated func extractPythonClassName(from line: String) -> String? {
        guard let classStart = line.range(of: "class ")?.upperBound else { return nil }
        let rest = line[classStart...]
        let end = rest.firstIndex(where: { $0 == "(" || $0 == ":" || $0 == " " }) ?? rest.endIndex
        let name = String(rest[..<end]).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    private nonisolated func extractRustFuncName(from line: String) -> String? {
        guard let fnStart = line.range(of: "fn ")?.upperBound else { return nil }
        let rest = line[fnStart...]
        guard let parenIdx = rest.firstIndex(of: "(") else { return nil }
        let name = String(rest[..<parenIdx]).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    private init() {}
}

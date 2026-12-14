//
//  TemplateValidatorTests.swift
//  BurinCoreTests
//
//  Regression coverage for template compile-check command rendering and
//  scratch-file cleanup. Command rendering uses an injected runner;
//  shell-escaping regressions also exercise literal arguments through sh.
//

import Foundation
import XCTest
@testable import BurinCore

final class TemplateValidatorTests: XCTestCase {
    private var tempDir: String!

    override func setUp() {
        super.setUp()
        tempDir = NSTemporaryDirectory() + "burin template validator test-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: tempDir)
        super.tearDown()
    }

    func testValidateAppendsFileArgToKnownFastCheckCommands() throws {
        let recorder = CommandInvocationRecorder()
        let validator = TemplateValidator(projectRoot: tempDir, runner: recorder.runner)
        let template = Template(
            id: "swift-template-validation",
            label: "Swift",
            description: "Validates a generated template",
            category: "unit-test",
            language: "swift",
            scope: .file,
            fileName: "swift.tmpl"
        )

        let result = validator.validate(
            template: template,
            content: "import Foundation\n\nlet value = 1\n",
            langConfig: try overriddenLanguageConfig(for: "swift", fastCheck: "swiftc -typecheck")
        )

        XCTAssertTrue(result.passed)
        XCTAssertNil(result.error)
        let invocation = try XCTUnwrap(recorder.invocations.first)
        let renderedShellCommand = try XCTUnwrap(invocation.arguments.last)
        XCTAssertTrue(
            renderedShellCommand.hasPrefix("swiftc -typecheck "),
            "expected the rendered shell command to start with the original prefix, got: \(renderedShellCommand)"
        )
        XCTAssertTrue(
            renderedShellCommand.contains(TemplateValidator.tempFilePrefix),
            "expected the temp file path to be appended to the command, got: \(renderedShellCommand)"
        )
        assertNoGeneratedScratchFiles()
    }

    func testValidateSubstitutesFilePlaceholderInFastCheckCommand() throws {
        let recorder = CommandInvocationRecorder()
        let validator = TemplateValidator(projectRoot: tempDir, runner: recorder.runner)
        let template = Template(
            id: "shell-template-validation",
            label: "Shell",
            description: "Validates placeholder fast-check commands",
            category: "unit-test",
            language: "swift",
            scope: .file,
            fileName: "shell.tmpl"
        )

        let result = validator.validate(
            template: template,
            content: "echo \"template\"\n",
            langConfig: try overriddenLanguageConfig(
                for: "swift",
                fastCheck: "sh -c 'test -e \"$1\"' sh {file}"
            )
        )

        XCTAssertTrue(result.passed)
        XCTAssertNil(result.error)
        let invocation = try XCTUnwrap(recorder.invocations.first)
        let renderedShellCommand = try XCTUnwrap(invocation.arguments.last)
        XCTAssertFalse(
            renderedShellCommand.contains("{file}"),
            "expected the {file} placeholder to be substituted, got: \(renderedShellCommand)"
        )
        XCTAssertTrue(
            renderedShellCommand.contains(TemplateValidator.tempFilePrefix),
            "expected the temp file path to be substituted into the placeholder, got: \(renderedShellCommand)"
        )
        assertNoGeneratedScratchFiles()
    }

    func testValidateSurfacesRunnerErrorAsValidationFailure() throws {
        struct StubRunnerError: Error {}
        let validator = TemplateValidator(projectRoot: tempDir) { _, _, _ in
            throw StubRunnerError()
        }
        let template = Template(
            id: "failing-template",
            label: "Failing",
            description: "Forces the runner to throw",
            category: "unit-test",
            language: "swift",
            scope: .file,
            fileName: "failing.tmpl"
        )

        let result = validator.validate(
            template: template,
            content: "import Foundation\n",
            langConfig: try overriddenLanguageConfig(for: "swift", fastCheck: "swiftc -typecheck")
        )

        XCTAssertFalse(result.passed)
        XCTAssertNotNil(result.error)
        assertNoGeneratedScratchFiles()
    }

    func testValidateReportsCompilerOutputWhenRunnerExitsNonZero() throws {
        let validator = TemplateValidator(projectRoot: tempDir) { _, _, _ in
            SubprocessDrainResult(
                exitCode: 1,
                stdout: "",
                stderr: "error: expected expression\n"
            )
        }
        let template = Template(
            id: "broken-template",
            label: "Broken",
            description: "Surfaces the compiler error from a non-zero exit",
            category: "unit-test",
            language: "swift",
            scope: .file,
            fileName: "broken.tmpl"
        )

        let result = validator.validate(
            template: template,
            content: "let value = ?\n",
            langConfig: try overriddenLanguageConfig(for: "swift", fastCheck: "swiftc -typecheck")
        )

        XCTAssertFalse(result.passed)
        XCTAssertEqual(result.error, "error: expected expression")
        assertNoGeneratedScratchFiles()
    }

    func testInitSweepsOldAndCurrentTemplateScratchFiles() throws {
        let staleCurrent = (tempDir as NSString).appendingPathComponent(".burin_template_check_generated.swift")
        let staleCurrentWithSuffix = (tempDir as NSString).appendingPathComponent(".burin_template_check_generated-old.swift")
        let staleLegacy = (tempDir as NSString).appendingPathComponent("burin_template_check_generated.swift")

        try "stale".write(toFile: staleCurrent, atomically: true, encoding: .utf8)
        try "stale".write(toFile: staleCurrentWithSuffix, atomically: true, encoding: .utf8)
        try "stale".write(toFile: staleLegacy, atomically: true, encoding: .utf8)

        _ = TemplateValidator(projectRoot: tempDir)

        XCTAssertFalse(FileManager.default.fileExists(atPath: staleCurrent))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleCurrentWithSuffix))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleLegacy))
    }

    #if !os(Windows)
    func testShellEscapingPreservesLiteralArguments() throws {
        for value in ["", "simple-value", "/usr/local/bin", "it's a test", "user:password",
                      "hello; printf INJECTED", "`printf INJECTED`", "$(printf INJECTED)", "$HOME"] {
            let result = try SubprocessDrain.run(
                executable: "/bin/sh",
                arguments: ["-c", "printf '%s' \(TemplateValidator.shellEscape(value))"],
                currentDirectory: tempDir,
                environment: ProcessInfo.processInfo.environment,
                timeout: 5,
                drainQueueLabel: "burin.template-validator.escape-test"
            )
            XCTAssertEqual(result.exitCode, 0)
            XCTAssertEqual(result.stdout, value)
        }
    }

    func testValidateTreatsShellMetacharactersInProjectPathAsLiteral() throws {
        let hostileRoot = (tempDir as NSString).appendingPathComponent("quote' ; printf INJECTED; $(printf INJECTED) `printf INJECTED` $HOME")
        try FileManager.default.createDirectory(atPath: hostileRoot, withIntermediateDirectories: true)
        let validator = TemplateValidator(projectRoot: hostileRoot)
        let template = Template(
            id: "literal-path", label: "Literal path", description: "Checks escaped scratch paths",
            category: "unit-test", language: "swift", scope: .file, fileName: "literal.tmpl"
        )

        let result = validator.validate(
            template: template, content: "let value = 1\n",
            langConfig: try overriddenLanguageConfig(for: "swift", fastCheck: "test -f {file}")
        )

        XCTAssertTrue(result.passed, result.error ?? "validation failed")
        assertNoGeneratedScratchFiles()
    }

    #endif

    // MARK: - Helpers

    private func assertNoGeneratedScratchFiles() {
        guard let enumerator = FileManager.default.enumerator(atPath: tempDir) else { return }
        for case let path as String in enumerator {
            let fileName = (path as NSString).lastPathComponent
            XCTAssertFalse(
                fileName.hasPrefix(".burin_template_check_generated")
                || fileName.hasPrefix("burin_template_check_generated")
            )
        }
    }

    private func overriddenLanguageConfig(for extensionString: String, fastCheck: String) throws -> LanguageConfig {
        let base = try XCTUnwrap(
            LanguageConfigRegistry.shared.config(forExtension: extensionString)
        )
        let data = try JSONEncoder().encode(base)
        var dict = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        dict["fastCheck"] = fastCheck
        let modified = try JSONSerialization.data(withJSONObject: dict)
        return try JSONDecoder().decode(LanguageConfig.self, from: modified)
    }
}

/// Thread-safe collector for runner invocations. Each call to `runner`
/// records the executable + arguments + cwd and returns an exit-0
/// result, so the test can inspect exactly the command shape the
/// validator built without ever spawning a subprocess.
private final class CommandInvocationRecorder: Sendable {
    struct Invocation: Sendable {
        let executable: String
        let arguments: [String]
        let currentDirectory: String
    }

    private let storage = MutexBox(initialState: [Invocation]())

    var invocations: [Invocation] {
        storage.withLock { $0 }
    }

    var runner: TemplateValidator.CommandRunner {
        { [storage] executable, arguments, cwd in
            storage.withLock {
                $0.append(Invocation(executable: executable, arguments: arguments, currentDirectory: cwd))
            }
            return SubprocessDrainResult(exitCode: 0, stdout: "", stderr: "")
        }
    }
}

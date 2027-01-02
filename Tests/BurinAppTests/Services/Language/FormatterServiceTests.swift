import XCTest
@testable import BurinApp
import AcceptanceSupport

@MainActor
final class FormatterServiceTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "FormatterServiceTests-\(UUID().uuidString)"
        defaults = TestUserDefaults.suite(suiteName)!
    }

    override func tearDown() async throws {
        defaults = nil
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        suiteName = nil
        try await super.tearDown()
    }

    // MARK: - Trailing Whitespace Trimming

    func testTrimTrailingWhitespace() {
        let service = FormatterService(defaults: defaults)
        let input = "hello   \nworld\t\t\n  spaces  \n\n"
        let result = service.trimTrailingWhitespaceFromLines(input)
        XCTAssertEqual(result, "hello\nworld\n  spaces\n\n")
    }

    func testTrimTrailingWhitespacePreservesLeadingSpaces() {
        let service = FormatterService(defaults: defaults)
        let input = "    indented line  \n\ttabbed line\t\n"
        let result = service.trimTrailingWhitespaceFromLines(input)
        XCTAssertEqual(result, "    indented line\n\ttabbed line\n")
    }

    func testTrimTrailingWhitespaceEmptyString() {
        let service = FormatterService(defaults: defaults)
        XCTAssertEqual(service.trimTrailingWhitespaceFromLines(""), "")
    }

    func testTrimTrailingWhitespaceNoTrailing() {
        let service = FormatterService(defaults: defaults)
        let input = "clean\nlines\n"
        XCTAssertEqual(service.trimTrailingWhitespaceFromLines(input), input)
    }

    // MARK: - Indentation Detection

    func testDetectSpaceIndentation4() {
        let content = "function foo() {\n    const x = 1;\n    if (x) {\n        return x;\n    }\n}\n"
        let service = FormatterService(defaults: defaults)
        let (usesSpaces, size) = service.detectIndentation(in: content)
        XCTAssertTrue(usesSpaces)
        XCTAssertEqual(size, 4)
    }

    func testDetectSpaceIndentation2() {
        let content = "function foo() {\n  const x = 1;\n  if (x) {\n    return x;\n  }\n}\n"
        let service = FormatterService(defaults: defaults)
        let (usesSpaces, size) = service.detectIndentation(in: content)
        XCTAssertTrue(usesSpaces)
        XCTAssertEqual(size, 2)
    }

    func testDetectTabIndentationBelowALicenseHeader() {
        let header = String(repeating: "// Copyright 2026 The Authors. Licensed under the Apache License 2.0.\r\n", count: 4)
        let content = header + "function foo() {\r\n\tconst x = 1;\r\n\tif (x) {\r\n\t\treturn x;\r\n\t}\r\n}\r\n"
        let service = FormatterService(defaults: defaults)
        let (usesSpaces, _) = service.detectIndentation(in: content)
        XCTAssertFalse(usesSpaces)
    }

    func testDetectIndentationEmptyFile() {
        let service = FormatterService(defaults: defaults)
        let (usesSpaces, size) = service.detectIndentation(in: "", fallbackTabSize: 4)
        // Should fall back to defaults
        XCTAssertTrue(usesSpaces)
        XCTAssertEqual(size, 4)
    }

    // MARK: - Built-in Formatter Configs

    func testBuiltInDefaults() {
        let service = FormatterService(defaults: defaults)
        let formatters = service.availableFormatters()

        XCTAssertNotNil(formatters["typescript"])
        XCTAssertEqual(formatters["typescript"]?.command, "prettier")
        XCTAssertTrue(formatters["typescript"]?.arguments.contains("--write") ?? false)

        XCTAssertNotNil(formatters["python"])
        XCTAssertEqual(formatters["python"]?.command, "black")

        XCTAssertNotNil(formatters["swift"])
        XCTAssertEqual(formatters["swift"]?.command, "swiftformat")

        XCTAssertNotNil(formatters["rust"])
        XCTAssertEqual(formatters["rust"]?.command, "rustfmt")

        XCTAssertNotNil(formatters["go"])
        XCTAssertEqual(formatters["go"]?.command, "gofmt")
    }

    func testUserOverridesMerge() {
        let service = FormatterService(defaults: defaults)
        let original = service.formatterConfigs

        // Add an override
        service.formatterConfigs["typescript"] = FormatterConfig(command: "biome", arguments: ["format", "--write"], isEnabled: true)

        let formatters = service.availableFormatters()
        XCTAssertEqual(formatters["typescript"]?.command, "biome")

        // Built-in for python should still be there
        XCTAssertEqual(formatters["python"]?.command, "black")

        // Restore
        service.formatterConfigs = original
    }

    func testTheIndentOfAFile() {
        let service = FormatterService(defaults: defaults)
        service.tabSize = 2
        XCTAssertEqual(service.indent(of: "a\n", at: "/a.swift"), "  ", "from Settings")
        XCTAssertEqual(service.indent(of: "a\n    b\n", at: "/a.swift"), "    ", "from the text")
        for name in ["a.go", "Makefile", "GNUmakefile", "rules.mk", "a.tsv"] {
            XCTAssertEqual(service.indent(of: "a\n    b\n", at: "/" + name), "\t", name)
        }
        service.autoDetectIndentation = false
        XCTAssertEqual(service.indent(of: "a\n    b\n", at: "/a.swift"), "  ", "not from the text")
        service.useSpacesForTabs = false
        XCTAssertEqual(service.indent(of: "a\n    b\n", at: "/a.swift"), "\t")
        (service.useSpacesForTabs, service.tabSize) = (true, 0)
        XCTAssertEqual(service.indent(of: "a\n", at: nil), " ", "never empty")
    }

    // MARK: - Resolve Command

    func testResolveCommandFindsLs() {
        let service = FormatterService(defaults: defaults)
        let resolved = service.resolveCommand("ls")
        XCTAssertNotNil(resolved, "Should find 'ls' on PATH")
    }

    func testResolveCommandMissing() {
        let service = FormatterService(defaults: defaults)
        let resolved = service.resolveCommand("definitely_not_a_real_command_xyz_123")
        XCTAssertNil(resolved)
    }

    // MARK: - FormatterConfig

    func testInvalidSavedFormatterConfigsFallbackToEmptyOverrides() {
        defaults.set(Data("not-json".utf8), forKey: "burin_formatter_configs")
        let service = FormatterService(defaults: defaults)
        XCTAssertEqual(service.formatterConfigs, [:])
        XCTAssertNotNil(service.availableFormatters()["swift"])
    }
}

//
//  TemplateResolver.swift
//  BurinCore
//
//  Derives names from file paths for template placeholder replacement.
//  Language-agnostic with per-language naming conventions.
//

import Foundation

public enum TemplateResolver {

    /// Derive a test/class name from a file path.
    /// E.g., "parser_extra_test.go" → "TestParserExtra", "test_health.py" → "test_health"
    public static func deriveTestName(from filePath: String, ext: String) -> String {
        let fileName = URL(fileURLWithPath: filePath).deletingPathExtension().lastPathComponent
        let stripped = stripTestSuffixesAndPrefixes(fileName, ext: ext)
        let parts = splitNameParts(stripped)
        let snake = parts.joined(separator: "_").lowercased()
        let pascal = toPascalCase(stripped)
        switch ext.lowercased() {
        case "py":
            return snake.isEmpty ? "test_case" : "test_\(snake)"
        case "go":
            return pascal.isEmpty ? "TestCase" : "Test\(pascal)"
        case "rs":
            return snake.isEmpty ? "test_case" : "test_\(snake)"
        case "swift":
            return pascal.isEmpty ? "testCase" : "test\(pascal)"
        default:
            return pascal
        }
    }

    /// Derive a stable subject key for template matching.
    /// E.g. "parser_extra_test.go" -> "parser", "user_service_test.go" -> "user-service".
    public static func deriveTemplateSubject(
        from filePath: String,
        sourcePath: String? = nil
    ) -> String {
        let canonicalPath = (sourcePath?.isEmpty == false ? sourcePath! : filePath)
        guard !canonicalPath.isEmpty else { return "" }

        let fileName = URL(fileURLWithPath: canonicalPath).deletingPathExtension().lastPathComponent
        let ext = URL(fileURLWithPath: canonicalPath).pathExtension
        var stripped = stripTestSuffixesAndPrefixes(fileName, ext: ext).lowercased()
        stripped = stripped.replacingOccurrences(
            of: #"[^a-z0-9]+"#,
            with: "-",
            options: .regularExpression
        )
        var components = stripped
            .split(separator: "-")
            .map(String.init)
            .filter { !$0.isEmpty }

        let trailingQualifiers = Set([
            "extra", "extras", "additional", "basic", "simple", "integration",
            "e2e", "unit", "spec", "test", "tests", "example", "examples",
            "case", "cases"
        ])
        while let last = components.last, trailingQualifiers.contains(last) {
            components.removeLast()
        }

        if components.isEmpty {
            return stripped.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        }
        return components.joined(separator: "-")
    }

    /// Determine the best template category for a file path.
    public static func inferCategory(for filePath: String) -> String {
        let lower = filePath.lowercased()
        if lower.contains("integration") || lower.contains("e2e") { return "integration-test" }
        if lower.contains("__tests__") || lower.contains("_test")
            || lower.contains(".test.") || lower.contains(".spec.")
            || lower.contains("spec/") || lower.contains("tests/") {
            return "unit-test"
        }
        if lower.contains("handler") || lower.contains("controller") { return "handler" }
        if lower.contains("middleware") { return "middleware" }
        if lower.contains("model") { return "model" }
        if lower.contains("service") { return "service" }
        if lower.contains("helper") || lower.contains("util") { return "helper" }
        return "class"
    }

    // MARK: - Namespace derivation

    /// Derive the namespace/package value for a file at the given directory.
    /// Uses the language config's `namespaceDerivation` to determine the strategy:
    ///   - "dirname": last path component, lowercased (Go)
    ///   - "dotpath": directory path relative to source root, dot-separated (Java/Kotlin/C#)
    ///   - "backslash": directory path relative to source root, backslash-separated (PHP)
    /// Returns nil if the language has no namespace concept.
    public static func deriveNamespace(
        directory: String, langConfig: LanguageConfig?
    ) -> String? {
        guard let derivation = langConfig?.namespaceDerivation else { return nil }
        let dir = directory.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        switch derivation {
        case "dirname":
            guard !dir.isEmpty else { return "main" }
            let name = URL(fileURLWithPath: dir).lastPathComponent
            let safe = name.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "_" }
            return safe.isEmpty ? "main" : safe

        case "dotpath":
            let stripped = Self.stripSourceRoot(dir)
            guard !stripped.isEmpty else { return nil }
            return stripped
                .components(separatedBy: "/")
                .joined(separator: ".")

        case "backslash":
            let stripped = Self.stripSourceRoot(dir)
            guard !stripped.isEmpty else { return nil }
            return stripped
                .components(separatedBy: "/")
                .map { $0.prefix(1).uppercased() + $0.dropFirst() }
                .joined(separator: "\\")

        default:
            return nil
        }
    }

    /// Strip common source root prefixes so "src/main/java/com/example" → "com/example".
    private static let sourceRootPrefixes = [
        "src/main/java/", "src/test/java/",
        "src/main/kotlin/", "src/test/kotlin/",
        "lib/src/main/kotlin/", "lib/src/test/kotlin/",
        "app/", "src/", "lib/"
    ]

    private static func stripSourceRoot(_ dir: String) -> String {
        for prefix in sourceRootPrefixes where dir.hasPrefix(prefix) {
            return String(dir.dropFirst(prefix.count))
        }
        return dir
    }

    // MARK: - Naming helpers

    /// Suffixes to strip per file extension. Ordered longest-first so greedy match works.
    private static let testSuffixesByExt: [String: [String]] = [
        "go": ["_test"],
        "ts": [".integration.test", ".e2e.test", ".test", ".spec"],
        "tsx": [".integration.test", ".e2e.test", ".test", ".spec"],
        "js": [".integration.test", ".e2e.test", ".test", ".spec"],
        "jsx": [".integration.test", ".e2e.test", ".test", ".spec"],
        "swift": ["Tests"],
        "rb": ["_spec"],
        "java": ["Tests", "Test"],
        "kt": ["Tests", "Test"],
        "cpp": ["_test"], "c": ["_test"], "h": ["_test"], "hpp": ["_test"],
        "cs": ["Tests", "Test"],
        "rs": ["_test"],
        "php": ["Test"],
        "scala": ["Spec", "Test"]
    ]

    /// Prefixes to strip per file extension.
    private static let testPrefixesByExt: [String: [String]] = [
        "py": ["test_"]
    ]

    /// Strip test-related suffixes and prefixes from a file name.
    /// "parser_extra_test" → "parser_extra", "test_experiment_service" → "experiment_service"
    private static func stripTestSuffixesAndPrefixes(_ name: String, ext: String) -> String {
        var result = name

        if let prefixes = testPrefixesByExt[ext] {
            for prefix in prefixes where result.hasPrefix(prefix) {
                result = String(result.dropFirst(prefix.count))
                break
            }
        }

        if let suffixes = testSuffixesByExt[ext] {
            for suffix in suffixes where result.hasSuffix(suffix) {
                result = String(result.dropLast(suffix.count))
                break
            }
        }

        return result
    }

    /// Convert a snake_case or kebab-case string to PascalCase.
    /// "parser_extra" → "ParserExtra", "user-service" → "UserService"
    static func toPascalCase(_ input: String) -> String {
        guard !input.isEmpty else { return input }

        // If already PascalCase (starts with uppercase, no separators), return as-is
        if input.first?.isUppercase == true
            && !input.contains("_") && !input.contains("-") {
            return input
        }

        return input
            .components(separatedBy: CharacterSet(charactersIn: "_-"))
            .map { word in
                guard !word.isEmpty else { return "" }
                return word.prefix(1).uppercased() + word.dropFirst()
            }
            .joined()
    }

    private static func splitNameParts(_ input: String) -> [String] {
        input
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: ".", with: "_")
            .split(separator: "_")
            .map(String.init)
            .filter { !$0.isEmpty }
    }
}

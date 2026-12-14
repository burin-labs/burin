//
//  LanguageRegistry+PrimaryLanguages.swift
//  burin
//
//  Primary language definitions with LSP support (Swift, TypeScript, Python, etc.)
//

import SwiftUI

// MARK: - Primary Language Definitions

extension LanguageRegistry {

    static func buildPrimaryLanguages() -> [LanguageEntry] {
        buildCoreLSPLanguages() + buildExtendedLSPLanguages()
    }

    private static func buildCoreLSPLanguages() -> [LanguageEntry] {
        buildCoreLSPLanguagesPart1() + buildCoreLSPLanguagesPart2() + buildCoreLSPLanguagesPart3()
    }

    private static func buildCoreLSPLanguagesPart1() -> [LanguageEntry] {
        buildCoreLSPLanguagesPart1Part1() + buildCoreLSPLanguagesPart1Part2()
    }

    private static func buildCoreLSPLanguagesPart1Part1() -> [LanguageEntry] {
        [

            LanguageEntry(
                id: "swift",
                displayName: "Swift",
                extensions: ["swift"],
                icon: "swift",
                iconColor: .orange,
                commentPrefix: "//",
                blockCommentStart: "/*",
                blockCommentEnd: "*/",
                foldDetectors: .braces
            )

        ]
    }

    private static func buildCoreLSPLanguagesPart1Part2() -> [LanguageEntry] {
        [
            LanguageEntry(
                id: "typescript",
                displayName: "TypeScript",
                extensions: ["ts", "tsx"],
                icon: "t.square",
                iconColor: .blue,
                commentPrefix: "//",
                blockCommentStart: "/*",
                blockCommentEnd: "*/",
                foldDetectors: .braces
            ),

            LanguageEntry(
                id: "javascript",
                displayName: "JavaScript",
                extensions: ["js", "jsx"],
                icon: "j.square",
                iconColor: .yellow,
                commentPrefix: "//",
                blockCommentStart: "/*",
                blockCommentEnd: "*/",
                foldDetectors: .braces
            )

        ]
    }

    private static func buildCoreLSPLanguagesPart2() -> [LanguageEntry] {
        buildCoreLSPLanguagesPart2Part1() + buildCoreLSPLanguagesPart2Part2()
    }

    private static func buildCoreLSPLanguagesPart2Part1() -> [LanguageEntry] {
        [
            LanguageEntry(
                id: "python",
                displayName: "Python",
                extensions: ["py"],
                icon: "p.square",
                iconColor: .cyan,
                commentPrefix: "#",
                blockCommentStart: nil,
                blockCommentEnd: nil,
                foldDetectors: .indentation
            ),

            LanguageEntry(
                id: "rust",
                displayName: "Rust",
                extensions: ["rs"],
                icon: "r.square",
                iconColor: .orange,
                commentPrefix: "//",
                blockCommentStart: "/*",
                blockCommentEnd: "*/",
                foldDetectors: .braces
            )

        ]
    }

    private static func buildCoreLSPLanguagesPart2Part2() -> [LanguageEntry] {
        [
            LanguageEntry(
                id: "go",
                displayName: "Go",
                extensions: ["go"],
                icon: "g.square",
                iconColor: .cyan,
                commentPrefix: "//",
                blockCommentStart: "/*",
                blockCommentEnd: "*/",
                foldDetectors: .braces
            ),

            LanguageEntry(
                id: "c",
                displayName: "C",
                extensions: ["c", "h"],
                icon: "c.square",
                iconColor: .blue,
                commentPrefix: "//",
                blockCommentStart: "/*",
                blockCommentEnd: "*/",
                foldDetectors: .braces
            )

        ]
    }

    private static func buildCoreLSPLanguagesPart3() -> [LanguageEntry] {
        [
            LanguageEntry(
                id: "cpp",
                displayName: "C++",
                extensions: ["cpp", "cc", "cxx", "hpp"],
                icon: "c.square",
                iconColor: .purple,
                commentPrefix: "//",
                blockCommentStart: "/*",
                blockCommentEnd: "*/",
                foldDetectors: .braces
            )
        ]
    }

    private static func buildExtendedLSPLanguages() -> [LanguageEntry] {
        buildExtendedLSPLanguagesPart1() + buildExtendedLSPLanguagesPart2() + buildExtendedLSPLanguagesPart3()
    }

    private static func buildExtendedLSPLanguagesPart1() -> [LanguageEntry] {
        buildExtendedLSPLanguagesPart1Part1() + buildExtendedLSPLanguagesPart1Part2()
    }

    private static func buildExtendedLSPLanguagesPart1Part1() -> [LanguageEntry] {
        [
            LanguageEntry(
                id: "java",
                displayName: "Java",
                extensions: ["java"],
                icon: "j.square",
                iconColor: .red,
                commentPrefix: "//",
                blockCommentStart: "/*",
                blockCommentEnd: "*/",
                foldDetectors: .braces
            ),

            LanguageEntry(
                id: "csharp",
                displayName: "C#",
                extensions: ["cs", "csx"],
                icon: "c.square",
                iconColor: .purple,
                commentPrefix: "//",
                blockCommentStart: "/*",
                blockCommentEnd: "*/",
                foldDetectors: .braces
            )

        ]
    }

    private static func buildExtendedLSPLanguagesPart1Part2() -> [LanguageEntry] {
        [
            LanguageEntry(
                id: "kotlin",
                displayName: "Kotlin",
                extensions: ["kt", "kts"],
                icon: "k.square",
                iconColor: .purple,
                commentPrefix: "//",
                blockCommentStart: "/*",
                blockCommentEnd: "*/",
                foldDetectors: .braces
            ),

            LanguageEntry(
                id: "php",
                displayName: "PHP",
                extensions: ["php"],
                icon: "p.square",
                iconColor: .indigo,
                commentPrefix: "//",
                blockCommentStart: "/*",
                blockCommentEnd: "*/",
                foldDetectors: .braces
            )

        ]
    }

    private static func buildExtendedLSPLanguagesPart2() -> [LanguageEntry] {
        buildExtendedLSPLanguagesPart2Part1() + buildExtendedLSPLanguagesPart2Part2()
    }

    private static func buildExtendedLSPLanguagesPart2Part1() -> [LanguageEntry] {
        [
            LanguageEntry(
                id: "scala",
                displayName: "Scala",
                extensions: ["scala", "sc"],
                icon: "s.square",
                iconColor: .red,
                commentPrefix: "//",
                blockCommentStart: "/*",
                blockCommentEnd: "*/",
                foldDetectors: .braces
            ),

            LanguageEntry(
                id: "dart",
                displayName: "Dart",
                extensions: ["dart"],
                icon: "d.square",
                iconColor: .cyan,
                commentPrefix: "//",
                blockCommentStart: "/*",
                blockCommentEnd: "*/",
                foldDetectors: .braces
            )

        ]
    }

    private static func buildExtendedLSPLanguagesPart2Part2() -> [LanguageEntry] {
        [
            LanguageEntry(
                id: "elixir",
                displayName: "Elixir",
                extensions: ["ex", "exs"],
                icon: "e.square",
                iconColor: .purple,
                commentPrefix: "#",
                blockCommentStart: nil,
                blockCommentEnd: nil,
                foldDetectors: .braces
            ),

            LanguageEntry(
                id: "haskell",
                displayName: "Haskell",
                extensions: ["hs", "lhs"],
                icon: "h.square",
                iconColor: .purple,
                commentPrefix: "--",
                blockCommentStart: "{-",
                blockCommentEnd: "-}",
                foldDetectors: .indentation
            )

        ]
    }

    private static func buildExtendedLSPLanguagesPart3() -> [LanguageEntry] {
        [
            LanguageEntry(
                id: "zig",
                displayName: "Zig",
                extensions: ["zig", "zon"],
                icon: "z.square",
                iconColor: .orange,
                commentPrefix: "//",
                blockCommentStart: nil,
                blockCommentEnd: nil,
                foldDetectors: .braces
            )
        ]
    }
}

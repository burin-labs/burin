//
//  LanguageRegistry+AdditionalLanguages.swift
//  burin
//
//  Additional language definitions (JSON, YAML, Markdown, Shell, HTML, CSS, etc.)
//

import SwiftUI
import BurinCore

// MARK: - Additional Language Definitions

extension LanguageRegistry {

    static func buildAdditionalLanguages() -> [LanguageEntry] {
        buildBurinLanguages() + buildWebLanguages() + buildToolingLanguages() + buildMiscLanguages()
    }

    // MARK: - Burin-native languages

    private static func buildBurinLanguages() -> [LanguageEntry] {
        [
            LanguageEntry(
                id: "harn",
                displayName: "Harn",
                extensions: ["harn"],
                icon: "wand.and.stars",
                iconColor: .orange,
                commentPrefix: "//",
                blockCommentStart: nil,
                blockCommentEnd: nil,
                foldDetectors: .braces
            ),

            LanguageEntry(
                id: "harn-prompt",
                displayName: "Harn Prompt",
                // The compound suffix wins over the bare one, so
                // `plan-system.harn.prompt` and `plan.prompt` both land here.
                extensions: ["harn.prompt", "prompt"],
                icon: "wand.and.stars",
                iconColor: .orange,
                commentPrefix: "{{#",
                blockCommentStart: "{{#",
                blockCommentEnd: "#}}",
                foldDetectors: [.markdownHeadings, .templateDirectives]
            )
        ]
    }

    private static func buildWebLanguages() -> [LanguageEntry] {
        buildWebLanguagesPart1() + buildWebLanguagesPart2()
    }

    private static func buildWebLanguagesPart1() -> [LanguageEntry] {
        buildWebLanguagesPart1Part1() + buildWebLanguagesPart1Part2()
    }

    private static func buildWebLanguagesPart1Part1() -> [LanguageEntry] {
        [
            LanguageEntry(
                id: "json",
                displayName: "JSON",
                extensions: ["json", "jsonc"],
                icon: "curlybraces",
                iconColor: .green,
                commentPrefix: "//",
                blockCommentStart: nil,
                blockCommentEnd: nil,
                foldDetectors: .braces
            ),

            LanguageEntry(
                id: "yaml",
                displayName: "YAML",
                extensions: ["yml", "yaml"],
                icon: "doc.text",
                iconColor: .red,
                commentPrefix: "#",
                blockCommentStart: nil,
                blockCommentEnd: nil,
                foldDetectors: .indentation
            )

        ]
    }

    private static func buildWebLanguagesPart1Part2() -> [LanguageEntry] {
        [
            LanguageEntry(
                id: "markdown",
                displayName: "Markdown",
                extensions: ["md", "markdown"],
                icon: "doc.text",
                iconColor: .gray,
                commentPrefix: "<!--",
                blockCommentStart: "<!--",
                blockCommentEnd: "-->",
                foldDetectors: .markdownHeadings
            ),

            LanguageEntry(
                id: "shell",
                displayName: "Shell",
                extensions: ["sh", "bash", "zsh"],
                icon: "terminal",
                iconColor: .green,
                commentPrefix: "#",
                blockCommentStart: nil,
                blockCommentEnd: nil,
                foldDetectors: .braces
            )

        ]
    }

    private static func buildWebLanguagesPart2() -> [LanguageEntry] {
        [
            LanguageEntry(
                id: "html",
                displayName: "HTML",
                extensions: ["html", "htm"],
                icon: "globe",
                iconColor: .orange,
                commentPrefix: "<!--",
                blockCommentStart: "<!--",
                blockCommentEnd: "-->",
                foldDetectors: []
            )
        ]
    }

    private static func buildToolingLanguages() -> [LanguageEntry] {
        buildToolingLanguagesPart1() + buildToolingLanguagesPart2()
    }

    private static func buildToolingLanguagesPart1() -> [LanguageEntry] {
        buildToolingLanguagesPart1Part1() + buildToolingLanguagesPart1Part2()
    }

    private static func buildToolingLanguagesPart1Part1() -> [LanguageEntry] {
        [
            LanguageEntry(
                id: "xml",
                displayName: "XML",
                extensions: ["xml", "svg", "plist"],
                icon: "globe",
                iconColor: .gray,
                commentPrefix: "<!--",
                blockCommentStart: "<!--",
                blockCommentEnd: "-->",
                foldDetectors: []
            ),

            LanguageEntry(
                id: "css",
                displayName: "CSS",
                extensions: ["css", "scss", "less"],
                icon: "globe",
                iconColor: .blue,
                commentPrefix: "/*",
                blockCommentStart: "/*",
                blockCommentEnd: "*/",
                foldDetectors: .braces
            )

        ]
    }

    private static func buildToolingLanguagesPart1Part2() -> [LanguageEntry] {
        [
            LanguageEntry(
                id: "sql",
                displayName: "SQL",
                extensions: ["sql"],
                icon: "tablecells",
                iconColor: .blue,
                commentPrefix: "--",
                blockCommentStart: "/*",
                blockCommentEnd: "*/",
                foldDetectors: []
            ),

            LanguageEntry(
                id: "ruby",
                displayName: "Ruby",
                extensions: ["rb"],
                icon: "r.square",
                iconColor: .red,
                commentPrefix: "#",
                blockCommentStart: "=begin",
                blockCommentEnd: "=end",
                foldDetectors: .braces
            )

        ]
    }

    private static func buildToolingLanguagesPart2() -> [LanguageEntry] {
        buildToolingLanguagesPart2Part1() + buildToolingLanguagesPart2Part2()
    }

    private static func buildToolingLanguagesPart2Part1() -> [LanguageEntry] {
        [
            LanguageEntry(
                id: "lua",
                displayName: "Lua",
                extensions: ["lua"],
                icon: "l.square",
                iconColor: .blue,
                commentPrefix: "--",
                blockCommentStart: "--[[",
                blockCommentEnd: "]]",
                foldDetectors: .braces
            ),

            LanguageEntry(
                id: "r",
                displayName: "R",
                extensions: ["r", "R", "Rmd"],
                icon: "r.square",
                iconColor: .blue,
                commentPrefix: "#",
                blockCommentStart: nil,
                blockCommentEnd: nil,
                foldDetectors: .braces
            )

        ]
    }

    private static func buildToolingLanguagesPart2Part2() -> [LanguageEntry] {
        [
            LanguageEntry(
                id: "toml",
                displayName: "TOML",
                extensions: ["toml"],
                icon: "doc.text",
                iconColor: .orange,
                commentPrefix: "#",
                blockCommentStart: nil,
                blockCommentEnd: nil,
                foldDetectors: []
            )
        ]
    }

    private static func buildMiscLanguages() -> [LanguageEntry] {
        buildMiscLanguagesPart1() + buildMiscLanguagesPart2()
    }

    private static func buildMiscLanguagesPart1() -> [LanguageEntry] {
        buildMiscLanguagesPart1Part1() + buildMiscLanguagesPart1Part2()
    }

    private static func buildMiscLanguagesPart1Part1() -> [LanguageEntry] {
        [
            LanguageEntry(
                id: "dockerfile",
                displayName: "Dockerfile",
                extensions: ["dockerfile"],
                icon: "shippingbox",
                iconColor: .blue,
                commentPrefix: "#",
                blockCommentStart: nil,
                blockCommentEnd: nil,
                foldDetectors: []
            ),

            LanguageEntry(
                id: "graphql",
                displayName: "GraphQL",
                extensions: ["graphql", "gql"],
                icon: "g.square",
                iconColor: .pink,
                commentPrefix: "#",
                blockCommentStart: nil,
                blockCommentEnd: nil,
                foldDetectors: .braces
            )

        ]
    }

    private static func buildMiscLanguagesPart1Part2() -> [LanguageEntry] {
        [
            LanguageEntry(
                id: "protobuf",
                displayName: "Protocol Buffers",
                extensions: ["proto"],
                icon: "p.square",
                iconColor: .green,
                commentPrefix: "//",
                blockCommentStart: "/*",
                blockCommentEnd: "*/",
                foldDetectors: .braces
            ),

            LanguageEntry(
                id: "terraform",
                displayName: "Terraform",
                extensions: ["tf", "hcl", "tfvars"],
                icon: "t.square",
                iconColor: .purple,
                commentPrefix: "#",
                blockCommentStart: "/*",
                blockCommentEnd: "*/",
                foldDetectors: .braces
            )

        ]
    }

    private static func buildMiscLanguagesPart2() -> [LanguageEntry] {
        [
            LanguageEntry(
                id: "plaintext",
                displayName: "Plain Text",
                extensions: ["txt", "log"],
                icon: "doc.text",
                iconColor: .gray,
                commentPrefix: "//",
                blockCommentStart: nil,
                blockCommentEnd: nil,
                foldDetectors: []
            )
        ]
    }
}

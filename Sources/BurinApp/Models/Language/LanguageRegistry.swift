//
//  LanguageRegistry.swift
//  burin
//
//  Language display and editing metadata. Server selection lives in the
//  BurinCore LSPServerRegistry, shared by the IDE and headless Core host.
//

import SwiftUI
import BurinCore

// MARK: - Language Definition

struct LanguageEntry: Identifiable, Sendable {
    let id: String                    // canonical language id (e.g. "swift", "typescript")
    let displayName: String           // human-readable (e.g. "TypeScript")
    /// Suffixes that identify this language. Usually a bare extension ("ts"),
    /// but may be a compound suffix ("harn.prompt"), which wins over a shorter
    /// one during lookup.
    let extensions: [String]
    let icon: String                  // SF Symbol name
    let iconColor: Color              // icon tint
    let commentPrefix: String         // single-line comment (e.g. "//", "#", "--")
    let blockCommentStart: String?    // e.g. "/*"
    let blockCommentEnd: String?      // e.g. "*/"
    let foldDetectors: FoldDetectors

    /// Display-only projection of BurinCore's server catalog. Executable
    /// selection for a project always goes through `LSPServerRegistry`.
    var lspConfig: LSPLanguageConfig? {
        guard let ext = extensions.first else { return nil }
        return LSPServerRegistry().configuration(forExtension: ext)
    }

    /// Which fold-region detectors apply to a language. These are independent —
    /// a Harn prompt folds both its Markdown headings and its template blocks —
    /// so a language declares a set rather than one strategy.
    struct FoldDetectors: OptionSet, Sendable {
        let rawValue: Int

        static let braces = FoldDetectors(rawValue: 1 << 0)
        static let indentation = FoldDetectors(rawValue: 1 << 1)
        static let markdownHeadings = FoldDetectors(rawValue: 1 << 2)
        static let templateDirectives = FoldDetectors(rawValue: 1 << 3)
    }
}

// MARK: - Language Registry

final class LanguageRegistry: @unchecked Sendable {
    static let shared = LanguageRegistry()

    let languages: [LanguageEntry]

    /// Extension → LanguageEntry lookup cache
    private let extensionMap: [String: LanguageEntry]

    private init() {
        let builtin = LanguageRegistry.buildLanguageList()
        // Append languages contributed by installed extensions (e.g. LaTeX from
        // @burin/latex). These get comment support and recognition now; their
        // highlighting comes from LSP semantic tokens (wired via
        // CoreLSPManager). Tree-sitter highlighting for contributed grammars is
        // the WASM-grammar follow-up (docs/adr).
        let contributed = LanguageRegistry.contributedLanguages()
        self.languages = builtin + contributed

        // Keys are lowercased because every lookup lowercases its query; a
        // mixed-case extension such as `Rmd` would otherwise never match.
        var map: [String: LanguageEntry] = [:]
        for lang in builtin {
            for ext in lang.extensions {
                map[ext.lowercased()] = lang
            }
            // Also map by language id and lowercase display name for flexibility
            // (e.g. "python" maps to the Python entry even though the extension is "py")
            map[lang.id.lowercased()] = lang
            map[lang.displayName.lowercased()] = lang
        }
        // Contributed languages never override a built-in extension mapping.
        for lang in contributed {
            for ext in lang.extensions where map[ext.lowercased()] == nil {
                map[ext.lowercased()] = lang
            }
            if map[lang.id.lowercased()] == nil { map[lang.id.lowercased()] = lang }
        }
        self.extensionMap = map
    }

    /// Synthesize `LanguageEntry`s from installed extensions' `editor.language`
    /// contributions. Cross-platform `ExtensionStore` supplies the data; the
    /// contributed `lineComment` drives comment-toggle.
    private static func contributedLanguages() -> [LanguageEntry] {
        let installed = ExtensionStore().loadInstalled()
        var result: [LanguageEntry] = []
        for ext in installed where ext.isEnabled {
            for contribution in ext.contributions(ofKind: ContributionKind.language) {
                let languageId = contribution.config["languageId"]?.stringValue ?? contribution.id
                let extensions = (contribution.config["extensions"]?.stringArray ?? [])
                    .map { $0.hasPrefix(".") ? String($0.dropFirst()) : $0 }
                    .filter { !$0.isEmpty }
                guard !extensions.isEmpty else { continue }
                result.append(
                    LanguageEntry(
                        id: languageId,
                        displayName: contribution.title ?? languageId.capitalized,
                        extensions: extensions,
                        icon: "doc.text",
                        iconColor: .gray,
                        commentPrefix: contribution.config["lineComment"]?.stringValue ?? "//",
                        blockCommentStart: contribution.config["blockCommentStart"]?.stringValue,
                        blockCommentEnd: contribution.config["blockCommentEnd"]?.stringValue,
                        foldDetectors: .braces
                    ))
            }
        }
        return result
    }

    // MARK: - Lookups

    func language(forExtension ext: String) -> LanguageEntry? {
        extensionMap[ext.lowercased()]
    }

    var lspExtensions: Set<String> {
        LSPServerRegistry().supportedExtensions
    }

    func resolvedLSPConfig(forExtension ext: String) -> BurinCore.ResolvedLSPServer? {
        LSPServerRegistry().resolve(forExtension: ext)
    }

    /// Resolve a file name by its longest dotted suffix, so `plan.harn.prompt`
    /// reaches the Harn Prompt entry rather than a bare `prompt` one. Falls back
    /// to progressively shorter suffixes, ending at the plain extension.
    func language(forFileName name: String) -> LanguageEntry? {
        let fileName = (name as NSString).lastPathComponent.lowercased()
        let parts = fileName.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count > 1 else { return nil }
        for start in 1..<parts.count {
            if let entry = extensionMap[parts[start...].joined(separator: ".")] {
                return entry
            }
        }
        return nil
    }

    func language(forPath path: String) -> LanguageEntry? {
        language(forFileName: URL(fileURLWithPath: path).lastPathComponent)
    }

    func displayName(forPath path: String) -> String {
        if let entry = language(forPath: path) { return entry.displayName }
        let ext = URL(fileURLWithPath: path).pathExtension
        return ext.isEmpty ? String(localized: "Plain Text") : ext.uppercased()
    }

    func icon(forFileName name: String) -> String {
        language(forFileName: name)?.icon ?? "doc"
    }

    func iconColor(forFileName name: String) -> Color {
        language(forFileName: name)?.iconColor ?? .gray
    }

    func commentPrefix(forExtension ext: String) -> String {
        language(forExtension: ext)?.commentPrefix ?? "//"
    }

    func usesHashComments(forExtension ext: String) -> Bool {
        let prefix = commentPrefix(forExtension: ext)
        return prefix == "#"
    }

    func foldDetectors(forExtension ext: String) -> LanguageEntry.FoldDetectors {
        language(forExtension: ext)?.foldDetectors ?? []
    }

    /// The delimiters the comment-toggle command should write. A language whose
    /// line comment is also its block opener (Markdown's `<!--`, a prompt's
    /// `{{#`) has no way to comment a line without closing it again, so it
    /// reports the closing delimiter too.
    func lineCommentDelimiters(forExtension ext: String) -> (prefix: String, suffix: String?) {
        guard let entry = language(forExtension: ext) else { return ("//", nil) }
        let needsClosing = entry.commentPrefix == entry.blockCommentStart
        return (entry.commentPrefix, needsClosing ? entry.blockCommentEnd : nil)
    }

    private static let importKeywordMap: [String: [String]] = [
        "swift": ["import "],
        "harn": ["import "],
        "typescript": ["import ", "require("],
        "javascript": ["import ", "require("],
        "python": ["import ", "from "],
        "go": ["import "],
        "java": ["import "],
        "rust": ["use "],
        "c": ["#include "],
        "cpp": ["#include "],
        "csharp": ["using "],
        "kotlin": ["import "],
        "php": ["use ", "require ", "include "],
        "scala": ["import "],
        "dart": ["import "],
        "elixir": ["import ", "use ", "require "],
        "haskell": ["import "],
        "ruby": ["require ", "require_relative "],
        "zig": ["@import("],
        "lua": ["require "],
        "r": ["library(", "require(", "source("]
    ]

    func importKeywords(forExtension ext: String) -> [String]? {
        guard let lang = language(forExtension: ext) else { return nil }
        return Self.importKeywordMap[lang.id]
    }

}

// MARK: - Language Definitions

extension LanguageRegistry {

    static func buildLanguageList() -> [LanguageEntry] {
        buildPrimaryLanguages() + buildAdditionalLanguages()
    }
}

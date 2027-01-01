//
//  SyntaxGrammar.swift
//  BurinApp
//
//  The one table of tree-sitter grammars the IDE ships: which file
//  extensions select each grammar, its parser, and the query files that color
//  it and embed other languages in it. Highlight and injection rules come
//  from each grammar package's own `queries/`, not from node-name tables here.
//

import Foundation
import BurinCore
import SwiftTreeSitter
import TreeSitterBash
import TreeSitterC
import TreeSitterCPP
import TreeSitterCSharp
import TreeSitterCSS
import TreeSitterDart
import TreeSitterDockerfile
import TreeSitterElixir
import TreeSitterGo
import TreeSitterGraphQL
import TreeSitterHarn
import TreeSitterHaskell
import TreeSitterHCL
import TreeSitterHTML
import TreeSitterJava
import TreeSitterJavaScript
import TreeSitterJSON
import TreeSitterKotlin
import TreeSitterLua
import TreeSitterMarkdown
import TreeSitterMarkdownInline
import TreeSitterPHP
import TreeSitterProto
import TreeSitterPython
import TreeSitterR
import TreeSitterRuby
import TreeSitterRust
import TreeSitterScala
import TreeSitterSql
import TreeSitterSwift
import TreeSitterTOML
import TreeSitterTSX
import TreeSitterTypeScript
import TreeSitterXML
import TreeSitterYAML
import TreeSitterZig

/// A grammar the IDE parses with tree-sitter. The raw value is the name an
/// injection query or a Markdown fence may use for it.
public enum TreeSitterLanguage: String, CaseIterable, Sendable {
    case typescript = "ts"
    case tsx
    case go
    case rust = "rs"
    case python = "py"
    case javascript = "js"
    case jsx
    case java
    case c
    case cpp
    case kotlin = "kt"
    case ruby = "rb"
    case csharp = "cs"
    case php
    case scala
    case bash = "sh"
    case swift
    case zig
    case elixir = "ex"
    case lua
    case haskell = "hs"
    case r
    case harn
    case json
    case yaml
    case html
    case css
    case markdown
    case markdownInline = "markdown_inline"
    case toml
    case xml
    case sql
    case dockerfile
    case graphql
    case protobuf = "proto"
    case hcl
    case dart

    /// File extensions this grammar parses. The Markdown inline grammar is
    /// reached only by injection from Markdown.
    var extensions: [String] {
        switch self {
        case .typescript: return ["ts", "mts", "cts"]
        case .tsx: return ["tsx"]
        case .go: return ["go"]
        case .rust: return ["rs"]
        case .python: return ["py", "pyi"]
        case .javascript: return ["js", "mjs", "cjs"]
        case .jsx: return ["jsx"]
        case .java: return ["java"]
        case .c: return ["c", "h"]
        case .cpp: return ["cpp", "cc", "cxx", "hpp", "hxx", "hh"]
        case .kotlin: return ["kt", "kts"]
        case .ruby: return ["rb"]
        case .csharp: return ["cs", "csx"]
        case .php: return ["php"]
        case .scala: return ["scala", "sc"]
        case .bash: return ["sh", "bash", "zsh"]
        case .swift: return ["swift"]
        case .zig: return ["zig", "zon"]
        case .elixir: return ["ex", "exs"]
        case .lua: return ["lua"]
        case .haskell: return ["hs", "lhs"]
        case .r: return ["r"]
        case .harn: return ["harn"]
        case .json: return ["json", "jsonc"]
        case .yaml: return ["yaml", "yml"]
        case .html: return ["html", "htm"]
        case .css: return ["css", "scss", "less"]
        // R Markdown is prose with R fences, so it parses as Markdown.
        case .markdown: return ["md", "markdown", "rmd"]
        case .markdownInline: return []
        case .toml: return ["toml"]
        case .xml: return ["xml", "svg", "plist"]
        case .sql: return ["sql"]
        case .dockerfile: return ["dockerfile"]
        case .graphql: return ["graphql", "gql"]
        case .protobuf: return ["proto"]
        case .hcl: return ["hcl", "tf", "tfvars"]
        case .dart: return ["dart"]
        }
    }

    public var tsLanguage: Language {
        switch self {
        case .typescript: return Language(language: tree_sitter_typescript())
        case .tsx: return Language(language: tree_sitter_tsx())
        case .go: return Language(language: tree_sitter_go())
        case .rust: return Language(language: tree_sitter_rust())
        case .python: return Language(language: tree_sitter_python())
        case .javascript, .jsx: return Language(language: tree_sitter_javascript())
        case .java: return Language(language: tree_sitter_java())
        case .c: return Language(language: tree_sitter_c())
        case .cpp: return Language(language: tree_sitter_cpp())
        case .kotlin: return Language(language: tree_sitter_kotlin())
        case .ruby: return Language(language: tree_sitter_ruby())
        case .csharp: return Language(language: tree_sitter_c_sharp())
        case .php: return Language(language: tree_sitter_php())
        case .scala: return Language(language: tree_sitter_scala())
        case .bash: return Language(language: tree_sitter_bash())
        case .swift: return Language(language: tree_sitter_swift())
        case .zig: return Language(language: tree_sitter_zig())
        case .elixir: return Language(language: tree_sitter_elixir())
        case .lua: return Language(language: tree_sitter_lua())
        case .haskell: return Language(language: tree_sitter_haskell())
        case .r: return Language(language: tree_sitter_r())
        case .harn: return Language(language: tree_sitter_harn())
        case .json: return Language(language: tree_sitter_json())
        case .yaml: return Language(language: tree_sitter_yaml())
        case .html: return Language(language: tree_sitter_html())
        case .css: return Language(language: tree_sitter_css())
        case .markdown: return Language(language: tree_sitter_markdown())
        case .markdownInline: return Language(language: tree_sitter_markdown_inline())
        case .toml: return Language(language: tree_sitter_toml())
        case .xml: return Language(language: tree_sitter_xml())
        case .sql: return Language(language: tree_sitter_sql())
        case .dockerfile: return Language(language: tree_sitter_dockerfile())
        case .graphql: return Language(language: tree_sitter_graphql())
        case .protobuf: return Language(language: tree_sitter_proto())
        case .hcl: return Language(language: tree_sitter_hcl())
        case .dart: return Language(language: tree_sitter_dart())
        }
    }

    /// The query files that color this grammar. A language that extends
    /// another lists the base files first: when two patterns capture the same
    /// node the later one wins (the Neovim and Helix convention the upstream
    /// queries are written for).
    var querySources: SyntaxQuerySources {
        let javaScript = "TreeSitterJavaScript"
        switch self {
        case .typescript:
            return .init(highlights: [.init(javaScript, "highlights.scm"), .init("TreeSitterTypeScript", "highlights.scm")],
                         injections: [.init(javaScript, "injections.scm")])
        case .tsx:
            return .init(highlights: [.init(javaScript, "highlights.scm"), .init(javaScript, "highlights-jsx.scm"),
                                      .init("TreeSitterTypeScript", target: "TreeSitterTSX", "highlights.scm")],
                         injections: [.init(javaScript, "injections.scm")])
        case .jsx:
            return .init(highlights: [.init(javaScript, "highlights.scm"), .init(javaScript, "highlights-jsx.scm")],
                         injections: [.init(javaScript, "injections.scm")])
        case .cpp:
            return .init(highlights: [.init("TreeSitterC", "highlights.scm"), .init("TreeSitterCPP", "highlights.scm")],
                         injections: [.init("TreeSitterCPP", "injections.scm")])
        case .php:
            return .init(highlights: [.init("TreeSitterPHP", "highlights.scm")],
                         injections: [.init("TreeSitterPHP", "injections.scm"), .init("TreeSitterPHP", "injections-text.scm")])
        case .markdownInline:
            return .standard("TreeSitterMarkdown", target: "TreeSitterMarkdownInline")
        case .xml:
            // This package copies `queries/xml` rather than `queries`.
            return .init(highlights: [.init("TreeSitterXML", "highlights.scm", directory: "xml")], injections: [])
        default:
            return .standard(packageName)
        }
    }

    /// Query patterns Burin appends after the grammar's own, so they win for
    /// the same node, including where the grammar is injected. A data format's
    /// mapping key is its structure (`@property.key`), unlike a code property
    /// such as `obj.name`. CSS captures selectors and property names alike as
    /// `@property` and leaves values and braces uncaptured. Markdown leaves
    /// heading, list and fence markers as plain punctuation.
    var highlightOverlay: String? {
        switch self {
        case .json:
            return "(pair key: (string) @property.key)"
        case .yaml:
            return """
            (block_mapping_pair key: (flow_node (plain_scalar (string_scalar) @property.key)))
            (flow_mapping (_ key: (flow_node [(double_quote_scalar) (single_quote_scalar)] @property.key)))
            (flow_mapping (_ key: (flow_node (plain_scalar (string_scalar) @property.key))))
            """
        case .css:
            return #"""
            [(property_name) (class_name) (id_name)] @type
            (declaration (plain_value) @constant)
            ["{" "}" ";" "(" ")"] @punctuation.bracket
            """#
        case .markdown:
            return """
            [
              (atx_h1_marker) (atx_h2_marker) (atx_h3_marker)
              (atx_h4_marker) (atx_h5_marker) (atx_h6_marker)
              (list_marker_plus) (list_marker_minus) (list_marker_star)
              (list_marker_dot) (list_marker_parenthesis)
              (fenced_code_block_delimiter)
            ] @keyword
            """
        default:
            return nil
        }
    }

    /// The grammar's target, which names its resource bundle.
    private var packageName: String {
        switch self {
        case .typescript, .tsx: return "TreeSitterTypeScript"
        case .javascript, .jsx: return "TreeSitterJavaScript"
        case .cpp: return "TreeSitterCPP"
        case .csharp: return "TreeSitterCSharp"
        case .php: return "TreeSitterPHP"
        case .json: return "TreeSitterJSON"
        case .yaml: return "TreeSitterYAML"
        case .html: return "TreeSitterHTML"
        case .css: return "TreeSitterCSS"
        case .markdown, .markdownInline: return "TreeSitterMarkdown"
        case .toml: return "TreeSitterTOML"
        case .xml: return "TreeSitterXML"
        case .sql: return "TreeSitterSql"
        case .graphql: return "TreeSitterGraphQL"
        case .protobuf: return "TreeSitterProto"
        case .hcl: return "TreeSitterHCL"
        default:
            let name = String(describing: self)
            return "TreeSitter" + name.prefix(1).uppercased() + name.dropFirst()
        }
    }

    private static let byName: [String: TreeSitterLanguage] = {
        var map: [String: TreeSitterLanguage] = [:]
        for language in allCases {
            map[language.rawValue] = language
            for ext in language.extensions { map[ext] = language }
        }
        return map
    }()

    /// The grammar for a file extension or grammar name, case-insensitive.
    public static func from(extension ext: String) -> TreeSitterLanguage? {
        byName[ext.lowercased()]
    }

    /// The grammar for anything that names a language: a file extension
    /// (`ts`), a grammar name (`markdown_inline`), or a language-registry id or
    /// display name (`typescript`, `JavaScript`, a Markdown fence's `shell`).
    static func resolve(_ name: String) -> TreeSitterLanguage? {
        let key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return nil }
        if let direct = from(extension: key) { return direct }
        guard let entry = LanguageRegistry.shared.language(forExtension: key) else { return nil }
        return entry.extensions.lazy.compactMap(from(extension:)).first
    }
}

/// One query file inside a grammar package's resource bundle.
struct SyntaxQueryFile: Hashable, Sendable {
    /// SwiftPM names a resource bundle `<Package>_<Target>`.
    let bundle: String
    let directory: String
    let file: String

    /// The grammars that share the package `TreeSitterGrammars`. Every other
    /// grammar is a package of its own, named after its target.
    private static let sharedPackage: Set<String> = [
        "TreeSitterCPP", "TreeSitterCSharp", "TreeSitterKotlin", "TreeSitterPHP", "TreeSitterRuby",
        "TreeSitterScala", "TreeSitterSql", "TreeSitterTSX", "TreeSitterTypeScript"
    ]

    init(_ package: String, target: String? = nil, _ file: String, directory: String = "queries") {
        let target = target ?? package
        bundle = "\(Self.sharedPackage.contains(target) ? "TreeSitterGrammars" : package)_\(target)"
        self.directory = directory
        self.file = file
    }
}

/// The query files a grammar uses, in concatenation order.
struct SyntaxQuerySources: Sendable {
    let highlights: [SyntaxQueryFile]
    let injections: [SyntaxQueryFile]

    /// A package's `highlights.scm` plus the `injections.scm` beside it, when
    /// present.
    static func standard(_ package: String, target: String? = nil) -> SyntaxQuerySources {
        SyntaxQuerySources(highlights: [.init(package, target: target, "highlights.scm")],
                           injections: [.init(package, target: target, "injections.scm")])
    }
}

/// Compiled grammar configurations, built once per process.
enum SyntaxGrammar {
    private final class BundleFinder {}

    private static let cache = MutexBox<[TreeSitterLanguage: LanguageConfiguration?]>(initialState: [:])
    private static let logger = BurinLogger(subsystem: "com.burin.code", category: "SyntaxGrammar")

    /// The grammar plus its compiled highlight and injection queries, or nil
    /// when the highlight query is missing or does not compile.
    static func configuration(for language: TreeSitterLanguage) -> LanguageConfiguration? {
        cache.withLock { cache in
            if let cached = cache[language] { return cached }
            let built = build(language)
            cache[language] = built
            return built
        }
    }

    /// Resolves a language named by an injection query (`"javascript"`,
    /// `"css"`, a Markdown fence's info string).
    static func injectedConfiguration(named name: String) -> LanguageConfiguration? {
        TreeSitterLanguage.resolve(name).flatMap(configuration(for:))
    }

    private static func build(_ language: TreeSitterLanguage) -> LanguageConfiguration? {
        let sources = language.querySources
        let tsLanguage = language.tsLanguage
        do {
            guard let highlights = try compile(sources.highlights, overlay: language.highlightOverlay, for: tsLanguage) else {
                logger.error("No highlight query found for \(language.rawValue)")
                return nil
            }
            var queries: [Query.Definition: Query] = [.highlights: highlights]
            queries[.injections] = try compile(sources.injections, for: tsLanguage)
            return LanguageConfiguration(tsLanguage, name: language.rawValue, queries: queries)
        } catch {
            logger.error("Query for \(language.rawValue) failed to compile: \(String(describing: error))")
            return nil
        }
    }

    /// Concatenates the files, in order, then `overlay`, into one query.
    /// Missing files are skipped; nil means none of them exist.
    private static func compile(_ files: [SyntaxQueryFile], overlay: String? = nil, for language: Language) throws -> Query? {
        var data = Data()
        for file in files {
            guard let url = bundleDirectory(file.bundle)?.appendingPathComponent("\(file.directory)/\(file.file)"),
                  let contents = try? Data(contentsOf: url) else { continue }
            data.append(contents)
            data.append(0x0A)
        }
        guard !data.isEmpty else { return nil }
        if let overlay { data.append(Data(overlay.utf8)) }
        return try Query(language: language, data: data)
    }

    private static let bundleDirectories = MutexBox<[String: URL?]>(initialState: [:])

    /// The directory holding a resource bundle's files. SwiftPM copies them
    /// flat into the bundle; an Xcode-built bundle nests them under
    /// `Contents/Resources`. A packaged app keeps the bundles in
    /// `Contents/Resources`, `swift run` beside the executable (which a bare
    /// executable reports as its resource URL), and `swift test` beside the
    /// test bundle that holds this code.
    private static func bundleDirectory(_ bundle: String) -> URL? {
        bundleDirectories.withLock { cache in
            if let cached = cache[bundle] { return cached }
            let containers: [URL?] = [
                Bundle.main.resourceURL,
                Bundle(for: BundleFinder.self).bundleURL.deletingLastPathComponent()
            ]
            let found = containers.lazy.compactMap { $0 }.flatMap { container in
                let root = container.appendingPathComponent("\(bundle).bundle")
                return [root.appendingPathComponent("Contents/Resources"), root]
            }.first { FileManager.default.fileExists(atPath: $0.path) }
            cache[bundle] = found
            return found
        }
    }
}

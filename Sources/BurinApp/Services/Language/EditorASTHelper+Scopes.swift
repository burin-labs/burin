//
//  EditorASTHelper+Scopes.swift
//  BurinApp
//
//  Scope extraction for sticky scroll, split from EditorASTHelper.swift.
//

import Foundation
import SwiftTreeSitter

// MARK: - Scope Extraction (for Sticky Scroll)

extension EditorASTHelper {

    /// Node types that represent scope-defining constructs, keyed by language.
    static let scopeNodeTypes: [TreeSitterLanguage: Set<String>] = [
        .typescript: ["class_declaration", "interface_declaration", "enum_declaration",
                      "function_declaration", "method_definition", "arrow_function"],
        .tsx: ["class_declaration", "interface_declaration", "enum_declaration",
               "function_declaration", "method_definition", "arrow_function"],
        .javascript: ["class_declaration", "function_declaration", "method_definition", "arrow_function"],
        .jsx: ["class_declaration", "function_declaration", "method_definition", "arrow_function"],
        .go: ["function_declaration", "method_declaration", "type_declaration"],
        .rust: ["function_item", "struct_item", "enum_item", "trait_item", "impl_item"],
        .python: ["class_definition", "function_definition"],
        .java: ["class_declaration", "interface_declaration", "enum_declaration", "method_declaration"],
        .c: ["function_definition", "struct_specifier"],
        .cpp: ["function_definition", "class_specifier", "struct_specifier"],
        .kotlin: ["class_declaration", "function_declaration", "object_declaration"],
        .ruby: ["class", "module", "method", "singleton_method"],
        .csharp: ["class_declaration", "struct_declaration", "interface_declaration",
                   "method_declaration", "namespace_declaration", "enum_declaration"],
        .php: ["class_declaration", "interface_declaration", "method_declaration",
               "function_definition", "enum_declaration"],
        .scala: ["class_definition", "trait_definition", "object_definition",
                  "function_definition", "val_definition"],
        .zig: ["function_declaration", "container_declaration", "test_declaration"],
        .elixir: ["call"],
        .lua: ["function_declaration", "local_function"],
        .haskell: ["function", "adt", "newtype", "class"],
        .r: ["function_definition"]
    ]

    /// Map node type strings to human-readable scope kinds.
    private static let scopeKindMap: [String: String] = [
        "class_declaration": "class", "class_definition": "class", "class_specifier": "class",
        "interface_declaration": "interface",
        "enum_declaration": "enum", "enum_item": "enum",
        "function_declaration": "function", "function_definition": "function",
        "function_item": "function", "arrow_function": "function",
        "method_definition": "method", "method_declaration": "method", "singleton_method": "method",
        "struct_item": "struct", "struct_specifier": "struct", "struct_declaration": "struct",
        "trait_item": "trait", "trait_definition": "trait",
        "impl_item": "impl",
        "type_declaration": "type",
        "object_declaration": "object", "object_definition": "object",
        "module": "module",
        "namespace_declaration": "namespace",
        "container_declaration": "struct",
        "test_declaration": "test",
        "local_function": "function",
        "adt": "type",
        "newtype": "type",
        "function": "function",
        "call": "function",
        "class": "class"
    ]

    static func scopeKind(for nodeType: String) -> String? {
        scopeKindMap[nodeType]
    }

    /// Extract scope ranges (start line, end line, name, kind) for sticky scroll.
    /// Returns nil if the language isn't supported.
    public static func extractScopes(from content: String, extension ext: String) -> [ScopeRange]? {
        guard let lang = TreeSitterLanguage.from(extension: ext) else { return nil }

        let parser = Parser()
        do {
            try parser.setLanguage(lang.tsLanguage)
        } catch {
            return nil
        }

        let parsedTree = recordParseTime(language: lang.rawValue, byteCount: content.utf8.count, isFull: true) {
            parser.parse(content)
        }
        guard let tree = parsedTree else { return nil }
        guard let rootNode = tree.rootNode else { return nil }

        var scopes: [ScopeRange] = []

        walkScopesRecursive(
            node: rootNode, source: content, lang: lang,
            depth: 0, scopes: &scopes
        )

        return scopes
    }

    static func walkScopesRecursive(
        node: Node, source: String, lang: TreeSitterLanguage,
        depth: Int, scopes: inout [ScopeRange]
    ) {
        let nodeType = node.nodeType ?? ""
        let validTypes = scopeNodeTypes[lang] ?? []
        var childDepth = depth

        if validTypes.contains(nodeType), let kind = scopeKind(for: nodeType) {
            let startLine = Int(node.pointRange.lowerBound.row) + 1
            let endLine = Int(node.pointRange.upperBound.row) + 1
            let name = extractScopeName(node: node, nodeType: nodeType, source: source)

            if !name.isEmpty && endLine > startLine {
                scopes.append(ScopeRange(
                    startLine: startLine, endLine: endLine,
                    name: name, kind: kind, depth: depth
                ))
            }
            childDepth = depth + 1
        }

        for i in 0..<node.childCount {
            guard let child = node.child(at: i), child.isNamed else { continue }
            walkScopesRecursive(
                node: child, source: source, lang: lang,
                depth: childDepth, scopes: &scopes
            )
        }
    }

    /// Extract a human-readable name from a scope node.
    static func extractScopeName(node: Node, nodeType: String, source: String) -> String {
        if let nameNode = node.child(byFieldName: "name") {
            return nodeText(nameNode, source: source)
        }
        if nodeType == "type_declaration" {
            for i in 0..<node.childCount {
                guard let spec = node.child(at: i), spec.nodeType == "type_spec" else { continue }
                if let nameNode = spec.child(byFieldName: "name") {
                    return nodeText(nameNode, source: source)
                }
            }
        }
        if nodeType == "impl_item" {
            if let typeNode = node.child(byFieldName: "type") {
                return nodeText(typeNode, source: source)
            }
        }
        // Elixir call nodes: first child is the keyword (defmodule/def/defp),
        // second child is the module/function name
        if nodeType == "call" {
            guard let keyword = node.child(at: 0) else { return "" }
            let kw = nodeText(keyword, source: source)
            if ["defmodule", "def", "defp"].contains(kw), let arg = node.child(at: 1) {
                let name = nodeText(arg, source: source)
                    .components(separatedBy: "\n").first ?? ""
                return "\(kw) \(name.components(separatedBy: "(").first ?? name)"
            }
            return ""
        }
        // Haskell function/class/adt: name is typically the first child
        if ["function", "adt", "newtype", "class"].contains(nodeType) {
            if let first = node.child(at: 0) {
                return nodeText(first, source: source)
            }
        }
        return ""
    }
}

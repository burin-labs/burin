//
//  EditorASTHelper.swift
//  BurinApp
//
//  Shared tree-sitter value types and node helpers for editor structure
//  features. Grammars and languages live in `SyntaxGrammar`.
//

import Foundation
import SwiftTreeSitter

// MARK: - Scope Range (for sticky scroll)

/// A scope range extracted from tree-sitter, representing a named code block
/// with start/end line information (1-based).
public struct ScopeRange: Sendable {
    public let startLine: Int   // 1-based
    public let endLine: Int     // 1-based
    public let name: String
    public let kind: String     // "function", "class", "struct", "enum", "interface", "method"
    public let depth: Int       // nesting level (0 = top-level)

    public init(startLine: Int, endLine: Int, name: String, kind: String, depth: Int) {
        self.startLine = startLine
        self.endLine = endLine
        self.name = name
        self.kind = kind
        self.depth = depth
    }
}

// MARK: - Shared node helpers

public struct EditorASTHelper {
    /// Extract text from a node using NSRange (UTF-16, matches SwiftTreeSitter default).
    static func nodeText(_ node: Node, source: String) -> String {
        let nsRange = node.range
        let nsString = source as NSString
        guard nsRange.location != NSNotFound,
              nsRange.location + nsRange.length <= nsString.length else { return "" }
        return nsString.substring(with: nsRange)
    }
}

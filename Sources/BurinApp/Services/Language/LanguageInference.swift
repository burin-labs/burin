//
//  LanguageInference.swift
//  burin
//
//  Content-based language detection for files with no extension or unknown extensions.
//  Uses shebang lines, common patterns, and heuristics.
//

import Foundation

enum LanguageInference {

    /// Try to detect language from file content. Returns a language ID or nil.
    static func detect(filePath: String) -> String? {
        guard let data = FileManager.default.contents(atPath: filePath),
              let content = String(data: data, encoding: .utf8),
              !content.isEmpty else { return nil }

        // Check shebang first
        if let shebang = detectFromShebang(content) {
            return shebang
        }

        // Only do pattern-based detection if we have enough content
        let lines = content.components(separatedBy: "\n")
        if lines.count >= 3 {
            return detectFromPatterns(lines)
        }

        return nil
    }

    /// Detect from content string directly (for files not yet saved)
    static func detectFromContent(_ content: String) -> String? {
        guard !content.isEmpty else { return nil }

        if let shebang = detectFromShebang(content) {
            return shebang
        }

        let lines = content.components(separatedBy: "\n")
        if lines.count >= 3 {
            return detectFromPatterns(lines)
        }

        return nil
    }

    // MARK: - Shebang Detection

    private static func detectFromShebang(_ content: String) -> String? {
        guard content.hasPrefix("#!") else { return nil }
        let firstLine = String(content.prefix(while: { $0 != "\n" }))
        let lower = firstLine.lowercased()

        if lower.contains("python") { return "python" }
        if lower.contains("node") { return "javascript" }
        if lower.contains("ruby") { return "ruby" }
        if lower.contains("bash") || lower.contains("/sh") { return "shell" }
        if lower.contains("zsh") { return "shell" }
        if lower.contains("perl") { return "plaintext" } // no Perl tokenizer yet
        if lower.contains("lua") { return "lua" }
        if lower.contains("elixir") { return "elixir" }
        if lower.contains("Rscript") || lower.contains("/R ") { return "r" }

        return "shell" // default shebang → shell
    }

    // MARK: - Pattern Detection

    private static func detectFromPatterns(_ lines: [String]) -> String? {
        var scores: [String: Int] = [:]
        let sampleLines = lines.prefix(50)

        for line in sampleLines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            scoreProgrammingLanguages(trimmed, scores: &scores, lines: lines, sampleLines: sampleLines)
            scoreAdditionalLanguages(trimmed, scores: &scores)
            scoreMarkupAndDataLanguages(trimmed, scores: &scores)
        }

        if let best = scores.max(by: { $0.value < $1.value }), best.value >= 3 {
            return best.key
        }
        return nil
    }

    // swiftlint:disable:next cyclomatic_complexity
    private static func scoreProgrammingLanguages(
        _ trimmed: String, scores: inout [String: Int],
        lines: [String], sampleLines: ArraySlice<String>
    ) {
        // Swift
        if trimmed.hasPrefix("import SwiftUI") || trimmed.hasPrefix("import Foundation") ||
           trimmed.hasPrefix("import UIKit") || trimmed.hasPrefix("@objc") ||
           trimmed.hasPrefix("@MainActor") || trimmed.contains("-> some View") {
            scores["swift", default: 0] += 3
        }
        if trimmed.contains("func ") && trimmed.contains("-> ") {
            scores["swift", default: 0] += 1
        }

        // TypeScript / JavaScript
        if trimmed.hasPrefix("import ") && trimmed.contains(" from ") {
            scores["typescript", default: 0] += 2
        }
        if trimmed.contains(": string") || trimmed.contains(": number") ||
           trimmed.contains("interface ") || trimmed.hasPrefix("export ") {
            scores["typescript", default: 0] += 2
        }

        // Python
        if trimmed.hasPrefix("def ") || trimmed.hasPrefix("class ") && trimmed.hasSuffix(":") {
            scores["python", default: 0] += 2
        }
        if trimmed.hasPrefix("from ") && trimmed.contains(" import ") {
            scores["python", default: 0] += 3
        }
        if trimmed.hasPrefix("if __name__") { scores["python", default: 0] += 5 }

        // Go
        if trimmed.hasPrefix("package ") { scores["go", default: 0] += 3 }
        if trimmed.contains(":=") || trimmed.hasPrefix("func (") { scores["go", default: 0] += 2 }

        // Rust
        if trimmed.hasPrefix("fn ") || trimmed.hasPrefix("pub fn ") ||
           trimmed.hasPrefix("use ") || trimmed.hasPrefix("mod ") {
            scores["rust", default: 0] += 2
        }
        if trimmed.contains("let mut ") || trimmed.contains("impl ") { scores["rust", default: 0] += 2 }

        // Shell
        if trimmed.hasPrefix("if [") || trimmed.hasPrefix("set -e") || trimmed.hasPrefix("set -euo") ||
           trimmed == "fi" || trimmed == "esac" || trimmed.hasPrefix("elif ") {
            scores["shell", default: 0] += 2
        }

        // Dart
        if trimmed.hasPrefix("import 'dart:") || trimmed.hasPrefix("import 'package:") {
            scores["dart", default: 0] += 4
        }
        if trimmed.contains("Widget build(") || trimmed.contains("StatelessWidget") {
            scores["dart", default: 0] += 3
        }

        // Scala
        if trimmed.hasPrefix("object ") && trimmed.contains("extends App") { scores["scala", default: 0] += 5 }
        if trimmed.hasPrefix("case class ") || trimmed.hasPrefix("trait ") ||
           trimmed.hasPrefix("import scala.") {
            scores["scala", default: 0] += 3
        }

        // C/C++
        if trimmed.hasPrefix("#include ") { scores["c", default: 0] += 3 }

        // Java
        if trimmed.hasPrefix("public class ") || trimmed.hasPrefix("public static void main") {
            scores["java", default: 0] += 4
        }
    }

    private static func scoreAdditionalLanguages(_ trimmed: String, scores: inout [String: Int]) {
        // Zig
        if trimmed.hasPrefix("const std = @import") || trimmed.contains("@import(\"") {
            scores["zig", default: 0] += 4
        }
        if trimmed.hasPrefix("pub fn ") || trimmed.hasPrefix("test \"") || trimmed.contains("comptime ") {
            scores["zig", default: 0] += 2
        }

        // Elixir
        if trimmed.hasPrefix("defmodule ") || trimmed.hasPrefix("defp ") {
            scores["elixir", default: 0] += 4
        }
        if trimmed.contains("|>") && !trimmed.hasPrefix("//") && !trimmed.hasPrefix("#") {
            scores["elixir", default: 0] += 2
        }
        if trimmed.hasPrefix("@moduledoc") || trimmed.hasPrefix("@doc") {
            scores["elixir", default: 0] += 3
        }

        // Haskell
        if trimmed.hasPrefix("module ") && trimmed.contains(" where") {
            scores["haskell", default: 0] += 5
        }
        if trimmed.hasPrefix("import qualified ") || trimmed.hasPrefix("data ") ||
           trimmed.contains("deriving ") {
            scores["haskell", default: 0] += 3
        }
        if trimmed.contains(":: ") && trimmed.contains("->") {
            scores["haskell", default: 0] += 2
        }

        // Lua
        if trimmed.hasPrefix("local function ") || trimmed.contains("setmetatable(") {
            scores["lua", default: 0] += 3
        }
        if trimmed.hasPrefix("require \"") || trimmed.hasPrefix("require '") ||
           trimmed.hasPrefix("require(") {
            scores["lua", default: 0] += 2
        }

        // R
        if trimmed.hasPrefix("library(") || (trimmed.contains("<-") && trimmed.contains("function(")) {
            scores["r", default: 0] += 4
        }
        if trimmed.contains("data.frame(") || trimmed.contains("ggplot(") || trimmed.contains("%>%") {
            scores["r", default: 0] += 2
        }
    }

    private static func scoreMarkupAndDataLanguages(_ trimmed: String, scores: inout [String: Int]) {
        // SQL
        let upper = trimmed.uppercased()
        if upper.hasPrefix("SELECT ") || upper.hasPrefix("CREATE TABLE") || upper.hasPrefix("INSERT INTO") {
            scores["sql", default: 0] += 3
        }

        // HTML
        if trimmed.hasPrefix("<!DOCTYPE") || trimmed.hasPrefix("<html") || trimmed.hasPrefix("<head") {
            scores["html", default: 0] += 5
        }

        // CSS
        if trimmed.contains("font-size:") || trimmed.contains("margin:") || trimmed.contains("display:") {
            scores["css", default: 0] += 2
        }

        // YAML
        if trimmed.contains(": ") && !trimmed.hasPrefix("//") && !trimmed.hasPrefix("#") &&
           !trimmed.contains("=") && !trimmed.contains("(") {
            scores["yaml", default: 0] += 1
        }

        // Markdown
        if trimmed.hasPrefix("# ") || trimmed.hasPrefix("## ") || trimmed.hasPrefix("### ") {
            scores["markdown", default: 0] += 2
        }
    }
}

//
//  LSPContextProvider.swift
//  burin
//
//  Gathers LSP-sourced context for the currently active file and formats it
//  for injection into the LLM system prompt. Provides document symbols,
//  diagnostics, and hover info in a token-efficient representation.
//
//  The provider caches results per file+version to avoid redundant LSP queries,
//  and exposes a synchronous `cachedContext` accessor so the system prompt
//  builder never blocks on LSP round-trips.
//

import Foundation
import LSPClient

@MainActor
final class LSPContextProvider: ObservableObject {
    static let shared = LSPContextProvider()

    // MARK: - Published state

    /// The latest formatted context string ready for system prompt injection.
    /// Updated asynchronously whenever the active file or cursor changes.
    @Published private(set) var currentContext: String = ""

    // MARK: - Cache

    /// Cache key is (filePath, version) — invalidated when either changes.
    private var cachedFilePath: String?
    private var cachedVersion: Int?
    private var cachedSymbols: [LSPSymbolInfo] = []
    private var cachedDiagnostics: [DiagnosticEntry] = []
    private var refreshTask: Task<Void, Never>?

    // MARK: - Configuration

    /// Maximum number of symbols to include in the prompt.
    static let maxSymbolsInPrompt = 40

    /// Maximum number of diagnostics to include.
    static let maxDiagnosticsInPrompt = 10

    private init() {}

    // MARK: - Public API

    /// Trigger a refresh of LSP context for the given file.
    /// Non-blocking: updates `currentContext` asynchronously.
    func refresh(filePath: String, version: Int = 1) {
        // Skip if cache is still valid
        if filePath == cachedFilePath && version == cachedVersion {
            return
        }

        cachedFilePath = filePath
        cachedVersion = version

        refreshTask?.cancel()
        refreshTask = Task {
            await gatherContext(filePath: filePath)
        }
    }

    /// Return cached LSP context only when it belongs to the requested file.
    func cachedContext(for filePath: String) -> String {
        cachedFilePath == filePath ? currentContext : ""
    }

    /// Clear the context (e.g., when no file is open).
    func clear() {
        cachedFilePath = nil
        cachedVersion = nil
        cachedSymbols = []
        cachedDiagnostics = []
        currentContext = ""
        refreshTask?.cancel()
    }

    // MARK: - Context Gathering

    private func gatherContext(filePath: String) async {
        guard !Task.isCancelled else { return }

        // Gather symbols and diagnostics concurrently
        async let symbolsFuture = LSPManager.shared.documentSymbols(path: filePath)
        let diagnostics = DiagnosticsManager.shared.diagnostics[filePath] ?? []

        let symbols = await symbolsFuture
        guard !Task.isCancelled else { return }

        cachedSymbols = symbols
        cachedDiagnostics = diagnostics

        currentContext = formatContext(
            filePath: filePath,
            symbols: symbols,
            diagnostics: diagnostics
        )
    }

    // MARK: - Formatting

    /// Format LSP data into a compact, token-efficient string for the system prompt.
    func formatContext(
        filePath: String,
        symbols: [LSPSymbolInfo],
        diagnostics: [DiagnosticEntry]
    ) -> String {
        var parts: [String] = []
        let fileName = URL(fileURLWithPath: filePath).lastPathComponent

        // Document outline from LSP symbols
        if !symbols.isEmpty {
            let outline = formatSymbolOutline(symbols: symbols, fileName: fileName)
            if !outline.isEmpty {
                parts.append(outline)
            }
        }

        // Active diagnostics
        if !diagnostics.isEmpty {
            let diagText = formatDiagnostics(diagnostics: diagnostics, fileName: fileName)
            if !diagText.isEmpty {
                parts.append(diagText)
            }
        }

        return parts.joined(separator: "\n")
    }

    /// Format LSP symbols into a compact outline.
    /// Groups by kind, shows name + line number.
    func formatSymbolOutline(symbols: [LSPSymbolInfo], fileName: String) -> String {
        guard !symbols.isEmpty else { return "" }

        let limited = Array(symbols.prefix(Self.maxSymbolsInPrompt))

        var lines: [String] = ["Document outline (\(fileName)):"]

        // Group by symbol kind for readability
        let grouped = Dictionary(grouping: limited) { symbolKindName($0.kind) }
        let kindOrder = ["class", "struct", "enum", "interface", "protocol",
                         "function", "method", "property", "variable", "constant", "other"]

        for kind in kindOrder {
            guard let syms = grouped[kind], !syms.isEmpty else { continue }
            let entries = syms.map { sym in
                "  \(sym.name) (L\(sym.location.range.start.line + 1))"
            }
            lines.append("  [\(kind)] \(entries.count):")
            lines.append(contentsOf: entries)
        }

        return lines.joined(separator: "\n")
    }

    /// Format diagnostics into a compact representation.
    func formatDiagnostics(diagnostics: [DiagnosticEntry], fileName: String) -> String {
        guard !diagnostics.isEmpty else { return "" }

        let errors = diagnostics.filter { $0.severity == .error }
        let warnings = diagnostics.filter { $0.severity == .warning }
        let limited = (errors + warnings).prefix(Self.maxDiagnosticsInPrompt)

        guard !limited.isEmpty else { return "" }

        var lines: [String] = ["Diagnostics (\(fileName)):"]
        for diag in limited {
            let severity = diag.severity == .error ? "ERR" : "WARN"
            lines.append("  L\(diag.line + 1): [\(severity)] \(diag.message)")
        }

        return lines.joined(separator: "\n")
    }

    /// Map LSP symbol kind integers to human-readable names.
    /// Uses the LSP SymbolKind enum values (1-based).
    private static let symbolKindNames: [Int: String] = [
        1: "file", 2: "module", 3: "namespace", 4: "package", 5: "class",
        6: "method", 7: "property", 8: "field", 9: "constructor", 10: "enum",
        11: "interface", 12: "function", 13: "variable", 14: "constant", 15: "string",
        16: "number", 17: "boolean", 18: "array", 19: "object", 20: "key",
        21: "null", 22: "enum_member", 23: "struct", 24: "event", 25: "operator",
        26: "type_parameter"
    ]

    func symbolKindName(_ kind: Int) -> String {
        Self.symbolKindNames[kind] ?? "other"
    }
}

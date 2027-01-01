//
//  LSPRPC.swift
//  BurinCore
//
//  Answers the `lsp.*` requests of the Harn host bridge and shapes the
//  language server's results for pipelines.
//

import Foundation
import LSPClient

enum LSPSourcePosition {
    /// LSP columns count UTF-16 code units. A model-supplied symbol and cursor
    /// must agree before the server is asked about it.
    static func names(_ symbol: String, in text: String, line: Int, character: Int) -> Bool {
        guard !symbol.isEmpty, line >= 0, character >= 0 else { return false }
        let lines = text.components(separatedBy: "\n")
        guard line < lines.count else { return false }
        let source = lines[line]
        let utf16 = source as NSString
        var search = NSRange(location: 0, length: utf16.length)
        while search.length > 0 {
            let match = utf16.range(of: symbol, options: .literal, range: search)
            guard match.location != NSNotFound else { break }
            if let swiftRange = Range(match, in: source) {
                let before = source[..<swiftRange.lowerBound].last
                let after = source[swiftRange.upperBound...].first
                if match.location <= character && character < NSMaxRange(match)
                    && !continuesIdentifier(before) && !continuesIdentifier(after) {
                    return true
                }
            }
            let next = NSMaxRange(match)
            search = NSRange(location: next, length: utf16.length - next)
        }
        return false
    }

    private static func continuesIdentifier(_ character: Character?) -> Bool {
        guard let character else { return false }
        return character.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || $0.value == 95 || $0.value == 36
        }
    }
}

public struct LSPReferenceQuery: Sendable {
    public let success: Bool
    public let locations: [LSPLocation]

    public init(success: Bool, locations: [LSPLocation]) {
        self.success = success
        self.locations = locations
    }
}

// `Sendable`: `CoreLSPManager` protects its mutable state so the
// existential can be shared across concurrency domains (e.g. captured into the
// fire-and-forget diagnostics task in `CoreToolExecutor`).
public protocol LSPRPCManaging: AnyObject, Sendable {
    func openDocument(path: String, content: String) async
    func updateDocument(path: String, content: String, version: Int) async
    func gotoDefinition(path: String, line: Int, character: Int) async -> [LSPLocation]
    func findReferences(path: String, line: Int, character: Int) async -> [LSPLocation]
    func referenceQuery(path: String, line: Int, character: Int) async -> LSPReferenceQuery
    func hover(path: String, line: Int, character: Int) async -> LSPHoverResult?
    func diagnostics(path: String) async
    func diagnosticsForFile(path: String) -> [LSPDiagnostic]
    /// Whether the running server selected for this file's package is available.
    /// The Harn diagnostics capability reports it as `available`, so pipelines
    /// fall back to a static checker (ruff / go vet / …) without a server.
    func hasServer(forPath path: String) -> Bool
}

extension CoreLSPManager: LSPRPCManaging {}

extension LSPRPCManaging {
    /// An adapter without file-scoped evidence cannot suppress static checking.
    public func hasServer(forPath path: String) -> Bool { false }

    /// Legacy adapters cannot prove an empty response was measured; concrete transports override this.
    public func referenceQuery(path: String, line: Int, character: Int) async -> LSPReferenceQuery {
        let locations = await findReferences(path: path, line: line, character: character)
        return LSPReferenceQuery(success: !locations.isEmpty, locations: locations)
    }
}

public enum LSPRPC {
    private struct LocationRequest {
        let path: String
        let line: Int
        let character: Int
    }

    public static func handle(
        op: String,
        args: [String: ACPValue],
        projectRoot: String,
        manager: LSPRPCManaging
    ) async -> ACPValue {
        switch op {
        case "definition":
            return await locations(op: op, args: args, projectRoot: projectRoot, manager: manager)
        case "references":
            return await locations(op: op, args: args, projectRoot: projectRoot, manager: manager)
        case "hover":
            return await hover(args: args, projectRoot: projectRoot, manager: manager)
        case "diagnostics":
            return await diagnostics(args: args, projectRoot: projectRoot, manager: manager)
        default:
            return .object([
                "success": .bool(false),
                "message": .string("unsupported lsp method \(op)")
            ])
        }
    }

    private static func locations(
        op: String,
        args: [String: ACPValue],
        projectRoot: String,
        manager: LSPRPCManaging
    ) async -> ACPValue {
        guard let request = locationRequest(args: args, projectRoot: projectRoot) else {
            return .object(["success": .bool(false), "locations": .array([])])
        }
        if op == "references",
           let expected = args["expected_symbol"]?.stringValue, !expected.isEmpty {
            let content = try? String(contentsOfFile: request.path, encoding: .utf8)
            guard let content,
                  LSPSourcePosition.names(expected, in: content, line: request.line, character: request.character) else {
                return .object([
                    "success": .bool(false),
                    "locations": .array([]),
                    "position_mismatch": .bool(true)
                ])
            }
        }
        let locations: [LSPLocation]
        let success: Bool
        switch op {
        case "definition":
            locations = await manager.gotoDefinition(
                path: request.path,
                line: request.line,
                character: request.character
            )
            success = !locations.isEmpty
        case "references":
            let query = await manager.referenceQuery(
                path: request.path,
                line: request.line,
                character: request.character
            )
            locations = query.locations
            success = query.success
        default:
            locations = []
            success = false
        }
        return .object([
            "success": .bool(success),
            "locations": .array(locations.map(serializeLocation))
        ])
    }

    private static func hover(
        args: [String: ACPValue],
        projectRoot: String,
        manager: LSPRPCManaging
    ) async -> ACPValue {
        guard let request = locationRequest(args: args, projectRoot: projectRoot),
              let result = await manager.hover(
                  path: request.path,
                  line: request.line,
                  character: request.character
              ) else {
            return .object([
                "success": .bool(false),
                "contents": .string("")
            ])
        }
        return .object([
            "success": .bool(true),
            "contents": .string(result.contents)
        ])
    }

    private static func diagnostics(
        args: [String: ACPValue],
        projectRoot: String,
        manager: LSPRPCManaging
    ) async -> ACPValue {
        guard let path = resolvePath(args: args, projectRoot: projectRoot) else {
            return .object([
                "diagnostics": .array([]),
                "error_count": .int(0),
                "warning_count": .int(0),
                "available": .bool(false)
            ])
        }
        await manager.diagnostics(path: path)
        let available = manager.hasServer(forPath: path)
        let diagnostics = manager.diagnosticsForFile(path: path)
        // Count over the full diagnostic set: the displayed `items` array is
        // capped at 20, but `error_count`/`warning_count` are consumed as
        // totals (pipelines gate "did this edit clear the errors?" on them), so
        // accumulating inside `prefix(20)` would silently undercount any file
        // with more than 20 diagnostics.
        let errorCount = diagnostics.filter { ($0.severity ?? 2) == 1 }.count
        let warningCount = diagnostics.filter { ($0.severity ?? 2) == 2 }.count
        let items = diagnostics.prefix(20).map { diagnostic in
            let severity = diagnostic.severity ?? 2
            let label = severity == 1 ? "ERROR" : severity == 2 ? "WARNING" : severity == 3 ? "INFO" : "HINT"
            return ACPValue.object([
                "line": .int(diagnostic.range.start.line + 1),
                "severity": .int(severity),
                "severity_label": .string(label),
                "message": .string(diagnostic.message)
            ])
        }
        return .object([
            "diagnostics": .array(items),
            "error_count": .int(errorCount),
            "warning_count": .int(warningCount),
            "available": .bool(available)
        ])
    }

    private static func resolvePath(args: [String: ACPValue], projectRoot: String) -> String? {
        let path = args["path"]?.stringValue ?? args["file"]?.stringValue ?? ""
        guard !path.isEmpty else {
            return nil
        }
        if path.hasPrefix("/") {
            return path
        }
        return (projectRoot as NSString).appendingPathComponent(path)
    }

    private static func locationRequest(
        args: [String: ACPValue],
        projectRoot: String
    ) -> LocationRequest? {
        guard let path = resolvePath(args: args, projectRoot: projectRoot) else {
            return nil
        }
        return LocationRequest(
            path: path,
            line: max(0, (args["line"]?.intValue ?? 1) - 1),
            character: max(0, (args["col"]?.intValue ?? args["character"]?.intValue ?? 1) - 1)
        )
    }

    private static func serializeLocation(_ location: LSPLocation) -> ACPValue {
        .object([
            "path": .string(location.filePath),
            "line": .int(location.range.start.line + 1),
            "col": .int(location.range.start.character + 1)
        ])
    }
}

//
//  LSPRPC.swift
//  BurinCore
//
//  Shared primitive `lsp.*` RPC surface used by both the Harn host bridge
//  and the long-lived workspace daemon. This keeps host-facing LSP result
//  shaping in one place instead of duplicating it across clients.
//

import Foundation
import LSPClient

enum LSPSourcePosition {
    /// LSP columns count UTF-16 code units. A model-supplied symbol and cursor
    /// must agree before a semantic rename can change the workspace.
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
    func rename(path: String, line: Int, character: Int, newName: String) async -> LSPWorkspaceEdit?
    func codeActions(path: String, range: LSPRange, diagnostics: [LSPDiagnostic]) async -> [LSPCodeAction]
    func workspaceSymbols(query: String) async -> [LSPSymbolInfo]
    func diagnostics(path: String) async
    func diagnosticsForFile(path: String) -> [LSPDiagnostic]
    /// Whether a language server is currently attached for the given file
    /// extension. Used by the Harn diagnostics capability to set the
    /// `available` flag so pipelines can fall back to a static checker
    /// (ruff / go vet / …) when no LS is running for the edited file.
    func hasServer(forExtension ext: String) -> Bool
    /// Whether the running server selected for this file's package is available.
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
        case "workspace_symbol":
            return await workspaceSymbols(args: args, manager: manager)
        case "rename":
            return await rename(args: args, projectRoot: projectRoot, manager: manager)
        case "code_actions":
            return await codeActions(args: args, projectRoot: projectRoot, manager: manager)
        case "has_server":
            if args["path"] != nil {
                let path = resolvePath(args: args, projectRoot: projectRoot)
                return .object(["available": .bool(path.map { manager.hasServer(forPath: $0) } ?? false)])
            }
            let ext = args["extension"]?.stringValue ?? ""
            return .object(["available": .bool(manager.hasServer(forExtension: ext))])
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

    private static func workspaceSymbols(
        args: [String: ACPValue],
        manager: LSPRPCManaging
    ) async -> ACPValue {
        let query = args["query"]?.stringValue ?? args["symbol"]?.stringValue ?? ""
        let symbols = await manager.workspaceSymbols(query: query)
        return .object([
            "success": .bool(!symbols.isEmpty),
            "symbols": .array(symbols.map { symbol in
                .object([
                    "name": .string(symbol.name),
                    "kind": .int(symbol.kind),
                    "path": .string(symbol.location.filePath),
                    "line": .int(symbol.location.range.start.line + 1),
                    "col": .int(symbol.location.range.start.character + 1)
                ])
            })
        ])
    }

    private static func rename(
        args: [String: ACPValue],
        projectRoot: String,
        manager: LSPRPCManaging
    ) async -> ACPValue {
        guard let request = locationRequest(args: args, projectRoot: projectRoot) else {
            return .object(["success": .bool(false), "changes": .object([:])])
        }
        let newName = args["new_name"]?.stringValue ?? args["newName"]?.stringValue ?? ""
        if let expected = args["expected_symbol"]?.stringValue, !expected.isEmpty {
            let content = try? String(contentsOfFile: request.path, encoding: .utf8)
            guard let content,
                  LSPSourcePosition.names(expected, in: content, line: request.line, character: request.character) else {
                return .object([
                    "success": .bool(false),
                    "position_mismatch": .bool(true),
                    "message": .string("Rename position does not name the requested symbol")
                ])
            }
        }
        guard !newName.isEmpty,
              let edit = await manager.rename(
                  path: request.path,
                  line: request.line,
                  character: request.character,
                  newName: newName
              ) else {
            return .object(["success": .bool(false), "changes": .object([:])])
        }
        return .object([
            "success": .bool(true),
            "changes": .object(serializeWorkspaceEdit(edit))
        ])
    }

    private static func codeActions(
        args: [String: ACPValue],
        projectRoot: String,
        manager: LSPRPCManaging
    ) async -> ACPValue {
        guard let path = resolvePath(args: args, projectRoot: projectRoot) else {
            return .object(["success": .bool(false), "actions": .array([])])
        }
        let range = resolveRange(args: args)
        let diagnostics = resolveDiagnostics(args: args, path: path, manager: manager)
        let actions = await manager.codeActions(path: path, range: range, diagnostics: diagnostics)
        return .object([
            "success": .bool(!actions.isEmpty),
            "actions": .array(actions.map { action in
                var item: [String: ACPValue] = [
                    "title": .string(action.title),
                    "is_preferred": .bool(action.isPreferred)
                ]
                if let kind = action.kind {
                    item["kind"] = .string(kind)
                }
                if let edit = action.edit {
                    item["edit"] = .object(serializeWorkspaceEdit(edit))
                }
                return .object(item)
            })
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

    private static func resolveRange(args: [String: ACPValue]) -> LSPRange {
        let startLine = max(0, (args["start_line"]?.intValue ?? args["line"]?.intValue ?? 1) - 1)
        let startCol = max(0, (args["start_col"]?.intValue ?? args["col"]?.intValue ?? args["character"]?.intValue ?? 1) - 1)
        let endLine = max(0, (args["end_line"]?.intValue ?? args["line"]?.intValue ?? 1) - 1)
        let endCol = max(0, (args["end_col"]?.intValue ?? args["col"]?.intValue ?? args["character"]?.intValue ?? 1) - 1)
        return LSPRange(
            start: LSPPosition(line: startLine, character: startCol),
            end: LSPPosition(line: endLine, character: endCol)
        )
    }

    private static func resolveDiagnostics(
        args: [String: ACPValue],
        path: String,
        manager: LSPRPCManaging
    ) -> [LSPDiagnostic] {
        if let items = args["diagnostics"]?.arrayValue {
            var diagnostics: [LSPDiagnostic] = []
            for item in items {
                guard let object = item.objectValue else { continue }
                let line = max(0, (object["line"]?.intValue ?? 1) - 1)
                let message = object["message"]?.stringValue ?? ""
                guard !message.isEmpty else { continue }
                diagnostics.append(LSPDiagnostic(
                    range: LSPRange(
                        start: LSPPosition(line: line, character: 0),
                        end: LSPPosition(line: line, character: 0)
                    ),
                    severity: object["severity"]?.intValue ?? 2,
                    message: message,
                    source: object["source"]?.stringValue
                ))
            }
            return diagnostics
        }
        return manager.diagnosticsForFile(path: path)
    }

    private static func serializeLocation(_ location: LSPLocation) -> ACPValue {
        .object([
            "path": .string(location.filePath),
            "line": .int(location.range.start.line + 1),
            "col": .int(location.range.start.character + 1)
        ])
    }

    public static func decodeLocations(_ value: ACPValue?) -> [LSPLocation] {
        let items = value?.objectValue?["locations"]?.arrayValue ?? value?.arrayValue ?? []
        return items.compactMap { item -> LSPLocation? in
            guard let object = item.objectValue else { return nil }
            let path = object["path"]?.stringValue ?? object["uri"]?.stringValue ?? ""
            guard !path.isEmpty else { return nil }
            let uri = path.hasPrefix("file://") ? path : "file://\(path)"
            let line = max(0, (object["line"]?.intValue ?? 1) - 1)
            let col = max(0, (object["col"]?.intValue ?? object["character"]?.intValue ?? 1) - 1)
            return LSPLocation(
                uri: uri,
                range: LSPRange(
                    start: LSPPosition(line: line, character: col),
                    end: LSPPosition(line: line, character: col)
                )
            )
        }
    }

    public static func decodeHover(_ value: ACPValue?) -> LSPHoverResult? {
        guard let contents = value?.objectValue?["contents"]?.stringValue, !contents.isEmpty else {
            return nil
        }
        return LSPHoverResult(contents: contents, range: nil)
    }

    public static func decodeDiagnostics(_ value: ACPValue?) -> [LSPDiagnostic] {
        let items = value?.objectValue?["diagnostics"]?.arrayValue ?? []
        return items.compactMap { item in
            guard let object = item.objectValue else { return nil }
            let line = max(0, (object["line"]?.intValue ?? 1) - 1)
            let message = object["message"]?.stringValue ?? ""
            guard !message.isEmpty else { return nil }
            return LSPDiagnostic(
                range: LSPRange(
                    start: LSPPosition(line: line, character: 0),
                    end: LSPPosition(line: line, character: 0)
                ),
                severity: object["severity"]?.intValue,
                message: message,
                source: object["source"]?.stringValue
            )
        }
    }

    public static func decodeWorkspaceSymbols(_ value: ACPValue?) -> [LSPSymbolInfo] {
        let items = value?.objectValue?["symbols"]?.arrayValue ?? []
        return items.compactMap { item -> LSPSymbolInfo? in
            guard let object = item.objectValue,
                  let name = object["name"]?.stringValue,
                  let kind = object["kind"]?.intValue else {
                return nil
            }
            let path = object["path"]?.stringValue ?? object["uri"]?.stringValue ?? ""
            guard !path.isEmpty else { return nil }
            let uri = path.hasPrefix("file://") ? path : "file://\(path)"
            let line = max(0, (object["line"]?.intValue ?? 1) - 1)
            let col = max(0, (object["col"]?.intValue ?? 1) - 1)
            return LSPSymbolInfo(
                name: name,
                kind: kind,
                location: LSPLocation(
                    uri: uri,
                    range: LSPRange(
                        start: LSPPosition(line: line, character: col),
                        end: LSPPosition(line: line, character: col)
                    )
                )
            )
        }
    }

    public static func decodeWorkspaceEdit(_ value: ACPValue?) -> LSPWorkspaceEdit? {
        let changes = value?.objectValue?["changes"]?.objectValue ?? value?.objectValue
        guard let changes else {
            return nil
        }

        var decodedChanges: [String: [LSPTextEdit]] = [:]
        for (uriOrPath, editsValue) in changes {
            guard let editArray = editsValue.arrayValue else { continue }
            let uri = uriOrPath.hasPrefix("file://") ? uriOrPath : "file://\(uriOrPath)"
            let edits = editArray.compactMap { item -> LSPTextEdit? in
                guard let object = item.objectValue else { return nil }
                return decodeTextEdit(object)
            }
            if !edits.isEmpty {
                decodedChanges[uri] = edits
            }
        }

        guard !decodedChanges.isEmpty else {
            return nil
        }
        return LSPWorkspaceEdit(changes: decodedChanges)
    }

    public static func decodeCodeActions(_ value: ACPValue?) -> [LSPCodeAction] {
        let items = value?.objectValue?["actions"]?.arrayValue ?? []
        return items.compactMap { item in
            guard let object = item.objectValue,
                  let title = object["title"]?.stringValue else {
                return nil
            }
            return LSPCodeAction(
                title: title,
                kind: object["kind"]?.stringValue,
                edit: decodeWorkspaceEdit(object["edit"]),
                isPreferred: object["is_preferred"]?.boolValue ?? false
            )
        }
    }

    public static func serializeWorkspaceEdit(_ edit: LSPWorkspaceEdit) -> [String: ACPValue] {
        var changes: [String: ACPValue] = [:]
        for (uri, edits) in edit.changes {
            changes[uri] = .array(edits.map { edit in
                .object([
                    "start_line": .int(edit.range.start.line + 1),
                    "start_col": .int(edit.range.start.character + 1),
                    "end_line": .int(edit.range.end.line + 1),
                    "end_col": .int(edit.range.end.character + 1),
                    "new_text": .string(edit.newText)
                ])
            })
        }
        return changes
    }

    private static func decodeTextEdit(_ object: [String: ACPValue]) -> LSPTextEdit? {
        guard let startLine = object["start_line"]?.intValue,
              let startCol = object["start_col"]?.intValue,
              let endLine = object["end_line"]?.intValue,
              let endCol = object["end_col"]?.intValue,
              let newText = object["new_text"]?.stringValue else {
            return nil
        }
        return LSPTextEdit(
            range: LSPRange(
                start: LSPPosition(line: max(0, startLine - 1), character: max(0, startCol - 1)),
                end: LSPPosition(line: max(0, endLine - 1), character: max(0, endCol - 1))
            ),
            newText: newText
        )
    }
}

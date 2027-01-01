//
//  LanguageServerClient+Features.swift
//  LSPClient
//
//  Typed LSP feature requests backed by swift-tools-protocols.
//

import Foundation
import LanguageServerProtocol

// The LSP permits `null` for a successful references reply. The pinned
// swift-tools-protocols ReferencesRequest models only [Location], so use the
// same wire shape with an optional response until that model admits null.
private struct NullableReferencesRequest: TextDocumentRequest, Hashable {
    static let method = ReferencesRequest.method
    typealias Response = [Location]?

    let textDocument: TextDocumentIdentifier
    let position: Position
    let context: ReferencesContext
}

extension LanguageServerClient {
    public func definition(uri: String, line: Int, character: Int) async throws -> [LSPLocation] {
        guard isRunning else { return [] }
        let response = try await send(
            DefinitionRequest(
                textDocument: try textDocument(uri),
                position: Position(line: line, utf16index: character)
            )
        )
        switch response {
        case .locations(let locations):
            return locations.map(\.productLocation)
        case .locationLinks(let links):
            return links.map {
                LSPLocation(uri: $0.targetUri.stringValue, range: $0.targetSelectionRange.productRange)
            }
        case nil:
            return []
        }
    }

    public func references(
        uri: String,
        line: Int,
        character: Int,
        includeDeclaration: Bool = true
    ) async throws -> [LSPLocation] {
        guard isRunning else { throw LSPError.notRunning }
        let response = try await send(
            NullableReferencesRequest(
                textDocument: try textDocument(uri),
                position: Position(line: line, utf16index: character),
                context: ReferencesContext(includeDeclaration: includeDeclaration)
            )
        )
        return (response ?? []).map(\.productLocation)
    }

    public func hover(uri: String, line: Int, character: Int) async throws -> LSPHoverResult? {
        guard isRunning else { return nil }
        guard let response = try await send(
            HoverRequest(
                textDocument: try textDocument(uri),
                position: Position(line: line, utf16index: character)
            )
        ) else { return nil }
        return LSPHoverResult(
            contents: response.contents.text,
            range: response.range?.productRange
        )
    }

    public func rename(
        uri: String,
        line: Int,
        character: Int,
        newName: String
    ) async throws -> LSPWorkspaceEdit? {
        guard isRunning else { return nil }
        let requestedAt = Date()
        return try await send(
            RenameRequest(
                textDocument: try textDocument(uri),
                position: Position(line: line, utf16index: character),
                newName: newName
            )
        )?.productEdit(requestedAt: requestedAt)
    }

    /// Decode through the toolchain's canonical `WorkspaceEdit` model. Kept
    /// internal for Harn's execute-command extension and focused unit tests.
    func parseWorkspaceEdit(_ value: LSPAny?, requestedAt: Date? = nil) -> LSPWorkspaceEdit? {
        guard let value,
              let data = try? JSONEncoder().encode(value),
              let edit = try? JSONDecoder().decode(WorkspaceEdit.self, from: data) else {
            return nil
        }
        return edit.productEdit(requestedAt: requestedAt)
    }

    public func completions(uri: String, line: Int, character: Int) async throws -> [LSPCompletionItem] {
        guard isRunning else { return [] }
        let response = try await send(
            CompletionRequest(
                textDocument: try textDocument(uri),
                position: Position(line: line, utf16index: character)
            )
        )
        return response.items.prefix(50).map {
            LSPCompletionItem(
                label: $0.label,
                kind: $0.kind.rawValue,
                detail: $0.detail,
                insertText: $0.insertText,
                documentation: $0.documentation?.text,
                sortText: $0.sortText
            )
        }
    }

    public func signatureHelp(uri: String, line: Int, character: Int) async throws -> LSPSignatureHelp? {
        guard isRunning else { return nil }
        guard let response = try await send(
            SignatureHelpRequest(
                textDocument: try textDocument(uri),
                position: Position(line: line, utf16index: character)
            )
        ), !response.signatures.isEmpty else { return nil }

        return LSPSignatureHelp(
            signatures: response.signatures.map { signature in
                LSPSignatureInfo(
                    label: signature.label,
                    documentation: signature.documentation?.text,
                    parameters: (signature.parameters ?? []).map { parameter in
                        LSPParameterInfo(
                            label: Self.parameterLabel(parameter.label, in: signature.label),
                            documentation: parameter.documentation?.text
                        )
                    }
                )
            },
            activeSignature: response.activeSignature ?? 0,
            activeParameter: response.activeParameter ?? 0
        )
    }

    private static func parameterLabel(
        _ label: ParameterInformation.Label,
        in signatureLabel: String
    ) -> String {
        switch label {
        case .string(let value):
            return value
        case .offsets(let start, let end):
            return parameterLabelSlice(offsets: [start, end], in: signatureLabel)
        }
    }

    static func parameterLabelSlice(offsets: [Int], in signatureLabel: String) -> String {
        guard offsets.count == 2 else { return "" }
        let unitCount = signatureLabel.utf16.count
        let startOffset = min(max(offsets[0], 0), unitCount)
        let endOffset = min(max(offsets[1], 0), unitCount)
        guard startOffset <= endOffset else { return signatureLabel }
        let start = String.Index(utf16Offset: startOffset, in: signatureLabel)
        let end = String.Index(utf16Offset: endOffset, in: signatureLabel)
        return String(signatureLabel[start..<end])
    }

    public func codeActions(
        uri: String,
        range: LSPRange,
        diagnostics: [LSPDiagnostic]
    ) async throws -> [LSPCodeAction] {
        guard isRunning else { return [] }
        let wireDiagnostics = diagnostics.map(\.protocolDiagnostic)
        let requestedAt = Date()
        guard let response = try await send(
            CodeActionRequest(
                range: range.protocolRange,
                context: CodeActionContext(diagnostics: wireDiagnostics),
                textDocument: try textDocument(uri)
            )
        ), case .codeActions(let actions) = response else { return [] }

        return actions.map { action in
            let data = action.data?.dictionaryValue ?? [:]
            return LSPCodeAction(
                title: action.title,
                kind: action.kind?.rawValue,
                edit: action.edit?.productEdit(requestedAt: requestedAt),
                isPreferred: action.isPreferred ?? false,
                repairId: data.string("repair_id"),
                safety: data.string("safety").flatMap(HarnDiagnosticSafety.init(rawValue:)),
                diagnosticCode: data.string("diagnostic_code")
            )
        }
    }

    public func executeCommand(command: String, arguments: [LSPAny]) async throws -> LSPAny? {
        guard isRunning else { throw LSPError.notRunning }
        return try await send(
            ExecuteCommandRequest(
                command: command,
                arguments: arguments
            )
        )
    }

    public func applyRepair(uri: String, repairId: String) async throws -> LSPWorkspaceEdit? {
        let requestedAt = Date()
        let result = try await executeCommand(
            command: LSPCommand.applyRepair,
            arguments: [
                .dictionary([
                    "uri": .string(uri),
                    "repair_id": .string(repairId)
                ])
            ]
        )
        return parseWorkspaceEdit(result, requestedAt: requestedAt)
    }

    public func documentSymbols(uri: String) async throws -> [LSPSymbolInfo] {
        guard isRunning else { return [] }
        guard let response = try await send(
            DocumentSymbolRequest(textDocument: try textDocument(uri))
        ) else { return [] }
        switch response {
        case .documentSymbols(let symbols):
            return symbols.map {
                LSPSymbolInfo(
                    name: $0.name,
                    kind: $0.kind.rawValue,
                    location: LSPLocation(uri: uri, range: $0.range.productRange)
                )
            }
        case .symbolInformation(let symbols):
            return symbols.map(\.productSymbol)
        }
    }

    public func documentSymbolsHierarchical(uri: String) async throws -> [LSPDocumentSymbol] {
        guard isRunning else { return [] }
        guard let response = try await send(
            DocumentSymbolRequest(textDocument: try textDocument(uri))
        ) else { return [] }
        switch response {
        case .documentSymbols(let symbols):
            return symbols.map(\.productDocumentSymbol)
        case .symbolInformation(let symbols):
            return buildHierarchyFromFlat(symbols.map(\.productDocumentSymbol))
        }
    }

    func buildHierarchyFromFlat(_ symbols: [LSPDocumentSymbol]) -> [LSPDocumentSymbol] {
        guard !symbols.isEmpty else { return [] }
        let sorted = symbols.sorted { lhs, rhs in
            if lhs.range.start.line != rhs.range.start.line {
                return lhs.range.start.line < rhs.range.start.line
            }
            return lhs.range.end.line - lhs.range.start.line > rhs.range.end.line - rhs.range.start.line
        }
        var roots: [LSPDocumentSymbol] = []
        var stack: [(symbol: LSPDocumentSymbol, children: [LSPDocumentSymbol])] = []
        func rebuilt(_ entry: (symbol: LSPDocumentSymbol, children: [LSPDocumentSymbol])) -> LSPDocumentSymbol {
            LSPDocumentSymbol(
                name: entry.symbol.name,
                detail: entry.symbol.detail,
                kind: entry.symbol.kind,
                range: entry.symbol.range,
                selectionRange: entry.symbol.selectionRange,
                children: entry.children
            )
        }
        for symbol in sorted {
            while let parent = stack.last,
                  !(parent.symbol.range.end.line >= symbol.range.end.line
                    && parent.symbol.range.start.line <= symbol.range.start.line
                    && !(parent.symbol.range.start.line == symbol.range.start.line
                        && parent.symbol.range.end.line == symbol.range.end.line
                        && parent.symbol.name == symbol.name)) {
                let finished = rebuilt(stack.removeLast())
                if stack.isEmpty { roots.append(finished) } else { stack[stack.count - 1].children.append(finished) }
            }
            stack.append((symbol, []))
        }
        while !stack.isEmpty {
            let finished = rebuilt(stack.removeLast())
            if stack.isEmpty { roots.append(finished) } else { stack[stack.count - 1].children.append(finished) }
        }
        return roots
    }

    public func workspaceSymbols(query: String) async throws -> [LSPSymbolInfo] {
        guard isRunning else { return [] }
        return try await (send(WorkspaceSymbolsRequest(query: query)) ?? [])
            .prefix(50)
            .compactMap(\.productSymbol)
    }

    private func textDocument(_ uri: String) throws -> TextDocumentIdentifier {
        TextDocumentIdentifier(try DocumentURI(string: uri))
    }
}

private extension LSPPosition {
    var protocolPosition: Position {
        Position(line: line, utf16index: character)
    }
}

private extension LSPRange {
    var protocolRange: Range<Position> {
        start.protocolPosition..<end.protocolPosition
    }
}

private extension Range where Bound == Position {
    var productRange: LSPRange {
        LSPRange(
            start: LSPPosition(line: lowerBound.line, character: lowerBound.utf16index),
            end: LSPPosition(line: upperBound.line, character: upperBound.utf16index)
        )
    }
}

private extension Location {
    var productLocation: LSPLocation {
        LSPLocation(uri: uri.stringValue, range: range.productRange)
    }
}

private extension WorkspaceEdit {
    func productEdit(requestedAt: Date?) -> LSPWorkspaceEdit? {
        guard let changes else { return nil }
        return LSPWorkspaceEdit(
            changes: Dictionary(
                uniqueKeysWithValues: changes.map { uri, edits in
                    (
                        uri.stringValue,
                        edits.map { LSPTextEdit(range: $0.range.productRange, newText: $0.newText) }
                    )
                }
            ),
            requestedAt: requestedAt
        )
    }
}

private extension StringOrMarkupContent {
    var text: String {
        switch self {
        case .string(let value): value
        case .markupContent(let content): content.value
        }
    }
}

private extension HoverResponseContents {
    var text: String {
        switch self {
        case .markupContent(let content):
            content.value
        case .markedStrings(let values):
            values.map {
                switch $0 {
                case .markdown(let value): value
                case .codeBlock(_, let value): value
                }
            }.joined(separator: "\n")
        }
    }
}

private extension LSPDiagnostic {
    var protocolDiagnostic: Diagnostic {
        var data: [String: LSPAny] = [:]
        if let code { data["code"] = .string(code) }
        if let repairId { data["repair_id"] = .string(repairId) }
        if let safety { data["safety"] = .string(safety.rawValue) }
        let diagnosticCode = code.map(DiagnosticCode.string)
        return Diagnostic(
            range: range.protocolRange,
            severity: severity.flatMap(DiagnosticSeverity.init(rawValue:)),
            code: diagnosticCode,
            source: source,
            message: message,
            data: data.isEmpty ? nil : .dictionary(data)
        )
    }
}

private extension DocumentSymbol {
    var productDocumentSymbol: LSPDocumentSymbol {
        LSPDocumentSymbol(
            name: name,
            detail: detail,
            kind: kind.rawValue,
            range: range.productRange,
            selectionRange: selectionRange.productRange,
            children: (children ?? []).map(\.productDocumentSymbol)
        )
    }
}

private extension SymbolInformation {
    var productSymbol: LSPSymbolInfo {
        LSPSymbolInfo(name: name, kind: kind.rawValue, location: location.productLocation)
    }

    var productDocumentSymbol: LSPDocumentSymbol {
        let range = location.range.productRange
        return LSPDocumentSymbol(
            name: name,
            detail: containerName,
            kind: kind.rawValue,
            range: range,
            selectionRange: range,
            children: []
        )
    }
}

private extension WorkspaceSymbolItem {
    var productSymbol: LSPSymbolInfo? {
        switch self {
        case .symbolInformation(let symbol):
            symbol.productSymbol
        case .workspaceSymbol(let symbol):
            switch symbol.location {
            case .location(let location):
                LSPSymbolInfo(name: symbol.name, kind: symbol.kind.rawValue, location: location.productLocation)
            case .uri:
                nil
            }
        }
    }
}

private extension LSPAny {
    var dictionaryValue: [String: LSPAny]? {
        guard case .dictionary(let dictionary) = self else { return nil }
        return dictionary
    }
}

private extension Dictionary where Key == String, Value == LSPAny {
    func string(_ key: String) -> String? {
        guard case .string(let value) = self[key] else { return nil }
        return value
    }
}

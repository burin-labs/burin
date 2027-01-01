//
//  LSPTypes.swift
//  LSPClient
//
//  LSP protocol data types used across the LSP client.
//

import Foundation
import LanguageServerProtocol

// MARK: - LSP Types

public struct LSPPosition: Codable, Sendable {
    public let line: Int
    public let character: Int
    public init(line: Int, character: Int) {
        self.line = line
        self.character = character
    }
}

public struct LSPRange: Codable, Sendable {
    public let start: LSPPosition
    public let end: LSPPosition

    public init(start: LSPPosition, end: LSPPosition) {
        self.start = start
        self.end = end
    }
}

public struct LSPLocation: Codable, Sendable {
    public let uri: String
    public let range: LSPRange

    public init(uri: String, range: LSPRange) {
        self.uri = uri
        self.range = range
    }

    public var filePath: String {
        LSPFileURI.filePath(from: uri)
    }
}

/// LSP diagnostic, plus Harn-specific structured metadata extracted from
/// the `code`/`data` fields when the server is `harn-lsp`. The Harn fields
/// follow the contract documented in harn-lsp's `helpers.rs::diagnostic_data_value`:
///
/// ```json
/// {
///   "code": "HARN-TYP-014",
///   "repair_id": "type/...",
///   "safety": "behavior-preserving"
/// }
/// ```
public struct LSPDiagnostic: Codable, Sendable {
    public let range: LSPRange
    public let severity: Int?
    public let message: String
    public let source: String?
    /// Diagnostic code as published by the server (e.g. `"HARN-TYP-014"`,
    /// or a numeric/string code from non-Harn servers). Parsed from either
    /// `Diagnostic.code` (LSP standard) or `Diagnostic.data.code` (Harn's
    /// `diagnostic_data_value` envelope).
    public let code: String?
    /// Repair identifier from harn-lsp's flat `data.repair_id`. `nil` for
    /// servers that don't publish a repair handle.
    public let repairId: String?
    /// Safety class from harn-lsp's flat `data.safety`. `nil` when the
    /// server doesn't publish a safety taxonomy.
    public let safety: HarnDiagnosticSafety?

    public init(
        range: LSPRange,
        severity: Int?,
        message: String,
        source: String?,
        code: String? = nil,
        repairId: String? = nil,
        safety: HarnDiagnosticSafety? = nil
    ) {
        self.range = range
        self.severity = severity
        self.message = message
        self.source = source
        self.code = code
        self.repairId = repairId
        self.safety = safety
    }
}

extension LSPDiagnostic {
    init(_ diagnostic: Diagnostic) {
        let data: [String: LSPAny]
        if case .dictionary(let dictionary) = diagnostic.data {
            data = dictionary
        } else {
            data = [:]
        }
        let code: String?
        switch diagnostic.code {
        case .number(let number): code = String(number)
        case .string(let string): code = string
        case nil: code = data.string("code")
        }
        self.init(
            range: LSPRange(
                start: LSPPosition(
                    line: diagnostic.range.lowerBound.line,
                    character: diagnostic.range.lowerBound.utf16index
                ),
                end: LSPPosition(
                    line: diagnostic.range.upperBound.line,
                    character: diagnostic.range.upperBound.utf16index
                )
            ),
            severity: diagnostic.severity?.rawValue,
            message: diagnostic.message,
            source: diagnostic.source,
            code: code,
            repairId: data.string("repair_id"),
            safety: data.string("safety").flatMap(HarnDiagnosticSafety.init(rawValue:))
        )
    }
}

public struct LSPHoverResult: Sendable {
    public let contents: String
    public let range: LSPRange?

    public init(contents: String, range: LSPRange?) {
        self.contents = contents
        self.range = range
    }
}

public struct LSPCompletionItem: Sendable {
    public let label: String
    public let kind: Int?
    public let detail: String?
    public let insertText: String?
    public let documentation: String?
    public let sortText: String?

    public init(label: String, kind: Int?, detail: String?, insertText: String?, documentation: String?, sortText: String? = nil) {
        self.label = label
        self.kind = kind
        self.detail = detail
        self.insertText = insertText
        self.documentation = documentation
        self.sortText = sortText
    }
}

public struct LSPSignatureHelp: Sendable {
    public let signatures: [LSPSignatureInfo]
    public let activeSignature: Int
    public let activeParameter: Int
}

public struct LSPSignatureInfo: Sendable {
    public let label: String
    public let documentation: String?
    public let parameters: [LSPParameterInfo]
}

public struct LSPParameterInfo: Sendable {
    public let label: String
    public let documentation: String?
}

public struct LSPCodeAction: Sendable {
    public let title: String
    public let kind: String?
    public let edit: LSPWorkspaceEdit?
    public let isPreferred: Bool
    /// `data.repair_id` from harn-lsp's repair-backed code actions
    /// (see `helpers.rs::repair_code_action_data`).
    public let repairId: String?
    /// `data.safety` from harn-lsp's repair-backed code actions. When set,
    /// callers can group actions by safety class and gate destructive
    /// actions behind an extra confirmation.
    public let safety: HarnDiagnosticSafety?
    /// `data.diagnostic_code` echoed by harn-lsp for cross-reference back
    /// to the originating diagnostic envelope.
    public let diagnosticCode: String?

    public init(
        title: String,
        kind: String?,
        edit: LSPWorkspaceEdit?,
        isPreferred: Bool,
        repairId: String? = nil,
        safety: HarnDiagnosticSafety? = nil,
        diagnosticCode: String? = nil
    ) {
        self.title = title
        self.kind = kind
        self.edit = edit
        self.isPreferred = isPreferred
        self.repairId = repairId
        self.safety = safety
        self.diagnosticCode = diagnosticCode
    }
}

// MARK: - Harn Diagnostic Safety

/// Mirror of harn-lsp's six-class repair safety taxonomy from
/// `harn-parser`'s `Repair::safety` field. Ordered from cheapest /
/// most-trusted to most-disruptive so UI grouping can simply iterate in
/// declaration order.
public enum HarnDiagnosticSafety: String, Codable, Sendable, CaseIterable {
    /// Whitespace / comment shuffling. One-click apply.
    case formatOnly = "format-only"
    /// Refactor with proven-equivalent semantics. One-click apply.
    case behaviorPreserving = "behavior-preserving"
    /// Confined to the current function / scope; may change observable
    /// behavior locally. Preview-then-apply.
    case scopeLocal = "scope-local"
    /// Changes the published surface (signatures, public types). Requires
    /// review.
    case surfaceChanging = "surface-changing"
    /// Adjusts the declared capability set. Requires review.
    case capabilityChanging = "capability-changing"
    /// Cannot be applied without human judgment.
    case needsHuman = "needs-human"

    /// Stable sort order matching declaration order. Higher = more
    /// disruptive, so renderers can sort ascending to list safe fixes
    /// first.
    public var sortIndex: Int {
        switch self {
        case .formatOnly: return 0
        case .behaviorPreserving: return 1
        case .scopeLocal: return 2
        case .surfaceChanging: return 3
        case .capabilityChanging: return 4
        case .needsHuman: return 5
        }
    }

    /// Whether the IDE should auto-apply on click (true) or prompt the
    /// user with a diff preview first (false).
    public var supportsOneClickApply: Bool {
        switch self {
        case .formatOnly, .behaviorPreserving: return true
        case .scopeLocal, .surfaceChanging, .capabilityChanging, .needsHuman: return false
        }
    }

    /// Whether the action carries an irreversible / destructive risk that
    /// warrants a warning badge in addition to the chip.
    public var isDestructive: Bool {
        switch self {
        case .surfaceChanging, .capabilityChanging, .needsHuman: return true
        case .formatOnly, .behaviorPreserving, .scopeLocal: return false
        }
    }
}

/// Identifiers for harn-lsp's `workspace/executeCommand` commands. Mirrors
/// the constants advertised in harn-lsp's `ServerCapabilities`
/// (`handlers/commands.rs::APPLY_REPAIR_COMMAND`).
public enum LSPCommand {
    /// Resolve a `data.repair_id` into the `WorkspaceEdit` that applies it.
    public static let applyRepair = "harn.applyRepair"
}

public struct LSPWorkspaceEdit: Sendable {
    public let changes: [String: [LSPTextEdit]]
    /// When the server was asked. Its positions are for the texts of that moment.
    public let requestedAt: Date?

    public init(changes: [String: [LSPTextEdit]], requestedAt: Date? = nil) {
        self.changes = changes
        self.requestedAt = requestedAt
    }
}

public struct LSPTextEdit: Sendable {
    public let range: LSPRange
    public let newText: String

    public init(range: LSPRange, newText: String) {
        self.range = range
        self.newText = newText
    }
}

public struct LSPSymbolInfo: Sendable {
    public let name: String
    public let kind: Int
    public let location: LSPLocation

    public init(name: String, kind: Int, location: LSPLocation) {
        self.name = name
        self.kind = kind
        self.location = location
    }
}

public struct LSPDocumentSymbol: Sendable, Identifiable {
    public let id: UUID
    public let name: String
    public let detail: String?
    public let kind: Int
    public let range: LSPRange
    public let selectionRange: LSPRange
    public let children: [LSPDocumentSymbol]

    public init(name: String, detail: String?, kind: Int, range: LSPRange, selectionRange: LSPRange, children: [LSPDocumentSymbol]) {
        self.id = UUID()
        self.name = name
        self.detail = detail
        self.kind = kind
        self.range = range
        self.selectionRange = selectionRange
        self.children = children
    }
}

// MARK: - Language Server Configuration

public typealias LSPJSONValue = LSPAny

public struct LanguageServerConfig: Sendable {
    public let languageId: String
    public let executablePath: String
    public let arguments: [String]
    public let fileExtensions: [String]
    public let initializationOptions: [String: LSPJSONValue]
    /// How long a single JSON-RPC request waits for a response before it is
    /// failed with `LSPError.timeout`. Configurable so tests can drive the
    /// timeout path without a multi-second wait.
    public let requestTimeout: TimeInterval

    public init(
        languageId: String,
        executablePath: String,
        arguments: [String],
        fileExtensions: [String],
        initializationOptions: [String: LSPJSONValue] = [:],
        requestTimeout: TimeInterval = 10
    ) {
        self.languageId = languageId
        self.executablePath = executablePath
        self.arguments = arguments
        self.fileExtensions = fileExtensions
        self.initializationOptions = initializationOptions
        self.requestTimeout = requestTimeout
    }

    public static func config(forExtension ext: String) -> LanguageServerConfig? {
        nil
    }
}

// MARK: - Server Capabilities

/// Product-facing view of the Swift toolchain's typed server capabilities.
public struct LSPServerCapabilities: Sendable, Equatable {
    public let supported: Set<LSPServerFeature>
    public let executeCommandNames: Set<String>
    /// Whether the server takes edits, not only a document's full text.
    public let takesEdits: Bool

    public init(
        supported: Set<LSPServerFeature>,
        executeCommandNames: Set<String>,
        takesEdits: Bool = false
    ) {
        self.supported = supported
        self.executeCommandNames = executeCommandNames
        self.takesEdits = takesEdits
    }

    public func supports(_ feature: LSPServerFeature) -> Bool {
        supported.contains(feature)
    }

    /// Whether the server advertised the given `workspace/executeCommand`
    /// command name (e.g. `LSPCommand.applyRepair`).
    public func supportsCommand(_ name: String) -> Bool {
        executeCommandNames.contains(name)
    }

    public static let none = LSPServerCapabilities(
        supported: [],
        executeCommandNames: []
    )
}

extension LSPServerCapabilities {
    init(_ capabilities: ServerCapabilities) {
        var supported: Set<LSPServerFeature> = []
        if capabilities.hoverProvider?.isSupported == true { supported.insert(.hover) }
        if capabilities.definitionProvider?.isSupported == true { supported.insert(.definition) }
        if capabilities.referencesProvider?.isSupported == true { supported.insert(.references) }
        if capabilities.renameProvider?.isSupported == true { supported.insert(.rename) }
        if capabilities.completionProvider != nil { supported.insert(.completion) }
        if capabilities.signatureHelpProvider != nil { supported.insert(.signatureHelp) }
        if capabilities.documentSymbolProvider?.isSupported == true { supported.insert(.documentSymbol) }
        if capabilities.codeActionProvider?.isSupported == true { supported.insert(.codeAction) }
        if capabilities.executeCommandProvider != nil { supported.insert(.executeCommand) }
        if capabilities.workspaceSymbolProvider?.isSupported == true { supported.insert(.workspaceSymbol) }
        let changes: TextDocumentSyncKind? = switch capabilities.textDocumentSync {
        case .options(let options): options.change
        case .kind(let kind): kind
        case nil: nil
        }
        self.init(
            supported: supported,
            executeCommandNames: Set(capabilities.executeCommandProvider?.commands ?? []),
            takesEdits: changes == .incremental
        )
    }
}

/// The server-capability features the host gates on. Each case maps to a
/// `*Provider` field in the LSP `ServerCapabilities` object.
public enum LSPServerFeature: String, Sendable, CaseIterable {
    case hover = "hoverProvider"
    case definition = "definitionProvider"
    case references = "referencesProvider"
    case rename = "renameProvider"
    case completion = "completionProvider"
    case signatureHelp = "signatureHelpProvider"
    case documentSymbol = "documentSymbolProvider"
    case codeAction = "codeActionProvider"
    case executeCommand = "executeCommandProvider"
    case workspaceSymbol = "workspaceSymbolProvider"
}

// MARK: - Diagnostics Notification

public struct LSPPublishDiagnostics: Sendable {
    public let uri: String
    public let diagnostics: [LSPDiagnostic]

    public var filePath: String {
        LSPFileURI.filePath(from: uri)
    }
}

// MARK: - Errors

public enum LSPError: Error, LocalizedError {
    case serverError(String)
    case notRunning
    case timeout

    public var errorDescription: String? {
        switch self {
        case .serverError(let msg): return "LSP: \(msg)"
        case .notRunning: return "Language server not running"
        case .timeout: return "LSP request timed out"
        }
    }
}

private extension Dictionary where Key == String, Value == LSPAny {
    func string(_ key: String) -> String? {
        guard case .string(let value) = self[key] else { return nil }
        return value
    }
}

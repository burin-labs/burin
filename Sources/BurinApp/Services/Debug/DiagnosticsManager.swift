//
//  DiagnosticsManager.swift
//  burin
//
//  Manages diagnostics (errors, warnings) from LSP servers and renders them
//  as "burin slice" underlines — a signature gradient cut mark instead of
//  generic squiggly lines.
//

import Foundation
import AppKit
import SwiftUI
import LSPClient

// MARK: - Diagnostic Entry

struct DiagnosticEntry: Identifiable {
    let id = UUID()
    let filePath: String
    let line: Int          // 0-based
    let startCharacter: Int
    let endCharacter: Int
    let message: String
    let severity: Severity
    let source: String?
    /// Diagnostic code as published by the LSP. For Harn this is the
    /// `HARN-<CAT>-<NNN>` string used in the IDE diagnostic panel.
    let code: String?
    /// Repair handle from harn-lsp, when the diagnostic is auto-fixable.
    let repairId: String?
    /// Repair safety class, when published.
    let safety: HarnDiagnosticSafety?

    init(
        filePath: String,
        line: Int,
        startCharacter: Int,
        endCharacter: Int,
        message: String,
        severity: Severity,
        source: String?,
        code: String? = nil,
        repairId: String? = nil,
        safety: HarnDiagnosticSafety? = nil
    ) {
        self.filePath = filePath
        self.line = line
        self.startCharacter = startCharacter
        self.endCharacter = endCharacter
        self.message = message
        self.severity = severity
        self.source = source
        self.code = code
        self.repairId = repairId
        self.safety = safety
    }

    /// `true` when this diagnostic carries the Harn `HARN-<CAT>-<NNN>`
    /// code envelope. Used to gate Harn-specific UI affordances (chip,
    /// safety grouping) without leaking Harn knowledge into non-Harn
    /// diagnostics.
    var isHarnDiagnostic: Bool {
        code?.hasPrefix("HARN-") == true
    }

    enum Severity: Int, Comparable {
        case error = 1
        case warning = 2
        case info = 3
        case hint = 4

        static func < (lhs: Severity, rhs: Severity) -> Bool {
            lhs.rawValue < rhs.rawValue
        }

        var label: String {
            switch self {
            case .error: return String(localized: "error")
            case .warning: return String(localized: "warning")
            case .info: return String(localized: "info")
            case .hint: return String(localized: "hint")
            }
        }

        var color: NSColor {
            switch self {
            case .error: return .systemRed
            case .warning: return .systemOrange
            case .info: return .systemBlue
            case .hint: return .systemGray
            }
        }

        var swiftUIColor: Color {
            switch self {
            case .error: return .red
            case .warning: return .orange
            case .info: return BurinColors.info
            case .hint: return .gray
            }
        }
    }
}

// MARK: - Harn Safety Styling (single mapping for the whole app)

/// Single source of truth for safety → label / color / icon. Used by the
/// diagnostic panel, the inline popover, and the code-action menu.
enum HarnSafetyStyle {
    static func label(for safety: HarnDiagnosticSafety) -> String {
        // Use the wire string verbatim so the IDE chip matches CLI /
        // server output. Localizing this would defeat the
        // cross-reference value.
        safety.rawValue
    }

    static func swiftUIColor(for safety: HarnDiagnosticSafety) -> Color {
        switch safety {
        case .formatOnly: return .gray
        case .behaviorPreserving: return .green
        case .scopeLocal: return BurinColors.info
        case .surfaceChanging: return .orange
        case .capabilityChanging: return BurinColors.warning
        case .needsHuman: return .red
        }
    }

    static func icon(for safety: HarnDiagnosticSafety) -> String {
        switch safety {
        case .formatOnly: return "text.alignleft"
        case .behaviorPreserving: return "checkmark.shield.fill"
        case .scopeLocal: return "scope"
        case .surfaceChanging: return "rectangle.connected.to.line.below"
        case .capabilityChanging: return "key.fill"
        case .needsHuman: return "person.fill.questionmark"
        }
    }
}

// MARK: - Diagnostics Manager

@MainActor
class DiagnosticsManager: ObservableObject {
    static let shared = DiagnosticsManager()

    /// All diagnostics grouped by file path
    @Published var diagnostics: [String: [DiagnosticEntry]] = [:]

    /// Summary counts
    var errorCount: Int {
        diagnostics.values.flatMap { $0 }.filter { $0.severity == .error }.count
    }

    var warningCount: Int {
        diagnostics.values.flatMap { $0 }.filter { $0.severity == .warning }.count
    }

    func diagnostics(forFile path: String) -> [DiagnosticEntry] {
        diagnostics[path] ?? []
    }

    func updateDiagnostics(forFile path: String, entries: [DiagnosticEntry]) {
        diagnostics[path] = entries
    }

    func clearDiagnostics(forFile path: String) {
        diagnostics.removeValue(forKey: path)
    }

    func clearAll() {
        diagnostics.removeAll()
    }
}

// MARK: - Diagnostic Gutter Marks

/// Represents a gutter icon for a line with diagnostics
struct DiagnosticGutterMark: Identifiable {
    let id: Int  // line number
    let severity: DiagnosticEntry.Severity
    let count: Int
    let messages: [String]
}

extension Array where Element == DiagnosticEntry {
    /// Group diagnostics by line for gutter rendering
    func gutterMarks() -> [DiagnosticGutterMark] {
        let grouped = Dictionary(grouping: self) { $0.line }
        return grouped.map { line, entries in
            let worstSeverity = entries.map(\.severity).min() ?? .hint
            return DiagnosticGutterMark(
                id: line,
                severity: worstSeverity,
                count: entries.count,
                messages: entries.map(\.message)
            )
        }.sorted { $0.id < $1.id }
    }
}

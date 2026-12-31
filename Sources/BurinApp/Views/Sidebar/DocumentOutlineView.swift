//
//  DocumentOutlineView.swift
//  burin
//
//  Collapsible document outline panel showing hierarchical symbols
//  from the LSP server, with scroll-sync and click-to-navigate.
//

import SwiftUI
import LSPClient

struct OutlineSymbolIdentity: Hashable {
    let name: String
    let kind: Int
    let startLine: Int
    let startCharacter: Int
    let endLine: Int
    let endCharacter: Int

    init(symbol: LSPDocumentSymbol) {
        name = symbol.name
        kind = symbol.kind
        startLine = symbol.range.start.line
        startCharacter = symbol.range.start.character
        endLine = symbol.range.end.line
        endCharacter = symbol.range.end.character
    }
}

/// One line of the outline. The symbol tree is flattened so the list can build
/// only the rows on screen; a lazy stack of nested rows builds whole subtrees.
struct OutlineRow: Identifiable {
    struct Key: Hashable {
        let symbol: OutlineSymbolIdentity
        /// Tells apart symbols a language server reports twice.
        let occurrence: Int
    }

    let id: Key
    let symbol: LSPDocumentSymbol
    let depth: Int
    let isExpanded: Bool

    func contains(line: Int) -> Bool {
        symbol.range.start.line <= line - 1 && line - 1 <= symbol.range.end.line
    }

    /// The rows to list, in document order, without the children of `collapsed`.
    static func rows(for symbols: [LSPDocumentSymbol], collapsed: Set<OutlineSymbolIdentity>) -> [OutlineRow] {
        var rows: [OutlineRow] = []
        var seen: [OutlineSymbolIdentity: Int] = [:]
        func add(_ symbols: [LSPDocumentSymbol], depth: Int) {
            for symbol in symbols {
                let identity = OutlineSymbolIdentity(symbol: symbol)
                let isExpanded = !collapsed.contains(identity)
                rows.append(OutlineRow(
                    id: Key(symbol: identity, occurrence: seen[identity, default: 0]),
                    symbol: symbol,
                    depth: depth,
                    isExpanded: isExpanded
                ))
                seen[identity, default: 0] += 1
                if isExpanded { add(symbol.children, depth: depth + 1) }
            }
        }
        add(symbols, depth: 0)
        return rows
    }

    /// The deepest listed row around a 1-based line.
    static func current(in rows: [OutlineRow], line: Int) -> OutlineRow? {
        var best: OutlineRow?
        for row in rows where row.contains(line: line) && row.depth >= (best?.depth ?? 0) { best = row }
        return best
    }
}

struct DocumentOutlineView: View {
    let symbols: [LSPDocumentSymbol]
    let currentLine: Int
    let filePath: String?

    @State private var outlineExpanded = true
    /// Symbols start expanded, so only the closed ones are remembered.
    @State private var collapsedSymbols: Set<OutlineSymbolIdentity> = []
    @State private var rows: [OutlineRow] = []
    @State private var lastScrolledRow: OutlineRow.Key?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack(spacing: 6) {
                Image(systemName: outlineExpanded ? "chevron.down" : "chevron.right")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(BurinColors.textMuted)
                    .frame(width: 12)

                Text(L10n.OutlineExt.title)
                    .font(.burin(BurinFontSize.body, weight: .medium))
                    .foregroundColor(.secondary)

                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .onTapGesture(perform: toggleOutline)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(outlineExpanded ? L10n.OutlineExt.collapse : L10n.OutlineExt.expand)
            .accessibilityHint(L10n.OutlineExt.toggleHint)
            .accessibilityAction(.default, toggleOutline)

            if outlineExpanded {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(rows) { row in
                                OutlineSymbolRow(
                                    row: row,
                                    isActive: row.contains(line: currentLine),
                                    filePath: filePath,
                                    onToggle: { toggle(row) }
                                )
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .onChange(of: currentLine) {
                        if let row = OutlineRow.current(in: rows, line: currentLine), row.id != lastScrolledRow {
                            lastScrolledRow = row.id
                            withAnimation(.easeInOut(duration: 0.1)) {
                                proxy.scrollTo(row.id, anchor: .center)
                            }
                        }
                    }
                }
            }
        }
        // Each answer from the language server carries new symbol IDs.
        .onChange(of: symbols.map(\.id), initial: true) { updateRows() }
        .onChange(of: collapsedSymbols) { updateRows() }
        .onChange(of: filePath) {
            collapsedSymbols = []
            lastScrolledRow = nil
        }
    }

    private func toggleOutline() {
        withAnimation(.easeInOut(duration: 0.15)) {
            outlineExpanded.toggle()
        }
    }

    private func updateRows() {
        rows = OutlineRow.rows(for: symbols, collapsed: collapsedSymbols)
    }

    private func toggle(_ row: OutlineRow) {
        if row.isExpanded {
            collapsedSymbols.insert(row.id.symbol)
        } else {
            collapsedSymbols.remove(row.id.symbol)
        }
    }
}

struct OutlineSymbolRow: View {
    let row: OutlineRow
    let isActive: Bool
    let filePath: String?
    let onToggle: () -> Void
    @State private var isHovered = false

    private var symbol: LSPDocumentSymbol { row.symbol }

    #if DEBUG
    /// Tests assert that a long outline builds only the rows on screen.
    static var bodyEvaluations = 0
    #endif

    var body: some View {
        #if DEBUG
        Self.bodyEvaluations += 1
        #endif
        return HStack(spacing: 4) {
            // Chevron for symbols with children
            if !symbol.children.isEmpty {
                Button(action: onToggle) {
                    Image(systemName: row.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(BurinColors.textMuted)
                        .frame(width: 12)
                }
                .buttonStyle(.plain)
                .plainButtonHover()
            } else {
                Spacer().frame(width: 12)
            }

            // Icon by symbol kind
            Image(systemName: iconForKind(symbol.kind))
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(colorForKind(symbol.kind))

            Text(symbol.name)
                .font(.burin(BurinFontSize.bodyLarge, design: .monospaced))
                .lineLimit(1)

            Spacer()
        }
        .padding(.leading, CGFloat(row.depth) * 16 + 8)
        .padding(.vertical, 3)
        .padding(.trailing, 8)
        .background(isActive ? BurinColors.diffChanged : isHovered ? BurinColors.sectionBackground : Color.clear)
        .contentShape(Rectangle())
        .onHover { hovering in isHovered = hovering }
        .onTapGesture(perform: jump)
        // One stop for VoiceOver: activating it jumps, and the arrow is an action on it.
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(L10n.OutlineExt.jumpToSymbol(symbol.name))
        .accessibilityHint(L10n.BreadcrumbsExt.scopeHint)
        .accessibilityValue(state)
        .accessibilityAction(.default, jump)
        .accessibilityActions {
            if !symbol.children.isEmpty {
                Button(
                    row.isExpanded ? L10n.OutlineExt.collapseSymbol : L10n.OutlineExt.expandSymbol, action: onToggle
                )
            }
        }
    }

    private var state: String {
        guard !symbol.children.isEmpty else { return "" }
        return row.isExpanded ? L10n.OutlineExt.expandedState : L10n.OutlineExt.collapsedState
    }

    private func jump() {
        guard let filePath else { return }
        let target: [String: Any] = ["line": symbol.selectionRange.start.line + 1, "filePath": filePath]
        NotificationCenter.default.post(name: .editorScrollToLine, object: nil, userInfo: target)
        NotificationCenter.default.post(name: .editorFlashLine, object: nil, userInfo: target)
    }

    private static let kindIcons: [Int: String] = [
        5: "c.square", 6: "m.square", 12: "f.square", 23: "s.square",
        10: "e.square", 13: "v.square", 8: "p.square", 14: "k.square",
        11: "circle.square", 2: "shippingbox"
    ]

    private func iconForKind(_ kind: Int) -> String {
        Self.kindIcons[kind] ?? "circle.fill"
    }

    /// Computed so a theme pack switch recolors the outline without a restart.
    private static var kindColors: [Int: Color] {
        [
            5: BurinColors.reasoning, 6: BurinColors.info, 12: BurinColors.info, 23: .orange,
            10: .green, 13: .teal, 8: .teal, 14: .teal,
            11: BurinColors.reasoning, 2: .gray
        ]
    }

    private func colorForKind(_ kind: Int) -> Color {
        Self.kindColors[kind] ?? .gray
    }
}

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

struct DocumentOutlineView: View {
    let symbols: [LSPDocumentSymbol]
    let currentLine: Int
    let filePath: String?

    @State private var outlineExpanded = true
    @State private var expandedSymbols: Set<OutlineSymbolIdentity> = []
    @State private var lastScrolledIdentity: OutlineSymbolIdentity?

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
            .accessibilityLabel(outlineExpanded ? L10n.OutlineExt.collapse : L10n.OutlineExt.expand)
            .accessibilityHint(L10n.OutlineExt.toggleHint)
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.15)) {
                    outlineExpanded.toggle()
                }
            }

            if outlineExpanded {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 1) {
                            ForEach(symbols) { symbol in
                                OutlineSymbolRow(
                                    symbol: symbol,
                                    depth: 0,
                                    currentLine: currentLine,
                                    filePath: filePath,
                                    expandedSymbols: $expandedSymbols
                                )
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .onChange(of: currentLine) {
                        if let activeIdentity = findActiveSymbolIdentity(in: symbols, line: currentLine - 1),
                           activeIdentity != lastScrolledIdentity {
                            lastScrolledIdentity = activeIdentity
                            withAnimation(.easeInOut(duration: 0.1)) {
                                proxy.scrollTo(activeIdentity, anchor: .center)
                            }
                        }
                    }
                }
            }
        }
        .onAppear {
            expandedSymbols = collectAllIdentities(symbols)
            lastScrolledIdentity = nil
        }
        .onChange(of: filePath) {
            expandedSymbols = collectAllIdentities(symbols)
            lastScrolledIdentity = nil
        }
        .onChange(of: symbolIdentitySignature) {
            reconcileExpandedSymbols()
            if let lastScrolledIdentity,
               !collectAllIdentities(symbols).contains(lastScrolledIdentity) {
                self.lastScrolledIdentity = nil
            }
        }
    }

    private var symbolIdentitySignature: [OutlineSymbolIdentity] {
        flattenIdentities(symbols)
    }

    private func flattenIdentities(_ syms: [LSPDocumentSymbol]) -> [OutlineSymbolIdentity] {
        syms.flatMap { symbol in
            [OutlineSymbolIdentity(symbol: symbol)] + flattenIdentities(symbol.children)
        }
    }

    private func collectAllIdentities(_ syms: [LSPDocumentSymbol]) -> Set<OutlineSymbolIdentity> {
        var ids = Set<OutlineSymbolIdentity>()
        for sym in syms {
            ids.insert(OutlineSymbolIdentity(symbol: sym))
            if !sym.children.isEmpty {
                ids.formUnion(collectAllIdentities(sym.children))
            }
        }
        return ids
    }

    private func reconcileExpandedSymbols() {
        let available = collectAllIdentities(symbols)
        if expandedSymbols.isEmpty {
            expandedSymbols = available
            return
        }
        let preserved = expandedSymbols.intersection(available)
        expandedSymbols = preserved.isEmpty ? available : preserved
    }

    /// Find the deepest symbol whose range contains the given 0-based line.
    private func findActiveSymbolIdentity(in syms: [LSPDocumentSymbol], line: Int) -> OutlineSymbolIdentity? {
        var best: OutlineSymbolIdentity?
        for sym in syms {
            if sym.range.start.line <= line && line <= sym.range.end.line {
                best = OutlineSymbolIdentity(symbol: sym)
                // Check children for a deeper match
                if let childIdentity = findActiveSymbolIdentity(in: sym.children, line: line) {
                    best = childIdentity
                }
            }
        }
        return best
    }
}

struct OutlineSymbolRow: View {
    let symbol: LSPDocumentSymbol
    let depth: Int
    let currentLine: Int
    let filePath: String?
    @Binding var expandedSymbols: Set<OutlineSymbolIdentity>
    @State private var isHovered = false

    private var isExpanded: Bool {
        expandedSymbols.contains(identity)
    }

    private var isActive: Bool {
        let zeroBasedLine = currentLine - 1
        return symbol.range.start.line <= zeroBasedLine && zeroBasedLine <= symbol.range.end.line
    }

    private var identity: OutlineSymbolIdentity {
        OutlineSymbolIdentity(symbol: symbol)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                // Chevron for symbols with children
                if !symbol.children.isEmpty {
                    Button(action: toggleExpanded) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.burin(BurinFontSize.caption))
                            .foregroundColor(BurinColors.textMuted)
                            .frame(width: 12)
                    }
                    .buttonStyle(.plain)
                    .plainButtonHover()
                    .accessibilityLabel(isExpanded ? L10n.OutlineExt.collapseSymbol : L10n.OutlineExt.expandSymbol)
                    .accessibilityHint(L10n.OutlineExt.toggleSymbolHint)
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
            .padding(.leading, CGFloat(depth) * 16 + 8)
            .padding(.vertical, 3)
            .padding(.trailing, 8)
            .background(isActive ? BurinColors.diffChanged : isHovered ? BurinColors.sectionBackground : Color.clear)
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L10n.OutlineExt.jumpToSymbol(symbol.name))
            .accessibilityHint(L10n.BreadcrumbsExt.scopeHint)
            .onHover { hovering in isHovered = hovering }
            .id(identity)
            .onTapGesture {
                guard let path = filePath else { return }
                let targetLine = symbol.selectionRange.start.line + 1
                NotificationCenter.default.post(
                    name: .editorScrollToLine,
                    object: nil,
                    userInfo: ["line": targetLine, "filePath": path]
                )
                NotificationCenter.default.post(
                    name: .editorFlashLine,
                    object: nil,
                    userInfo: ["line": targetLine, "filePath": path]
                )
            }

            // Children
            if !symbol.children.isEmpty && isExpanded {
                ForEach(symbol.children) { child in
                    OutlineSymbolRow(
                        symbol: child,
                        depth: depth + 1,
                        currentLine: currentLine,
                        filePath: filePath,
                        expandedSymbols: $expandedSymbols
                    )
                }
            }
        }
    }

    private func toggleExpanded() {
        if isExpanded {
            expandedSymbols.remove(identity)
        } else {
            expandedSymbols.insert(identity)
        }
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

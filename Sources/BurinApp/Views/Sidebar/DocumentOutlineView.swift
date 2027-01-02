//
//  DocumentOutlineView.swift
//  burin
//
//  Collapsible document outline panel showing hierarchical symbols
//  from the LSP server, with scroll-sync and click-to-navigate.
//

import SwiftUI

struct DocumentOutlineView: View {
    let outline: DocumentOutline

    @State private var outlineExpanded = true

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
                            ForEach(outline.rows) { row in
                                OutlineSymbolRow(row: row, outline: outline, highlight: outline.highlight(for: row.id))
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .background { OutlineCaretScroller(outline: outline, proxy: proxy) }
                }
                .onAppear { outline.listAppeared() }
                .onDisappear { outline.listDisappeared() }
            }
        }
    }

    private func toggleOutline() {
        withAnimation(.easeInOut(duration: 0.15)) {
            outlineExpanded.toggle()
        }
    }
}

/// Keeps the caret's symbol in view. Apart from the list, so that moving the
/// caret does not evaluate it.
private struct OutlineCaretScroller: View {
    let outline: DocumentOutline
    let proxy: ScrollViewProxy

    var body: some View {
        Color.clear.onChange(of: outline.currentRow) { _, row in
            guard let row else { return }
            withAnimation(.easeInOut(duration: 0.1)) { proxy.scrollTo(row, anchor: .center) }
        }
    }
}

struct OutlineSymbolRow: View {
    let row: OutlineRow
    let outline: DocumentOutline
    let highlight: OutlineHighlight
    @State private var isHovered = false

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
            if row.hasChildren {
                Button(action: toggle) {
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
            Image(systemName: iconForKind(row.kind))
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(colorForKind(row.kind))

            Text(row.name)
                .font(.burin(BurinFontSize.bodyLarge))
                .lineLimit(1)

            Spacer()
        }
        .padding(.leading, CGFloat(row.depth) * 16 + 8)
        .padding(.vertical, 3)
        .padding(.trailing, 8)
        .background(highlight.isActive ? BurinColors.diffChanged : isHovered ? BurinColors.sectionBackground : Color.clear)
        .contentShape(Rectangle())
        .onHover { hovering in isHovered = hovering }
        .onTapGesture(perform: jump)
        // One stop for VoiceOver: activating it jumps, and the arrow is an action on it.
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(L10n.OutlineExt.jumpToSymbol(row.name))
        .accessibilityHint(L10n.BreadcrumbsExt.scopeHint)
        .accessibilityValue(state)
        .accessibilityAction(.default, jump)
        .accessibilityActions {
            if row.hasChildren {
                Button(
                    row.isExpanded ? L10n.OutlineExt.collapseSymbol : L10n.OutlineExt.expandSymbol, action: toggle
                )
            }
        }
    }

    private var state: String {
        guard row.hasChildren else { return "" }
        return row.isExpanded ? L10n.OutlineExt.expandedState : L10n.OutlineExt.collapsedState
    }

    private func toggle() { outline.toggle(row.id) }

    private func jump() { outline.jump(to: row.id) }

    static let kindIcons: [Int: String] = [
        5: "c.square", 6: "m.square", 9: "m.square", 12: "f.square", 23: "s.square",
        10: "e.square", 22: "e.square", 13: "v.square", 7: "p.square", 8: "p.square", 14: "k.square",
        11: "circle.square", 26: "t.square", 2: "shippingbox"
    ]

    private func iconForKind(_ kind: Int) -> String {
        Self.kindIcons[kind] ?? "circle.fill"
    }

    /// Computed so a theme pack switch recolors the outline without a restart.
    private static var kindColors: [Int: Color] {
        [
            5: BurinColors.reasoning, 6: BurinColors.info, 9: BurinColors.info, 12: BurinColors.info, 23: .orange,
            10: .green, 22: .green, 13: .teal, 7: .teal, 8: .teal, 14: .teal,
            11: BurinColors.reasoning, 26: BurinColors.reasoning, 2: .gray
        ]
    }

    private func colorForKind(_ kind: Int) -> Color {
        Self.kindColors[kind] ?? .gray
    }
}

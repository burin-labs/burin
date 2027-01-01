//
//  AutocompleteView.swift
//  burin
//
//  LSP-powered autocomplete popup. Triggered on typing, shows completions
//  from the language server with kind icons, fuzzy matching, documentation
//  panel, and recently-used boost.
//

import SwiftUI
import AppKit
import LSPClient
import BurinCore

// MARK: - Autocomplete Popup Window

@MainActor
class AutocompletePopup {
    /// Maximum visible items before scrolling kicks in
    static let maxVisibleItems = 12

    private var panel: NSPanel?
    private var hostingView: NSHostingView<AutocompleteListView>?
    private var displayItems: [LSPCompletionItemWrapper] = []
    /// The full unfiltered set of items from the last LSP response
    private(set) var allItems: [LSPCompletionItem] = []
    private var selectedIndex: Int = 0
    private var onAccept: ((LSPCompletionItem) -> Void)?
    private var onDismiss: (() -> Void)?
    /// Recently accepted completions (for sort boost)
    private var recentlyUsed: Set<String> = []
    /// Current in-flight LSP completion task
    private var currentCompletionTask: Task<Void, Never>?

    var isVisible: Bool { panel?.isVisible ?? false }
    /// Shown, or asked for and not answered yet.
    var isInUse: Bool { isVisible || currentCompletionTask != nil }

    /// Cancel any in-flight LSP completion request
    func cancelInFlightRequest() {
        currentCompletionTask?.cancel()
        currentCompletionTask = nil
    }

    /// Track a completion task so it can be cancelled on new typing
    func setCompletionTask(_ task: Task<Void, Never>) {
        currentCompletionTask?.cancel()
        currentCompletionTask = task
    }

    func show(
        items: [LSPCompletionItem],
        near textView: NSTextView,
        charIndex: Int,
        onAccept: @escaping (LSPCompletionItem) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        guard !items.isEmpty else {
            dismiss()
            return
        }

        self.allItems = items
        self.displayItems = items.map { LSPCompletionItemWrapper(item: $0) }
        self.selectedIndex = 0
        self.onAccept = { [weak self] item in
            // Track as recently used
            self?.recentlyUsed.insert(item.label)
            // Keep set from growing unbounded
            if let count = self?.recentlyUsed.count, count > 100 {
                self?.recentlyUsed = Set(Array(self?.recentlyUsed ?? []).suffix(50))
            }
            onAccept(item)
        }
        self.onDismiss = onDismiss

        ensurePanel()
        updateViewAndResize(near: textView, charIndex: charIndex)
        panel?.orderFront(nil)
    }

    func dismiss() {
        panel?.orderOut(nil)
        displayItems = []
        allItems = []
        cancelInFlightRequest()
        onDismiss?()
    }

    /// Re-filter the existing items by a typed prefix using fuzzy matching.
    /// Returns false if no items match (caller should dismiss).
    @discardableResult
    func filterItems(prefix: String) -> Bool {
        guard !allItems.isEmpty else { return false }

        if prefix.isEmpty {
            displayItems = allItems.map { LSPCompletionItemWrapper(item: $0) }
        } else {
            let wrappers = allItems.map { LSPCompletionItemWrapper(item: $0) }
            let sorted = FuzzyCompletionSorter.sortCompletions(items: wrappers, prefix: prefix, recentlyUsed: recentlyUsed)

            // Attach matched indices for highlighting
            displayItems = sorted.map { wrapper in
                var w = wrapper
                if let result = FuzzyMatcher.match(pattern: prefix, text: wrapper.item.label) {
                    w.matchedIndices = result.matchedIndices
                }
                return w
            }
        }

        guard !displayItems.isEmpty else { return false }

        selectedIndex = 0
        updateViewOnly()
        resizePanel()
        return true
    }

    func moveSelection(by delta: Int) {
        guard !displayItems.isEmpty else { return }
        selectedIndex = (selectedIndex + delta + displayItems.count) % displayItems.count
        updateViewOnly()
    }

    func acceptCurrent() {
        guard selectedIndex < displayItems.count else { return }
        onAccept?(displayItems[selectedIndex].item)
        dismiss()
    }

    // MARK: - Private

    private func ensurePanel() {
        guard panel == nil else { return }
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 220),
            styleMask: [.nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        p.isFloatingPanel = true
        p.hidesOnDeactivate = true
        p.hasShadow = true
        p.backgroundColor = .clear
        p.isOpaque = false
        p.level = .popUpMenu
        panel = p
    }

    private func updateViewAndResize(near textView: NSTextView, charIndex: Int) {
        let view = makeView()
        let hosting = NSHostingView(rootView: view)

        let (width, height) = panelSize()
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
        panel?.contentView = hosting
        panel?.setContentSize(NSSize(width: width, height: height))
        hostingView = hosting

        // Position near the cursor
        if let layoutManager = textView.layoutManager,
           let textContainer = textView.textContainer {
            let glyphRange = layoutManager.glyphRange(forCharacterRange: NSRange(location: charIndex, length: 0), actualCharacterRange: nil)
            let rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
            let viewRect = textView.convert(rect, to: nil)
            if let window = textView.window {
                var screenPoint = window.convertToScreen(NSRect(origin: viewRect.origin, size: .zero)).origin
                screenPoint.y -= CGFloat(height) + 4
                screenPoint.x += textView.textContainerInset.width
                panel?.setFrameOrigin(screenPoint)
            }
        }
    }

    private func updateViewOnly() {
        hostingView?.rootView = makeView()
    }

    private func resizePanel() {
        let (width, height) = panelSize()
        hostingView?.frame = NSRect(x: 0, y: 0, width: width, height: height)
        panel?.setContentSize(NSSize(width: width, height: height))
    }

    private func panelSize() -> (CGFloat, CGFloat) {
        let hasDoc = displayItems.indices.contains(selectedIndex) &&
            (displayItems[selectedIndex].item.documentation != nil || displayItems[selectedIndex].item.detail != nil)
        let width: CGFloat = hasDoc ? 584 : 340
        let visibleCount = min(displayItems.count, Self.maxVisibleItems)
        let height = CGFloat(visibleCount * 28 + 8)
        return (width, height)
    }

    private func makeView() -> AutocompleteListView {
        AutocompleteListView(
            items: displayItems,
            selectedIndex: selectedIndex,
            onSelect: { [weak self] item in
                self?.onAccept?(item)
                self?.dismiss()
            }
        )
    }
}

// MARK: - Autocomplete List View

struct AutocompleteListView: View {
    let items: [LSPCompletionItemWrapper]
    let selectedIndex: Int
    let onSelect: @MainActor (LSPCompletionItem) -> Void

    private var selectedItem: LSPCompletionItemWrapper? {
        guard selectedIndex >= 0, selectedIndex < items.count else { return nil }
        return items[selectedIndex]
    }

    private var hasDocumentation: Bool {
        guard let wrapper = selectedItem else { return false }
        return wrapper.item.documentation != nil || wrapper.item.detail != nil
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            completionList
            documentationPanel
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
                .shadow(color: .black.opacity(0.3), radius: 8, y: 4)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(BurinColors.border, lineWidth: 1)
        )
    }

    private var completionList: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: true) {
                VStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.offset) { index, wrapper in
                        AutocompleteRow(
                            item: wrapper.item,
                            matchedIndices: wrapper.matchedIndices,
                            isSelected: index == selectedIndex
                        )
                        .id(index)
                        .contentShape(Rectangle())
                        .onTapGesture { onSelect(wrapper.item) }
                    }
                }
                .padding(.vertical, 4)
            }
            .onChange(of: selectedIndex) { _, newIndex in
                withAnimation(.easeOut(duration: 0.1)) {
                    proxy.scrollTo(newIndex, anchor: .center)
                }
            }
        }
        .frame(
            width: 340,
            height: min(CGFloat(items.count) * 28 + 8, CGFloat(AutocompletePopup.maxVisibleItems * 28 + 8))
        )
    }

    @ViewBuilder
    private var documentationPanel: some View {
        if hasDocumentation, let wrapper = selectedItem {
            Divider()
            DocumentationPanelView(item: wrapper.item)
        }
    }
}

struct DocumentationPanelView: View {
    let item: LSPCompletionItem

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            headerView
            detailView
            docView
        }
        .padding(8)
        .frame(width: 240, alignment: .topLeading)
    }

    private var headerView: some View {
        HStack(spacing: 4) {
            Image(systemName: CompletionKindInfo.icon(for: item.kind))
                .font(.burin(BurinFontSize.label))
                .foregroundColor(CompletionKindInfo.color(for: item.kind))
            Text(item.label)
                .font(.burin(BurinFontSize.body, weight: .semibold, design: .monospaced))
                .lineLimit(2)
        }
    }

    @ViewBuilder
    private var detailView: some View {
        if let detail = item.detail {
            Text(detail)
                .font(.burin(BurinFontSize.label, design: .monospaced))
                .foregroundColor(.secondary)
                .lineLimit(4)
        }
    }

    @ViewBuilder
    private var docView: some View {
        if let doc = item.documentation, !doc.isEmpty {
            Divider()
            ScrollView {
                Text(doc)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.primary.opacity(0.8))
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct AutocompleteRow: View {
    let item: LSPCompletionItem
    let matchedIndices: [Int]
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 6) {
            kindIcon
            highlightedLabel
            detailText
            kindBadge
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(height: 28)
        .background(isSelected ? BurinColors.accentOverlay : Color.clear)
    }

    private var kindIcon: some View {
        Image(systemName: CompletionKindInfo.icon(for: item.kind))
            .font(.burin(BurinFontSize.label))
            .foregroundColor(CompletionKindInfo.color(for: item.kind))
            .frame(width: 16)
    }

    @ViewBuilder
    private var detailText: some View {
        if let detail = item.detail {
            Spacer()
            Text(detail)
                .font(.burin(BurinFontSize.label, design: .monospaced))
                .foregroundColor(.gray)
                .lineLimit(1)
        } else {
            Spacer()
        }
    }

    @ViewBuilder
    private var kindBadge: some View {
        let kindLabel = CompletionKindInfo.label(for: item.kind)
        if !kindLabel.isEmpty {
            Text(kindLabel)
                .font(.burin(BurinFontSize.micro, weight: .medium))
                .foregroundColor(BurinColors.textDimmed)
                .padding(.horizontal, 3)
                .padding(.vertical, 1)
                .background(BurinColors.sectionBackground)
                .continuousCornerRadius(BurinCornerRadius.xxs)
        }
    }

    @ViewBuilder
    private var highlightedLabel: some View {
        if matchedIndices.isEmpty {
            Text(item.label)
                .font(.burin(BurinFontSize.bodyLarge, design: .monospaced))
                .lineLimit(1)
        } else {
            Text(buildHighlightedString())
                .lineLimit(1)
        }
    }

    private func buildHighlightedString() -> AttributedString {
        let matchSet = Set(matchedIndices)
        var result = AttributedString()
        for (idx, ch) in item.label.enumerated() {
            var part = AttributedString(String(ch))
            part.font = .burin(BurinFontSize.bodyLarge, weight: matchSet.contains(idx) ? .bold : .regular, design: .monospaced)
            part.foregroundColor = matchSet.contains(idx) ? BurinColors.accent : .primary
            result.append(part)
        }
        return result
    }
}

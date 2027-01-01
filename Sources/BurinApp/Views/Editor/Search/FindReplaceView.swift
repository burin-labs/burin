//
//  FindReplaceView.swift
//  burin
//
//  Inline find/replace bar with match count, navigation, regex support,
//  and case sensitivity toggle.
//

import SwiftUI

struct FindReplaceView: View {
    @Binding var isPresented: Bool
    @Binding var documentContent: String
    let focusRequestToken: UUID
    /// Called when matches or current match changes, so the editor can highlight and scroll
    var onMatchChange: ((_ allMatches: [Range<String.Index>], _ currentIndex: Int) -> Void)?
    /// Called when the user wants every current match promoted into editor selections.
    var onSelectMatchesAsCursors: ((_ allMatches: [Range<String.Index>]) -> Void)?
    @State private var searchText: String = ""
    @State private var replaceText: String = ""
    @State private var showReplace: Bool = false
    @State private var caseSensitive: Bool = false
    @State private var useRegex: Bool = false
    @State private var wholeWord: Bool = false
    @State private var currentMatchIndex: Int = 0
    @State private var matches: [Range<String.Index>] = []
    @State private var statusMessage: String = ""
    @State private var searchDebounceTask: Task<Void, Never>?
    @FocusState private var searchFieldFocused: Bool

    /// Find Next opens a bar when no editor has one.
    @MainActor static var isOpen: Bool { openBars > 0 }
    @MainActor private static var openBars = 0
    @MainActor private static var lastSearch = ""

    var body: some View {
        VStack(spacing: 0) {
            // Find row
            HStack(spacing: BurinSpacing.xsm) {
                // Toggle replace
                BurinIconButton(
                    title: L10n.Accessibility.toggleReplace,
                    systemImage: showReplace ? "chevron.down" : "chevron.right",
                    help: showReplace ? L10n.FindReplaceChrome.hideReplaceHint : L10n.FindReplaceChrome.showReplaceHint
                ) { withAnimation(.easeInOut(duration: 0.15)) { showReplace.toggle() } }

                // Search field
                BurinSearchField(title: L10n.FindReplace.find, text: $searchText, focus: $searchFieldFocused)
                    .onSubmit { findNext() }
                    .accessibilityLabel(L10n.AccessibilityExt.findText)
                    .accessibilityHint(L10n.FindReplaceChrome.searchHint)
                    .onChange(of: searchText) {
                        searchDebounceTask?.cancel()
                        searchDebounceTask = Task {
                            try? await Task.sleep(nanoseconds: 150_000_000)
                            guard !Task.isCancelled else { return }
                            updateMatches()
                        }
                    }

                // Match count
                Text(matchCountLabel)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(matches.isEmpty && !searchText.isEmpty ? .red : .secondary)
                    .frame(minWidth: BurinZoom.shared.size(50))

                // Navigation
                BurinIconButton(
                    title: L10n.FindReplace.previousMatch, systemImage: "chevron.up",
                    help: L10n.FindReplaceChrome.previousHint, action: findPrevious
                )
                .disabled(matches.isEmpty)

                BurinIconButton(
                    title: L10n.FindReplace.nextMatch, systemImage: "chevron.down",
                    help: L10n.FindReplaceChrome.nextHint, action: findNext
                )
                .disabled(matches.isEmpty)

                Divider().frame(height: BurinZoom.shared.size(16))

                // Options
                BurinSearchOptions(caseSensitive: $caseSensitive, wholeWord: $wholeWord,
                                   useRegex: $useRegex, onChange: updateMatches)

                BurinIconButton(title: L10n.FindReplaceChrome.allCursors, systemImage: "plus.square.on.square",
                                help: L10n.FindReplaceChrome.allCursorsHint) {
                    onSelectMatchesAsCursors?(matches)
                }
                .disabled(matches.isEmpty)

                Spacer()

                // Close
                BurinIconButton(title: L10n.Accessibility.closeFindReplace, systemImage: "xmark",
                                help: L10n.FindReplaceChrome.closeHint) { isPresented = false }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, BurinSpacing.sm)
            .padding(.vertical, BurinSpacing.sm)
            .onAppear { requestSearchFieldFocus() }
            .onChange(of: isPresented) { if isPresented { requestSearchFieldFocus() } }
            .onChange(of: focusRequestToken) { _, _ in requestSearchFieldFocus() }
            .onChange(of: documentContent) { _, _ in updateMatches() }

            // Replace row
            if showReplace {
                HStack(spacing: BurinSpacing.xsm) {
                    Color.clear.frame(width: BurinZoom.shared.size(22))

                    BurinSearchField(title: L10n.FindReplaceExt.replace, text: $replaceText,
                                     systemImage: "arrow.right.arrow.left")
                        .onSubmit { replaceCurrent() }
                        .accessibilityLabel(L10n.AccessibilityExt.replaceText)
                        .accessibilityHint(L10n.FindReplaceChrome.replaceHint)

                    BurinIconButton(title: L10n.FindReplaceExt.replaceCurrent, systemImage: "arrow.forward.square",
                                    help: L10n.FindReplaceChrome.replaceCurrentHint, action: replaceCurrent)
                    .disabled(matches.isEmpty)

                    BurinIconButton(title: L10n.FindReplaceExt.replaceAll, systemImage: "arrow.forward.square.fill",
                                    help: L10n.FindReplaceChrome.replaceAllHint, action: replaceAll)
                    .disabled(matches.isEmpty)

                    if !statusMessage.isEmpty {
                        Text(statusMessage)
                            .font(.burin(BurinFontSize.label))
                            .foregroundColor(.secondary)
                    }

                    Spacer()
                }
                .padding(.horizontal, BurinSpacing.sm)
                .padding(.vertical, BurinSpacing.xsm)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            Self.openBars += 1
            // Find Next with the bar closed repeats the last search.
            if searchText.isEmpty { searchText = Self.lastSearch }
            updateMatches()
        }
        .onReceive(NotificationCenter.default.publisher(for: .findNext)) { _ in findNext() }
        .onReceive(NotificationCenter.default.publisher(for: .findPrevious)) { _ in findPrevious() }
        .onDisappear {
            Self.openBars -= 1
            Self.lastSearch = searchText
            searchDebounceTask?.cancel()
            onMatchChange?([], 0)
        }
    }

    private func requestSearchFieldFocus() {
        DispatchQueue.main.async {
            searchFieldFocused = true
        }
    }

    // MARK: - Match Count Label

    private var matchCountLabel: String {
        if searchText.isEmpty { return "" }
        if matches.isEmpty { return L10n.FindReplaceExt.noResults }
        return "\(currentMatchIndex + 1)/\(matches.count)"
    }

    // MARK: - Find Logic

    private func updateMatches() {
        guard !searchText.isEmpty else {
            matches = []
            currentMatchIndex = 0
            statusMessage = ""
            onMatchChange?([], 0)
            return
        }

        guard let pattern = searchPattern else {
            matches = []
            statusMessage = L10n.FindReplaceExt.invalidRegex
            onMatchChange?([], 0)
            return
        }
        matches = pattern.ranges(in: documentContent)
        statusMessage = ""

        // Clamp current match index
        if matches.isEmpty {
            currentMatchIndex = 0
        } else if currentMatchIndex >= matches.count {
            currentMatchIndex = 0
        }

        onMatchChange?(matches, currentMatchIndex)
    }

    private func findNext() {
        guard !matches.isEmpty else { return }
        currentMatchIndex = (currentMatchIndex + 1) % matches.count
        onMatchChange?(matches, currentMatchIndex)
    }

    private func findPrevious() {
        guard !matches.isEmpty else { return }
        currentMatchIndex = (currentMatchIndex - 1 + matches.count) % matches.count
        onMatchChange?(matches, currentMatchIndex)
    }

    // MARK: - Replace Logic

    private var searchPattern: SearchPattern? {
        SearchPattern(query: searchText, caseSensitive: caseSensitive, regex: useRegex, wholeWord: wholeWord)
    }

    private func replaceCurrent() {
        guard !matches.isEmpty else { return }
        guard let pattern = searchPattern else { return }
        documentContent = pattern.replacing(documentContent, with: replaceText, at: currentMatchIndex)
        updateMatches()
        statusMessage = L10n.FindReplaceChrome.replacedCount(1)
    }

    private func replaceAll() {
        guard !matches.isEmpty else { return }
        let count = matches.count

        guard let pattern = searchPattern else { return }
        documentContent = pattern.replacing(documentContent, with: replaceText)
        updateMatches()
        statusMessage = L10n.FindReplaceChrome.replacedCount(count)
    }
}

//
//  CommandPaletteView.swift
//  burin
//

import SwiftUI
import AppKit
import BurinCore

// MARK: - Command Palette View

struct CommandPaletteView: View {
    @Binding var isPresented: Bool
    @Binding var mode: PaletteMode
    @ObservedObject var fileSystem: FileSystemModel
    @Binding var selectedFilePath: String?
    /// Extension commands to include in the action palette
    var extensionCommands: [ContributionCommand] = []
    /// Repo-checked-in `.burin/agents/*.md` entries to include in the action palette.
    var agentManifests: [PersonaManifest] = []
    /// Called when an extension command is selected
    var onExtensionCommand: ((ContributionCommand) -> Void)?
    /// Called when a repo agent command is selected.
    var onAgentManifest: ((PersonaManifest) -> Void)?

    @StateObject var state = CommandPaletteState()
    /// Read once per opening, so a debugger that pauses meanwhile cannot move
    /// another command under the selection.
    @State private var debugCommands = PaletteAction.availableDebugCommands()

    private var maxResults: Int { state.maxResults }

    // MARK: - Action Results

    var filteredActionResults: [PaletteAction] {
        let actions = buildAllActions()
        let trimmed = state.searchText.trimmingCharacters(in: .whitespaces).lowercased()
        if trimmed.isEmpty { return actions }
        return actions.filter { $0.title.lowercased().contains(trimmed) }
    }

    private func buildAllActions() -> [PaletteAction] {
        buildCommandPaletteActions(
            extensionCommands: extensionCommands,
            agentManifests: agentManifests,
            debugCommands: debugCommands
        )
    }

    var currentResultCount: Int {
        switch mode {
        // The rows for the text just typed are not known yet.
        case .files: return state.isFileResultsPending ? maxResults : state.fileResults.count
        case .actions: return filteredActionResults.count
        }
    }

    // MARK: - Body

    var body: some View {
        ZStack {
            // Dimmed backdrop
            Color.black.opacity(0.32)
                .ignoresSafeArea()
                .onTapGesture { dismiss() }

            VStack(spacing: 0) {
                // Search field
                HStack(spacing: BurinSpacing.sm) {
                    Image(systemName: mode == .files ? "magnifyingglass" : "chevron.right")
                        .foregroundColor(mode == .files ? .secondary : BurinColors.accent)
                        .font(.burin(BurinFontSize.headline))

                    // Using a native NSTextField (via representable) rather than
                    // SwiftUI's TextField: on macOS, SwiftUI TextField can hold
                    // ASCII input in IME marked-text/composition state, which
                    // means $searchText isn't written until the composition is
                    // committed (by punctuation, space, etc.). That's why
                    // typing "extensionman" left results stale but typing "-"
                    // then backspace "refreshed" them — the hyphen committed
                    // the composition. CommandPaletteTextField commits every
                    // keystroke via NSTextFieldDelegate.controlTextDidChange.
                    CommandPaletteTextField(
                        text: state.searchText,
                        placeholder: mode == .files ? L10n.CommandPalette.searchFilesPlaceholder : L10n.CommandPalette.searchCommandsPlaceholder,
                        onTextChange: { [state] newValue in state.updateQuery(newValue) },
                        onSubmit: { executeSelected() },
                        onMoveUp: { moveSelection(by: -1) },
                        onMoveDown: { moveSelection(by: 1) },
                        onCancel: { dismiss() }
                    )
                    .frame(height: BurinZoom.shared.size(24))

                    // Mode toggle pill
                    Button(action: { toggleMode() }, label: {
                        Text(mode == .files ? L10n.CommandPalette.files : L10n.CommandPalette.actions)
                            .font(.burin(BurinFontSize.label, weight: .medium))
                            .foregroundColor(mode == .files ? .secondary : BurinColors.accent)
                            .padding(.horizontal, BurinSpacing.sm)
                            .padding(.vertical, BurinSpacing.xs)
                            .background(
                                Capsule()
                                    .fill(mode == .files ? BurinColors.surfaceSubtle : BurinColors.accentMuted)
                            )
                    })
                    .buttonStyle(PlainButtonStyle())
                    .plainButtonHover()
                    .help(L10n.CommandPalette.toggleMode)
                    .accessibilityLabel(mode == .files ? L10n.CommandPaletteExt.switchToActions : L10n.CommandPaletteExt.switchToFiles)
                    .accessibilityHint(mode == .files ? L10n.CommandPaletteExt.currentModeFiles : L10n.CommandPaletteExt.currentModeActions)
                }
                .padding(.horizontal, BurinSpacing.md)
                .padding(.vertical, BurinZoom.shared.size(10))

                // Results
                switch mode {
                case .files:
                    fileResultsList
                case .actions:
                    actionResultsList
                }
            }
            .background(
                RoundedRectangle(cornerRadius: BurinCornerRadius.xl)
                    .fill(.ultraThickMaterial)
                    .shadow(color: .black.opacity(0.5), radius: 20, y: 8)
            )
            .clipShape(RoundedRectangle(cornerRadius: BurinCornerRadius.xl))
            .overlay(
                RoundedRectangle(cornerRadius: BurinCornerRadius.xl)
                    .stroke(BurinColors.border, lineWidth: BurinControlTokens.borderWidth)
            )
            .frame(maxWidth: BurinZoom.shared.size(560))
            .frame(maxHeight: .infinity, alignment: .top)
            .padding(.top, BurinZoom.shared.size(80))
            .padding([.horizontal, .bottom], BurinSpacing.lg)
            .onAppear {
                state.open(rootPath: fileSystem.rootPath, files: fileSystem.commandPaletteFiles)
            }
            .onDisappear { state.close() }
            .onChange(of: mode) {
                state.updateQuery("")
            }
        }
    }

    // MARK: - File Results List

    @ViewBuilder
    private var fileResultsList: some View {
        let results = state.fileResults
        if !results.isEmpty {
            Divider()
                .background(BurinColors.border)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(results.enumerated()), id: \.element.path) { index, match in
                            Button(action: { openFile(match) }, label: {
                                fileResultRow(match: match, isSelected: index == state.selectedIndex)
                            })
                            .buttonStyle(.plain)
                            .plainButtonHover()
                            .commandPaletteRowCursor()
                            .id(match.path)
                        }
                    }
                }
                .frame(maxHeight: CGFloat(min(results.count, maxResults)) * BurinZoom.shared.size(32))
                .onChange(of: state.selectedIndex) { _, newIndex in
                    let currentResults = state.fileResults
                    if newIndex < currentResults.count {
                        proxy.scrollTo(currentResults[newIndex].path, anchor: .center)
                    }
                }
            }
        } else if !state.searchText.isEmpty && !state.isFileResultsPending {
            Divider()
                .background(BurinColors.border)

            Text(L10n.CommandPalette.noMatchingFiles)
                .foregroundColor(.secondary)
                .font(.burin(BurinFontSize.subheadline))
                .padding(.vertical, BurinSpacing.md)
                .frame(maxWidth: .infinity)
        }
    }

    // MARK: - Action Results List

    @ViewBuilder
    private var actionResultsList: some View {
        let results = filteredActionResults
        if !results.isEmpty {
            Divider()
                .background(BurinColors.border)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(results.enumerated()), id: \.element.id) { index, action in
                            Button(action: { executeAction(action) }, label: {
                                actionResultRow(action: action, isSelected: index == state.selectedIndex)
                            })
                            .buttonStyle(.plain)
                            .plainButtonHover()
                            .commandPaletteRowCursor()
                            .id(action.id)
                        }
                    }
                }
                .frame(maxHeight: CGFloat(min(results.count, maxResults)) * BurinZoom.shared.size(32))
                .onChange(of: state.selectedIndex) { _, newIndex in
                    let actions = filteredActionResults
                    if newIndex < actions.count {
                        proxy.scrollTo(actions[newIndex].id, anchor: .center)
                    }
                }
            }
        } else if !state.searchText.isEmpty {
            Divider()
                .background(BurinColors.border)

            Text(L10n.CommandPalette.noMatchingCommands)
                .foregroundColor(.secondary)
                .font(.burin(BurinFontSize.subheadline))
                .padding(.vertical, BurinSpacing.md)
                .frame(maxWidth: .infinity)
        }
    }

    // MARK: - Row Views

    @ViewBuilder
    private func fileResultRow(match: FuzzyMatch, isSelected: Bool) -> some View {
        let filename = (match.relativePath as NSString).lastPathComponent
        let directory = (match.relativePath as NSString).deletingLastPathComponent
        let filenameStart = match.relativePath.count - filename.count
        let isRecent = state.recentFilePaths.contains(match.path)
        HStack(spacing: BurinSpacing.sm) {
            Image(systemName: iconForFile(match.relativePath))
                .foregroundColor(iconColor(for: match.relativePath))
                .font(.burin(BurinFontSize.subheadline))
                .frame(width: BurinZoom.shared.size(18))

            highlightedText(
                filename,
                matchedIndices: match.matchedIndices,
                offset: filenameStart,
                font: .burin(BurinFontSize.subheadline),
                baseColor: .primary
            )
            .lineLimit(1)

            if !directory.isEmpty {
                highlightedText(
                    directory,
                    matchedIndices: match.matchedIndices,
                    offset: 0,
                    font: .burin(BurinFontSize.body),
                    baseColor: .secondary
                )
                .lineLimit(1)
                .truncationMode(.middle)
            }

            Spacer()

            if isRecent {
                Text(L10n.CommandPalette.recentBadge)
                    .font(.burin(BurinFontSize.label, weight: .medium))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, BurinSpacing.xsm)
                    .padding(.vertical, BurinSpacing.xxs)
                    .background(
                        Capsule()
                            .fill(BurinColors.surfaceSubtle)
                    )
                    .accessibilityLabel(L10n.CommandPaletteExt.recentFileBadge)
            }
        }
        .padding(.horizontal, BurinSpacing.md)
        .padding(.vertical, BurinSpacing.xsm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isSelected ? BurinColors.accentOverlay : Color.clear)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L10n.CommandPaletteExt.openFile(filename))
        .accessibilityHint(directory.isEmpty ? L10n.CommandPaletteExt.openFileHint : L10n.CommandPaletteExt.openFileFrom(directory))
    }

    /// Builds a Text view with matched characters in bold and the accent color.
    /// `offset` is the starting index of this substring within the full relative path.
    private func highlightedText(
        _ text: String,
        matchedIndices: [Int],
        offset: Int,
        font: Font,
        baseColor: Color
    ) -> Text {
        let matchSet = Set(matchedIndices.map { $0 - offset })
        var highlighted = AttributedString()
        // One run per stretch of matched or unmatched characters.
        let characters = Array(text)
        var start = 0
        while start < characters.count {
            let isMatch = matchSet.contains(start)
            let end = characters.indices[start...].first { matchSet.contains($0) != isMatch } ?? characters.count
            var run = AttributedString(String(characters[start..<end]))
            run.font = isMatch ? font.bold() : font
            run.foregroundColor = isMatch ? BurinColors.accent : baseColor
            highlighted += run
            start = end
        }
        return Text(highlighted)
    }

    @ViewBuilder
    private func actionResultRow(action: PaletteAction, isSelected: Bool) -> some View {
        HStack(spacing: BurinSpacing.sm) {
            Image(systemName: action.icon)
                .foregroundColor(BurinColors.accent)
                .font(.burin(BurinFontSize.subheadline))
                .frame(width: BurinZoom.shared.size(18))

            Text(action.title)
                .font(.burin(BurinFontSize.subheadline))
                .foregroundColor(.primary)
                .lineLimit(1)

            Spacer()

            if let shortcut = action.currentShortcut() {
                Text(shortcut)
                    .font(.burin(BurinFontSize.label, weight: .medium))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, BurinSpacing.xsm)
                    .padding(.vertical, BurinSpacing.xxs)
                    .background(BurinColors.sectionBackground)
                    .continuousCornerRadius(BurinCornerRadius.xs)
            }
        }
        .padding(.horizontal, BurinSpacing.md)
        .padding(.vertical, BurinSpacing.xsm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isSelected ? BurinColors.accentOverlay : Color.clear)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L10n.CommandPaletteExt.runAction(action.title))
        .accessibilityHint(L10n.CommandPaletteExt.runActionHint)
    }

    // MARK: - Helpers

    func iconColor(for path: String) -> Color {
        // Language branding lives in the language registry, not in palette chrome.
        LanguageRegistry.shared.iconColor(forFileName: path)
    }
}

private struct CommandPaletteRowCursorModifier: ViewModifier {
    func body(content: Content) -> some View {
        content.onHover { hovering in
            if hovering {
                NSCursor.pointingHand.push()
            } else {
                NSCursor.pop()
            }
        }
    }
}

private extension View {
    func commandPaletteRowCursor() -> some View {
        modifier(CommandPaletteRowCursorModifier())
    }
}

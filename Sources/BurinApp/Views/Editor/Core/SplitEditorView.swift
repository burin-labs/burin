//
//  SplitEditorView.swift
//  burin
//
//  Renders the split editor tree recursively, with each leaf pane containing
//  a CodeEditorView and optional tab bar.
//

import SwiftUI

struct SplitEditorView: View {
    @ObservedObject var splitState: EditorSplitState
    @ObservedObject var themeManager: ThemeManager
    let openDocuments: OpenDocuments
    let inlineEdits: InlineEditService
    let activeFilePath: String?
    let selection: SelectedFile
    let onNavigate: (String, Int?) -> Void
    var onFixWithAI: ((String, Int, String) -> Void)?

    var body: some View {
        splitNodeView(splitState.root)
    }

    private func splitNodeView(_ node: SplitNode) -> AnyView {
        switch node {
        case .leaf(let paneID):
            return AnyView(paneView(paneID))

        case .split(_, let direction, let first, let second):
            switch direction {
            case .horizontal:
                return AnyView(
                    HSplitView {
                        splitNodeView(first)
                            .frame(minWidth: 200)
                        splitNodeView(second)
                            .frame(minWidth: 200)
                    }
                )
            case .vertical:
                return AnyView(
                    VSplitView {
                        splitNodeView(first)
                            .frame(minHeight: 100)
                        splitNodeView(second)
                            .frame(minHeight: 100)
                    }
                )
            }
        }
    }

    @ViewBuilder
    private func paneView(_ paneID: PaneID) -> some View {
        let isFocused = splitState.focusedPane == paneID
        let filePath = splitState.file(for: paneID)

        VStack(spacing: 0) {
            if splitState.isSplit {
                paneHeader(paneID: paneID, filePath: filePath, isFocused: isFocused)
            }

            if let path = filePath, let doc = openDocuments[path] {
                CodeEditorView(
                    document: doc,
                    themeManager: themeManager,
                    filePath: path,
                    pane: splitState.editorPane(paneID),
                    selection: isFocused ? selection : nil,
                    onNavigate: onNavigate,
                    onFixWithAI: onFixWithAI,
                    isFocusedPane: isFocused,
                    onFocus: { splitState.focus(paneID) },
                    foldingState: CodeFoldingState(doc.places.place(in: splitState.editorPane(paneID), for: doc.content)),
                    inlineEdits: inlineEdits
                )
                .background(themeManager.colors.editorBackground)
                .id("\(paneID.id)-\(path)")
            } else {
                paneEmptyState
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 0)
                .stroke(isFocused && splitState.isSplit ? BurinColors.accentOverlay : Color.clear, lineWidth: 2)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            splitState.focusedPane = paneID
        }
    }

    private func paneHeader(paneID: PaneID, filePath: String?, isFocused: Bool) -> some View {
        let fileName = filePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? L10n.SplitEditor.noFile

        return HStack(spacing: 6) {
            if filePath != nil {
                Image(systemName: FileIcons.icon(for: fileName))
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(FileIcons.color(for: fileName))
                Text(fileName)
                    .font(.burin(BurinFontSize.label, design: .monospaced))
                    .lineLimit(1)
                    .foregroundColor(isFocused ? .primary : .secondary)
            } else {
                Text(L10n.SplitEditor.emptyPane)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
            }

            Spacer()

            BurinIconButton(title: L10n.SplitEditor.splitRight, systemImage: "rectangle.split.2x1",
                            help: L10n.SplitEditor.splitRightHint) {
                splitState.focusedPane = paneID
                splitState.split(direction: .horizontal)
            }

            BurinIconButton(title: L10n.SplitEditor.splitDown, systemImage: "rectangle.split.1x2",
                            help: L10n.SplitEditor.splitDownHint) {
                splitState.focusedPane = paneID
                splitState.split(direction: .vertical)
            }

            BurinIconButton(title: L10n.SplitEditor.closePane, systemImage: "xmark",
                            help: L10n.SplitEditor.closePaneHint) {
                splitState.closePane(paneID)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(isFocused ? themeManager.colors.panelBackground : themeManager.colors.panelBackground.opacity(0.6))
    }

    private var paneEmptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "doc.text")
                .font(.system(size: 24))
                .foregroundColor(.secondary.opacity(0.5))
            Text(L10n.SplitEditor.selectFile)
                .font(.burin(BurinFontSize.subheadline))
                .foregroundColor(.secondary.opacity(0.5))
        }
        .fillFrame()
        .background(themeManager.colors.editorBackground)
    }
}

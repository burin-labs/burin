// CanvasToolbar.swift
// burin
//
// Canvas toolbar: tool picker, color palette, zoom, export, title.
//

import SwiftUI
import CanvasCore

struct CanvasToolbar: View {
    @ObservedObject var viewModel: CanvasViewModel
    @Environment(\.colorScheme) var colorScheme

    @State private var isEditingTitle = false
    @State private var editedTitle = ""

    var onClose: () -> Void
    var onExport: (CanvasExportFormat) -> Void

    var body: some View {
        HStack(spacing: 12) {
            // Close button
            BurinIconButton(title: L10n.Canvas.close, systemImage: "xmark",
                            help: "Close the current canvas", action: onClose)

            Divider().frame(height: 20)

            // Canvas title
            if isEditingTitle {
                TextField("Canvas name", text: $editedTitle)
                    .textFieldStyle(.burin)
                    .frame(width: 180)
                    .font(.burin(BurinFontSize.bodyLarge))
                    .onSubmit {
                        viewModel.rename(editedTitle)
                        isEditingTitle = false
                    }
                    .onExitCommand {
                        isEditingTitle = false
                    }
            } else {
                Text(viewModel.title)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    .foregroundColor(.primary)
                    .onTapGesture(count: 2) {
                        editedTitle = viewModel.title
                        isEditingTitle = true
                    }
                    .help(L10n.Canvas.rename)
                    .accessibilityLabel(L10n.Canvas.rename)
            }

            Divider().frame(height: 20)

            // Tool picker
            HStack(spacing: 4) {
                ForEach(CanvasTool.allCases, id: \.rawValue) { tool in
                    toolButton(tool)
                }
            }

            Divider().frame(height: 20)

            // Color palette
            HStack(spacing: 6) {
                ForEach(CanvasColor.allCases, id: \.rawValue) { color in
                    colorSwatch(color)
                }
            }

            Spacer()

            // Undo/redo
            HStack(spacing: 4) {
                BurinIconButton(title: L10n.Canvas.undo, systemImage: "arrow.uturn.backward",
                                help: "Undo the last canvas change (⌘Z)") { viewModel.performUndo() }
                .disabled(!viewModel.canUndo)

                BurinIconButton(title: L10n.Canvas.redo, systemImage: "arrow.uturn.forward",
                                help: "Redo the last undone canvas change (⇧⌘Z)") { viewModel.performRedo() }
                .disabled(!viewModel.canRedo)
            }

            Divider().frame(height: 20)

            // Export menu
            Menu {
                Button(L10n.Canvas.copyAsSVG) { onExport(.svg) }
                Button(L10n.Canvas.copyAsASCII) { onExport(.ascii) }
                Button(L10n.Canvas.copyAsMermaid) { onExport(.mermaid) }
                Button(L10n.Canvas.exportPNG) { onExport(.png) }
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .chromeIcon(font: .burin(BurinFontSize.subheadline))
            }
            .chromeIconMenu()
            .help(L10n.Canvas.export)
            .accessibilityLabel(L10n.Canvas.export)
            .accessibilityHint("Export or copy the current canvas")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private func toolButton(_ tool: CanvasTool) -> some View {
        let isActive = viewModel.activeTool == tool
        return Button(
            action: { viewModel.activeTool = tool },
            label: {
                Image(systemName: tool.icon)
                    .font(.burin(BurinFontSize.subheadline))
                    .foregroundColor(isActive ? .white : .secondary)
                    .frame(width: 26, height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: BurinCornerRadius.sm, style: .continuous)
                            .fill(isActive ? BurinColors.accent : Color.clear)
                    )
            }
        )
        .buttonStyle(.plain)
        .plainButtonHover()
        .help(tool.rawValue.capitalized)
        .accessibilityLabel(tool.rawValue.capitalized)
        .accessibilityHint("Select the \(tool.rawValue) tool")
    }

    private func colorSwatch(_ color: CanvasColor) -> some View {
        let isActive = viewModel.activeColor == color
        return Button(
            action: { viewModel.activeColor = color },
            label: {
                Circle()
                    .fill(Color(nsColor: color.nsColor))
                    .frame(width: 16, height: 16)
                    .overlay(
                        Circle()
                            .stroke(Color.primary, lineWidth: isActive ? 2 : 0)
                            .padding(-2)
                    )
            }
        )
        .buttonStyle(.plain)
        .plainButtonHover()
        .help(color.displayName)
        .accessibilityLabel(color.displayName)
        .accessibilityHint("Set the active canvas color to \(color.displayName)")
    }
}

enum CanvasExportFormat {
    case svg, ascii, mermaid, png
}

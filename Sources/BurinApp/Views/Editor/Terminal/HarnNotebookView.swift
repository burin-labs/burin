//
//  HarnNotebookView.swift
//  BurinApp
//
//  Jupyter-style interactive notebook for writing and executing pipeline code.
//  Debug feature accessible from the menu bar (Debug > Pipeline Notebook).
//

import SwiftUI
import AppKit
import BurinCore

// MARK: - Notebook view

struct HarnNotebookView: View {
    @ObservedObject var notebook: HarnNotebook
    @ObservedObject var runner: HarnNotebookRunner
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            // Toolbar
            notebookToolbar

            Divider()

            // Cell list
            ScrollView {
                LazyVStack(spacing: 12) {
                    ForEach(notebook.cells) { cell in
                        NotebookCellView(
                            cell: binding(for: cell.id),
                            isNotebookRunning: notebook.isRunning,
                            onRun: { runner.runCell(notebook: notebook, cellId: cell.id) },
                            onDelete: { notebook.deleteCell(id: cell.id) }
                        )
                    }

                    // Add cell button
                    Button {
                        notebook.addCell()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "plus")
                                .font(.burin(BurinFontSize.bodyLarge))
                            Text(L10n.Notebook.addCell)
                                .font(.burin(BurinFontSize.bodyLarge))
                        }
                        .foregroundColor(.secondary)
                        .padding(.vertical, 6)
                        .padding(.horizontal, 12)
                        .background(Color.secondary.opacity(0.08))
                        .continuousCornerRadius(BurinCornerRadius.md)
                    }
                    .buttonStyle(.plain)
                    .plainButtonHover()
                    .padding(.top, 6)
                    .padding(.bottom, 4)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
            }
        }
        .frame(minWidth: 640, idealWidth: 760, maxWidth: .infinity, minHeight: 520, maxHeight: .infinity)
        .clipped()
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Toolbar

    private var notebookToolbar: some View {
        HStack(spacing: 12) {
            Text(L10n.Notebook.title)
                .font(.burin(BurinFontSize.headline, weight: .semibold))

            Spacer()

            if notebook.isRunning {
                Button {
                    runner.cancel()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "stop.fill")
                            .font(.burin(BurinFontSize.label))
                        Text(L10n.Notebook.stop)
                            .font(.burin(BurinFontSize.bodyLarge))
                    }
                }
                .buttonStyle(.burinStandard)
                .notebookHoverLift()
            } else {
                Button {
                    runner.runAll(notebook: notebook)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "play.fill")
                            .font(.burin(BurinFontSize.label))
                        Text(L10n.Notebook.runAll)
                            .font(.burin(BurinFontSize.bodyLarge))
                    }
                }
                .buttonStyle(.burinStandard)
                .notebookHoverLift()
            }

            Button {
                notebook.clearOutputs()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "xmark.circle")
                        .font(.burin(BurinFontSize.label))
                    Text(L10n.Notebook.clearOutputs)
                        .font(.burin(BurinFontSize.bodyLarge))
                }
            }
            .buttonStyle(.burinStandard)
            .notebookHoverLift()
            .disabled(notebook.isRunning)

            Button {
                runner.resetInterpreter()
                notebook.clearOutputs()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.burin(BurinFontSize.label))
                    Text(L10n.Notebook.reset)
                        .font(.burin(BurinFontSize.bodyLarge))
                }
            }
            .buttonStyle(.burinStandard)
            .notebookHoverLift()
            .disabled(notebook.isRunning)

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.burinStandard)
            .notebookHoverLift()
            .help(L10n.Notebook.close)
            .accessibilityLabel(L10n.Notebook.close)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    // MARK: - Helpers

    private func binding(for id: UUID) -> Binding<NotebookCell> {
        Binding(
            get: { notebook.cells.first { $0.id == id } ?? NotebookCell() },
            set: { newValue in
                if let index = notebook.cellIndex(id: id) {
                    notebook.cells[index] = newValue
                }
            }
        )
    }
}

// MARK: - Cell view

struct NotebookCellView: View {
    @Binding var cell: NotebookCell
    let isNotebookRunning: Bool
    let onRun: () -> Void
    let onDelete: () -> Void

    @State private var isHovering = false
    @StateObject private var gutterData = GutterData()
    @ObservedObject private var themeManager = ThemeManager.shared
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            cellHeader

            NativeCodeEditorView(
                text: $cell.source,
                font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular),
                textColor: swuiColorToNSColor(resolvedColors.editorForeground),
                backgroundColor: NSColor.textBackgroundColor.withAlphaComponent(0.82),
                language: "harn",
                themeColors: resolvedColors,
                filePath: nil,
                diagnostics: [],
                gitGutterInfo: nil,
                foldRanges: [],
                foldedLines: [],
                showBlame: false,
                blameLines: [],
                enableGhostText: false,
                diffHighlightLines: [:],
                testLines: [:],
                onFoldToggle: nil,
                onRunTest: nil,
                onEditorAction: nil,
                gutterData: gutterData
            )
            .frame(minHeight: 112)
            .background(Color(nsColor: .textBackgroundColor).opacity(0.74))
            .clipShape(RoundedRectangle(cornerRadius: BurinCornerRadius.xl, style: .continuous))
            .cornerRadius(BurinCornerRadius.xl, corners: cell.output.isEmpty ? [.bottomLeft, .bottomRight] : .allCorners)

            // Output area (if non-empty)
            if !cell.output.isEmpty {
                Divider()

                ScrollView {
                    Text(cell.output)
                        .font(.burin(BurinFontSize.bodyLarge, design: .monospaced))
                        .foregroundColor(cell.status == .error ? .red : .secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 200)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.4))
                .cornerRadius(BurinCornerRadius.xl, corners: [.bottomLeft, .bottomRight])
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.xl, style: .continuous)
                .stroke(borderColor, lineWidth: 1)
        )
        .onHover { hovering in
            isHovering = hovering
        }
    }

    private var cellHeader: some View {
        HStack(spacing: 10) {
            statusIcon

            if let duration = cell.duration {
                Text(formatDuration(duration))
                    .font(.burin(BurinFontSize.label, design: .monospaced))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.1))
                    .continuousCornerRadius(BurinCornerRadius.sm)
            }

            Spacer()

            Button(action: onRun) {
                Image(systemName: "play.fill")
                    .font(.burin(BurinFontSize.headline, weight: .semibold))
                    .foregroundColor(.accentColor)
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .plainButtonHover()
            .notebookHoverLift()
            .disabled(isNotebookRunning)
            .accessibilityLabel(L10n.Notebook.runCell)

            if isHovering {
                Button(action: onDelete) {
                    Image(systemName: "trash")
                        .font(.burin(BurinFontSize.headline, weight: .medium))
                        .foregroundColor(.secondary)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .plainButtonHover()
                .notebookHoverLift()
                .accessibilityLabel(L10n.Notebook.deleteCell)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.34))
        .cornerRadius(BurinCornerRadius.xl, corners: [.topLeft, .topRight])
    }

    private var resolvedColors: ThemeColors {
        ThemeColors.builtIn(
            pack: themeManager.themePack,
            scheme: colorScheme == .dark ? .dark : .light
        )
    }

    // MARK: - Status icon

    @ViewBuilder
    private var statusIcon: some View {
        switch cell.status {
        case .idle:
            Image(systemName: "circle")
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(.gray.opacity(0.5))
        case .running:
            ProgressView()
                .controlSize(.mini)
        case .success:
            Image(systemName: "checkmark.circle.fill")
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(.green)
        case .error:
            Image(systemName: "xmark.circle.fill")
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(.red)
        }
    }

    private var borderColor: Color {
        switch cell.status {
        case .idle: return .gray.opacity(0.2)
        case .running: return BurinColors.info.opacity(0.4)
        case .success: return .green.opacity(0.3)
        case .error: return .red.opacity(0.3)
        }
    }
}

private struct NotebookHoverLiftModifier: ViewModifier {
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .shadow(color: .black.opacity(isHovered ? 0.16 : 0), radius: isHovered ? 8 : 0, y: isHovered ? 2 : 0)
            .animation(.easeOut(duration: 0.14), value: isHovered)
            .onHover { isHovered = $0 }
    }
}

private extension View {
    func notebookHoverLift() -> some View {
        modifier(NotebookHoverLiftModifier())
    }
}

// MARK: - Corner radius helper

extension View {
    func cornerRadius(_ radius: CGFloat, corners: RectCorner) -> some View {
        clipShape(RoundedCornerShape(radius: radius, corners: corners))
    }
}

struct RectCorner: OptionSet {
    let rawValue: Int

    static let topLeft = RectCorner(rawValue: 1 << 0)
    static let topRight = RectCorner(rawValue: 1 << 1)
    static let bottomLeft = RectCorner(rawValue: 1 << 2)
    static let bottomRight = RectCorner(rawValue: 1 << 3)
    static let allCorners: RectCorner = [.topLeft, .topRight, .bottomLeft, .bottomRight]
}

struct RoundedCornerShape: Shape {
    var radius: CGFloat
    var corners: RectCorner

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let tl = corners.contains(.topLeft) ? radius : 0
        let tr = corners.contains(.topRight) ? radius : 0
        let bl = corners.contains(.bottomLeft) ? radius : 0
        let br = corners.contains(.bottomRight) ? radius : 0

        path.move(to: CGPoint(x: rect.minX + tl, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - tr, y: rect.minY))
        if tr > 0 {
            path.addArc(
                center: CGPoint(x: rect.maxX - tr, y: rect.minY + tr),
                radius: tr, startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false
            )
        }
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - br))
        if br > 0 {
            path.addArc(
                center: CGPoint(x: rect.maxX - br, y: rect.maxY - br),
                radius: br, startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false
            )
        }
        path.addLine(to: CGPoint(x: rect.minX + bl, y: rect.maxY))
        if bl > 0 {
            path.addArc(
                center: CGPoint(x: rect.minX + bl, y: rect.maxY - bl),
                radius: bl, startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false
            )
        }
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + tl))
        if tl > 0 {
            path.addArc(
                center: CGPoint(x: rect.minX + tl, y: rect.minY + tl),
                radius: tl, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false
            )
        }
        path.closeSubpath()
        return path
    }
}

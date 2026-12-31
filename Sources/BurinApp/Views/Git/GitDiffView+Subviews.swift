//
//  GitDiffView+Subviews.swift
//  burin
//

import SwiftUI

// MARK: - GitDiffView

struct GitDiffView: View {
    let filePath: String
    let projectRoot: String
    @ObservedObject var gitService: GitService
    @ObservedObject var themeManager: ThemeManager

    @State var oldContent: String = ""
    @State var newContent: String = ""
    @State var sideBySideLines: [SideBySideLine] = []
    @State var branchName: String = ""
    @State var isLoading = true
    @State var errorMessage: String?
    @State var scrollOffset: CGFloat = 0

    @Environment(\.dismiss) private var dismiss

    var colors: ThemeColors { themeManager.colors }

    /// The file path relative to the project root
    var relativePath: String {
        if filePath.hasPrefix(projectRoot) {
            let start = filePath.index(filePath.startIndex, offsetBy: projectRoot.count)
            var rel = String(filePath[start...])
            if rel.hasPrefix("/") { rel = String(rel.dropFirst()) }
            return rel
        }
        return filePath
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().background(colors.panelBorder)

            if isLoading {
                loadingView
            } else if let error = errorMessage {
                errorView(error)
            } else if sideBySideLines.isEmpty {
                noChangesView
            } else {
                diffContent
            }

            Divider().background(colors.panelBorder)
            toolbarBar
        }
        .background(colors.editorBackground)
        .task {
            await loadDiff()
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.left.arrow.right")
                .foregroundColor(BurinColors.reasoning)
                .font(.burin(BurinFontSize.bodyLarge))

            Text(relativePath)
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold, design: .monospaced))
                .foregroundColor(colors.panelForeground)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer()

            if !branchName.isEmpty {
                Text(branchName)
                    .font(.burin(BurinFontSize.label, weight: .medium, design: .monospaced))
                    .foregroundColor(BurinColors.reasoning)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(BurinColors.reasoningSubtle)
                    .continuousCornerRadius(BurinCornerRadius.sm)
            }

            diffStats

                        Button(action: { dismiss() }, label: {
                Image(systemName: "xmark")
                    .font(.burin(BurinFontSize.body, weight: .medium))
                    .foregroundColor(colors.editorLineNumber)
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .help("Close Diff View")
            .accessibilityLabel("Close Diff View")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(colors.panelBackground)
    }

    private var diffStats: some View {
        let additions = sideBySideLines.filter { $0.rightType == .added || $0.rightType == .modified }.count
        let deletions = sideBySideLines.filter { $0.leftType == .deleted || $0.leftType == .modified }.count

        return HStack(spacing: 6) {
            if additions > 0 {
                Text("+\(additions)")
                    .font(.burin(BurinFontSize.label, weight: .bold, design: .monospaced))
                    .foregroundColor(BurinColors.diffAddedStrong)
            }
            if deletions > 0 {
                Text("-\(deletions)")
                    .font(.burin(BurinFontSize.label, weight: .bold, design: .monospaced))
                    .foregroundColor(BurinColors.diffRemovedStrong)
            }
        }
    }

    // MARK: - Column Headers

    private var columnHeaders: some View {
        HStack(spacing: 0) {
            // Left header
            HStack {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.burin(BurinFontSize.label))
                Text("HEAD")
                    .font(.burin(BurinFontSize.label, weight: .semibold, design: .monospaced))
                Spacer()
            }
            .foregroundColor(colors.editorLineNumber)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(colors.panelBackground.opacity(0.5))

            Divider()
                .frame(width: 1)
                .background(colors.panelBorder)

            // Right header
            HStack {
                Image(systemName: "pencil")
                    .font(.burin(BurinFontSize.label))
                Text("Working Copy")
                    .font(.burin(BurinFontSize.label, weight: .semibold, design: .monospaced))
                Spacer()
            }
            .foregroundColor(colors.editorLineNumber)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(colors.panelBackground.opacity(0.5))
        }
        .frame(height: 24)
    }

    // MARK: - Diff Content (Synchronized Scroll)

    private var diffContent: some View {
        VStack(spacing: 0) {
            columnHeaders
            Divider().background(colors.panelBorder)

            ScrollView([.vertical, .horizontal]) {
                LazyVStack(spacing: 0) {
                    ForEach(sideBySideLines) { line in
                        sideBySideRow(line)
                    }
                }
            }
        }
    }

    private func sideBySideRow(_ line: SideBySideLine) -> some View {
        HStack(spacing: 0) {
            // Left pane (old/HEAD)
            lineCell(
                lineNumber: line.leftLineNumber,
                text: line.leftText,
                type: line.leftType,
                isLeft: true
            )

            // Center divider
            Rectangle()
                .fill(colors.panelBorder)
                .frame(width: 1)

            // Right pane (new/working)
            lineCell(
                lineNumber: line.rightLineNumber,
                text: line.rightText,
                type: line.rightType,
                isLeft: false
            )
        }
    }

    private func lineCell(lineNumber: Int?, text: String?, type: SideBySideLineType, isLeft: Bool) -> some View {
        HStack(spacing: 0) {
            // Line number gutter
            Text(lineNumber.map { String($0) } ?? "")
                .font(.system(size: themeManager.baseFontSize - 1, design: .monospaced))
                .foregroundColor(colors.editorLineNumber)
                .frame(width: 44, alignment: .trailing)
                .padding(.trailing, 6)

            // Change indicator
            Text(changeIndicator(type, isLeft: isLeft))
                .font(.system(size: themeManager.baseFontSize, weight: .bold, design: .monospaced))
                .foregroundColor(changeIndicatorColor(type))
                .frame(width: 14)

            // Line text
            if let text = text {
                Text(text)
                    .font(.system(size: themeManager.baseFontSize, design: .monospaced))
                    .foregroundColor(lineTextColor(type))
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
        .padding(.vertical, 1)
        .padding(.trailing, 4)
        .background(lineBackground(type))
        .frame(minWidth: 200, maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Line Styling

    private func changeIndicator(_ type: SideBySideLineType, isLeft: Bool) -> String {
        switch type {
        case .unchanged, .empty: return " "
        case .added: return "+"
        case .deleted: return "-"
        case .modified: return isLeft ? "-" : "+"
        }
    }

    private func changeIndicatorColor(_ type: SideBySideLineType) -> Color {
        switch type {
        case .unchanged, .empty: return colors.editorLineNumber
        case .added: return BurinColors.diffAddedStrong
        case .deleted: return BurinColors.diffRemovedStrong
        case .modified: return BurinColors.diffModifiedStrong
        }
    }

    private func lineTextColor(_ type: SideBySideLineType) -> Color {
        switch type {
        case .unchanged: return colors.editorForeground
        case .empty: return colors.editorLineNumber
        case .added: return BurinColors.diffAddedStrong
        case .deleted: return BurinColors.diffRemovedStrong
        case .modified: return BurinColors.diffModifiedStrong
        }
    }

    private func lineBackground(_ type: SideBySideLineType) -> Color {
        switch type {
        case .unchanged: return Color.clear
        case .empty: return colors.panelBackground.opacity(0.3)
        case .added: return BurinColors.diffAdded
        case .deleted: return BurinColors.diffRemoved
        case .modified: return BurinColors.diffModified
        }
    }

    // MARK: - Toolbar

    private var toolbarBar: some View {
        HStack(spacing: 12) {
                        Button(action: { Task { await stageFile() } }, label: {
                HStack(spacing: 4) {
                    Image(systemName: "plus.circle")
                    Text("Stage Changes")
                }
                .font(.burin(BurinFontSize.body, weight: .medium))
                .foregroundColor(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(BurinColors.reasoning)
                .continuousCornerRadius(BurinCornerRadius.md)
            })
            .buttonStyle(.plain)
            .plainButtonHover()

                        Button(action: { Task { await discardFile() } }, label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.uturn.backward")
                    Text("Discard Changes")
                }
                .font(.burin(BurinFontSize.body, weight: .medium))
                .foregroundColor(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(BurinColors.diffRejectFill)
                .continuousCornerRadius(BurinCornerRadius.md)
            })
            .buttonStyle(.plain)
            .plainButtonHover()

            Spacer()

                        Button(action: { Task { await loadDiff() } }, label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.clockwise")
                    Text("Refresh")
                }
                .font(.burin(BurinFontSize.body, weight: .medium))
                .foregroundColor(colors.panelForeground)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(colors.panelBackground)
                .continuousCornerRadius(BurinCornerRadius.md)
                .overlay(
                    RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                        .stroke(colors.panelBorder, lineWidth: 1)
                )
            })
            .buttonStyle(.plain)
            .plainButtonHover()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(colors.panelBackground)
    }

    // MARK: - Loading / Error / Empty States

    private var loadingView: some View {
        VStack(spacing: 12) {
            ProgressView()
                .scaleEffect(0.8)
            Text("Loading diff...")
                .font(.burin(BurinFontSize.bodyLarge, design: .monospaced))
                .foregroundColor(colors.editorLineNumber)
        }
        .fillFrame()
    }

    private func errorView(_ message: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.burin(BurinFontSize.iconPrimary))
                .foregroundColor(BurinColors.warning)
            Text(message)
                .font(.burin(BurinFontSize.bodyLarge, design: .monospaced))
                .foregroundColor(colors.editorLineNumber)
                .multilineTextAlignment(.center)
        }
        .fillFrame()
    }

    private var noChangesView: some View {
        VStack(spacing: 8) {
            Image(systemName: "checkmark.circle")
                .font(.burin(BurinFontSize.iconPrimary))
                .foregroundColor(BurinColors.success)
            Text("No changes detected")
                .font(.burin(BurinFontSize.bodyLarge, design: .monospaced))
                .foregroundColor(colors.editorLineNumber)
        }
        .fillFrame()
    }

}

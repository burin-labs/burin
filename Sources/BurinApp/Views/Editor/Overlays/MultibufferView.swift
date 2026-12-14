//
//  MultibufferView.swift
//  burin
//
//  Renders a MultibufferDocument as a scrollable list of file-grouped excerpts.
//  Each excerpt is an editable text view with syntax highlighting.
//

import SwiftUI

struct MultibufferView: View {
    @ObservedObject var document: MultibufferDocument
    let colors: ThemeColors
    let onOpenFile: (String, Int) -> Void

    @State private var saveErrors: [String] = []
    @State private var showSaveSuccess = false

    var body: some View {
        VStack(spacing: 0) {
            // Header bar
            headerBar
            Divider().background(colors.panelBorder)

            // Excerpts
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(document.fileGroups, id: \.filePath) { group in
                        fileGroupView(group)
                    }
                }
            }
        }
        .background(colors.editorBackground)
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "rectangle.split.3x1")
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(BurinColors.accent)

            Text(document.title)
                .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                .foregroundColor(colors.panelForeground)

            Spacer()

            if document.hasDirtyExcerpts {
                Text("Modified files: \(document.dirtyFileCount)")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.orange)
            }

            if showSaveSuccess {
                Text("Saved")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.green)
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                            showSaveSuccess = false
                        }
                    }
            }

            Button(action: saveAll) {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.down.doc")
                        .font(.burin(BurinFontSize.label))
                    Text("Save all")
                        .font(.burin(BurinFontSize.label))
                }
            }
            .buttonStyle(.plain)
            .plainButtonHover()
            .disabled(!document.hasDirtyExcerpts || document.isSaving)
            .opacity(document.hasDirtyExcerpts ? 1 : 0.4)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(colors.panelBackground)
    }

    // MARK: - File group

    private func fileGroupView(_ group: (filePath: String, excerpts: [MultibufferExcerpt])) -> some View {
        VStack(spacing: 0) {
            // File header
            HStack(spacing: 6) {
                Image(systemName: FileIcons.icon(for: URL(fileURLWithPath: group.filePath).lastPathComponent))
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(FileIcons.color(for: URL(fileURLWithPath: group.filePath).lastPathComponent))

                Text(URL(fileURLWithPath: group.filePath).lastPathComponent)
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                    .foregroundColor(colors.panelForeground)

                Text(shortenedPath(group.filePath))
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(colors.editorLineNumber)

                Spacer()

                Button(action: {
                    if let first = group.excerpts.first {
                        onOpenFile(group.filePath, first.sourceLineRange.lowerBound)
                    }
                                }, label: {
                    Image(systemName: "arrow.right.circle")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.gray)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .help("Open file")
                .accessibilityLabel("Open file")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(colors.panelBackground.opacity(0.7))

            // Excerpts for this file
            ForEach(group.excerpts) { excerpt in
                excerptView(excerpt)
            }
        }
    }

    // MARK: - Excerpt view

    private func excerptView(_ excerpt: MultibufferExcerpt) -> some View {
        VStack(spacing: 0) {
            // Line range indicator
            HStack {
                Text("Lines \(excerpt.sourceLineRange.lowerBound)-\(excerpt.sourceLineRange.upperBound)")
                    .font(.burin(BurinFontSize.caption, design: .monospaced))
                    .foregroundColor(colors.editorLineNumber)
                if excerpt.isDirty {
                    Circle().fill(Color.orange).frame(width: 5, height: 5)
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)

            // Editable text area
            MultibufferExcerptEditor(
                excerpt: excerpt,
                colors: colors,
                onContentChange: { newContent in
                    document.updateExcerpt(id: excerpt.id, newContent: newContent)
                }
            )
            .frame(minHeight: CGFloat(excerpt.content.components(separatedBy: "\n").count) * 18 + 8)

            Divider().background(colors.panelBorder.opacity(0.5))
        }
    }

    // MARK: - Helpers

    private func shortenedPath(_ path: String) -> String {
        let components = path.split(separator: "/")
        if components.count > 3 {
            return ".../" + components.suffix(3).joined(separator: "/")
        }
        return path
    }

    private func saveAll() {
        Task {
            let result = await document.saveAll()
            if result.errors.isEmpty {
                showSaveSuccess = true
            } else {
                saveErrors = result.errors
            }
        }
    }
}

// MARK: - Excerpt Editor

/// Lightweight text editor for a single multibuffer excerpt.
/// Uses a TextEditor for editable content with line numbers.
struct MultibufferExcerptEditor: View {
    let excerpt: MultibufferExcerpt
    let colors: ThemeColors
    let onContentChange: (String) -> Void

    @State private var editableContent: String

    init(excerpt: MultibufferExcerpt, colors: ThemeColors, onContentChange: @escaping (String) -> Void) {
        self.excerpt = excerpt
        self.colors = colors
        self.onContentChange = onContentChange
        self._editableContent = State(initialValue: excerpt.content)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            // Line numbers
            VStack(alignment: .trailing, spacing: 0) {
                ForEach(Array(lineRange.enumerated()), id: \.offset) { _, lineNum in
                    Text("\(lineNum)")
                        .font(.burin(BurinFontSize.body, design: .monospaced))
                        .foregroundColor(colors.editorLineNumber)
                        .frame(height: 18)
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 4)
            .background(colors.editorBackground.opacity(0.5))

            // Editable text
            TextEditor(text: $editableContent)
                .font(.burin(BurinFontSize.bodyLarge, design: .monospaced))
                .foregroundColor(colors.editorForeground)
                .scrollContentBackground(.hidden)
                .background(colors.editorBackground)
                .onChange(of: editableContent) { _, newValue in
                    onContentChange(newValue)
                }
        }
    }

    private var lineRange: [Int] {
        let start = excerpt.sourceLineRange.lowerBound
        let count = editableContent.components(separatedBy: "\n").count
        return Array(start..<(start + count))
    }
}

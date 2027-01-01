//
//  BreadcrumbsView.swift
//  burin
//
//  Breadcrumbs bar showing: project name › folder path › filename › code scope
//  Placed between the tab bar and the editor content.
//

import SwiftUI
import os

private let breadcrumbsLogger = Logger(subsystem: "com.burin.code", category: "Breadcrumbs")

struct BreadcrumbsView: View {
    let projectName: String
    let filePath: String
    let projectRoot: String
    var currentScope: String?
    var onSegmentTap: ((BreadcrumbSegment) -> Void)?
    /// Called when user picks a sibling from the dropdown
    var onSiblingSelected: ((String) -> Void)?

    @State private var activeDropdownSegmentID: String?

    private var segments: [BreadcrumbSegment] {
        var result: [BreadcrumbSegment] = []

        // Project name
        result.append(BreadcrumbSegment(
            kind: .project,
            label: projectName,
            icon: "folder.fill",
            iconColor: BurinColors.accent,
            fullPath: projectRoot
        ))

        // Derive relative path
        let relativePath: String
        if filePath.hasPrefix(projectRoot) {
            var trimmed = String(filePath.dropFirst(projectRoot.count))
            if trimmed.hasPrefix("/") { trimmed = String(trimmed.dropFirst()) }
            relativePath = trimmed
        } else {
            relativePath = (filePath as NSString).lastPathComponent
        }

        let components = relativePath.split(separator: "/").map(String.init)

        // Folder segments (everything except the last component)
        if components.count > 1 {
            var currentPath = projectRoot
            for folder in components.dropLast() {
                currentPath = (currentPath as NSString).appendingPathComponent(folder)
                result.append(BreadcrumbSegment(
                    kind: .folder,
                    label: folder,
                    icon: "folder",
                    iconColor: BurinColors.textMuted,
                    fullPath: currentPath
                ))
            }
        }

        // Filename segment
        if let fileName = components.last {
            result.append(BreadcrumbSegment(
                kind: .file,
                label: fileName,
                icon: Self.iconForFile(fileName),
                iconColor: Self.colorForFile(fileName),
                fullPath: filePath
            ))
        }

        return result
    }

    /// The file's name stays readable: its folders become one shortened part, and then go.
    var body: some View {
        let path = segments
        let parents = path.filter { $0.kind != .file }
        var parent = parents[parents.count - 1]
        parent.label = parents.map(\.label).joined(separator: "/")
        parent.isShortened = true
        return ViewThatFits(in: .horizontal) {
            row(path)
            row([parent] + path.dropFirst(parents.count))
            row(path.filter { $0.kind == .file })
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: BurinZoom.shared.size(24))
        .background(BurinColors.surfaceChrome)
    }

    private func row(_ path: [BreadcrumbSegment]) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: BurinSpacing.xs) {
                ForEach(Array(path.enumerated()), id: \.element.id) { index, segment in
                    if index > 0 { separator }
                    part(segment).layoutPriority(segment.kind == .file ? 1 : 0)
                }
            }
            .layoutPriority(1)

            // The function gets the room that is left and counts for nothing
            // above, so moving the caret never changes the path.
            if let currentScope, !currentScope.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: BurinSpacing.xs) {
                        separator
                        part(BreadcrumbSegment(
                            kind: .scope, label: currentScope, icon: "", iconColor: .clear, isShortened: true
                        ))
                    }
                    .padding(.leading, BurinSpacing.xs)
                    Color.clear.frame(width: 0, height: 0)
                }
                .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, BurinZoom.shared.size(10))
    }

    private var separator: some View {
        Text("\u{203A}")
            .font(.burin(BurinFontSize.body, weight: .regular))
            .foregroundColor(BurinColors.textDimmed)
            .padding(.horizontal, BurinSpacing.xsm)
    }

    private func part(_ segment: BreadcrumbSegment) -> some View {
        BreadcrumbSegmentView(
            segment: segment,
            isDropdownActive: activeDropdownSegmentID == segment.id,
            onTap: { onSegmentTap?(segment) },
            onToggleDropdown: {
                activeDropdownSegmentID = activeDropdownSegmentID == segment.id ? nil : segment.id
            },
            siblingProvider: { siblingEntries(for: segment) },
            onSiblingSelected: { path in
                activeDropdownSegmentID = nil
                onSiblingSelected?(path)
            }
        )
    }

    // MARK: - Sibling directory entries

    private static let hiddenNames: Set<String> = [
        ".git", ".build", ".swiftpm", "DerivedData", "xcuserdata",
        ".DS_Store", "node_modules", ".env", "__pycache__", ".cache"
    ]

    private func siblingEntries(for segment: BreadcrumbSegment) -> [SiblingEntry] {
        guard let fullPath = segment.fullPath else { return [] }
        let parentDir: String
        switch segment.kind {
        case .project:
            // Show contents of the project root
            parentDir = fullPath
        case .folder, .file:
            parentDir = (fullPath as NSString).deletingLastPathComponent
        case .scope:
            return []
        }
        let fm = FileManager.default
        let entries: [String]
        do {
            entries = try fm.contentsOfDirectory(atPath: parentDir)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        } catch {
            breadcrumbsLogger.error("Failed to enumerate breadcrumb siblings in \(parentDir, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return []
        }
        var siblings: [SiblingEntry] = []
        for entry in entries.sorted() {
            guard !Self.hiddenNames.contains(entry), !entry.hasPrefix(".") || entry == ".env.example" else { continue }
            let entryPath = (parentDir as NSString).appendingPathComponent(entry)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: entryPath, isDirectory: &isDir) else { continue }
            siblings.append(SiblingEntry(
                name: entry,
                path: entryPath,
                isDirectory: isDir.boolValue,
                isCurrent: entryPath == fullPath
            ))
        }
        // Sort: directories first, then files
        return siblings.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    // MARK: - File icon helpers (matching FileTreeView)

    private static let fileExtIcons: [String: String] = [
        "swift": "swift", "ts": "t.square", "tsx": "t.square",
        "js": "j.square", "jsx": "j.square", "json": "curlybraces",
        "md": "doc.text", "txt": "doc.text", "yml": "list.bullet",
        "yaml": "list.bullet", "py": "p.square", "html": "globe",
        "css": "globe", "sh": "terminal", "zsh": "terminal",
        "bash": "terminal", "gitignore": "eye.slash"
    ]

    fileprivate static func iconForFile(_ name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        return fileExtIcons[ext] ?? "doc"
    }

    fileprivate static func colorForFile(_ name: String) -> Color {
        LanguageRegistry.shared.iconColor(forFileName: name)
    }
}

// MARK: - Segment model

struct BreadcrumbSegment: Identifiable {
    var id: String {
        if let fullPath {
            return "\(kind.idPrefix):\(fullPath)"
        }
        return "\(kind.idPrefix):\(label)"
    }
    let kind: Kind
    var label: String
    let icon: String
    let iconColor: Color
    /// Full path to the folder/file this segment represents
    var fullPath: String?
    /// As wide as there is room for, instead of its whole text.
    var isShortened = false

    enum Kind {
        case project
        case folder
        case file
        case scope

        var idPrefix: String {
            switch self {
            case .project: return "project"
            case .folder: return "folder"
            case .file: return "file"
            case .scope: return "scope"
            }
        }
    }
}

// MARK: - Sibling entry model

struct SiblingEntry: Identifiable {
    var id: String { path }
    let name: String
    let path: String
    let isDirectory: Bool
    let isCurrent: Bool
}

// MARK: - Individual segment view

private struct BreadcrumbSegmentView: View {
    let segment: BreadcrumbSegment
    var isDropdownActive: Bool = false
    var onTap: (() -> Void)?
    var onToggleDropdown: (() -> Void)?
    var siblingProvider: (() -> [SiblingEntry])?
    var onSiblingSelected: ((String) -> Void)?

    @State private var isHovering = false
    @State private var siblings: [SiblingEntry] = []

    /// Finder's icon for a file on disk. A draft keeps its symbol.
    private var documentPath: String? {
        guard segment.kind == .file, let path = segment.fullPath,
              FileManager.default.fileExists(atPath: path) else { return nil }
        return path
    }

    var body: some View {
        HStack(spacing: 0) {
            if let documentPath { DocumentIcon(path: documentPath) }
            segmentButton
        }
    }

    private var segmentButton: some View {
        Button(action: {
            onTap?()
            if segment.kind != .scope {
                siblings = siblingProvider?() ?? []
                onToggleDropdown?()
            }
        }, label: {
            HStack(spacing: BurinSpacing.xs) {
                if (segment.kind == .file && documentPath == nil) || segment.kind == .project {
                    Image(systemName: segment.icon)
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(segment.iconColor)
                }

                Text(segment.label)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(idealWidth: segment.isShortened ? BurinZoom.shared.size(40) : nil)

                if segment.kind != .scope {
                    Image(systemName: "chevron.down")
                        .font(.burin(7, weight: .semibold))
                        .foregroundColor(BurinColors.textDimmed)
                        .padding(.leading, BurinSpacing.xxs)
                }
            }
            .font(.burin(BurinFontSize.body))
            .foregroundColor(foregroundColor)
            .padding(.horizontal, BurinSpacing.sm)
            .padding(.vertical, BurinSpacing.xxs)
            .background(
                RoundedRectangle(cornerRadius: BurinCornerRadius.xs, style: .continuous)
                    .fill(isHovering || isDropdownActive ? BurinColors.surfaceSubtle : Color.clear)
            )
        })
        .buttonStyle(.plain)
        .help(segment.fullPath ?? segment.label)
        .accessibilityLabel(L10n.BreadcrumbsExt.segment(segment.label))
        .accessibilityHint(segment.kind == .scope ? L10n.BreadcrumbsExt.scopeHint : L10n.BreadcrumbsExt.siblingHint)
        .onHover { hovering in
            isHovering = hovering
        }
        .popover(isPresented: Binding(
            get: { isDropdownActive },
            set: { if !$0 { onToggleDropdown?() } }
        ), arrowEdge: .bottom) {
            SiblingListView(
                siblings: siblings,
                onSelect: { path in
                    onSiblingSelected?(path)
                }
            )
        }
    }

    private var foregroundColor: Color {
        switch segment.kind {
        case .file:
            return .primary
        case .scope:
            return BurinColors.accent
        case .project, .folder:
            return BurinColors.textMuted
        }
    }
}

// MARK: - Document icon

/// The open file's icon, which drags the file to Finder, Terminal or a message
/// like the icon beside a document window's title.
struct DocumentIcon: View {
    let path: String

    private var url: URL { URL(fileURLWithPath: path) }

    var body: some View {
        Image(nsImage: NSWorkspace.shared.icon(forFile: path))
            .resizable()
            .frame(width: BurinZoom.shared.size(16), height: BurinZoom.shared.size(16))
            .onDrag { NSItemProvider(object: url as NSURL) }
            .contextMenu {
                Button(L10n.FileTree.revealInFinder) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
            .help(path)
            .accessibilityHidden(true)
    }
}

// MARK: - Sibling list popover

private struct SiblingListView: View {
    let siblings: [SiblingEntry]
    let onSelect: (String) -> Void

    @State private var filter = ""

    private var filtered: [SiblingEntry] {
        if filter.isEmpty { return siblings }
        return siblings.filter { $0.name.localizedCaseInsensitiveContains(filter) }
    }

    var body: some View {
        VStack(spacing: 0) {
            TextField(L10n.Breadcrumbs.filter, text: $filter)
                .textFieldStyle(.plain)
                .font(.burin(BurinFontSize.body))
                .padding(BurinSpacing.xsm)
                .accessibilityLabel(L10n.BreadcrumbsExt.filterSiblings)
                .accessibilityHint(L10n.TabBarExt.filterSiblingsHint)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(filtered) { entry in
                                                Button(action: { onSelect(entry.path) }, label: {
                            HStack(spacing: BurinSpacing.xsm) {
                                Image(systemName: entry.isDirectory ? "folder" : BreadcrumbsView.iconForFile(entry.name))
                                    .font(.burin(BurinFontSize.label))
                                    .foregroundColor(entry.isDirectory ? BurinColors.accent : BreadcrumbsView.colorForFile(entry.name))
                                    .frame(width: BurinControlTokens.iconMinimumSide)
                                Text(entry.name)
                                    .font(.burin(BurinFontSize.body))
                                    .foregroundColor(entry.isCurrent ? BurinColors.accent : .primary)
                                    .lineLimit(1)
                                Spacer()
                                if entry.isCurrent {
                                    Image(systemName: "checkmark")
                                        .font(.burin(BurinFontSize.caption, weight: .semibold))
                                        .foregroundColor(BurinColors.accent)
                                }
                            }
                            .padding(.horizontal, BurinSpacing.sm)
                            .padding(.vertical, BurinSpacing.xs)
                            .contentShape(Rectangle())
                        })
                        .buttonStyle(.plain)
                        .plainButtonHover()
                        .background(entry.isCurrent ? BurinColors.accentWash : Color.clear)
                        .accessibilityLabel(entry.name)
                        .accessibilityHint(entry.isCurrent ? L10n.BreadcrumbsExt.currentSelection : L10n.BreadcrumbsExt.openSibling)
                    }
                }
            }
            .frame(maxHeight: BurinZoom.shared.size(300))
        }
        .frame(width: BurinZoom.shared.size(220))
    }
}

// MARK: - Preview

struct BreadcrumbsView_Previews: PreviewProvider {
    static var previews: some View {
        VStack(spacing: 0) {
            BreadcrumbsView(
                projectName: "burin-code",
                filePath: "/Users/dev/projects/burin-code/Sources/BurinApp/Views/Editor/Shell/EditorView.swift",
                projectRoot: "/Users/dev/projects/burin-code",
                currentScope: "func body"
            )
            BreadcrumbsView(
                projectName: "burin-code",
                filePath: "/Users/dev/projects/burin-code/Package.swift",
                projectRoot: "/Users/dev/projects/burin-code"
            )
        }
    }
}

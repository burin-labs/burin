//
//  MergeConflictEditorView.swift
//  burin
//
//  Interactive merge conflict resolution view that replaces the normal editor
//  when a file contains git conflict markers.
//

import SwiftUI

// MARK: - Merge conflict editor view

struct MergeConflictEditorView: View {
    @ObservedObject var session: MergeConflictSession
    @ObservedObject var themeManager: ThemeManager
    @State private var showCompareSheet = false
    @State private var compareHunk: ConflictHunk?
    @State private var scrollTarget: UUID?

    var colors: ThemeColors { themeManager.colors }

    var body: some View {
        VStack(spacing: 0) {
            conflictToolbar
            Divider()
            conflictScrollView
        }
        .sheet(isPresented: $showCompareSheet) {
            if let hunk = compareHunk {
                CompareSheetView(hunk: hunk, themeManager: themeManager)
            }
        }
    }

    // MARK: - Toolbar

    private var conflictToolbar: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
                .font(.burin(BurinFontSize.subheadline))

            let resolved = session.totalCount - session.unresolvedCount
            Text("\(session.totalCount) conflicts (\(resolved) resolved, \(session.unresolvedCount) remaining)")
                .font(.burin(BurinFontSize.bodyLarge, weight: .medium))

            Spacer()

            Button("Accept all current") {
                session.acceptAllCurrent()
            }
            .font(.burin(BurinFontSize.body, weight: .medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(BurinColors.diffAdded)
            .foregroundColor(.green)
            .continuousCornerRadius(BurinCornerRadius.sm)
            .accessibilityHint("Resolve every conflict by keeping the current branch version")

            Button("Accept all incoming") {
                session.acceptAllIncoming()
            }
            .font(.burin(BurinFontSize.body, weight: .medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(BurinColors.diffChanged)
            .foregroundColor(BurinColors.info)
            .continuousCornerRadius(BurinCornerRadius.sm)
            .accessibilityHint("Resolve every conflict by keeping the incoming branch version")

            if session.unresolvedCount > 0 {
                Button(action: scrollToNextUnresolved) {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.down")
                            .font(.burin(BurinFontSize.label))
                        Text("Next")
                            .font(.burin(BurinFontSize.body, weight: .medium))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.orange.opacity(0.12))
                .foregroundColor(.orange)
                .continuousCornerRadius(BurinCornerRadius.sm)
                .accessibilityHint("Jump to the next unresolved merge conflict")
            }

            if session.isFullyResolved {
                Button(action: {
                    NotificationCenter.default.post(
                        name: .mergeConflictResolved,
                        object: nil,
                        userInfo: [
                            "filePath": session.filePath,
                            "content": session.buildResolvedContent()
                        ]
                    )
                                }, label: {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.burin(BurinFontSize.body))
                        Text("Apply resolution")
                    }
                })
                .font(.burin(BurinFontSize.body, weight: .semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(BurinColors.diffAdded)
                .foregroundColor(.green)
                .continuousCornerRadius(BurinCornerRadius.sm)
                .accessibilityHint("Apply the resolved file content back into the editor")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(colors.panelBackground)
    }

    // MARK: - Scroll view with interleaved sections and hunks

    private var conflictScrollView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(interleavedItems) { item in
                        switch item.kind {
                        case .section(let text):
                            if !text.isEmpty {
                                ConflictFreeSectionView(
                                    text: text,
                                    colors: colors
                                )
                            }
                        case .hunk(let hunk):
                            ConflictHunkView(
                                hunk: hunk,
                                oursBranch: session.oursBranch,
                                theirsBranch: session.theirsBranch,
                                colors: colors,
                                onResolve: { choice in
                                    session.resolveHunk(id: hunk.id, choice: choice)
                                },
                                onCompare: {
                                    compareHunk = hunk
                                    showCompareSheet = true
                                }
                            )
                            .id(hunk.id)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            .background(colors.editorBackground)
            .onChange(of: scrollTarget) { _, target in
                if let target {
                    withAnimation {
                        proxy.scrollTo(target, anchor: .center)
                    }
                    scrollTarget = nil
                }
            }
        }
    }

    // MARK: - Interleaved items

    private var interleavedItems: [InterleavedItem] {
        var items: [InterleavedItem] = []
        for (i, section) in session.sections.enumerated() {
            items.append(InterleavedItem(kind: .section(section.joined(separator: "\n"))))
            if i < session.hunks.count {
                items.append(InterleavedItem(kind: .hunk(session.hunks[i])))
            }
        }
        return items
    }

    // MARK: - Navigation

    private func scrollToNextUnresolved() {
        if let nextHunk = session.hunks.first(where: { $0.resolution == nil }) {
            scrollTarget = nextHunk.id
        }
    }
}

// MARK: - Interleaved item model

private struct InterleavedItem: Identifiable {
    let id = UUID()

    enum Kind {
        case section(String)
        case hunk(ConflictHunk)
    }

    let kind: Kind
}

// MARK: - Conflict-free section view

private struct ConflictFreeSectionView: View {
    let text: String
    let colors: ThemeColors

    var body: some View {
        Text(text)
            .font(.burin(BurinFontSize.bodyLarge, design: .monospaced))
            .foregroundColor(colors.editorForeground)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
    }
}

// MARK: - Conflict hunk view

private struct ConflictHunkView: View {
    let hunk: ConflictHunk
    let oursBranch: String
    let theirsBranch: String
    let colors: ThemeColors
    let onResolve: (ConflictResolutionChoice) -> Void
    let onCompare: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let resolution = hunk.resolution {
                resolvedView(choice: resolution)
            } else {
                unresolvedView
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - Unresolved

    private var unresolvedView: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Action bar
            HStack(spacing: 8) {
                Button("Accept current (\(oursBranch))") {
                    onResolve(.ours)
                }
                .font(.burin(BurinFontSize.label, weight: .medium))
                .foregroundColor(.green)
                .accessibilityHint("Resolve this conflict using the current branch version")

                Text("|").foregroundColor(.gray).font(.burin(BurinFontSize.label))

                Button("Accept incoming (\(theirsBranch))") {
                    onResolve(.theirs)
                }
                .font(.burin(BurinFontSize.label, weight: .medium))
                .foregroundColor(BurinColors.info)
                .accessibilityHint("Resolve this conflict using the incoming branch version")

                Text("|").foregroundColor(.gray).font(.burin(BurinFontSize.label))

                Button("Accept both") {
                    onResolve(.both)
                }
                .font(.burin(BurinFontSize.label, weight: .medium))
                .foregroundColor(BurinColors.accent)
                .accessibilityHint("Resolve this conflict by keeping both versions")

                Text("|").foregroundColor(.gray).font(.burin(BurinFontSize.label))

                Button("Compare") {
                    onCompare()
                }
                .font(.burin(BurinFontSize.label, weight: .medium))
                .foregroundColor(.orange)
                .accessibilityHint("Open a side by side comparison for this conflict")
            }
            .buttonStyle(PlainButtonStyle())
            .plainButtonHover()
            .padding(.horizontal, 16)
            .padding(.vertical, 4)

            // Current (ours) section
            Text(hunk.ours)
                .font(.burin(BurinFontSize.bodyLarge, design: .monospaced))
                .foregroundColor(colors.editorForeground)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 4)
                .background(BurinColors.diffAdded)

            // Divider
            Rectangle()
                .fill(BurinColors.borderSubtle)
                .frame(height: 1)
                .padding(.horizontal, 16)

            // Incoming (theirs) section
            Text(hunk.theirs)
                .font(.burin(BurinFontSize.bodyLarge, design: .monospaced))
                .foregroundColor(colors.editorForeground)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 4)
                .background(BurinColors.diffChanged)
        }
    }

    // MARK: - Resolved

    private func resolvedView(choice: ConflictResolutionChoice) -> some View {
        let resolvedText: String = {
            switch choice {
            case .ours:
                return hunk.ours
            case .theirs:
                return hunk.theirs
            case .both:
                return hunk.ours + "\n" + hunk.theirs
            }
        }()

        let label: String = {
            switch choice {
            case .ours: return "Current (\(oursBranch))"
            case .theirs: return "Incoming (\(theirsBranch))"
            case .both: return "Both"
            }
        }()

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.green)
                    .font(.burin(BurinFontSize.label))
                Text("Resolved: \(label)")
                    .font(.burin(BurinFontSize.label, weight: .medium))
                    .foregroundColor(.green)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 2)

            Text(resolvedText)
                .font(.burin(BurinFontSize.bodyLarge, design: .monospaced))
                .foregroundColor(colors.editorForeground)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 4)
                .background(BurinColors.accentWash)
        }
    }
}

// MARK: - Compare sheet (side-by-side diff)

private struct CompareSheetView: View {
    let hunk: ConflictHunk
    @ObservedObject var themeManager: ThemeManager
    @Environment(\.dismiss) private var dismiss

    var colors: ThemeColors { themeManager.colors }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Compare conflict")
                    .font(.burin(BurinFontSize.headline, weight: .semibold))
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)
            .background(colors.panelBackground)

            Divider()

            HStack(spacing: 0) {
                // Ours side
                VStack(alignment: .leading, spacing: 4) {
                    Text("Current (\(hunk.oursBranch))")
                        .font(.burin(BurinFontSize.body, weight: .semibold))
                        .foregroundColor(.green)
                        .padding(.horizontal, 12)
                        .padding(.top, 8)

                    ScrollView {
                        Text(hunk.ours)
                            .font(.burin(BurinFontSize.bodyLarge, design: .monospaced))
                            .foregroundColor(colors.editorForeground)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                    }
                    .background(BurinColors.diffAdded)
                }
                .frame(maxWidth: .infinity)

                Divider()

                // Theirs side
                VStack(alignment: .leading, spacing: 4) {
                    Text("Incoming (\(hunk.theirsBranch))")
                        .font(.burin(BurinFontSize.body, weight: .semibold))
                        .foregroundColor(BurinColors.info)
                        .padding(.horizontal, 12)
                        .padding(.top, 8)

                    ScrollView {
                        Text(hunk.theirs)
                            .font(.burin(BurinFontSize.bodyLarge, design: .monospaced))
                            .foregroundColor(colors.editorForeground)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                    }
                    .background(BurinColors.diffChanged)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .frame(minWidth: 700, minHeight: 400)
        .background(colors.editorBackground)
    }
}

// MARK: - Notification name for merge conflict resolution

extension Notification.Name {
    static let mergeConflictResolved = Notification.Name("burin.mergeConflictResolved")
}

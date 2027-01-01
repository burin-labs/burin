//
//  EditorUtilityViews.swift
//  burin
//
//  Standalone editor utility types: file icons, language detection/picker,
//  keyboard shortcuts, conflict banners, and tab drag-and-drop.
//

import AppKit
import BurinCore
import SwiftUI

private let editorUtilityPanelOpacity = 0.5

// MARK: - Color Conversion

/// Convert a SwiftUI Color to an NSColor. Targets macOS 14+ so NSColor(color:) is available.
func swuiColorToNSColor(_ color: Color) -> NSColor {
    NSColor(color)
}

// MARK: - Shared Utilities

enum FileIcons {
    static func icon(for name: String) -> String {
        LanguageRegistry.shared.icon(forFileName: name)
    }

    static func color(for name: String) -> Color {
        LanguageRegistry.shared.iconColor(forFileName: name)
    }
}

// MARK: - Language Picker Button

struct LanguagePickerButton: View {
    let filePath: String
    @ObservedObject var projectState: ProjectStateManager

    private var currentName: String {
        projectState.effectiveDisplayName(forPath: filePath)
    }

    private var hasOverride: Bool {
        projectState.languageOverride(forFile: filePath) != nil
    }

    var body: some View {
        Menu {
            let currentId = projectState.effectiveLanguageId(forPath: filePath)

            Section(L10n.EditorUtilities.detected) {
                let ext = URL(fileURLWithPath: filePath).pathExtension.lowercased()
                let detected = LanguageRegistry.shared.language(forExtension: ext)?.displayName
                    ?? LanguageInference.detect(filePath: filePath).flatMap {
                        LanguageRegistry.shared.language(forExtension: $0)?.displayName
                    }
                    ?? L10n.EditorUtilities.plainText
                Text(detected)
                    .font(.burin(BurinFontSize.body))
            }

            if hasOverride {
                Button(L10n.EditorUtilities.resetToAutoDetect) {
                    projectState.setLanguageOverride(forFile: filePath, languageId: nil)
                }
            }

            Divider()

            ForEach(LanguageRegistry.shared.languages) { lang in
                Button {
                    projectState.setLanguageOverride(forFile: filePath, languageId: lang.id)
                } label: {
                    HStack {
                        Text(lang.displayName)
                        if lang.id == currentId {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                if hasOverride {
                    Image(systemName: "pencil.circle.fill")
                        .font(.burin(BurinFontSize.micro))
                        .foregroundColor(BurinColors.warning)
                }
                Text(currentName)
                    .font(.burin(BurinFontSize.label))
                Image(systemName: "chevron.down")
                    .font(.system(size: 7, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .plainButtonHover()
    }
}

// MARK: - File Conflict Banner

struct FileConflictBanner: View {
    @ObservedObject var document: DocumentModel
    @ObservedObject var themeManager: ThemeManager

    private var conflictCount: Int {
        GitConflictHighlighter.conflictCount(document.content)
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(BurinColors.warning)
                .font(.burin(BurinFontSize.headline))

            VStack(alignment: .leading, spacing: 2) {
                if document.hasMergeConflictMarkers {
                    Text(L10n.EditorUtilities.mergeConflictsDetected)
                        .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                    Text(L10n.EditorUtilities.mergeConflictSummary(count: conflictCount, fileName: document.fileName))
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                } else {
                    Text(L10n.EditorUtilities.fileChangedOnDisk)
                        .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                    Text(L10n.EditorUtilities.externalChangeSummary(document.fileName))
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                }
            }

            Spacer()

            Button(L10n.EditorUtilities.keepMine) {
                document.resolveConflict(.keepLocal)
            }
            .font(.burin(BurinFontSize.body, weight: .medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(BurinColors.accentMuted)
            .foregroundColor(BurinColors.accent)
            .continuousCornerRadius(BurinCornerRadius.sm)
            .accessibilityLabel(L10n.EditorUtilities.keepMine)

            Button(L10n.EditorUtilities.reloadFromDisk) {
                document.resolveConflict(.reloadFromDisk)
            }
            .font(.burin(BurinFontSize.body, weight: .medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(BurinColors.warningMuted)
            .foregroundColor(BurinColors.warning)
            .continuousCornerRadius(BurinCornerRadius.sm)
            .accessibilityLabel(L10n.EditorUtilities.reloadFromDisk)

            Button(L10n.EditorUtilities.showDiff) {
                // Add pending edit to show the diff
                if let conflict = document.conflict {
                    PendingEditsManager.shared.addPendingEdit(
                        filePath: conflict.filePath,
                        oldContent: conflict.localContent,
                        newContent: conflict.diskContent,
                        toolName: "disk_change",
                        writer: .person()
                    )
                }
            }
            .font(.burin(BurinFontSize.body, weight: .medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(BurinColors.diffChanged)
            .foregroundColor(BurinColors.info)
            .continuousCornerRadius(BurinCornerRadius.sm)
            .accessibilityLabel(L10n.EditorUtilities.showDiff)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(BurinColors.warningSubtle)
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                .stroke(BurinColors.warningMuted, lineWidth: 1)
        )
        .continuousCornerRadius(BurinCornerRadius.md)
    }
}

// MARK: - Tab Drag & Drop

struct TabDropDelegate: DropDelegate {
    let targetPath: String
    @Binding var openTabPaths: [String]
    var pinnedTabPaths: Set<String> = []

    func performDrop(info: DropInfo) -> Bool {
        guard let item = info.itemProviders(for: [.text]).first else { return false }
        item.loadObject(ofClass: NSString.self) { reading, _ in
            guard let draggedPath = reading as? String else { return }
            DispatchQueue.main.async { move(draggedPath) }
        }
        return true
    }

    /// A tab someone puts in its place is there to stay, so it stops being a preview.
    func move(_ draggedPath: String) {
        guard let fromIndex = openTabPaths.firstIndex(of: draggedPath),
              let toIndex = openTabPaths.firstIndex(of: targetPath),
              fromIndex != toIndex else { return }

        // Prevent dragging pinned tabs into unpinned zone and vice versa
        let draggedIsPinned = pinnedTabPaths.contains(draggedPath)
        let targetIsPinned = pinnedTabPaths.contains(targetPath)
        guard draggedIsPinned == targetIsPinned else { return }

        withAnimation(BurinMotion.standard) {
            openTabPaths.move(fromOffsets: IndexSet(integer: fromIndex), toOffset: toIndex > fromIndex ? toIndex + 1 : toIndex)
        }
        NotificationCenter.default.post(name: .previewTabPromote, object: nil, userInfo: ["filePath": draggedPath])
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func validateDrop(info: DropInfo) -> Bool {
        true
    }
}

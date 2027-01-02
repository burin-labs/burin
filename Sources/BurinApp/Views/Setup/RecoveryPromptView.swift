//
//  RecoveryPromptView.swift
//  burin
//
//  Shown on launch after a crash when recoverable unsaved files exist.
//  Lists each file with its last auto-save timestamp and lets the user
//  restore or discard individually or in bulk.
//

import SwiftUI

struct RecoveryPromptView: View {
    let files: [RecoverableFile]
    let warning: (RecoverableFile) -> String?
    let onRestore: ([RecoverableFile]) -> Void
    let onDiscard: () -> Void

    @State private var selected: Set<URL> = []
    @Environment(\.dismiss) private var dismiss

    init(
        files: [RecoverableFile],
        warning: @escaping (RecoverableFile) -> String?,
        onRestore: @escaping ([RecoverableFile]) -> Void,
        onDiscard: @escaping () -> Void
    ) {
        self.files = files
        self.warning = warning
        self.onRestore = onRestore
        self.onDiscard = onDiscard
        _selected = State(initialValue: Self.initialSelection(of: files))
    }

    /// Only the newest copy of each file: the last one restored would take the
    /// place of the others. Untitled files each get a name of their own.
    static func initialSelection(of files: [RecoverableFile]) -> Set<URL> {
        let newest = Dictionary(files.map { ($0.originalPath, $0) }, uniquingKeysWith: { $0.timestamp > $1.timestamp ? $0 : $1 })
        return Set(files.filter { $0.isDraft || newest[$0.originalPath]?.id == $0.id }.map(\.id))
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            VStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.burin(BurinFontSize.iconHero))
                    .foregroundColor(BurinColors.warning)

                Text("Recover unsaved changes?")
                    .font(.headline)

                Text("The previous session ended unexpectedly. The following files had unsaved changes that can be restored.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 16)

            Divider()

            // File list
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(files) { file in
                        RecoveryFileRow(
                            file: file,
                            warning: warning(file),
                            isSelected: selected.contains(file.id),
                            onToggle: { toggleSelection(file) }
                        )
                    }
                }
                .padding(.vertical, 8)
                .padding(.horizontal, 16)
            }
            .frame(maxHeight: 300)

            Divider()

            // Actions
            HStack {
                Button("Select All") {
                    selected = Set(files.map(\.id))
                }
                .buttonStyle(.plain)
                .plainButtonHover()
                .foregroundColor(.accentColor)

                Button("Select None") {
                    selected.removeAll()
                }
                .buttonStyle(.plain)
                .plainButtonHover()
                .foregroundColor(.accentColor)

                Spacer()

                // Keeps every copy, to be offered again.
                Button("Not now") { dismiss() }
                    .keyboardShortcut(.cancelAction)

                Button("Discard All") {
                    onDiscard()
                    dismiss()
                }

                Button("Restore Selected") {
                    let toRestore = files.filter { selected.contains($0.id) }
                    onRestore(toRestore)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selected.isEmpty)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .frame(width: 520)
    }

    private func toggleSelection(_ file: RecoverableFile) {
        if selected.contains(file.id) {
            selected.remove(file.id)
        } else {
            selected.insert(file.id)
        }
    }
}

// MARK: - File row

private struct RecoveryFileRow: View {
    let file: RecoverableFile
    let warning: String?
    let isSelected: Bool
    let onToggle: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .foregroundColor(isSelected ? .accentColor : .secondary)
                .onTapGesture { onToggle() }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(file.fileName)
                        .fontWeight(.medium)

                    if file.isDraft {
                        Text("(never saved)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else if !file.originalFileExists {
                        Text("(deleted from disk)")
                            .font(.caption)
                            .foregroundColor(BurinColors.warning)
                    }
                }

                Text(file.relativePath)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let warning {
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundColor(BurinColors.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer()

            Text(file.formattedTimestamp)
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 10)
        .background(isSelected ? BurinColors.accentWash : Color.clear)
        .continuousCornerRadius(BurinCornerRadius.md)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel([file.fileName, file.relativePath, warning].compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint(isSelected ? "Selected for restore" : "Not selected for restore")
        .onTapGesture { onToggle() }
    }
}

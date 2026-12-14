//
//  WorkspaceAddRootConfirmationSheet.swift
//  BurinApp
//

import SwiftUI

struct WorkspaceAddRootConfirmationSheet: View {
    let request: WorkspaceRootMountRequest
    let onCancel: () -> Void
    let onConfirm: (MountMode) -> Void

    @State private var selectedMode: MountMode

    init(
        request: WorkspaceRootMountRequest,
        onCancel: @escaping () -> Void,
        onConfirm: @escaping (MountMode) -> Void
    ) {
        self.request = request
        self.onCancel = onCancel
        self.onConfirm = onConfirm
        _selectedMode = State(initialValue: request.mountMode)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "folder.badge.plus")
                    .font(.burin(BurinFontSize.title))
                    .foregroundColor(BurinColors.accent)
                Text("Add Workspace Root")
                    .font(.burin(BurinFontSize.headline, weight: .semibold))
                Spacer()
            }

            VStack(alignment: .leading, spacing: 6) {
                Text((request.path as NSString).lastPathComponent)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                Text(request.path)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(BurinColors.textMuted)
                    .textSelection(.enabled)
                    .lineLimit(3)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Mount Mode")
                    .font(.burin(BurinFontSize.body, weight: .medium))
                Picker("", selection: $selectedMode) {
                    ForEach(MountMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                Text(selectedMode.permissionSummary)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
            }

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .buttonStyle(.burinStandard)
                    .keyboardShortcut(.cancelAction)
                Button {
                    onConfirm(selectedMode)
                } label: {
                    Label("Add Root", systemImage: "folder.badge.plus")
                }
                .buttonStyle(.burinPrimary)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

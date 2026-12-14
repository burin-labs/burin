//
//  FirstSavePromptView.swift
//  burin
//

import SwiftUI
import AppKit

struct FirstSavePromptView: View {
    @Binding var fileName: String
    let onCancel: () -> Void
    let onSubmit: () -> Void

    @FocusState private var isNameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.UntitledDraft.title)
                .font(.burin(BurinFontSize.title, weight: .semibold))

            Text(L10n.UntitledDraft.body)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(.secondary)

            TextField(L10n.UntitledDraft.namePlaceholder, text: $fileName)
                .textFieldStyle(.burin)
                .font(.burin(BurinFontSize.body))
                .focused($isNameFocused)
                .onSubmit(onSubmit)
                .accessibilityLabel(L10n.UntitledDraft.saveAs)
                .accessibilityHint(L10n.UntitledDraft.saveAsHint)

            HStack {
                Spacer()

                Button(L10n.Common.cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)

                Button(L10n.Common.save, action: onSubmit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(fileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
        .onAppear { focusAndSelectFileName() }
    }

    private func focusAndSelectFileName() {
        isNameFocused = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
        }
    }
}

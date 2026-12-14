//
//  DebugTaskPromptSheet.swift
//  burin
//
//  Modal sheet shown when the user clicks the debug bar Play button.
//  Captures the human prompt that becomes `HARN_TASK` for the script.
//
//  Three escape hatches:
//  1. Type a prompt + Run — most common case, debug with a fresh task.
//  2. Use chat input — focus the AI Chat sidebar; the next chat message
//     submitted there kicks off the debug session with that prompt.
//     Useful when you want richer drafting with image attachments etc.
//  3. "Always reuse last debug prompt" toggle — skips the modal entirely
//     on subsequent plays; the rerun button on the bar offers the same
//     reuse behavior on demand.
//

import SwiftUI

struct DebugTaskPromptSheet: View {
    let lastPrompt: String?
    /// Called with the typed prompt when user clicks Run.
    let onRun: (String) -> Void
    /// Called when user picks "Use chat input"; the parent focuses the
    /// chat sidebar and arms a one-shot listener for the next submission.
    let onUseChat: () -> Void
    let onCancel: () -> Void

    @State private var prompt: String = ""
    @AppStorage("burin_debugReuseLastPrompt") private var reuseLastPrompt = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                Image(systemName: "play.circle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(.green)
                Text("Debug Harn script")
                    .font(.system(size: 16, weight: .semibold))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Task / prompt")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                TextEditor(text: $prompt)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(minHeight: 90, maxHeight: 160)
                    .padding(6)
                    .background(Color(nsColor: .textBackgroundColor),
                                in: RoundedRectangle(cornerRadius: 6))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
                    )
                    .focused($focused)

                if let last = lastPrompt, !last.isEmpty {
                    Button {
                        prompt = last
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.uturn.backward")
                                .font(.system(size: 10))
                            Text("Reuse last: \(last.prefix(60))\(last.count > 60 ? "…" : "")")
                                .font(.system(size: 10))
                                .lineLimit(1)
                        }
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }

                Toggle(isOn: $reuseLastPrompt) {
                    Text("Always reuse last prompt (skip this dialog)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .toggleStyle(.burinCheckbox)
                .disabled(lastPrompt?.isEmpty ?? true)
            }

            HStack(spacing: 8) {
                Button("Cancel") { onCancel() }
                    .keyboardShortcut(.cancelAction)

                Spacer()

                Button {
                    onUseChat()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "bubble.left")
                        Text("Use chat input…")
                    }
                }
                .help("Focus the AI Chat sidebar; your next chat submission becomes the debug task")

                Button("Run") {
                    let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    onRun(trimmed)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear {
            if let last = lastPrompt, !last.isEmpty {
                prompt = last
            }
            focused = true
        }
    }
}

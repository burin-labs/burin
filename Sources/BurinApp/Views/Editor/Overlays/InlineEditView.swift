//
//  InlineEditView.swift
//  burin
//
//  Floating inline edit prompt and diff preview for AI-assisted code edits.
//  Users select code, press Cmd+Shift+K, type an instruction, and see the
//  edit applied inline with a diff preview.
//

import SwiftUI
import AppKit

/// Floating inline edit prompt that appears above a code selection
struct InlineEditOverlay: View {
    @Binding var isPresented: Bool
    @Binding var instruction: String
    var selectedCode: String
    var filePath: String
    var selectionRange: NSRange
    var onSubmit: (String, String, String, NSRange) -> Void  // instruction, selectedCode, filePath, range

    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "wand.and.stars")
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(BurinColors.accent)

                TextField("Describe the edit...", text: $instruction)
                    .textFieldStyle(.plain)
                    .font(.burin(BurinFontSize.bodyLarge, design: .monospaced))
                    .focused($isFocused)
                    .onSubmit {
                        if !instruction.isEmpty {
                            onSubmit(instruction, selectedCode, filePath, selectionRange)
                            instruction = ""
                            isPresented = false
                        }
                    }

                Button(action: {
                    isPresented = false
                    instruction = ""
                                }, label: {
                    Image(systemName: "xmark")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.gray)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            // Show what's selected
            Text("\(selectedCode.components(separatedBy: "\n").count) line(s) selected")
                .font(.burin(BurinFontSize.caption, design: .monospaced))
                .foregroundColor(.gray.opacity(0.5))
                .padding(.horizontal, 10)
                .padding(.bottom, 4)
        }
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(nsColor: .controlBackgroundColor))
                .shadow(color: BurinColors.accent.opacity(0.2), radius: 8, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(BurinColors.accent.opacity(0.3), lineWidth: 1)
        )
        .frame(maxWidth: 400)
        .onAppear { isFocused = true }
    }
}

// MARK: - Inline Edit Result Diff Preview

struct InlineEditResultView: View {
    let original: String
    let edited: String
    var onAccept: () -> Void
    var onReject: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("AI Edit Preview")
                    .font(.burin(BurinFontSize.body, weight: .medium, design: .monospaced))
                    .foregroundColor(BurinColors.accent)
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(edited, forType: .string)
                }
                .font(.burin(BurinFontSize.label, weight: .medium))
                Button("Accept", action: onAccept)
                    .font(.burin(BurinFontSize.label, weight: .medium))
                    .foregroundColor(.green)
                    .keyboardShortcut(.return, modifiers: [])
                Button("Reject", action: onReject)
                    .font(.burin(BurinFontSize.label, weight: .medium))
                    .foregroundColor(.red)
                    .keyboardShortcut(.escape, modifiers: [])
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(diffLines().enumerated()), id: \.offset) { _, line in
                        Text(line.text)
                            .font(.burin(BurinFontSize.label, design: .monospaced))
                            .foregroundColor(line.color)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(line.backgroundColor)
                    }
                }
            }
            .frame(maxHeight: 200)
            .background(Color(nsColor: .controlBackgroundColor))
            .continuousCornerRadius(BurinCornerRadius.sm)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(nsColor: .controlBackgroundColor))
                .shadow(color: .black.opacity(0.3), radius: 8, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(BurinColors.accent.opacity(0.2), lineWidth: 1)
        )
        .frame(maxWidth: 500)
    }

    private struct DiffLine {
        let text: String
        let color: Color
        let backgroundColor: Color
    }

    private func diffLines() -> [DiffLine] {
        let oldLines = original.components(separatedBy: "\n")
        let newLines = edited.components(separatedBy: "\n")
        var result: [DiffLine] = []

        // Simple line diff
        let maxLen = max(oldLines.count, newLines.count)
        for i in 0..<maxLen {
            let oldLine = i < oldLines.count ? oldLines[i] : nil
            let newLine = i < newLines.count ? newLines[i] : nil

            if oldLine == newLine {
                result.append(DiffLine(text: "  " + (oldLine ?? ""), color: .gray, backgroundColor: .clear))
            } else {
                if let old = oldLine {
                    result.append(DiffLine(text: "- " + old, color: .red, backgroundColor: BurinColors.diffRemoved))
                }
                if let new = newLine {
                    result.append(DiffLine(text: "+ " + new, color: .green, backgroundColor: BurinColors.diffAdded))
                }
            }
        }

        return result
    }
}

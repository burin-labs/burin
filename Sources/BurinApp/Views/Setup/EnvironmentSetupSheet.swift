//
//  EnvironmentSetupSheet.swift
//  burin
//
//  Modal sheet shown when opening a project with missing prerequisites.
//  Displays required tools with status, install buttons, and re-check action.
//

import SwiftUI
import BurinCore

struct EnvironmentSetupSheet: View {
    let prerequisites: [SkillPrerequisite]
    let colors: ThemeColors
    @Environment(\.dismiss) var dismiss

    @State private var checkResults: [String: ToolStatus] = [:]
    @State private var isChecking = false

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Image(systemName: "wrench.and.screwdriver")
                    .font(.burin(BurinFontSize.headline))
                    .foregroundColor(BurinColors.accent)
                Text("Environment setup")
                    .font(.burin(BurinFontSize.headline, weight: .semibold))
                    .foregroundColor(colors.panelForeground)
                Spacer()
            }
            .padding(.horizontal, BurinSpacing.lg)
            .padding(.vertical, BurinSpacing.md)

            Divider()

            // Prerequisites list
            ScrollView {
                VStack(alignment: .leading, spacing: BurinSpacing.sm) {
                    Text("This project requires the following tools:")
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(colors.editorLineNumber)

                    ForEach(prerequisites, id: \.name) { prereq in
                        prereqRow(prereq)
                    }
                }
                .padding(.horizontal, BurinSpacing.lg)
                .padding(.vertical, BurinSpacing.md)
            }

            BurinSheetFooter(horizontalPadding: BurinSpacing.lg) {
                Button("Skip") { dismiss() }
                    .font(.burin(BurinFontSize.bodyLarge))
                    .buttonStyle(.burinStandard)
            } trailing: {
                if isChecking {
                    ProgressView()
                        .controlSize(.small)
                }

                Button(action: { recheck() }, label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise")
                            .font(.burin(BurinFontSize.label))
                        Text("Re-check")
                            .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    }
                })
                .buttonStyle(.burinPrimary)
                .disabled(isChecking)
            }
        }
        .frame(width: 480, height: 400)
        .onAppear { recheck() }
    }

    private func prereqRow(_ prereq: SkillPrerequisite) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusColor(for: prereq))
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(prereq.name)
                        .font(.burin(BurinFontSize.body, weight: .medium))
                        .foregroundColor(colors.panelForeground)
                    if prereq.optional {
                        Text("(optional)")
                            .font(.burin(BurinFontSize.caption))
                            .foregroundColor(colors.editorLineNumber.opacity(0.6))
                    }
                }
                if let hint = prereq.installHint {
                    Text(hint)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(colors.editorLineNumber)
                }
            }

            Spacer()

            if let status = checkResults[prereq.name] {
                if case .notFound = status, let cmd = prereq.installCommand {
                    Button("Install") { installTool(cmd, name: prereq.name) }
                        .font(.burin(BurinFontSize.label))
                        .buttonStyle(.burinStandard)
                        .controlSize(.small)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func statusColor(for prereq: SkillPrerequisite) -> Color {
        guard let status = checkResults[prereq.name] else { return BurinColors.textMuted }
        switch status {
        case .found: return BurinColors.success
        case .notFound: return prereq.optional ? BurinColors.warning : BurinColors.danger
        // Nothing was measured, so neither green nor red is honest here.
        case .neverAnswered: return BurinColors.textMuted
        case .versionMismatch: return BurinColors.warning
        }
    }

    private func recheck() {
        isChecking = true
        Task {
            let scanner = EnvironmentScanner.shared
            await scanner.scanAll()
            var results: [String: ToolStatus] = [:]
            for prereq in prerequisites {
                if let tool = scanner.tools.first(where: {
                    $0.displayName.lowercased() == prereq.name.lowercased()
                }) {
                    results[prereq.name] = tool.status
                } else {
                    results[prereq.name] = .notFound
                }
            }
            await MainActor.run {
                checkResults = results
                isChecking = false
            }
        }
    }

    private func installTool(_ command: String, name: String) {
        Task {
            await EnvironmentScanner.shared.install(toolId: name.lowercased())
            recheck()
        }
    }
}

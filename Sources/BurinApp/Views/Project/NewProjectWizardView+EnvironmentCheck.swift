//
//  NewProjectWizardView+EnvironmentCheck.swift
//  burin
//
//  Environment check and project creation (Step 3) for the new project wizard.
//

import SwiftUI
import BurinCore
import LSPClient

extension NewProjectWizardView {

    // MARK: - Environment Check (Step 3)

    var environmentCheckView: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Selected skill summary
                    if let skill = selectedSkill {
                        skillSummary(skill: skill)
                        Divider()
                        prerequisitesList(skill: skill)
                    }

                    Divider()

                    // Project summary
                    projectSummary

                    Divider()

                    // Cost estimate
                    costEstimate
                }
                .padding(20)
            }

            Divider()

            // Create button
            createButton
        }
    }

    // MARK: - Skill Summary

    private func skillSummary(skill: BurinSkill) -> some View {
        HStack(spacing: 12) {
            Image(systemName: skill.icon)
                .font(.system(size: 18))
                .foregroundColor(BurinColors.accent)
                .frame(width: 32, height: 32)
                .background(BurinColors.accentMuted)
                .continuousCornerRadius(BurinCornerRadius.md)

            VStack(alignment: .leading, spacing: 2) {
                Text(skill.name)
                    .font(.burin(BurinFontSize.subheadline, weight: .semibold))
                    .foregroundColor(colors.panelForeground)
                Text("~\(skill.estimatedMinutes) min")
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(colors.editorLineNumber)
            }

            Spacer()
        }
    }

    // MARK: - Prerequisites

    private func prerequisitesList(skill: BurinSkill) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Prerequisites")
                .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                .foregroundColor(colors.panelForeground)

            if skill.prerequisites.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.burin(BurinFontSize.bodyLarge))
                        .foregroundColor(.green)
                    Text("No special prerequisites")
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(colors.editorLineNumber)
                }
            } else {
                ForEach(skill.prerequisites, id: \.name) { prereq in
                    prerequisiteRow(prereq)
                }
            }
        }
    }

    private func prerequisiteRow(_ prereq: SkillPrerequisite) -> some View {
        HStack(spacing: 8) {
            Image(systemName: prereqIcon(prereq))
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(prereqColor(prereq))
                .frame(width: 16)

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

            if let installCmd = prereq.installCommand {
                Button("Install") {
                    installPrerequisite(installCmd)
                }
                .font(.burin(BurinFontSize.label))
                .buttonStyle(.burinStandard)
                .controlSize(.small)
            }
        }
    }

    private func prereqIcon(_ prereq: SkillPrerequisite) -> String {
        // Check against the environment scanner for installed tools
        let scanner = EnvironmentScanner.shared
        if let tool = scanner.tools.first(where: {
            $0.displayName.lowercased() == prereq.name.lowercased()
        }) {
            switch tool.status {
            case .found: return "checkmark.circle.fill"
            case .notFound: return "xmark.circle.fill"
            case .neverAnswered: return "questionmark.circle"
            case .versionMismatch: return "exclamationmark.triangle.fill"
            }
        }
        return "questionmark.circle"
    }

    private func prereqColor(_ prereq: SkillPrerequisite) -> Color {
        let scanner = EnvironmentScanner.shared
        if let tool = scanner.tools.first(where: {
            $0.displayName.lowercased() == prereq.name.lowercased()
        }) {
            switch tool.status {
            case .found: return .green
            case .notFound: return prereq.optional ? .yellow : .red
            case .neverAnswered: return .gray
            case .versionMismatch: return .orange
            }
        }
        return .gray
    }

    private func installPrerequisite(_ command: String) {
        Task {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ShellPathResolver.preferredShell())
            process.arguments = ["-l", "-c", command]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? ChildProcessLaunch.launch(process)
            process.waitUntilExit()
            await scanner.scanAll()
        }
    }

    // MARK: - Project Summary

    private var projectSummary: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Project details")
                .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                .foregroundColor(colors.panelForeground)

            summaryRow(String(localized: "Name:"), value: projectName)
            summaryRow(String(localized: "Path:"), value: "\(parentDirectory)/\(projectName)")

            if !customization.trimmingCharacters(in: .whitespaces).isEmpty {
                summaryRow(String(localized: "Customization:"), value: customization)
            }

            let infraItems = infraSummary
            if !infraItems.isEmpty {
                summaryRow(String(localized: "Infrastructure:"), value: infraItems.joined(separator: ", "))
            }
        }
    }

    private func summaryRow(_ label: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.burin(BurinFontSize.body, weight: .medium))
                .foregroundColor(colors.editorLineNumber)
                .frame(width: 100, alignment: .trailing)
            Text(value)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(colors.panelForeground)
                .lineLimit(2)
        }
    }

    private var infraSummary: [String] {
        var items: [String] = []
        if addDocker { items.append("Docker") }
        if addKubernetes { items.append("Kubernetes") }
        if useVersionManager { items.append("Version manager") }
        if addCICD { items.append("CI/CD") }
        return items
    }

    // MARK: - Cost Estimate

    private var costEstimate: some View {
        HStack(spacing: 6) {
            Image(systemName: "dollarsign.circle")
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(BurinColors.reasoning.opacity(0.7))
            Text("Estimated cost: ~\(estimatedTokens) tokens")
                .font(.burin(BurinFontSize.body))
                .foregroundColor(colors.editorLineNumber)
            Spacer()
        }
    }

    private var estimatedTokens: String {
        let minutes = selectedSkill?.estimatedMinutes ?? 1
        let tokens = 2000 + minutes * 500 + (customization.isEmpty ? 0 : 1500)
        if tokens >= 1000 {
            return "\(tokens / 1000)k"
        }
        return "\(tokens)"
    }

    // MARK: - Create Button

    private var createButton: some View {
        HStack {
            if isCreating {
                ProgressView()
                    .controlSize(.small)
                    .padding(.trailing, 4)
                Text(creationProgress)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(colors.editorLineNumber)
                    .lineLimit(1)
            }

            Spacer()

            Button {
                createProject()
            } label: {
                HStack(spacing: 6) {
                    if isCreating {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "hammer")
                            .font(.burin(BurinFontSize.bodyLarge))
                    }
                    Text(isCreating ? "Creating..." : "Create project")
                        .font(.burin(BurinFontSize.subheadline, weight: .medium))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .buttonStyle(.burinPrimary)
            .disabled(isCreating)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    // MARK: - Create Action

    private func createProject() {
        guard let skill = selectedSkill else { return }
        let name = projectName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }

        isCreating = true
        creationError = nil

        let parentDirectory = self.parentDirectory

        Task {
            do {
                let request = ProjectScaffolder.ScaffoldRequest(
                    skill: skill,
                    projectName: name,
                    parentDirectory: parentDirectory
                )
                let result = try await ProjectScaffolder.scaffold(request) { progress in
                    Task { @MainActor in
                        creationProgress = progress
                    }
                }
                await MainActor.run {
                    isCreating = false
                    if result.success {
                        onComplete(result.projectPath)
                        dismiss()
                    } else {
                        creationError = "Scaffolding completed with errors."
                    }
                }
            } catch {
                await MainActor.run {
                    isCreating = false
                    creationError = error.localizedDescription
                }
            }
        }
    }
}

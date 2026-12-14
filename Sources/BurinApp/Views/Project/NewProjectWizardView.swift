//
//  NewProjectWizardView.swift
//  burin
//
//  3-step modal wizard for creating new projects from skill templates.
//

import SwiftUI
import BurinCore

struct NewProjectWizardView: View {
    let colors: ThemeColors
    let onComplete: (String) -> Void
    @Environment(\.dismiss) var dismiss

    @State var step: WizardStep = .selectType
    @State var selectedSkill: BurinSkill?
    @State var projectName = ""
    @State var parentDirectory = NewProjectFolder.defaultParentDirectory
    @State var customization = ""
    @State var addDocker = false
    @State var addKubernetes = false
    @State var useVersionManager = false
    @State var addCICD = false
    @State var isCreating = false
    @State var creationProgress = ""
    @State var creationError: String?
    @State var searchText = ""
    @State var selectedCategory: SkillCategory?
    @StateObject var scanner = EnvironmentScanner.shared

    enum WizardStep: Int, CaseIterable {
        case selectType = 0
        case configure = 1
        case environmentCheck = 2

        var title: String {
            switch self {
            case .selectType: return String(localized: "Choose template")
            case .configure: return String(localized: "Configure")
            case .environmentCheck: return String(localized: "Review & create")
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            stepIndicator
            Divider()
            stepContent
                .fillFrame()
            footer
        }
        .frame(width: 680, height: 560)
        .background(colors.editorBackground)
    }

    // MARK: - Header

    private var header: some View {
        HStack {
            Image(systemName: "plus.rectangle.on.folder")
                .font(.burin(BurinFontSize.title))
                .foregroundColor(BurinColors.accent)
            Text("New project")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(colors.panelForeground)
            Spacer()
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.burin(BurinFontSize.bodyLarge))
                    .foregroundColor(colors.editorLineNumber)
            }
            .buttonStyle(.plain)
            .plainButtonHover()
        }
        .padding(.horizontal, BurinSpacing.xl)
        .padding(.vertical, BurinSpacing.md)
    }

    // MARK: - Step Indicator

    private var stepIndicator: some View {
        HStack(spacing: 0) {
            ForEach(WizardStep.allCases, id: \.rawValue) { s in
                HStack(spacing: 6) {
                    Circle()
                        .fill(stepCircleColor(for: s))
                        .frame(width: 8, height: 8)
                    Text(s.title)
                        .font(.burin(BurinFontSize.body, weight: s == step ? .semibold : .regular))
                        .foregroundColor(s == step ? colors.panelForeground : colors.editorLineNumber)
                }
                .padding(.horizontal, 12)

                if s.rawValue < WizardStep.allCases.count - 1 {
                    Rectangle()
                        .fill(colors.editorLineNumber.opacity(0.2))
                        .frame(height: 1)
                        .frame(maxWidth: 40)
                }
            }
        }
        .padding(.vertical, 10)
    }

    private func stepCircleColor(for s: WizardStep) -> Color {
        if s.rawValue < step.rawValue { return .green }
        if s == step { return BurinColors.accent }
        return colors.editorLineNumber.opacity(0.3)
    }

    // MARK: - Step Content

    @ViewBuilder
    private var stepContent: some View {
        switch step {
        case .selectType:
            typeSelectionView
        case .configure:
            configureView
        case .environmentCheck:
            environmentCheckView
        }
    }

    // MARK: - Configure (Step 2)

    private var configureView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Project name
                VStack(alignment: .leading, spacing: 6) {
                    Text("Project name")
                        .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                        .foregroundColor(colors.panelForeground)
                    TextField("my-awesome-project", text: $projectName)
                        .textFieldStyle(.burin)
                        .font(.burin(BurinFontSize.subheadline))
                }

                // Parent directory
                VStack(alignment: .leading, spacing: 6) {
                    Text("Location")
                        .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                        .foregroundColor(colors.panelForeground)
                    HStack(spacing: 8) {
                        Text(parentDirectory)
                            .font(.burin(BurinFontSize.bodyLarge))
                            .foregroundColor(colors.editorLineNumber)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("Choose...") {
                            chooseFolderDialog()
                        }
                        .font(.burin(BurinFontSize.bodyLarge))
                    }
                }

                Divider()

                // Customize with AI
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "sparkles")
                            .font(.burin(BurinFontSize.bodyLarge))
                            .foregroundColor(BurinColors.accent.opacity(0.8))
                        Text("Customize with AI (optional)")
                            .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                            .foregroundColor(colors.panelForeground)
                    }
                    TextEditor(text: $customization)
                        .font(.burin(BurinFontSize.bodyLarge))
                        .frame(height: 60)
                        .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(BurinColors.accentOverlay, lineWidth: 1)
                        )
                        .continuousCornerRadius(BurinCornerRadius.md)
                    Text("Describe extra requirements — the agent will incorporate them during scaffolding.")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(colors.editorLineNumber)
                }

                Divider()

                // Infrastructure options
                VStack(alignment: .leading, spacing: 10) {
                    Text("Infrastructure")
                        .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                        .foregroundColor(colors.panelForeground)

                    infraToggle(
                        String(localized: "Add Dockerfile"),
                        isOn: $addDocker,
                        tooltip: "Generates a multi-stage Dockerfile for the project."
                    )
                    infraToggle(
                        String(localized: "Add Kubernetes manifests"),
                        isOn: $addKubernetes,
                        tooltip: "Generates deployment, service, and ingress YAML files."
                    )
                    infraToggle(
                        String(localized: "Use version manager config"),
                        isOn: $useVersionManager,
                        tooltip: "Creates .tool-versions / .nvmrc / .python-version as appropriate."
                    )
                    infraToggle(
                        String(localized: "Add CI/CD pipeline"),
                        isOn: $addCICD,
                        tooltip: "Generates a GitHub Actions workflow for build, test, and deploy."
                    )
                }
            }
            .padding(20)
        }
    }

    private func infraToggle(_ label: String, isOn: Binding<Bool>, tooltip: String) -> some View {
        HStack(spacing: 8) {
            Toggle(isOn: isOn) {
                Text(label)
                    .font(.burin(BurinFontSize.bodyLarge))
            }
            .toggleStyle(.burinSwitch)
            .controlSize(.small)

            HelpTooltipView(
                shortText: tooltip,
                longText: nil,
                whenToUse: nil,
                docsURL: nil
            )

            Spacer()
        }
    }

    private func chooseFolderDialog() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.directoryURL = URL(fileURLWithPath: parentDirectory)
        if panel.runModal() == .OK, let url = panel.url {
            parentDirectory = url.path
        }
    }

    // MARK: - Footer

    private var footer: some View {
        BurinSheetFooter(horizontalPadding: 20) {
            if step != .selectType {
                Button("Back") {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        step = WizardStep(rawValue: step.rawValue - 1) ?? .selectType
                    }
                }
                .buttonStyle(.burinStandard)
            }
        } trailing: {
            if let error = creationError {
                Text(error)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.red)
                    .lineLimit(2)
                    .frame(maxWidth: 300, alignment: .trailing)
            }

            if step == .selectType {
                Button("Next") {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        step = .configure
                    }
                }
                .buttonStyle(.burinPrimary)
                .disabled(selectedSkill == nil)
            } else if step == .configure {
                Button("Next") {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        step = .environmentCheck
                    }
                }
                .buttonStyle(.burinPrimary)
                .disabled(projectName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }
}

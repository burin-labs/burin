//
//  LLMPanelView+Testbench.swift
//  burin
//
//  Agent run controls for live, mock, and tape-backed replay execution.
//

import AppKit
import SwiftUI

private struct TestbenchModeChip: View {
    let mode: TestbenchAgentRunMode
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: mode.systemImage)
                    .font(.burin(BurinFontSize.caption, weight: .medium))
                Text(mode.label)
                    .font(AgentTypography.font(10, weight: .semibold, minimum: 9))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundColor(isSelected ? BurinColors.accent : .secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .background(isSelected ? BurinColors.accent.opacity(0.1) : Color.clear)
            .continuousCornerRadius(BurinCornerRadius.sm)
        }
        .buttonStyle(.plain)
        .plainButtonHover()
        .help(mode.help)
        .accessibilityLabel(mode.label)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct TestbenchInputPathRow: View {
    let label: String
    @Binding var path: String
    let accessibilityID: String
    let chooseAction: () -> Void
    @State private var isEditingPath = false
    @State private var draftPath = ""
    @FocusState private var isPathFocused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Text(label)
                .font(AgentTypography.font(10, weight: .medium, minimum: 9))
                .foregroundColor(.secondary)
                .fixedSize()
            if isEditingPath {
                TextField(label, text: $draftPath)
                    .textFieldStyle(.burin)
                    .font(AgentTypography.font(10, weight: .regular, minimum: 9))
                    .onSubmit(commitEditedPath)
                    .onExitCommand { isEditingPath = false }
                    .focused($isPathFocused)
                    .accessibilityIdentifier(accessibilityID)
            } else {
                Text(path.isEmpty ? L10n.EmptyState.noFileSelected : URL(fileURLWithPath: path).lastPathComponent)
                    .font(AgentTypography.font(10, weight: .regular, minimum: 9))
                    .foregroundColor(path.isEmpty ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(path.isEmpty ? label : path)
                    .accessibilityIdentifier(accessibilityID)
                    .accessibilityValue(path.isEmpty ? L10n.EmptyState.noFileSelected : path)
            }
            Button(action: {
                if isEditingPath {
                    commitEditedPath()
                } else {
                    draftPath = path
                    isEditingPath = true
                    isPathFocused = true
                }
            }, label: {
                Image(systemName: isEditingPath ? "checkmark" : "pencil")
                    .font(.burin(BurinFontSize.caption))
                    .frame(width: 18)
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .help(isEditingPath ? "Finish editing path" : "Edit path")
            .accessibilityLabel(isEditingPath ? "Finish editing path" : "Edit path")
            Button(action: {
                isEditingPath = false
                isPathFocused = false
                chooseAction()
            }, label: {
                Image(systemName: "folder")
                    .font(.burin(BurinFontSize.body))
                    .frame(width: 18)
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .help("Choose \(label.lowercased())")
            .accessibilityLabel("Choose \(label.lowercased())")
        }
    }

    private func commitEditedPath() {
        path = draftPath
        isEditingPath = false
        isPathFocused = false
    }
}

extension LLMPanelView {
    /// The testbench is a developer feature (deterministic mock/replay agent
    /// runs). Surface it only when opted in, or when a non-live mode is active
    /// so a mocked run is never invisible.
    var showsTestbenchRunModeBar: Bool {
        showAgentTestbench || testbenchRunSettings.settings.mode != .live
    }

    /// Personas are an advanced feature most new users don't need. Surface the
    /// inline picker only when opted in.
    var showsPersonasSection: Bool {
        showPersonas
    }

    /// Collapsible personas picker shown in agent mode. Lives here (an
    /// extension) rather than inline in `panelBody` to keep the main view
    /// struct under SwiftLint's body-length limit.
    @ViewBuilder
    var personasSection: some View {
        if showsPersonasSection {
            VStack(alignment: .leading, spacing: 8) {
                Button(action: { withAnimation(.easeInOut(duration: 0.18)) { isPersonasExpanded.toggle() } }, label: {
                    HStack(spacing: 6) {
                        Image(systemName: isPersonasExpanded ? "chevron.down" : "chevron.right")
                            .font(AgentTypography.font(9, weight: .semibold, minimum: 8))
                            .foregroundColor(.secondary)
                            .frame(width: 10)
                        Text(L10n.Personas.title)
                            .font(AgentTypography.font(11, weight: .semibold, minimum: 10))
                            .foregroundColor(.secondary)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .help(L10n.Personas.disclosureHelp)
                .accessibilityLabel(isPersonasExpanded ? L10n.Personas.collapse : L10n.Personas.expand)

                if isPersonasExpanded {
                    VStack(alignment: .leading, spacing: 8) {
                        PersonaManifestPickerRow(
                            manifests: conversation.availablePersonas,
                            compact: true
                        ) { manifest in
                            if !conversation.entries.isEmpty {
                                newChat()
                            }
                            conversation.invokePersona(manifest)
                        }
                        Button(action: { showPersonaManager = true }, label: {
                            Label(L10n.Personas.manage, systemImage: "person.crop.square.badge.gearshape")
                                .font(AgentTypography.font(10, weight: .medium, minimum: 9))
                        })
                        .buttonStyle(.plain)
                        .foregroundColor(BurinColors.accent)
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, isPersonasExpanded ? 12 : 8)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.18))
        }
    }

    @ViewBuilder
    var testbenchRunModeBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 2) {
                    ForEach(TestbenchAgentRunMode.allCases) { mode in
                        TestbenchModeChip(
                            mode: mode,
                            isSelected: testbenchRunSettings.settings.mode == mode,
                            action: {
                                testbenchRunSettings.setMode(mode)
                                let root = conversation.projectRoot
                                Task {
                                    await sessionReadiness.refresh(
                                        projectRoot: root.isEmpty ? nil : root,
                                        modelSource: mode.modelSource
                                    )
                                }
                            }
                        )
                    }
                }
                .padding(2)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
                .continuousCornerRadius(BurinCornerRadius.md)
                .accessibilityIdentifier("testbench.run.modePicker")
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Agent run mode")

                switch testbenchRunSettings.settings.mode {
                case .live:
                    EmptyView()
                case .mock:
                    TestbenchInputPathRow(
                        label: String(localized: "Mock fixture"),
                        path: Binding(
                            get: { testbenchRunSettings.settings.mockFixturePath },
                            set: { testbenchRunSettings.setMockFixturePath($0) }
                        ),
                        accessibilityID: "testbench.run.fixturePath",
                        chooseAction: { chooseTestbenchInput(mode: .mock) }
                    )
                case .replay:
                    TestbenchInputPathRow(
                        label: String(localized: "Replay tape"),
                        path: Binding(
                            get: { testbenchRunSettings.settings.replayTapePath },
                            set: { testbenchRunSettings.setReplayTapePath($0) }
                        ),
                        accessibilityID: "testbench.run.tapePath",
                        chooseAction: { chooseTestbenchInput(mode: .replay) }
                    )
                }
            }

            if let error = testbenchRunSettings.lastRuntimeError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(AgentTypography.font(10, weight: .medium, minimum: 9))
                    .foregroundColor(.orange)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.16))
        .borderBottom()
    }

    private func chooseTestbenchInput(mode: TestbenchAgentRunMode) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.directoryURL = conversation.projectRoot.isEmpty ? nil : URL(fileURLWithPath: conversation.projectRoot)
        switch mode {
        case .live:
            return
        case .mock:
            panel.title = String(localized: "Choose Mock Fixture")
        case .replay:
            panel.title = String(localized: "Choose Replay Tape")
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        switch mode {
        case .live:
            return
        case .mock:
            testbenchRunSettings.setMockFixturePath(url.path)
        case .replay:
            testbenchRunSettings.setReplayTapePath(url.path)
        }
    }
}

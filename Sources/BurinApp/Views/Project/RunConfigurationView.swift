//
//  RunConfigurationView.swift
//  burin
//
//  Run configuration dropdown for the tab bar and configuration editor sheet.
//

import SwiftUI

// MARK: - Tab bar dropdown

struct RunConfigDropdown: View {
    @ObservedObject var configManager: RunConfigurationManager
    /// What Run starts for the file on screen.
    var runnableConfig: RunConfiguration?
    var syncStatus: WorktreeSyncProgress?
    private static let spacing: CGFloat = 4
    /// Without the text that says there is no configuration.
    var isCompact = false
    /// Gets the room that text takes.
    var onTextWidth: (CGFloat) -> Void = { _ in }
    var onRun: (RunConfiguration) -> Void
    var onEditConfigurations: () -> Void

    private var isRunDisabled: Bool {
        runnableConfig == nil || syncStatus?.isBlocking == true
    }

    var body: some View {
        let _: Void = BodyCounts.note(Self.self)
        HStack(spacing: 4) {
            // Run button
            Button(action: { runSelected() }, label: {
                Image(systemName: "play.fill")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.green)
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .help(runHelpText)
            .accessibilityLabel(L10n.RunConfigurations.runSelected)
            .accessibilityHint("Run the currently selected configuration")
            .disabled(isRunDisabled)

            if let syncStatus, syncStatus.isBlocking {
                ProgressView(value: syncStatus.fractionComplete)
                    .frame(width: 36)
                    .help(syncStatus.message)
            }

            // Config picker
            Menu {
                RunConfigMenuEntries(configManager: configManager, currentId: runnableConfig?.id)

                Divider()

                Button(L10n.RunConfigurations.editConfigurations) {
                    onEditConfigurations()
                }
            } label: {
                HStack(spacing: Self.spacing) {
                    if let config = runnableConfig {
                        Text(config.name)
                            .font(.burin(BurinFontSize.label))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 160, alignment: .leading)
                    } else if !isCompact {
                        Text(L10n.RunConfigurations.noConfig)
                            .font(.burin(BurinFontSize.label))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: true, vertical: false)
                            .onGeometryChange(for: CGFloat.self, of: \.size.width) { onTextWidth($0 + Self.spacing) }
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 7))
                        .foregroundColor(.secondary)
                }
            }
            .chromeIconMenu()
            .help(runnableConfig?.name ?? L10n.RunConfigurations.noConfig)
            .accessibilityLabel("Run configuration menu")
            .accessibilityHint("Choose which run configuration is active")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
        .continuousCornerRadius(BurinCornerRadius.base)
    }

    private func runSelected() {
        guard let config = runnableConfig else { return }
        onRun(config)
    }

    private var runHelpText: String {
        if let syncStatus, syncStatus.isBlocking {
            return syncStatus.message
        }
        guard let config = runnableConfig else { return L10n.RunConfigurations.runSelected }
        return "\(L10n.RunConfigurations.runSelected): \(config.name)"
    }
}

/// The configurations to choose from, with macOS's own checkmark on the one
/// the bar names.
struct RunConfigMenuEntries: View {
    @ObservedObject var configManager: RunConfigurationManager
    var currentId: UUID?

    var body: some View {
        if configManager.configurations.isEmpty {
            Text(L10n.RunConfigurations.noConfigurations)
        } else {
            // A picker, because the app's own checkbox style would replace a
            // toggle's system mark.
            Picker(L10n.RunConfigurations.title, selection: Binding(
                get: { currentId },
                set: { if let id = $0 { configManager.selectConfiguration(id: id) } }
            )) {
                ForEach(configManager.configurations) { config in
                    Text(config.name).tag(UUID?.some(config.id))
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
    }
}

// MARK: - Configuration editor

struct RunConfigEditorView: View {
    @ObservedObject var configManager: RunConfigurationManager
    @Environment(\.dismiss) var dismiss

    @State private var selectedId: UUID?
    @State private var editName = ""
    @State private var editCommand = ""
    @State private var editArguments = ""
    @State private var editWorkingDir = ""
    @State private var editType: RunConfigType = .run
    @State private var editEnvText = ""

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text(L10n.RunConfigurations.title)
                    .font(.burin(BurinFontSize.headline, weight: .semibold))
                Spacer()
                                Button(action: { dismiss() }, label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.burin(BurinFontSize.title))
                        .foregroundColor(.gray)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .accessibilityLabel(L10n.RunConfigurations.close)
                .accessibilityHint("Close run configuration editor")
            }
            .padding()

            Divider()

            HStack(spacing: 0) {
                // List
                VStack(spacing: 0) {
                    List(configManager.configurations, selection: $selectedId) { config in
                        HStack(spacing: 8) {
                            Image(systemName: config.type.icon)
                                .font(.burin(BurinFontSize.label))
                                .foregroundColor(colorForType(config.type))
                            VStack(alignment: .leading, spacing: 1) {
                                Text(config.name)
                                    .font(.burin(BurinFontSize.body, weight: .medium))
                                if config.isAutoDetected {
                                    Text(L10n.RunConfigurations.autoDetected)
                                        .font(.burin(BurinFontSize.micro))
                                        .foregroundColor(.gray)
                                }
                            }
                        }
                        .tag(config.id)
                    }
                    .listStyle(.sidebar)

                    HStack(spacing: 4) {
                        Button(action: addConfig) {
                            Image(systemName: "plus")
                                .font(.burin(BurinFontSize.body))
                        }
                        .buttonStyle(.plain)
                        .plainButtonHover()
                        .accessibilityLabel(L10n.RunConfigurations.add)
                        .accessibilityHint("Add a new run configuration")

                        Button(action: removeSelected) {
                            Image(systemName: "minus")
                                .font(.burin(BurinFontSize.body))
                        }
                        .buttonStyle(.plain)
                        .plainButtonHover()
                        .accessibilityLabel(L10n.RunConfigurations.remove)
                        .accessibilityHint("Remove the selected run configuration")
                        .disabled(selectedId == nil)

                        Spacer()
                    }
                    .padding(8)
                }
                .frame(width: 200)

                Divider()

                // Detail editor
                if let id = selectedId, let config = configManager.configurations.first(where: { $0.id == id }) {
                    configDetailView(config)
                } else {
                    VStack {
                        Spacer()
                        Text(L10n.RunConfigurations.selectConfiguration)
                            .font(.burin(BurinFontSize.bodyLarge))
                            .foregroundColor(.secondary)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .frame(width: 600, height: 420)
        .onChange(of: selectedId) { _, newId in
            if let id = newId, let config = configManager.configurations.first(where: { $0.id == id }) {
                loadConfig(config)
            }
        }
    }

    private func configDetailView(_ config: RunConfiguration) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                configNameField
                configTypeField
                configCommandField
                configArgumentsField
                configWorkingDirField
                configEnvVarsField
            }
            .padding()
        }
        .frame(maxWidth: .infinity)
    }

    private var configNameField: some View {
        HStack {
            Text(L10n.RunConfigurations.name).font(.burin(BurinFontSize.body, weight: .medium)).frame(width: 100, alignment: .leading)
            TextField(L10n.RunConfigurations.namePlaceholder, text: $editName)
                .textFieldStyle(.burin).font(.burin(BurinFontSize.body))
                .onChange(of: editName) { _, val in updateField { $0.name = val } }
        }
    }

    private var configTypeField: some View {
        HStack {
            Text(L10n.RunConfigurations.type).font(.burin(BurinFontSize.body, weight: .medium)).frame(width: 100, alignment: .leading)
            Picker("", selection: $editType) {
                ForEach(RunConfigType.allCases, id: \.self) { t in
                    HStack { Image(systemName: t.icon); Text(t.rawValue) }.tag(t)
                }
            }
            .pickerStyle(.segmented).frame(width: 200)
            .onChange(of: editType) { _, val in updateField { $0.type = val } }
            Spacer()
        }
    }

    private var configCommandField: some View {
        HStack(alignment: .top) {
            Text(L10n.RunConfigurations.command).font(.burin(BurinFontSize.body, weight: .medium)).frame(width: 100, alignment: .leading)
            TextField(L10n.RunConfigurations.commandPlaceholder, text: $editCommand)
                .textFieldStyle(.burin).font(.burin(BurinFontSize.body, design: .monospaced))
                .onChange(of: editCommand) { _, val in updateField { $0.command = val } }
        }
    }

    private var configArgumentsField: some View {
        HStack {
            Text(L10n.RunConfigurations.arguments).font(.burin(BurinFontSize.body, weight: .medium)).frame(width: 100, alignment: .leading)
            TextField(L10n.RunConfigurations.argumentsPlaceholder, text: $editArguments)
                .textFieldStyle(.burin).font(.burin(BurinFontSize.body, design: .monospaced))
                .onChange(of: editArguments) { _, val in updateField { $0.arguments = val } }
        }
    }

    private var configWorkingDirField: some View {
        HStack {
            Text(L10n.RunConfigurations.workingDirectory).font(.burin(BurinFontSize.body, weight: .medium)).frame(width: 100, alignment: .leading)
            TextField(L10n.RunConfigurations.workingDirectoryPlaceholder, text: $editWorkingDir)
                .textFieldStyle(.burin).font(.burin(BurinFontSize.body))
                .onChange(of: editWorkingDir) { _, val in updateField { $0.workingDirectory = val } }
        }
    }

    private var configEnvVarsField: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.RunConfigurations.environmentVariables)
                .font(.burin(BurinFontSize.body, weight: .medium))
            TextEditor(text: $editEnvText)
                .font(.burin(BurinFontSize.body, design: .monospaced))
                .frame(height: 80)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
                .continuousCornerRadius(BurinCornerRadius.sm)
                .onChange(of: editEnvText) { _, val in
                    let env = parseEnvText(val)
                    updateField { $0.environmentVariables = env }
                }
        }
    }

    private func loadConfig(_ config: RunConfiguration) {
        editName = config.name
        editCommand = config.command
        editArguments = config.arguments
        editWorkingDir = config.workingDirectory
        editType = config.type
        editEnvText = config.environmentVariables
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "\n")
    }

    private func updateField(_ update: (inout RunConfiguration) -> Void) {
        guard let id = selectedId,
              var config = configManager.configurations.first(where: { $0.id == id }) else { return }
        update(&config)
        configManager.updateConfiguration(config)
    }

    private func addConfig() {
        let config = RunConfiguration(name: "New configuration", command: "")
        configManager.addConfiguration(config)
        selectedId = config.id
    }

    private func removeSelected() {
        guard let id = selectedId else { return }
        configManager.removeConfiguration(id: id)
        selectedId = configManager.configurations.first?.id
    }

    private func parseEnvText(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, let eqIdx = trimmed.firstIndex(of: "=") else { continue }
            let key = String(trimmed[trimmed.startIndex..<eqIdx])
            let value = String(trimmed[trimmed.index(after: eqIdx)...])
            if !key.isEmpty {
                result[key] = value
            }
        }
        return result
    }

    private func colorForType(_ type: RunConfigType) -> Color {
        switch type {
        case .run: return .green
        case .debug: return .orange
        case .test: return BurinColors.info
        }
    }
}

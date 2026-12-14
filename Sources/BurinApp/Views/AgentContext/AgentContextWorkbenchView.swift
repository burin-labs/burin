//
//  AgentContextWorkbenchView.swift
//  burin
//
//  One sheet for durable context: memories, AGENTS.md, output styles, and
//  prompt assembly inspection.
//

import SwiftUI
import BurinCore

struct AgentContextWorkbenchView: View {
    @Environment(\.dismiss) private var dismiss

    let projectRoot: String
    let onAnalyzeNow: (() -> Void)?
    let onRetryGaps: (() -> Void)?

    @State private var tab: ContextWorkbenchTab = .memories
    @State private var status: String?

    @State private var rulesFiles: [String] = []
    @State private var selectedRulesPath: String?
    @State private var rulesText = ""

    @State private var outputStyles: [AgentOutputStyleRecord] = []
    @State private var activeOutputStyleID: String?
    @State private var selectedOutputStyleID: String?
    @State private var outputStyleName = ""
    @State private var outputStyleText = ""
    @State private var outputStyleScope: AgentOutputStyleScope = .project

    private let outputStyleStore = AgentOutputStyleStore()

    init(
        projectRoot: String,
        onAnalyzeNow: (() -> Void)? = nil,
        onRetryGaps: (() -> Void)? = nil
    ) {
        self.projectRoot = projectRoot
        self.onAnalyzeNow = onAnalyzeNow
        self.onRetryGaps = onRetryGaps
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("", selection: $tab) {
                    ForEach(ContextWorkbenchTab.allCases, id: \.self) { item in
                        Label(item.title, systemImage: item.icon).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding()

                Divider()

                Group {
                    switch tab {
                    case .memories:
                        memoriesView
                    case .learning:
                        learningView
                    case .directoryContext:
                        directoryContextView
                    case .library:
                        libraryView
                    case .hypotheses:
                        hypothesesView
                    case .rules:
                        rulesView
                    case .outputStyles:
                        outputStylesView
                    case .inspector:
                        contextInspectorView
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .navigationTitle("Agent Context")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Reload") {
                        reloadAll()
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let status {
                    Text(status)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                        .background(.bar)
                }
            }
            .frame(minWidth: 920, minHeight: 680)
        }
        .onAppear(perform: reloadAll)
    }

    private var memoriesView: some View {
        MemoriesReviewQueueView(projectRoot: projectRoot, statusMessage: $status)
    }

    private var learningView: some View {
        PatternLearningReviewQueueView(projectRoot: projectRoot, statusMessage: $status)
    }

    private var directoryContextView: some View {
        DirectoryContextReviewQueueView(projectRoot: projectRoot, statusMessage: $status)
    }

    private var libraryView: some View {
        PromptLibrarianReviewQueueView(projectRoot: projectRoot, statusMessage: $status)
    }

    private var hypothesesView: some View {
        HumanHypothesesInboxView(projectRoot: projectRoot, statusMessage: $status)
    }

    private var rulesView: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 8) {
                Text("Available guidance")
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                List(selection: $selectedRulesPath) {
                    ForEach(rulesFiles, id: \.self) { path in
                        Label(relativePath(path), systemImage: "doc.text")
                            .tag(path as String?)
                    }
                }
            }
            .frame(minWidth: 260, idealWidth: 300)
            .onChange(of: selectedRulesPath) { _, _ in loadSelectedRulesFile() }

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Button("Create Root AGENTS.md", action: createRootAgentsFile)
                        .buttonStyle(.burinStandard)
                    Spacer()
                    Button("Save", action: saveRulesFile)
                        .buttonStyle(.burinPrimary)
                        .disabled(selectedRulesPath == nil)
                }

                HSplitView {
                    VStack(alignment: .leading) {
                        Text("Editor")
                            .font(.burin(BurinFontSize.label, weight: .semibold))
                        TextEditor(text: $rulesText)
                            .font(.system(.body, design: .monospaced))
                    }
                    VStack(alignment: .leading) {
                        Text("Preview")
                            .font(.burin(BurinFontSize.label, weight: .semibold))
                        ScrollView {
                            Text(rulesPreview)
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                        }
                        .background(BurinColors.sectionBackground)
                        .continuousCornerRadius(BurinCornerRadius.sm)
                    }
                }

                if !rulesValidationMessages.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(rulesValidationMessages, id: \.self) { message in
                            Label(message, systemImage: "exclamationmark.triangle")
                                .font(.burin(BurinFontSize.label))
                                .foregroundColor(.orange)
                        }
                    }
                }
            }
            .padding()
            .frame(minWidth: 600)
        }
    }

    private var outputStylesView: some View {
        HSplitView {
            List(selection: $selectedOutputStyleID) {
                ForEach(outputStyles) { style in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(style.name)
                                .font(.burin(BurinFontSize.body, weight: .medium))
                            if activeOutputStyleID == styleIdentity(style) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(BurinColors.accent)
                            }
                        }
                        Text(style.scope.rawValue.capitalized)
                            .font(.burin(BurinFontSize.label))
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 4)
                    .tag(styleIdentity(style) as String?)
                }
            }
            .frame(minWidth: 280, idealWidth: 320)
            .onChange(of: selectedOutputStyleID) { _, _ in loadSelectedOutputStyle() }

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Picker("Scope", selection: $outputStyleScope) {
                        Text("Project").tag(AgentOutputStyleScope.project)
                        Text("User").tag(AgentOutputStyleScope.user)
                    }
                    .pickerStyle(.segmented)
                    TextField("Name", text: $outputStyleName)
                        .textFieldStyle(.burin)
                    Button("New", action: clearOutputStyleEditor)
                    Button("Delete", role: .destructive, action: deleteOutputStyle)
                        .disabled(selectedOutputStyleID == nil)
                    Button("Use", action: activateOutputStyle)
                        .disabled(selectedOutputStyleID == nil)
                    Button("Save", action: saveOutputStyle)
                        .disabled(outputStyleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                HSplitView {
                    VStack(alignment: .leading) {
                        Text("Style File")
                            .font(.burin(BurinFontSize.label, weight: .semibold))
                        TextEditor(text: $outputStyleText)
                            .font(.system(.body, design: .monospaced))
                    }
                    VStack(alignment: .leading) {
                        Text("Prompt Preview")
                            .font(.burin(BurinFontSize.label, weight: .semibold))
                        ScrollView {
                            Text(outputStylePreview)
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                        }
                        .background(BurinColors.sectionBackground)
                        .continuousCornerRadius(BurinCornerRadius.sm)
                    }
                }
            }
            .padding()
            .frame(minWidth: 600)
        }
    }

    private var contextInspectorView: some View {
        ContextInspectorView(
            projectRoot: projectRoot,
            onAnalyzeNow: onAnalyzeNow,
            onRetryGaps: onRetryGaps
        )
    }

    private var rulesPreview: String {
        let selected = selectedRulesPath.map(relativePath) ?? "AGENTS.md"
        return """
        <agent_instructions source="\(selected)">
        \(rulesText.trimmingCharacters(in: .whitespacesAndNewlines))
        </agent_instructions>
        """
    }

    private var outputStylePreview: String {
        """
        <output_style name="\(outputStyleName.isEmpty ? "Untitled" : outputStyleName)" scope="\(outputStyleScope.rawValue)">
        \(outputStyleText.trimmingCharacters(in: .whitespacesAndNewlines))
        </output_style>
        """
    }

    private var rulesValidationMessages: [String] {
        var messages: [String] = []
        let trimmed = rulesText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            messages.append("Rules file is empty.")
        }
        if rulesText.count > 24_000 {
            messages.append("Rules file is large enough to crowd prompt context.")
        }
        if !trimmed.isEmpty && !trimmed.hasPrefix("#") && !trimmed.hasPrefix("<INSTRUCTIONS>") {
            messages.append("Add a top-level heading or <INSTRUCTIONS> wrapper for clearer parsing.")
        }
        if trimmed.contains("BEGIN RSA PRIVATE KEY") || trimmed.contains("OPENAI_API_KEY=") {
            messages.append("Rules appear to contain secret material.")
        }
        return messages
    }

    private func reloadAll() {
        do {
            outputStyles = try outputStyleStore.listStyles(workspaceRoot: projectRoot)
            activeOutputStyleID = try outputStyleStore.activeStyle(workspaceRoot: projectRoot).map(styleIdentity)
            status = "Loaded context files."
            // Guidance discovery runs in Harn, so it cannot be answered on this
            // synchronous path. Everything above is local store state.
            Task { await loadRulesFiles() }
        } catch {
            status = error.localizedDescription
        }
    }

    private func loadSelectedRulesFile() {
        guard let selectedRulesPath else {
            rulesText = ""
            return
        }
        rulesText = (try? String(contentsOfFile: selectedRulesPath, encoding: .utf8)) ?? ""
    }

    private func createRootAgentsFile() {
        let path = (projectRoot as NSString).appendingPathComponent("AGENTS.md")
        if !FileManager.default.fileExists(atPath: path) {
            try? "# AGENTS.md\n\n## Project Instructions\n\n"
                .write(toFile: path, atomically: true, encoding: .utf8)
        }
        reloadAll()
        selectedRulesPath = path
        loadSelectedRulesFile()
    }

    private func saveRulesFile() {
        guard let selectedRulesPath else { return }
        do {
            try rulesText.write(toFile: selectedRulesPath, atomically: true, encoding: .utf8)
            status = "Saved \(relativePath(selectedRulesPath))."
        } catch {
            status = error.localizedDescription
        }
    }

    private func loadSelectedOutputStyle() {
        guard let selected = outputStyles.first(where: { styleIdentity($0) == selectedOutputStyleID }) else { return }
        outputStyleName = selected.name
        outputStyleText = selected.body
        outputStyleScope = selected.scope
    }

    private func clearOutputStyleEditor() {
        selectedOutputStyleID = nil
        outputStyleName = "Direct"
        outputStyleText = "# Direct\n\nAnswer tersely. Lead with the result, then include only necessary details."
        outputStyleScope = .project
    }

    private func saveOutputStyle() {
        do {
            let id = selectedOutputStyleID?.split(separator: ":", maxSplits: 1).last.map(String.init) ?? outputStyleName
            let previous = outputStyles.first { styleIdentity($0) == selectedOutputStyleID }
            let saved = try outputStyleStore.saveStyle(
                id: id,
                scope: outputStyleScope,
                name: outputStyleName,
                body: outputStyleText,
                workspaceRoot: projectRoot
            )
            if let previous, previous.scope != saved.scope {
                try outputStyleStore.delete(id: previous.id, scope: previous.scope, workspaceRoot: projectRoot)
            }
            selectedOutputStyleID = styleIdentity(saved)
            reloadAll()
            status = "Saved output style."
        } catch {
            status = error.localizedDescription
        }
    }

    private func activateOutputStyle() {
        guard let selected = outputStyles.first(where: { styleIdentity($0) == selectedOutputStyleID }) else { return }
        do {
            try outputStyleStore.setActiveStyle(id: selected.id, scope: selected.scope, workspaceRoot: projectRoot)
            reloadAll()
            status = "Using \(selected.name)."
        } catch {
            status = error.localizedDescription
        }
    }

    private func deleteOutputStyle() {
        guard let selected = outputStyles.first(where: { styleIdentity($0) == selectedOutputStyleID }) else { return }
        do {
            try outputStyleStore.delete(id: selected.id, scope: selected.scope, workspaceRoot: projectRoot)
            clearOutputStyleEditor()
            reloadAll()
            status = "Deleted output style."
        } catch {
            status = error.localizedDescription
        }
    }

    /// The available guidance files, asked of the one owner rather than
    /// recomputed here. A Swift copy of the discovery rules is how this panel
    /// and the model's Project Rules block came to disagree.
    ///
    /// An unanswerable question leaves the previous list and says so, instead
    /// of clearing the panel — an empty list would claim this workspace has no
    /// guidance, which is a different and wrong statement.
    private func loadRulesFiles() async {
        guard let resolution = await HarnWorkspaceGuidanceClient.resolve(
            workspaceRoot: projectRoot
        ) else {
            status = "Could not read the workspace guidance files."
            return
        }
        rulesFiles = resolution.absolutePaths(workspaceRoot: projectRoot)
        if selectedRulesPath == nil {
            selectedRulesPath = rulesFiles.first
            loadSelectedRulesFile()
        }
    }

    private func relativePath(_ path: String) -> String {
        let prefix = projectRoot.hasSuffix("/") ? projectRoot : projectRoot + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }

    private func styleIdentity(_ style: AgentOutputStyleRecord) -> String {
        "\(style.scope.rawValue):\(style.id)"
    }
}

private enum ContextWorkbenchTab: CaseIterable {
    case memories
    case learning
    case directoryContext
    case library
    case hypotheses
    case rules
    case outputStyles
    case inspector

    var title: String {
        switch self {
        case .memories: return String(localized: "Memories")
        case .learning: return String(localized: "Learning")
        case .directoryContext: return String(localized: "Directory Context")
        case .library: return String(localized: "Library")
        case .hypotheses: return String(localized: "Hypotheses")
        case .rules: return String(localized: "AGENTS.md")
        case .outputStyles: return String(localized: "Output Styles")
        case .inspector: return String(localized: "Context Inspector")
        }
    }

    var icon: String {
        switch self {
        case .memories: return "brain.head.profile"
        case .learning: return "sparkles"
        case .directoryContext: return "doc.text.magnifyingglass"
        case .library: return "books.vertical"
        case .hypotheses: return "lightbulb"
        case .rules: return "doc.text.magnifyingglass"
        case .outputStyles: return "text.quote"
        case .inspector: return "list.bullet.rectangle"
        }
    }
}

struct AgentContextWorkbenchObserverModifier: ViewModifier {
    let projectRoot: String?
    @Binding var showAgentContextWorkbench: Bool
    @Binding var showSettings: Bool
    @Binding var openAfterSettings: Bool

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .openAgentContextWorkbench)) { _ in
                // Settings is a sheet on this window too, and only one sheet shows
                // at a time: close it and open the workbench once it is gone.
                if showSettings {
                    openAfterSettings = true
                    showSettings = false
                } else {
                    showAgentContextWorkbench = true
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .cycleOutputStyle)) { _ in
                cycleOutputStyle()
            }
            .background(
                Button("") {
                    NotificationCenter.default.post(name: .cycleOutputStyle, object: nil)
                }
                .keyboardShortcut("y", modifiers: [.command, .option])
                .opacity(0)
            )
    }

    private func cycleOutputStyle() {
        guard let projectRoot else { return }
        do {
            if let style = try AgentOutputStyleStore().cycleActiveStyle(workspaceRoot: projectRoot) {
                NotificationManager.shared.addNotification(.success("Output style: \(style.name)"))
            } else {
                showAgentContextWorkbench = true
            }
        } catch {
            NotificationManager.shared.addNotification(.error(error.localizedDescription))
        }
    }
}

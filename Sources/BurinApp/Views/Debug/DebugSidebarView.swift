//
//  DebugSidebarView.swift
//  burin
//
//  Right-side debug pane: toolbar, locals (split values vs functions
//  with a search filter), watches, LLM metadata, call stack, breakpoints.
//  All sections share consistent typography and subtle separators so the
//  pane reads as one cohesive surface instead of a stack of cards.
//

import SwiftUI
import LSPClient

struct DebugSidebarView: View {
    @ObservedObject var debugManager: DebugManager
    @Binding var selectedFilePath: String?
    @State var expandedScopes: Set<String> = ["Locals", "Local"]
    @State var newWatchExpression = ""
    @State var localsFilter: String = ""
    @State var valuesExpanded = true
    @State var functionsExpanded = false
    @State var watchExpanded = true
    @State var threadsExpanded = true
    @State var callStackExpanded = true
    @State var breakpointsExpanded = true
    /// Call-stack folding preference (#101): when true, consecutive
    /// frames from `pipelines/lib/` or stdlib (empty source path) are
    /// collapsed into a single `… N library frames` row that expands
    /// on click. Persisted so the fold state carries across sessions.
    @AppStorage("debug.foldLibraryFrames") var foldLibraryFrames: Bool = true
    /// When the user clicks the fold row, the corresponding group id
    /// lands here and stays until they fold again or a new run starts.
    @State var expandedLibraryGroups: Set<Int> = []
    /// Identifiers of variable rows whose long string value the user has
    /// chosen to expand. Keyed by "scope|name" so two different scopes
    /// can hold the same variable name independently.
    @State var expandedLongValues: Set<String> = []

    var body: some View {
        VStack(spacing: 0) {
            debugToolbar

            sectionDivider

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if debugManager.isDebugging {
                        variablesSection
                        sectionDivider
                        watchSection
                        sectionDivider
                        DebugMetadataPane(debugManager: debugManager)
                        sectionDivider
                        threadsSection
                        sectionDivider
                        callStackSection
                        sectionDivider
                        breakpointsSection
                    } else {
                        noSessionView
                    }
                }
            }
        }
    }

    // MARK: - Debug toolbar

    private var debugToolbar: some View {
        HStack(spacing: 2) {
            if debugManager.isDebugging {
                if debugManager.canInspectSelectedThread {
                    toolbarButton(
                        "play.fill",
                        color: .green,
                        help: HarnDebugThreadPresenter.controlHelp(
                            for: .continueExecution,
                            selectedThread: debugManager.selectedThread,
                            fallback: L10n.withShortcut(L10n.Debug.continueExecution, for: .debugContinue)
                        )
                    ) {
                        Task { await debugManager.continueExecution() }
                    }
                } else {
                    toolbarButton(
                        "pause.fill",
                        color: .yellow,
                        help: HarnDebugThreadPresenter.controlHelp(
                            for: .pause,
                            selectedThread: debugManager.selectedThread,
                            fallback: L10n.withShortcut(L10n.Debug.pause, for: .debugPause)
                        )
                    ) {
                        Task { await debugManager.pause() }
                    }
                }

                toolbarButton("arrow.right", help: L10n.withShortcut(L10n.Debug.stepOver, for: .debugStepOver)) {
                    Task { await debugManager.stepOver() }
                }
                .disabled(!debugManager.canInspectSelectedThread)

                toolbarButton(
                    "arrow.down.right",
                    help: HarnDebugThreadPresenter.controlHelp(
                        for: .stepIn,
                        selectedThread: debugManager.selectedThread,
                        fallback: L10n.withShortcut(L10n.Debug.stepInto, for: .debugStepIn)
                    )
                ) {
                    Task { await debugManager.stepIn() }
                }
                .disabled(!debugManager.canInspectSelectedThread)

                toolbarButton(
                    "arrow.up.right",
                    help: HarnDebugThreadPresenter.controlHelp(
                        for: .stepOut,
                        selectedThread: debugManager.selectedThread,
                        fallback: L10n.withShortcut(L10n.Debug.stepOut, for: .debugStepOut)
                    )
                ) {
                    Task { await debugManager.stepOut() }
                }
                .disabled(!debugManager.canInspectSelectedThread)

                Divider().frame(height: 14)

                toolbarButton("arrow.counterclockwise", color: .green, help: L10n.Debug.restart) {
                    Task { await debugManager.restart() }
                }

                toolbarButton("stop.fill", color: .red, help: L10n.withShortcut(L10n.Debug.stop, for: .debugStop)) {
                    Task { await debugManager.stopSession() }
                }
            }

            Spacer()

            if debugManager.isDebugging {
                Text(debugManager.statusMessage.isEmpty ? "Running" : debugManager.statusMessage)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .workbenchHeader()
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.3))
    }

    private func toolbarButton(
        _ systemName: String,
        color: Color = .primary,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11))
                .foregroundColor(color)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .plainButtonHover()
        .help(help)
        .accessibilityLabel(help.replacingOccurrences(of: "\\s*\\([^)]*\\)\\s*$", with: "", options: .regularExpression))
    }

    // MARK: - Locals (split values vs closures)

    /// Live values (everything *not* a closure/function) for the active
    /// scope's variables, filtered by `localsFilter` text.
    private func filteredVariables(_ scope: DAPScope, predicate: (DAPVariable) -> Bool) -> [DAPVariable] {
        let raw = debugManager.variables[scope.name] ?? []
        let needle = localsFilter.lowercased()
        return raw.filter { variable in
            guard predicate(variable) else { return false }
            if needle.isEmpty { return true }
            return variable.name.lowercased().contains(needle)
                || variable.value.lowercased().contains(needle)
        }
    }

    private static func isClosureLike(_ variable: DAPVariable) -> Bool {
        let type = (variable.type ?? "").lowercased()
        if type.contains("closure") || type.contains("function") || type.contains("fn") {
            return true
        }
        let value = variable.value
        return value.hasPrefix("<closure") || value.hasPrefix("<fn ") || value.hasPrefix("function(")
    }

    private var variablesSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeader("Locals", icon: "curlybraces")

            if !debugManager.canInspectSelectedThread {
                Text(L10n.Debug.notPaused)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .padding(.leading, 16)
                    .padding(.vertical, 4)
            } else if debugManager.scopes.isEmpty {
                Text(L10n.Debug.noVariables)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .padding(.leading, 16)
                    .padding(.vertical, 4)
            } else {
                localsSearchField

                ForEach(debugManager.scopes, id: \.name) { scope in
                    splitScopeRow(scope)
                }
            }
        }
        .padding(.horizontal, 8)
    }

    private var localsSearchField: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
            TextField("Filter locals", text: $localsFilter)
                .textFieldStyle(.plain)
                .font(.system(size: 11, design: .monospaced))
            if !localsFilter.isEmpty {
                Button(action: { localsFilter = "" }, label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                })
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.5),
                    in: RoundedRectangle(cornerRadius: 4))
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }

    private func splitScopeRow(_ scope: DAPScope) -> some View {
        let values = filteredVariables(scope) { !Self.isClosureLike($0) }
        let funcs = filteredVariables(scope) { Self.isClosureLike($0) }

        return VStack(alignment: .leading, spacing: 0) {
            // Values (real data) — primary group, expanded by default.
            if !values.isEmpty {
                DisclosureGroup(isExpanded: $valuesExpanded) {
                    ForEach(values, id: \.name) { variable in
                        variableRow(variable, indent: 1)
                    }
                } label: {
                    subgroupLabel(String(localized: "Values"), count: values.count)
                }
            }

            // Functions (closures) — collapsed by default to keep the
            // pane scannable; "Locals" is mostly used to inspect data.
            if !funcs.isEmpty {
                DisclosureGroup(isExpanded: $functionsExpanded) {
                    ForEach(funcs, id: \.name) { variable in
                        variableRow(variable, indent: 1)
                    }
                } label: {
                    subgroupLabel(String(localized: "Functions"), count: funcs.count)
                }
            }

            if values.isEmpty && funcs.isEmpty && !localsFilter.isEmpty {
                Text("No matches")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .padding(.leading, 16)
                    .padding(.vertical, 4)
            }
        }
    }

    private func subgroupLabel(_ text: String, count: Int) -> some View {
        HStack(spacing: 4) {
            Text(text)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(.secondary)
            Text("\(count)")
                .font(.system(size: 9, weight: .regular, design: .monospaced))
                .foregroundColor(.secondary.opacity(0.6))
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(Color.secondary.opacity(0.10), in: Capsule())
            Spacer()
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }

    /// Renders a variable row. Short values stay inline; long strings
    /// collapse behind an expand affordance so they don't dominate the
    /// pane; dicts/lists are expandable via a click on the whole row.
    private func variableRow(_ variable: DAPVariable, indent: Int) -> AnyView {
        let valueKey = "\(variable.variablesReference)|\(variable.name)"
        let hasChildren = variable.variablesReference > 0
        let valueExpanded = expandedLongValues.contains(valueKey)
        let isLongValue = variable.value.count > 64 || variable.value.contains("\n")

        return AnyView(
            VStack(alignment: .leading, spacing: 0) {
                VariableRow(
                    variable: variable,
                    indent: indent,
                    hasChildren: hasChildren,
                    isChildrenExpanded: debugManager.expandedVariables[variable.variablesReference] != nil,
                    isLongValue: isLongValue,
                    isValueExpanded: valueExpanded,
                    onToggleChildren: {
                        if hasChildren {
                            Task { await debugManager.expandVariable(reference: variable.variablesReference) }
                        }
                    },
                    onToggleValue: {
                        if expandedLongValues.contains(valueKey) {
                            expandedLongValues.remove(valueKey)
                        } else {
                            expandedLongValues.insert(valueKey)
                        }
                    },
                    onCommitEdit: hasChildren ? nil : { newValueExpr in
                        // Scope reference for the variable row — the
                        // parent scope's variablesReference is what
                        // harn-dap expects for `setVariable`. When
                        // unknown (children of a composite variable),
                        // fall through with an error so the user sees
                        // a clear message instead of a silent noop.
                        let scopeRef = variable.variablesReference
                        do {
                            try await debugManager.setVariable(
                                variablesReference: scopeRef,
                                name: variable.name,
                                valueExpr: newValueExpr
                            )
                            return nil
                        } catch {
                            return error.localizedDescription
                        }
                    }
                )

                if let children = debugManager.expandedVariables[variable.variablesReference] {
                    ForEach(children, id: \.name) { child in
                        variableRow(child, indent: indent + 1)
                    }
                }
            }
        )
    }

    // MARK: - Watch expressions

    private var watchSection: some View {
        DisclosureGroup(isExpanded: $watchExpanded) {
            ForEach(debugManager.watchExpressions) { watch in
                HStack(spacing: 4) {
                    Image(systemName: "eye")
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)

                    Text(watch.expression)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(BurinColors.accent)

                    Text("=")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)

                    if let value = watch.value {
                        Text(value)
                            .font(.system(size: 11, design: .monospaced))
                            .lineLimit(1)
                    } else if let error = watch.error {
                        Text(error)
                            .font(.system(size: 11))
                            .foregroundColor(.red)
                            .lineLimit(1)
                    } else {
                        Text(L10n.Debug.notAvailable)
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }

                    Spacer()

                    Button(action: { debugManager.removeWatch(watch.id) }, label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9))
                            .foregroundColor(.secondary)
                    })
                    .buttonStyle(.plain)
                    .plainButtonHover()
                    .accessibilityLabel("Remove watch expression")
                }
                .padding(.leading, 16)
                .padding(.vertical, 2)
            }

            HStack(spacing: 4) {
                Image(systemName: "plus")
                    .font(.system(size: 9))
                    .foregroundColor(.secondary)

                TextField(L10n.Debug.addExpression, text: $newWatchExpression)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11, design: .monospaced))
                    .onSubmit {
                        guard !newWatchExpression.isEmpty else { return }
                        debugManager.addWatch(newWatchExpression)
                        newWatchExpression = ""
                    }
            }
            .padding(.leading, 16)
            .padding(.vertical, 2)
        } label: {
            sectionHeader("Watch", icon: "eye")
        }
        .padding(.horizontal, 8)
    }

    // MARK: - Subtle inter-section separator
    var sectionDivider: some View {
        Rectangle()
            .fill(Color.secondary.opacity(0.15))
            .frame(height: 0.5)
            .padding(.vertical, 4)
    }
}

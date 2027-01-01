//
//  ProblemPanelView.swift
//  burin
//
//  Diagnostics aggregation panel showing all problems across open files,
//  with filtering by severity and click-to-navigate support.
//

import SwiftUI
import LSPClient

struct ProblemPanelView: View {
    @ObservedObject var diagnosticsManager: DiagnosticsManager
    @Binding var selectedFilePath: String?

    // MARK: - Filter State

    @State private var showErrors = true
    @State private var showWarnings = true
    @State private var showInfo = true
    @State private var showHints = true
    @State private var searchText = ""
    @State private var allCollapsed = false
    @State private var collapsedFiles: Set<String> = []

    // MARK: - Computed Properties

    private var allEntries: [DiagnosticEntry] {
        diagnosticsManager.diagnostics.values.flatMap { $0 }
    }

    private var errorCount: Int {
        allEntries.filter { $0.severity == .error }.count
    }

    private var warningCount: Int {
        allEntries.filter { $0.severity == .warning }.count
    }

    private var infoCount: Int {
        allEntries.filter { $0.severity == .info }.count
    }

    private var hintCount: Int {
        allEntries.filter { $0.severity == .hint }.count
    }

    private var filteredDiagnostics: [String: [DiagnosticEntry]] {
        var result: [String: [DiagnosticEntry]] = [:]
        for (filePath, entries) in diagnosticsManager.diagnostics {
            let filtered = entries.filter { entry in
                severityAllowed(entry.severity) && matchesSearch(entry)
            }
            if !filtered.isEmpty {
                result[filePath] = filtered.sorted { $0.line < $1.line }
            }
        }
        return result
    }

    private var sortedFilePaths: [String] {
        filteredDiagnostics.keys.sorted()
    }

    private var totalFilteredErrors: Int {
        filteredDiagnostics.values.flatMap { $0 }.filter { $0.severity == .error }.count
    }

    private var totalFilteredWarnings: Int {
        filteredDiagnostics.values.flatMap { $0 }.filter { $0.severity == .warning }.count
    }

    // MARK: - Body

    var body: some View {
        VStack(spacing: 0) {
            toolbarView
            Divider()

            if sortedFilePaths.isEmpty {
                emptyStateView
            } else {
                diagnosticsListView
            }

            Divider()
            footerView
        }
        .background(BurinColors.appBackground)
    }

    // MARK: - Toolbar

    private var toolbarView: some View {
        HStack(spacing: BurinSpacing.sm) {
            filterButton(label: L10n.ProblemPanel.errors, count: errorCount, isOn: $showErrors, color: BurinColors.danger)
            filterButton(label: L10n.ProblemPanel.warnings, count: warningCount, isOn: $showWarnings, color: BurinColors.warning)
            filterButton(label: L10n.ProblemPanel.info, count: infoCount, isOn: $showInfo, color: BurinColors.info)
            filterButton(label: L10n.ProblemPanel.hints, count: hintCount, isOn: $showHints, color: BurinColors.textMuted)

            Spacer()

            searchField

            Button(action: toggleCollapseAll) {
                Image(systemName: allCollapsed ? "chevron.right.2" : "chevron.down.2")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .plainButtonHover()
            .help(allCollapsed ? L10n.Diagnostics.expandAll : L10n.Diagnostics.collapseAll)
            .accessibilityLabel(allCollapsed ? L10n.Diagnostics.expandAll : L10n.Diagnostics.collapseAll)
            .accessibilityHint(L10n.ProblemPanelExt.collapseSectionsHint)
        }
        .padding(.horizontal, BurinSpacing.sm)
        .padding(.vertical, BurinSpacing.xsm)
        .background(BurinColors.surfaceChrome)
    }

    private func filterButton(label: String, count: Int, isOn: Binding<Bool>, color: Color) -> some View {
                Button(action: { isOn.wrappedValue.toggle() }, label: {
            HStack(spacing: BurinSpacing.xs) {
                Text(label)
                    .font(.burin(BurinFontSize.body))
                Text("(\(count))")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, BurinSpacing.xsm)
            .padding(.vertical, BurinSpacing.xxs)
            .background(isOn.wrappedValue ? color.opacity(0.15) : Color.clear)
            .continuousCornerRadius(BurinCornerRadius.sm)
            .overlay(
                RoundedRectangle(cornerRadius: BurinCornerRadius.sm, style: .continuous)
                    .stroke(isOn.wrappedValue ? color.opacity(0.4) : Color.clear, lineWidth: 1)
            )
        })
        .buttonStyle(.plain)
        .plainButtonHover()
        .foregroundColor(isOn.wrappedValue ? color : .secondary)
        .accessibilityLabel(L10n.ProblemPanelExt.severityFilter(label, count: count, isEnabled: isOn.wrappedValue))
        .accessibilityHint(L10n.ProblemPanelExt.toggleFilterHint)
    }

    private var searchField: some View {
        HStack(spacing: BurinSpacing.xs) {
            Image(systemName: "magnifyingglass")
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
            TextField(L10n.Diagnostics.filter, text: $searchText)
                .textFieldStyle(.plain)
                .font(.burin(BurinFontSize.body))
                .frame(width: BurinZoom.shared.size(120))
                .accessibilityLabel(L10n.ProblemPanelExt.search)
                .accessibilityHint(L10n.ProblemPanelExt.searchHint)
        }
        .padding(.horizontal, BurinSpacing.xsm)
        .padding(.vertical, BurinSpacing.xs)
        .background(BurinColors.surfaceSubtle)
        .continuousCornerRadius(BurinCornerRadius.sm)
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.sm, style: .continuous)
                .stroke(BurinColors.borderSubtle, lineWidth: 1)
        )
    }

    // MARK: - Empty State

    private var emptyStateView: some View {
        VStack(spacing: BurinSpacing.sm) {
            Spacer()
            Image(systemName: "checkmark.circle")
                .font(.burin(28))
                .foregroundColor(BurinColors.success)
            Text(L10n.EmptyState.noProblemsFound)
                .font(.burin(BurinFontSize.subheadline))
                .foregroundColor(.secondary)
            Spacer()
        }
        .fillFrame()
    }

    // MARK: - Diagnostics List

    private var diagnosticsListView: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(sortedFilePaths, id: \.self) { filePath in
                    fileSection(filePath: filePath)
                }
            }
        }
    }

    private func fileSection(filePath: String) -> some View {
        let entries = filteredDiagnostics[filePath] ?? []
        let fileName = (filePath as NSString).lastPathComponent
        let isCollapsed = collapsedFiles.contains(filePath)

        return VStack(alignment: .leading, spacing: 0) {
            // File header
                        Button(action: { toggleFile(filePath) }, label: {
                HStack(spacing: BurinSpacing.xsm) {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                        .frame(width: BurinZoom.shared.size(10))

                    Image(systemName: FileIcons.icon(for: fileName))
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(FileIcons.color(for: fileName))

                    Text(fileName)
                        .font(.burin(BurinFontSize.body, weight: .medium))
                        .foregroundColor(.primary)
                        .lineLimit(1)

                    Text("\(entries.count)")
                        .font(.burin(BurinFontSize.caption, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, BurinSpacing.xsm)
                        .padding(.vertical, 1)
                        .background(worstSeverityColor(entries).opacity(0.7))
                        .continuousCornerRadius(BurinCornerRadius.md)

                    Spacer()

                    Text(shortenedPath(filePath))
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                .padding(.horizontal, BurinSpacing.sm)
                .padding(.vertical, BurinSpacing.xs)
                .background(BurinColors.surfaceSubtle)
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .accessibilityLabel(L10n.ProblemPanelExt.fileHeader(fileName, count: entries.count))
            .accessibilityHint(isCollapsed ? "Expand this file's diagnostics" : "Collapse this file's diagnostics")

            // Diagnostic rows
            if !isCollapsed {
                ForEach(entries) { entry in
                    diagnosticRow(entry: entry)
                }
            }
        }
    }

    private func diagnosticRow(entry: DiagnosticEntry) -> some View {
                Button(action: { navigateTo(entry: entry) }, label: {
            HStack(spacing: BurinSpacing.xsm) {
                Spacer().frame(width: BurinSpacing.lg)

                Image(systemName: severityIcon(entry.severity))
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(entry.severity.swiftUIColor)
                    .frame(width: BurinControlTokens.iconMinimumSide)

                if let code = entry.code, entry.isHarnDiagnostic {
                    HarnDiagnosticCodeChip(code: code)
                }

                Text(entry.message)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .help(entry.message)
                    .textSelection(.enabled)

                if let safety = entry.safety {
                    HarnSafetyChip(safety: safety)
                }

                Spacer()

                Text(L10n.Diagnostics.lineNumber(entry.line + 1))
                    .font(.burin(BurinFontSize.label, weight: .medium))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, BurinSpacing.xsm)
                    .padding(.vertical, 1)
                    .background(BurinColors.surfaceSubtle)
                    .continuousCornerRadius(BurinCornerRadius.xs)
            }
            .padding(.horizontal, BurinSpacing.sm)
            .padding(.vertical, BurinSpacing.xs)
            .contentShape(Rectangle())
        })
        .buttonStyle(.plain)
        .plainButtonHover()
        .accessibilityLabel(diagnosticRowAccessibilityLabel(entry))
        .accessibilityHint("Open this problem in the editor")
        .onHover { hovering in
            if hovering {
                NSCursor.pointingHand.push()
            } else {
                NSCursor.pop()
            }
        }
    }

    // MARK: - Footer

    private var footerView: some View {
        HStack {
            Text(L10n.ProblemPanelExt.problemSummary(errors: totalFilteredErrors, warnings: totalFilteredWarnings))
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
            Spacer()
        }
        .padding(.horizontal, BurinSpacing.sm)
        .padding(.vertical, BurinSpacing.xs)
        .background(BurinColors.surfaceChrome)
    }

    // MARK: - Helpers

    private func severityAllowed(_ severity: DiagnosticEntry.Severity) -> Bool {
        switch severity {
        case .error: return showErrors
        case .warning: return showWarnings
        case .info: return showInfo
        case .hint: return showHints
        }
    }

    private func matchesSearch(_ entry: DiagnosticEntry) -> Bool {
        if searchText.isEmpty { return true }
        return entry.message.localizedCaseInsensitiveContains(searchText)
            || entry.filePath.localizedCaseInsensitiveContains(searchText)
    }

    private func severityIcon(_ severity: DiagnosticEntry.Severity) -> String {
        switch severity {
        case .error: return "xmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .info: return "info.circle.fill"
        case .hint: return "lightbulb.fill"
        }
    }

    private func worstSeverityColor(_ entries: [DiagnosticEntry]) -> Color {
        let worst = entries.map(\.severity).min() ?? .hint
        return worst.swiftUIColor
    }

    private func shortenedPath(_ path: String) -> String {
        let components = (path as NSString).pathComponents
        if components.count > 3 {
            return components.suffix(3).joined(separator: "/")
        }
        return path
    }

    private func toggleFile(_ filePath: String) {
        if collapsedFiles.contains(filePath) {
            collapsedFiles.remove(filePath)
        } else {
            collapsedFiles.insert(filePath)
        }
    }

    private func toggleCollapseAll() {
        if allCollapsed {
            collapsedFiles.removeAll()
        } else {
            collapsedFiles = Set(sortedFilePaths)
        }
        allCollapsed.toggle()
    }

    private func navigateTo(entry: DiagnosticEntry) {
        selectedFilePath = entry.filePath
        NotificationCenter.default.post(
            name: .editorScrollToLine,
            object: nil,
            userInfo: ["line": entry.line + 1, "filePath": entry.filePath]
        )
    }

    private func diagnosticRowAccessibilityLabel(_ entry: DiagnosticEntry) -> String {
        var parts: [String] = []
        if let code = entry.code, entry.isHarnDiagnostic {
            parts.append(code)
        }
        parts.append(entry.message)
        if let safety = entry.safety {
            parts.append("safety \(HarnSafetyStyle.label(for: safety))")
        }
        parts.append(L10n.Diagnostics.lineNumber(entry.line + 1))
        return parts.joined(separator: ", ")
    }
}

// MARK: - Harn Diagnostic Chips

/// Renders the `HARN-<CAT>-<NNN>` code as a small monospaced chip. Shows
/// the code prominently next to each diagnostic so users can cross-
/// reference against the Harn error registry without hunting for it.
struct HarnDiagnosticCodeChip: View {
    let code: String

    var body: some View {
        Text(code)
            .font(.burin(BurinFontSize.caption, weight: .semibold, design: .monospaced))
            .foregroundColor(BurinColors.accent)
            .padding(.horizontal, BurinSpacing.xsm)
            .padding(.vertical, 1)
            .background(BurinColors.accentMuted)
            .continuousCornerRadius(BurinCornerRadius.xs)
            .accessibilityLabel("Harn diagnostic code \(code)")
    }
}

/// Renders the repair safety class as a colored chip. Single source of
/// truth for safety → color/label lives in `HarnSafetyStyle`.
struct HarnSafetyChip: View {
    let safety: HarnDiagnosticSafety

    var body: some View {
        let color = HarnSafetyStyle.swiftUIColor(for: safety)
        HStack(spacing: BurinSpacing.xs) {
            Image(systemName: HarnSafetyStyle.icon(for: safety))
                .font(.burin(BurinFontSize.micro))
            Text(HarnSafetyStyle.label(for: safety))
                .font(.burin(BurinFontSize.caption, weight: .medium, design: .monospaced))
        }
        .foregroundColor(color)
        .padding(.horizontal, BurinSpacing.xsm)
        .padding(.vertical, 1)
        .background(color.opacity(0.12))
        .continuousCornerRadius(BurinCornerRadius.xs)
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.xs, style: .continuous)
                .stroke(color.opacity(0.35), lineWidth: 1)
        )
        .accessibilityLabel("Safety \(HarnSafetyStyle.label(for: safety))")
    }
}

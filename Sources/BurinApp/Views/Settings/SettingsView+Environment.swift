//
//  SettingsView+Environment.swift
//  burin
//
//  Settings section: environment tools overview grouped by category.
//

import SwiftUI

extension SettingsView {

    // MARK: - Environment

    var environmentSection: some View {
        EnvironmentSettingsPane(scanner: scanner)
    }
}

/// The settings environment pane, over whichever scanner it is handed, so a
/// test can drive it with a detector that could not run (bc#9043).
struct EnvironmentSettingsPane: View {
    @ObservedObject var scanner: EnvironmentScanner

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(SettingsRow.developmentEnvironment.title)
                    .font(.system(.headline))
                    .foregroundColor(BurinColors.accent)

                Spacer()

                if scanner.isScanning {
                    ProgressView()
                        .controlSize(.small)
                } else {
                                        Button(action: { Task { await scanner.scanAll() } }, label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.clockwise")
                                .font(.burin(BurinFontSize.label))
                            Text(L10n.Common.refresh)
                                .font(.burin(BurinFontSize.body))
                        }
                    })
                    .buttonStyle(.borderless)
                }
            }

            if let lastScan = scanner.lastScanDate {
                Text(SettingsL10n.Environment.lastScanned(relativeTime(lastScan)))
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.textMuted)
            }

            Text(SettingsRow.developmentEnvironment.help)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(BurinColors.textMuted)

            // A detector that could not run must not read as a machine with
            // nothing installed (bc#8991).
            if scanner.lastScanUnavailable {
                Text(SettingsL10n.Environment.scanUnavailable)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.warning)
            }

            ForEach(ToolCategory.allCases, id: \.rawValue) { category in
                let categoryTools = scanner.tools.filter { $0.category == category }
                if !categoryTools.isEmpty {
                    environmentCategorySection(category: category, tools: categoryTools)
                }
            }
        }
        .settingsSectionCard()
        .settingsSearchAnchor(SettingsRow.developmentEnvironment)
        .onAppear {
            if scanner.tools.isEmpty {
                Task { await scanner.scanAll() }
            }
        }
    }

    private func environmentCategorySection(category: ToolCategory, tools: [DetectedTool]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(category.rawValue)
                .font(.burin(BurinFontSize.body, weight: .semibold))
                .foregroundColor(BurinColors.textMuted)
                .padding(.top, 4)

            ForEach(tools) { tool in
                environmentToolRow(tool)
            }
        }
    }

    private func environmentToolRow(_ tool: DetectedTool) -> some View {
        HStack(spacing: 8) {
            // Status circle
            Circle()
                .fill(toolStatusColor(tool.status))
                .frame(width: 8, height: 8)

            // Tool name
            Text(tool.displayName)
                .font(.burin(BurinFontSize.body, weight: .medium))
                .frame(width: 130, alignment: .leading)

            // Version / status text
            switch tool.status {
            case .found(let version, let path):
                Text(version)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                    .frame(width: 80, alignment: .leading)
                Text(path)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(BurinColors.textMuted.opacity(0.6))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(path)
                .accessibilityLabel(path)
            case .notFound:
                Text(SettingsL10n.Environment.notInstalled)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.danger.opacity(0.7))
            case .neverAnswered(let reason):
                Text(SettingsL10n.Environment.notChecked)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.textMuted)
                    .help(reason)
                    .accessibilityLabel(reason)
            case .versionMismatch(let found, let required):
                Text(SettingsL10n.Environment.versionMismatch(found: found, required: required))
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.warning)
            }

            Spacer()

            // Install button for missing tools
            if case .notFound = tool.status, tool.installCommand != nil {
                Button(L10n.Common.install) {
                    Task { await scanner.install(toolId: tool.id) }
                }
                .font(.burin(BurinFontSize.label))
                .buttonStyle(.burinStandard)
                .controlSize(.small)
            }

            // Help tooltip / docs link
            if let docsURL = tool.docsURL, let url = URL(string: docsURL) {
                Link(destination: url) {
                    Image(systemName: "questionmark.circle")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(BurinColors.textMuted.opacity(0.5))
                }
                .help(docsURL)
                .accessibilityLabel(docsURL)
            }
        }
    }

    private func toolStatusColor(_ status: ToolStatus) -> Color {
        switch status {
        case .found: return BurinColors.success
        case .notFound: return BurinColors.danger.opacity(0.6)
        // The check never answered, so this row is not a verdict either way.
        case .neverAnswered: return BurinColors.textMuted
        case .versionMismatch: return BurinColors.warning
        }
    }

    private func relativeTime(_ date: Date) -> String {
        let seconds = Int(Date().timeIntervalSince(date))
        if seconds < 60 { return "just now" }
        if seconds < 3600 { return "\(seconds / 60) min ago" }
        if seconds < 86400 { return "\(seconds / 3600) hr ago" }
        return "\(seconds / 86400) days ago"
    }

}

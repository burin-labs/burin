//
//  SettingsView+Permissions.swift
//  burin
//
//  Persistent allowlist editor for `PermissionPolicyStore`. Surfaces
//  remembered approval rules from both the user (`~/.burin/...`) and
//  workspace (`<project>/.burin/...`) layers so the user can audit and
//  revoke entries that previously got an "always" decision.
//

import BurinCore
import SwiftUI

struct PermissionsAllowlistView: View {
    let projectRoot: String

    @State private var userRules: [PermissionPolicyRule] = []
    @State private var workspaceRules: [PermissionPolicyRule] = []
    @State private var errorMessage: String?

    var body: some View {
        Section {
            layerRow(
                title: L10n.Permissions.userLayerTitle,
                subtitle: PermissionPolicyStore.userPolicyPath(),
                rules: userRules
            )
            ForEach(userRules, id: \.id) { ruleRow(rule: $0, layer: .user) }
            layerRow(
                title: L10n.Permissions.workspaceLayerTitle,
                subtitle: projectRoot.isEmpty
                    ? L10n.Permissions.noWorkspace
                    : PermissionPolicyStore.workspacePolicyPath(projectRoot: projectRoot),
                rules: workspaceRules
            )
            ForEach(workspaceRules, id: \.id) { ruleRow(rule: $0, layer: .workspace) }
            LabeledContent {
                Button("Show in sidebar") {
                    NotificationCenter.default.post(name: .openTrustRecords, object: nil)
                }
                .buttonStyle(.burinStandard)
                .disabled(projectRoot.isEmpty)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Permission records")
                        .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    Text("See what agents were allowed to do in this project.")
                        .font(.burin(BurinFontSize.label))
                        .foregroundStyle(BurinColors.textMuted)
                }
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.danger)
            }
        } header: {
            SettingsSectionHeader(
                SettingsRow.permissionRules.title,
                help: SettingsRow.permissionRules.help,
                anchor: .row(.permissionRules)
            )
            .onAppear(perform: reload)
        }
    }

    private func layerRow(title: String, subtitle: String, rules: [PermissionPolicyRule]) -> some View {
        LabeledContent {
            Text(rules.isEmpty ? L10n.Permissions.empty : String(localized: "Rules: \(rules.count)"))
                .font(.burin(BurinFontSize.label))
                .foregroundStyle(BurinColors.textMuted)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                Text(subtitle)
                    .font(.burin(BurinFontSize.label, design: .monospaced))
                    .foregroundStyle(BurinColors.textMuted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(subtitle)
            }
        }
    }

    private func ruleRow(rule: PermissionPolicyRule, layer: PermissionPolicyLayer) -> some View {
        HStack(alignment: .top, spacing: 12) {
            actionBadge(rule.action)
            VStack(alignment: .leading, spacing: 2) {
                Text(matchSummary(rule.match))
                    .font(.callout)
                    .textSelection(.enabled)
                if let reason = rule.reason, !reason.isEmpty {
                    Text(reason)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            Spacer(minLength: 0)
            Button(role: .destructive) {
                deleteRule(rule.id, layer: layer)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help(L10n.Permissions.deleteHelp)
        }
    }

    private func actionBadge(_ action: PermissionPolicyAction) -> some View {
        let (label, color): (String, Color) = {
            switch action {
            case .allow: return (L10n.Permissions.allow, BurinColors.success)
            case .deny: return (L10n.Permissions.deny, BurinColors.danger)
            case .ask: return (L10n.Permissions.ask, BurinColors.warning)
            }
        }()
        return Text(label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.18)))
            .foregroundColor(color)
            .frame(width: 60)
    }

    // MARK: - Helpers

    private func matchSummary(_ match: PermissionPolicyMatch) -> String {
        let order = [
            "tool",
            "tool_kind",
            "side_effect",
            "path",
            "command",
            "url",
            "domain",
            "mcp_server",
            "mcp_tool",
            "method",
            "env_mode",
            "capability"
        ]
        let known = order.compactMap { key -> String? in
            guard let value = match.fields[key] else { return nil }
            return "\(key)=\(renderValue(value))"
        }
        let extras = match.fields.keys
            .filter { !order.contains($0) }
            .sorted()
            .compactMap { key -> String? in
                guard let value = match.fields[key] else { return nil }
                return "\(key)=\(renderValue(value))"
            }
        let parts = known + extras
        return parts.isEmpty ? L10n.Permissions.matchAll : parts.metadataJoined()
    }

    private func renderValue(_ value: HarnValue) -> String {
        switch value {
        case .string(let string):
            return string
        case .list(let items):
            let strings = items.compactMap { item -> String? in
                if case .string(let inner) = item { return inner }
                return nil
            }
            return strings.joined(separator: ",")
        default:
            return value.asString
        }
    }

    private func reload() {
        let store = PermissionPolicyStore(
            projectRoot: projectRoot.isEmpty ? FileManager.default.currentDirectoryPath : projectRoot
        )
        do {
            userRules = try store.storedRules(layer: .user)
            workspaceRules = projectRoot.isEmpty ? [] : try store.storedRules(layer: .workspace)
            errorMessage = nil
        } catch {
            userRules = []
            workspaceRules = []
            errorMessage = error.localizedDescription
        }
    }

    private func deleteRule(_ id: String, layer: PermissionPolicyLayer) {
        let store = PermissionPolicyStore(
            projectRoot: projectRoot.isEmpty ? FileManager.default.currentDirectoryPath : projectRoot
        )
        do {
            _ = try store.deleteRule(id: id, layer: layer)
            errorMessage = nil
            reload()
        } catch {
            errorMessage = String(
                localized: "Could not delete rule: \(String(describing: error))"
            )
        }
    }
}

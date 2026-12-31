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
        VStack(alignment: .leading, spacing: 22) {
            descriptionSection
            section(
                title: L10n.Permissions.userLayerTitle,
                subtitle: PermissionPolicyStore.userPolicyPath(),
                rules: userRules,
                layer: .user
            )
            section(
                title: L10n.Permissions.workspaceLayerTitle,
                subtitle: projectRoot.isEmpty
                    ? L10n.Permissions.noWorkspace
                    : PermissionPolicyStore.workspacePolicyPath(projectRoot: projectRoot),
                rules: workspaceRules,
                layer: .workspace
            )
            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundColor(BurinColors.danger)
            }
        }
        .settingsSearchAnchor(SettingsRow.permissionRules)
        .onAppear(perform: reload)
    }

    // MARK: - Sections

    private var descriptionSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(SettingsRow.permissionRules.title)
                .font(.headline)
            Text(SettingsRow.permissionRules.help)
                .font(.callout)
                .foregroundColor(.secondary)
        }
    }

    @ViewBuilder
    private func section(
        title: String,
        subtitle: String,
        rules: [PermissionPolicyRule],
        layer: PermissionPolicyLayer
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("Rules: \(rules.count)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Text(subtitle)
                .font(.caption.monospaced())
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            if rules.isEmpty {
                Text(L10n.Permissions.empty)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rules, id: \.id) { rule in
                        ruleRow(rule: rule, layer: layer)
                        Divider()
                    }
                }
                .background(BurinColors.surfaceSubtle)
                .clipShape(RoundedRectangle(cornerRadius: BurinCornerRadius.md))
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
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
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

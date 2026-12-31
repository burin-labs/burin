//
//  ActivityHistoryView.swift
//  burin
//
//  Native projection of Burin's one governed-action history.
//

import BurinCore
import SwiftUI

struct ActivityHistoryView: View {
    @State private var entries: [ActivityEntry] = []
    @State private var spend: [ExternalActionSpendTotal] = []
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            spendSummary
            if let errorMessage {
                Text(errorMessage)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(BurinColors.danger)
            } else if entries.isEmpty {
                Text("No governed actions or permission decisions yet.")
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
            } else {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                        ActivityHistoryRow(entry: entry)
                    }
                }
            }
        }
        .settingsSectionCard()
        .settingsSearchAnchor(SettingsRow.activityHistory)
        .onAppear(perform: refresh)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text(SettingsRow.activityHistory.title)
                    .font(.system(.headline))
                    .foregroundColor(BurinColors.accent)
                Text(SettingsRow.activityHistory.help)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(BurinColors.textMuted)
            }
            Spacer()
            Button("Refresh", action: refresh)
                .font(.burin(BurinFontSize.label))
        }
    }

    @ViewBuilder
    private var spendSummary: some View {
        if !spend.isEmpty {
            HStack(spacing: 8) {
                Text("Outside spend")
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                ForEach(spend, id: \.currency) { total in
                    Text("\(money(total.amountMinor, currency: total.currency)), \(total.confirmedActions) confirmed")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func refresh() {
        do {
            entries = try ExternalActionLedger.shared.list(limit: 100).entries
            spend = try ExternalActionLedger.shared.spendSummary(sinceMs: 0).totals
            errorMessage = nil
        } catch {
            entries = []
            spend = []
            errorMessage = String(localized: "Burin could not load Activity. Check local storage and try again.")
        }
    }
}

private struct ActivityHistoryRow: View {
    let entry: ActivityEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: icon)
                    .foregroundColor(color)
                Text(title)
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                Spacer(minLength: 8)
                Text(status)
                    .font(.burin(BurinFontSize.caption, weight: .semibold))
                    .foregroundColor(color)
            }
            ForEach(details, id: \.self) { detail in
                Text(detail)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BurinColors.surfaceSubtle)
        .continuousCornerRadius(BurinCornerRadius.sm)
        .accessibilityElement(children: .combine)
    }

    private var title: String {
        switch entry {
        case .externalAction(let action): return action.summary
        case .toolPermission(let permission): return String(localized: "Permission for \(friendly(permission.toolName))")
        }
    }

    private var status: String {
        switch entry {
        case .externalAction(let action): return friendly(action.status.rawValue)
        case .toolPermission(let permission): return friendly(permission.outcome.rawValue)
        }
    }

    private var icon: String {
        switch entry {
        case .externalAction: return "paperplane.circle"
        case .toolPermission: return "checkmark.shield"
        }
    }

    private var color: Color {
        switch entry {
        case .externalAction(let action):
            switch action.status {
            case .confirmed: return BurinColors.success
            case .denied, .cancelled, .timedOut, .failedBeforeDispatch, .rejected: return BurinColors.warning
            case .reconciliationRequired: return BurinColors.danger
            default: return BurinColors.accent
            }
        case .toolPermission(let permission):
            return permission.outcome == .approved ? BurinColors.success : BurinColors.warning
        }
    }

    private var details: [String] {
        switch entry {
        case .externalAction(let action): return externalDetails(action)
        case .toolPermission(let permission): return permissionDetails(permission)
        }
    }

    private func externalDetails(_ action: HarnExternalActionActivityRecord) -> [String] {
        var rows = [
            "When: \(activityDate(action.updatedAtMs))",
            "Service: \(friendly(action.provider)), \(friendly(action.operation)), \(friendly(action.environment.rawValue))"
        ]
        if let amount = action.externalSpend {
            rows.append("\(amountLabel(action.status)): \(money(amount.amountMinor, currency: amount.currency))")
        }
        for policy in action.policyEvaluations {
            rows.append("Policy: \(friendly(policy.layer.rawValue)) → \(friendly(policy.outcome.rawValue)) (\(friendly(policy.reasonCode)))")
        }
        if let decision = action.decision {
            rows.append("Decision: \(friendly(decision.outcome.rawValue)) by \(friendly(decision.decider.rawValue)) (\(friendly(decision.reasonCode)))")
        }
        if let disclosure = action.disclosure {
            let fields = disclosure.fieldClasses.map { friendly($0.rawValue) }.joined(separator: ", ")
            rows.append("Shared: \(fields) with \(disclosure.recipient) for \(disclosure.purpose)")
        }
        rows.append(action.dispatch.attempted
            ? "Dispatch: attempted through \(action.dispatch.adapterId.map(friendly) ?? "the service adapter")"
            : "Dispatch: not attempted")
        if let reconciliation = action.reconciliation {
            rows.append("Reconciliation: \(friendly(reconciliation.status.rawValue))")
        }
        let requester = [action.requester.agentId, action.requester.modelProvider, action.requester.modelId]
            .compactMap { $0 }
            .map(friendly)
            .metadataJoined()
        if !requester.isEmpty { rows.append("Requested by: \(requester)") }
        if let session = action.requester.sessionId { rows.append("Session: \(session)") }
        return rows
    }

    private func amountLabel(_ status: HarnExternalActionActivityStatus) -> String {
        switch status {
        case .confirmed: "Committed outside amount"
        case .reconciliationRequired: "Outside amount pending reconciliation"
        case .dispatchPending: "Approved outside amount"
        default: "Proposed outside amount"
        }
    }

    private func permissionDetails(_ permission: HarnToolPermissionActivityRecord) -> [String] {
        var rows = [
            "When: \(activityDate(permission.occurredAtMs))",
            "Decision: \(friendly(permission.outcome.rawValue)) by \(friendly(permission.decider.rawValue))",
            "Scope: \(friendly(permission.scope.toolKind.rawValue)), \(friendly(permission.scope.sideEffect.rawValue))"
        ]
        if !permission.scope.capabilities.isEmpty {
            rows.append("Capabilities: \(permission.scope.capabilities.map(friendly).joined(separator: ", "))")
        }
        for policy in permission.policyEvaluations {
            rows.append("Policy: \(friendly(policy.layer.rawValue)) → \(friendly(policy.outcome.rawValue))")
        }
        if let grant = permission.grant {
            rows.append("Grant evidence: \(friendly(grant.scope.rawValue)); expires \(friendly(grant.expires.rawValue)); reusable: \(grant.reusable ? "yes" : "no")")
        }
        let requester = [permission.requester.agentId, permission.requester.modelProvider, permission.requester.modelId]
            .compactMap { $0 }
            .map(friendly)
            .metadataJoined()
        if !requester.isEmpty { rows.append("Requested by: \(requester)") }
        rows.append("Session: \(permission.requester.sessionId)")
        return rows
    }
}

private func friendly(_ value: String) -> String {
    value.replacingOccurrences(of: "_", with: " ")
        .replacingOccurrences(of: ".", with: " ")
}

private func money(_ amountMinor: Int64, currency: String) -> String {
    let major = amountMinor / 100
    let minor = amountMinor % 100
    return "\(currency.uppercased()) \(major).\(String(format: "%02lld", minor))"
}

private func activityDate(_ milliseconds: Int64) -> String {
    Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1_000)
        .formatted(date: .abbreviated, time: .standard)
}

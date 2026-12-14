//
//  RuleToolResultView.swift
//  burin
//
//  Transcript detail cards for Harn rule-engine scan/codemod results.
//

import BurinCore
import LSPClient
import SwiftUI

struct AgentRuleToolResultView: View {
    let entry: ToolCallEntry
    let result: RuleToolResult
    let onApplyCodemodPreview: ((ToolCallEntry, RuleCodemodResult) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch result {
            case .scan(let scan):
                RuleScanResultView(result: scan)
            case .codemod(let codemod):
                RuleCodemodResultView(
                    entry: entry,
                    result: codemod,
                    onApplyCodemodPreview: onApplyCodemodPreview
                )
            }
        }
        .padding(8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
        .continuousCornerRadius(BurinCornerRadius.sm)
    }
}

private struct RuleScanResultView: View {
    let result: RuleScanResult

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            RuleToolHeader(status: result.status, ok: result.ok, message: result.message)
            RuleSummaryGrid(fields: result.summary)
            RuleSafetyBucketStrip(buckets: result.safetyBuckets)
            if !result.matches.isEmpty {
                RuleMatchesTable(matches: result.matches)
            }
            ForEach(result.dataTables) { table in
                RuleDataTableSection(table: table)
            }
            RuleToolIssueList(issues: result.errors)
        }
    }
}

private struct RuleCodemodResultView: View {
    let entry: ToolCallEntry
    let result: RuleCodemodResult
    let onApplyCodemodPreview: ((ToolCallEntry, RuleCodemodResult) -> Void)?

    private var applyPromptAvailable: Bool {
        result.applyArgumentsJSONString(from: entry.rawInput) != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                RuleToolHeader(status: result.status, ok: result.ok, message: result.message)
                Spacer()
                if result.canRequestApply, applyPromptAvailable, let onApplyCodemodPreview {
                    Button(action: { onApplyCodemodPreview(entry, result) }, label: {
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark.shield.fill")
                            Text("Apply safe changes")
                        }
                        .font(AgentTypography.font(10, weight: .medium, minimum: 9))
                    })
                    .buttonStyle(.plain)
                    .plainButtonHover()
                    .foregroundColor(BurinColors.accent)
                    .accessibilityLabel("Apply safe codemod changes")
                }
            }
            RuleSummaryGrid(fields: result.summary + previewFields)
            RuleSafetyBucketStrip(buckets: result.safetyBuckets)
            if !result.blockedSafety.isEmpty {
                RuleBlockedSafetyList(diffs: result.blockedSafety)
            }
            if !result.diffs.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Diffs")
                        .font(AgentTypography.font(10, weight: .semibold, minimum: 9))
                        .foregroundColor(.secondary)
                    ForEach(result.diffs) { diff in
                        RuleDiffBlock(diff: diff, status: result.status, dryRun: result.dryRun)
                    }
                }
            }
            RuleToolIssueList(issues: result.errors)
        }
    }

    private var previewFields: [RuleDisplayField] {
        var fields: [RuleDisplayField] = []
        if !result.previewID.isEmpty {
            fields.append(RuleDisplayField(key: "preview_id", value: result.previewID))
        }
        if !result.expectedPreviewID.isEmpty {
            fields.append(RuleDisplayField(key: "expected_preview_id", value: result.expectedPreviewID))
        }
        if !result.suppliedPreviewID.isEmpty {
            fields.append(RuleDisplayField(key: "supplied_preview_id", value: result.suppliedPreviewID))
        }
        return fields
    }
}

private struct RuleToolHeader: View {
    let status: String
    let ok: Bool
    let message: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: statusIcon)
                    .font(AgentTypography.font(10, minimum: 9))
                Text(status.isEmpty ? "result" : status)
                    .font(AgentTypography.font(10, weight: .semibold, minimum: 9))
            }
            .foregroundColor(statusColor)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(statusColor.opacity(0.12))
            .continuousCornerRadius(4)

            if !message.isEmpty {
                Text(message)
                    .font(AgentTypography.font(11, minimum: 10))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
        }
    }

    private var statusIcon: String {
        switch status {
        case "applied", "ok":
            return "checkmark.circle.fill"
        case "dry_run":
            return "doc.text.magnifyingglass"
        case "blocked":
            return "hand.raised.slash"
        case "partial":
            return "exclamationmark.triangle.fill"
        case "error":
            return "xmark.circle.fill"
        default:
            return ok ? "checkmark.circle.fill" : "info.circle"
        }
    }

    private var statusColor: Color {
        switch status {
        case "applied", "ok":
            return .green
        case "dry_run":
            return BurinColors.accent
        case "blocked", "partial":
            return .orange
        case "error":
            return .red
        default:
            return ok ? .green : .secondary
        }
    }
}

private struct RuleSummaryGrid: View {
    let fields: [RuleDisplayField]

    private let columns = [
        GridItem(.adaptive(minimum: 92), spacing: 6, alignment: .leading)
    ]

    var body: some View {
        if !fields.isEmpty {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 6) {
                ForEach(fields) { field in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(label(field.key))
                            .font(AgentTypography.font(9, minimum: 8))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                        Text(field.value.isEmpty ? "-" : field.value)
                            .font(AgentTypography.font(10, weight: .medium, minimum: 9).monospaced())
                            .foregroundColor(.primary.opacity(0.85))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(Color.secondary.opacity(0.06))
                    .continuousCornerRadius(4)
                }
            }
        }
    }

    private func label(_ key: String) -> String {
        key.replacingOccurrences(of: "_", with: " ")
    }
}

private struct RuleSafetyBucketStrip: View {
    let buckets: [RuleSafetyBucket]

    var body: some View {
        if !buckets.isEmpty {
            HStack(spacing: 5) {
                ForEach(buckets) { bucket in
                    RuleSafetyBadge(safety: bucket.safety, count: bucket.count)
                }
            }
        }
    }
}

private struct RuleSafetyBadge: View {
    let safety: String
    let count: Int?

    init(safety: String, count: Int? = nil) {
        self.safety = safety
        self.count = count
    }

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(AgentTypography.font(8, minimum: 7))
            Text(safety.isEmpty ? "unspecified" : safety)
                .font(AgentTypography.font(9, weight: .medium, minimum: 8).monospaced())
            if let count {
                Text("\(count)")
                    .font(AgentTypography.font(9, weight: .semibold, minimum: 8).monospaced())
            }
        }
        .foregroundColor(color)
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(color.opacity(0.12))
        .continuousCornerRadius(4)
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .stroke(color.opacity(0.3), lineWidth: 1)
        )
    }

    private var knownSafety: HarnDiagnosticSafety? {
        HarnDiagnosticSafety(rawValue: safety)
    }

    private var color: Color {
        knownSafety.map(HarnSafetyStyle.swiftUIColor(for:)) ?? .secondary
    }

    private var icon: String {
        knownSafety.map(HarnSafetyStyle.icon(for:)) ?? "shield"
    }
}

private struct RuleMatchesTable: View {
    let matches: [RuleScanMatch]
    @State private var isExpanded = true

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            RulePlainTable(
                columns: ["path", "location", "rule", "text", "captures"],
                rows: matches.prefix(10).map { match in
                    [
                        "path": match.path,
                        "location": match.location,
                        "rule": match.ruleID,
                        "text": match.text,
                        "captures": capturesLabel(match.captures)
                    ]
                },
                hiddenCount: max(0, matches.count - 10)
            )
            .padding(.top, 4)
        } label: {
            Text("Findings")
                .font(AgentTypography.font(10, weight: .semibold, minimum: 9))
                .foregroundColor(.secondary)
        }
    }

    private func capturesLabel(_ captures: [RuleDisplayField]) -> String {
        captures.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
    }
}

private struct RuleDataTableSection: View {
    let table: RuleDataTable
    @State private var isExpanded = true

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 4) {
                RuleSummaryGrid(fields: table.summary)
                RulePlainTable(
                    columns: table.columns,
                    rows: table.rows.prefix(10).map(\.values),
                    hiddenCount: max(0, table.rows.count - 10)
                )
            }
            .padding(.top, 4)
        } label: {
            HStack(spacing: 5) {
                Text("Data table")
                    .font(AgentTypography.font(10, weight: .semibold, minimum: 9))
                if !table.ruleID.isEmpty {
                    Text(table.ruleID)
                        .font(AgentTypography.font(9, minimum: 8).monospaced())
                }
            }
            .foregroundColor(.secondary)
        }
    }
}

private struct RulePlainTable: View {
    let columns: [String]
    let rows: [[String: String]]
    let hiddenCount: Int

    var body: some View {
        if columns.isEmpty || rows.isEmpty {
            Text("No rows")
                .font(AgentTypography.font(10, minimum: 9))
                .foregroundColor(.secondary)
        } else {
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 0) {
                    tableRow(columns.reduce(into: [:]) { $0[$1] = label($1) }, isHeader: true)
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        tableRow(row, isHeader: false)
                    }
                    if hiddenCount > 0 {
                        Text("+\(hiddenCount) hidden")
                            .font(AgentTypography.font(9, minimum: 8))
                            .foregroundColor(.secondary)
                            .padding(.top, 4)
                    }
                }
            }
        }
    }

    private func tableRow(_ row: [String: String], isHeader: Bool) -> some View {
        HStack(spacing: 0) {
            ForEach(columns, id: \.self) { column in
                Text(row[column] ?? "")
                    .font(AgentTypography.font(
                        isHeader ? 9 : 10,
                        weight: isHeader ? .semibold : .regular,
                        minimum: isHeader ? 8 : 9
                    ).monospaced())
                    .foregroundColor(isHeader ? .secondary : .primary.opacity(0.8))
                    .lineLimit(1)
                    .textSelection(.enabled)
                    .frame(width: width(for: column), alignment: .leading)
                    .padding(.vertical, 3)
                    .padding(.horizontal, 5)
                    .background(isHeader ? Color.secondary.opacity(0.08) : Color.clear)
            }
        }
    }

    private func label(_ key: String) -> String {
        key.replacingOccurrences(of: "_", with: " ")
    }

    private func width(for column: String) -> CGFloat {
        switch column {
        case "path":
            return 220
        case "text", "captures":
            return 180
        default:
            return 120
        }
    }
}

private struct RuleBlockedSafetyList: View {
    let diffs: [RuleCodemodDiff]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Blocked safety")
                .font(AgentTypography.font(10, weight: .semibold, minimum: 9))
                .foregroundColor(.orange)
            ForEach(diffs) { diff in
                HStack(spacing: 6) {
                    RuleSafetyBadge(safety: diff.safety)
                    Text(diff.path)
                        .font(AgentTypography.font(10, minimum: 9).monospaced())
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(6)
        .background(Color.orange.opacity(0.08))
        .continuousCornerRadius(4)
    }
}

private struct RuleDiffBlock: View {
    let diff: RuleCodemodDiff
    let status: String
    let dryRun: Bool
    @State private var isExpanded = true

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            if diff.diff.isEmpty {
                Text("No textual diff")
                    .font(AgentTypography.font(10, minimum: 9))
                    .foregroundColor(.secondary)
                    .padding(.top, 4)
            } else {
                ScrollView(.horizontal) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(diff.diff.split(separator: "\n", omittingEmptySubsequences: false).enumerated()),
                                id: \.offset) { _, line in
                            diffLine(String(line))
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(maxHeight: 240)
                .padding(.top, 4)
            }
        } label: {
            HStack(spacing: 6) {
                Text(diff.path.isEmpty ? "(unknown file)" : diff.path)
                    .font(AgentTypography.font(10, weight: .medium, minimum: 9).monospaced())
                    .lineLimit(1)
                RuleSafetyBadge(safety: diff.safety)
                Text(stateLabel)
                    .font(AgentTypography.font(9, weight: .medium, minimum: 8))
                    .foregroundColor(stateColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(stateColor.opacity(0.12))
                    .continuousCornerRadius(3)
            }
        }
    }

    private var stateLabel: String {
        if diff.applied { return "applied" }
        if status == "blocked" { return "blocked" }
        if dryRun { return "preview" }
        if diff.idempotent { return "idempotent" }
        return diff.changed ? "pending" : "unchanged"
    }

    private var stateColor: Color {
        switch stateLabel {
        case "applied":
            return .green
        case "blocked":
            return .orange
        case "preview":
            return BurinColors.accent
        default:
            return .secondary
        }
    }

    private func diffLine(_ line: String) -> some View {
        Text(line.isEmpty ? " " : line)
            .font(AgentTypography.font(10, minimum: 9).monospaced())
            .foregroundColor(diffLineColor(line))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(diffLineBackground(line))
            .textSelection(.enabled)
    }

    private func diffLineColor(_ line: String) -> Color {
        if line.hasPrefix("+"), !line.hasPrefix("+++") { return .green }
        if line.hasPrefix("-"), !line.hasPrefix("---") { return .red }
        if line.hasPrefix("@@") { return BurinColors.accent }
        return .secondary
    }

    private func diffLineBackground(_ line: String) -> Color {
        if line.hasPrefix("+"), !line.hasPrefix("+++") { return Color.green.opacity(0.08) }
        if line.hasPrefix("-"), !line.hasPrefix("---") { return Color.red.opacity(0.08) }
        return Color.clear
    }
}

private struct RuleToolIssueList: View {
    let issues: [RuleToolIssue]

    var body: some View {
        if !issues.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("Errors")
                    .font(AgentTypography.font(10, weight: .semibold, minimum: 9))
                    .foregroundColor(.red)
                ForEach(issues) { issue in
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        if !issue.ruleID.isEmpty {
                            Text(issue.ruleID)
                                .font(AgentTypography.font(9, minimum: 8).monospaced())
                                .foregroundColor(.secondary)
                        }
                        Text(issue.message)
                            .font(AgentTypography.font(10, minimum: 9))
                            .foregroundColor(.red.opacity(0.85))
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }
}

import BurinCore
import SwiftUI

struct HarnWorkflowPreviewView: View {
    let preview: HarnWorkflowPreview
    @State private var selectedNodeID: String?

    private var selectedNode: HarnWorkflowPreviewNode? {
        guard let selectedNodeID else { return preview.sortedNodes.first }
        return preview.sortedNodes.first { $0.id == selectedNodeID } ?? preview.sortedNodes.first
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HSplitView {
                nodeList
                    .frame(minWidth: 220, idealWidth: 260)
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if let selectedNode {
                            selectedNodeDetail(selectedNode)
                        }
                        triggersSection
                        connectorsSection
                        environmentSection
                        diagnosticsSection
                        mermaidSection
                    }
                    .padding()
                }
            }
        }
        .onAppear {
            selectedNodeID = selectedNodeID ?? preview.sortedNodes.first?.id
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(preview.bundleId)
                    .font(.burin(BurinFontSize.headline, weight: .semibold))
                Text("\(preview.workflowId) v\(preview.workflowVersion)")
                    .font(.burin(BurinFontSize.micro, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            Spacer()
            validationBadge
            Text(preview.graphDigest)
                .font(.burin(BurinFontSize.micro, design: .monospaced))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 220, alignment: .trailing)
        }
        .padding(.horizontal, BurinSpacing.md)
        .padding(.vertical, BurinSpacing.sm)
    }

    private var validationBadge: some View {
        Text(preview.validation.valid ? "Valid" : "Invalid")
            .font(.burin(BurinFontSize.micro, weight: .semibold))
            .foregroundColor(preview.validation.valid ? .green : .red)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(preview.validation.valid ? Color.green.opacity(0.12) : Color.red.opacity(0.12))
            .clipShape(Capsule(style: .continuous))
    }

    private var nodeList: some View {
        List(preview.sortedNodes, selection: $selectedNodeID) { node in
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    nodeIcon(node.category)
                    Text(node.displayLabel)
                        .font(.burin(BurinFontSize.body, weight: .medium))
                        .lineLimit(1)
                }
                Text("\(node.id), \(node.category.displayName)")
                    .font(.burin(BurinFontSize.micro, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                if !node.triggerIds.isEmpty {
                    Text("trigger \(node.triggerIds.joined(separator: ", "))")
                        .font(.burin(BurinFontSize.micro))
                        .foregroundColor(BurinColors.accent)
                        .lineLimit(1)
                }
            }
            .padding(.vertical, 4)
            .tag(node.id)
        }
        .listStyle(.sidebar)
    }

    private func selectedNodeDetail(_ node: HarnWorkflowPreviewNode) -> some View {
        sectionCard(title: String(localized: "Node")) {
            metadataRow(String(localized: "ID"), node.id)
            metadataRow(String(localized: "Kind"), node.category.displayName)
            metadataRow(String(localized: "Label"), node.displayLabel)
            if let promptCapsule = node.promptCapsule {
                metadataRow(String(localized: "Prompt"), promptCapsule)
            }
            if !node.triggerIds.isEmpty {
                metadataRow(String(localized: "Triggers"), node.triggerIds.joined(separator: ", "))
            }
            metadataRow(String(localized: "Next"), node.outgoing.isEmpty ? "Terminal" : node.outgoing.joined(separator: ", "))

            let diagnostics = preview.diagnosticsByNode[node.id] ?? []
            if !diagnostics.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Diagnostics")
                        .font(.burin(BurinFontSize.micro, weight: .semibold))
                        .foregroundColor(.secondary)
                    ForEach(diagnostics) { diagnostic in
                        diagnosticRow(diagnostic)
                    }
                }
                .padding(.top, 4)
            }
        }
    }

    private var triggersSection: some View {
        sectionCard(title: String(localized: "Triggers")) {
            if preview.triggers.isEmpty {
                secondaryText(String(localized: "No triggers"))
            } else {
                ForEach(preview.triggers) { trigger in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(trigger.id)
                            .font(.burin(BurinFontSize.body, weight: .medium))
                        Text(trigger.summary)
                            .font(.burin(BurinFontSize.micro))
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private var connectorsSection: some View {
        sectionCard(title: String(localized: "Connectors")) {
            if preview.connectors.isEmpty {
                secondaryText(String(localized: "No connector requirements"))
            } else {
                ForEach(preview.connectors) { connector in
                    metadataRow(connector.id, connector.summary)
                }
            }
        }
    }

    private var environmentSection: some View {
        sectionCard(title: String(localized: "Environment")) {
            let summary = preview.environment.summary
            if summary.isEmpty {
                secondaryText(String(localized: "No environment requirements"))
            } else {
                ForEach(summary, id: \.self) { line in
                    Text(line)
                        .font(.burin(BurinFontSize.body))
                }
            }
        }
    }

    private var diagnosticsSection: some View {
        sectionCard(title: String(localized: "Validation")) {
            if preview.diagnostics.isEmpty {
                secondaryText(String(localized: "No diagnostics"))
            } else {
                ForEach(preview.diagnostics) { diagnostic in
                    diagnosticRow(diagnostic)
                }
            }
        }
    }

    private var mermaidSection: some View {
        sectionCard(title: String(localized: "Mermaid")) {
            Text(preview.mermaid())
                .font(.burin(BurinFontSize.micro, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func sectionCard<Content: View>(
        title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.burin(BurinFontSize.body, weight: .semibold))
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BurinColors.surfaceSubtle)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func metadataRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.burin(BurinFontSize.micro, weight: .semibold))
                .foregroundColor(.secondary)
                .frame(width: 86, alignment: .leading)
            Text(value)
                .font(.burin(BurinFontSize.body, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func diagnosticRow(_ diagnostic: HarnWorkflowPreviewDiagnostic) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: diagnostic.severity == "error" ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                .foregroundColor(diagnostic.severity == "error" ? .red : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(diagnostic.message)
                    .font(.burin(BurinFontSize.body))
                Text(diagnostic.renderedLocation)
                    .font(.burin(BurinFontSize.micro, design: .monospaced))
                    .foregroundColor(.secondary)
            }
        }
    }

    private func secondaryText(_ text: String) -> some View {
        Text(text)
            .font(.burin(BurinFontSize.body))
            .foregroundColor(.secondary)
    }

    private func nodeIcon(_ category: HarnWorkflowPreviewNodeCategory) -> some View {
        let name: String
        switch category {
        case .trigger: name = "bolt.horizontal.circle"
        case .action: name = "play.circle"
        case .agent: name = "person.crop.circle.badge.gearshape"
        case .subagent: name = "person.2"
        case .wait: name = "timer"
        case .approval: name = "person.badge.key"
        case .connector: name = "point.3.connected.trianglepath.dotted"
        case .notification: name = "bell"
        case .dlq: name = "exclamationmark.triangle"
        case .catchup: name = "arrow.clockwise"
        case .terminal: name = "checkmark.circle"
        case .verification: name = "checklist"
        case .other: name = "circle"
        }
        return Image(systemName: name)
            .foregroundColor(BurinColors.accent)
    }
}

#Preview("Workflow Preview") {
    HarnWorkflowPreviewView(preview: HarnWorkflowPreview(
        schemaVersion: 1,
        bundleId: "github-pr-monitor",
        bundleVersion: "1.0.0",
        workflowId: "pr_monitor_workflow",
        workflowVersion: 1,
        graphDigest: "sha256:preview",
        validation: HarnWorkflowPreviewValidation(
            valid: true,
            bundleId: "github-pr-monitor",
            workflowId: "pr_monitor_workflow",
            graphDigest: "sha256:preview",
            errors: [],
            warnings: []
        ),
        triggers: [
            HarnWorkflowPreviewTrigger(
                id: "github-pr-updated",
                kind: "github",
                provider: "github",
                events: ["pull_request.opened"],
                schedule: nil,
                delay: nil,
                webhookPath: nil,
                mcpTool: nil,
                resumeKey: nil,
                nodeId: "ingest",
                metadata: [:]
            )
        ],
        connectors: [
            HarnWorkflowPreviewConnector(
                id: "github",
                providerId: "github",
                scopes: ["pull_requests:read"],
                setupRequired: true,
                statusRequired: true
            )
        ],
        environment: HarnWorkflowPreviewEnvironment(
            repoSetupProfile: "default",
            worktreePolicy: "host_managed",
            commandGates: ["make test"]
        ),
        nodes: [
            HarnWorkflowPreviewNode(
                id: "ingest",
                kind: "action",
                label: "Normalize PR event",
                promptCapsule: nil,
                triggerIds: ["github-pr-updated"],
                outgoing: ["wait_for_deploy"]
            ),
            HarnWorkflowPreviewNode(
                id: "wait_for_deploy",
                kind: "waitpoint",
                label: "Wait for deploy",
                promptCapsule: nil,
                triggerIds: [],
                outgoing: []
            )
        ],
        edges: [
            HarnWorkflowPreviewEdge(from: "ingest", to: "wait_for_deploy", branch: nil, label: nil)
        ]
    ))
    .frame(width: 760, height: 520)
}

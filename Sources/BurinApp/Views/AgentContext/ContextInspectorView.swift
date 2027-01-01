//
//  ContextInspectorView.swift
//  burin
//
//  Live inspector for the layered context stack — the user-facing answer
//  to "what's actually in my prompt right now?" promised by issue #246.
//

import SwiftUI
import BurinCore

struct ContextInspectorView: View {
    let projectRoot: String
    let onAnalyzeNow: (() -> Void)?
    let onRetryGaps: (() -> Void)?

    @State private var contextSnapshot: HarnContextSnapshot?
    @State private var readiness: ProjectContextReadiness?
    @State private var statusMessage: String?
    @State private var contextProfile: ContextProfileSummary?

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
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let readiness {
                    readinessSurface(readiness)
                } else {
                    readinessPlaceholder
                }
                contextProfileSection
                inspectorHeader
                if let snapshot = contextSnapshot {
                    ForEach(snapshot.layers, id: \.id) { layer in
                        inspectorLayer(layer)
                    }
                } else {
                    Text("No live context snapshot yet. Run an agent turn to capture the Harn-owned layers and exact system prompt.")
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.secondary)
                }
                if let snapshot = contextSnapshot {
                    debugSection(String(localized: "Exact System Prompt"), snapshot.systemPrompt)
                }
                if let statusMessage {
                    Text(statusMessage)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                }
            }
            .padding()
        }
        .task { await reloadSnapshot() }
        .task { await loadContextProfile() }
    }

    /// Project context profiles auto-activated from the workspace signals
    /// (issue #1512): which profiles matched, why, and the prompt-token
    /// saving versus the always-on catalog. Mirrors the `/context-profile`
    /// TUI surface — both read the same `workspace/context-profile`
    /// resolver, so the provenance never drifts between surfaces.
    @ViewBuilder
    private var contextProfileSection: some View {
        if let profile = contextProfile {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("Project context profiles")
                        .font(.burin(BurinFontSize.body, weight: .semibold))
                    if let delta = profile.tokenDelta, delta.savedTokens > 0 {
                        inspectorBadge(
                            label: String(localized: "\(delta.savedTokens) tokens saved"),
                            color: BurinColors.accent
                        )
                    }
                }
                if !profile.enabled {
                    Text("Auto context profiles are turned off for this project; the always-on catalog is in effect.")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                } else if profile.isMinimalActivation {
                    Text("No profiles matched — minimal activation. A bare folder adds zero profile prompt tokens.")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                } else {
                    ForEach(profile.profiles, id: \.id) { entry in
                        contextProfileRow(entry)
                    }
                }
            }
            .padding(12)
            .background(BurinColors.sectionBackground)
            .continuousCornerRadius(BurinCornerRadius.sm)
        }
    }

    private func contextProfileRow(_ entry: ContextProfileEntry) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(entry.id)
                    .font(.burin(BurinFontSize.label, weight: .semibold))
                    .strikethrough(entry.disabled)
                    .foregroundColor(entry.disabled ? .secondary : .primary)
                if entry.disabled {
                    inspectorBadge(label: String(localized: "off"), color: .secondary)
                }
                Spacer()
                if !entry.skills.isEmpty {
                    Text(entry.skills.joined(separator: ", "))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            Text(entry.reason)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
                .lineLimit(2)
        }
        .padding(9)
        .background(BurinColors.surfaceTint.opacity(0.45))
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private func loadContextProfile() async {
        let runner = LightweightPipelineRunner(projectRoot: projectRoot)
        let input: HarnValue = .dict(["output_format": .string("json")])
        guard
            let json = try? await runner.run(pipeline: "workspace/context-profile", input: input, timeout: 30),
            let summary = try? ContextProfileSummary.decode(from: json)
        else {
            return
        }
        contextProfile = summary
    }

    private var readinessPlaceholder: some View {
        HStack(spacing: 8) {
            Text("Context Readiness")
                .font(.burin(BurinFontSize.body, weight: .semibold))
            ProgressView().controlSize(.small)
            Spacer()
        }
        .padding(12)
        .background(BurinColors.sectionBackground)
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private func readinessSurface(_ snapshot: ProjectContextReadiness) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text("Context Readiness")
                            .font(.burin(BurinFontSize.body, weight: .semibold))
                        inspectorBadge(
                            label: snapshot.personStateLabel,
                            color: readinessColor(snapshot)
                        )
                    }
                    Text(snapshot.personSummary)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                HStack(spacing: 8) {
                    Button("Analyze now", action: analyzeNow)
                        .disabled(onAnalyzeNow == nil)
                    Button("Retry gaps", action: retryGaps)
                        .disabled(onRetryGaps == nil || !snapshot.hasGaps)
                }
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 8)], spacing: 8) {
                ForEach(snapshot.components) { component in
                    readinessComponent(component)
                }
            }

            if !snapshot.traceArtifacts.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Loaded artifacts")
                        .font(.burin(BurinFontSize.label, weight: .semibold))
                        .foregroundColor(.secondary)
                    ForEach(snapshot.traceArtifacts.prefix(8)) { artifact in
                        HStack(spacing: 6) {
                            Text(artifact.id)
                                .font(.system(.caption, design: .monospaced))
                                .lineLimit(1)
                            Text(artifact.freshness)
                                .font(.burin(BurinFontSize.label))
                                .foregroundColor(.secondary)
                            Spacer()
                            Text(artifact.source)
                                .font(.burin(BurinFontSize.label))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(BurinColors.sectionBackground)
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private func readinessComponent(_ component: ProjectContextReadinessComponent) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Circle()
                    .fill(componentColor(component))
                    .frame(width: 7, height: 7)
                Text(component.title)
                    .font(.burin(BurinFontSize.label, weight: .semibold))
                    .lineLimit(1)
                Spacer()
                Text(component.state)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Text(component.summary)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
                .lineLimit(2)
            if let gap = component.gaps.first {
                Text(gap)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.orange)
                    .lineLimit(2)
            }
        }
        .padding(9)
        .background(BurinColors.surfaceTint.opacity(0.45))
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private func readinessColor(_ snapshot: ProjectContextReadiness) -> Color {
        if snapshot.ready { return BurinColors.accent }
        if snapshot.executionReadiness == "ready_with_gaps" { return .orange }
        return .red
    }

    private func componentColor(_ component: ProjectContextReadinessComponent) -> Color {
        if component.stale { return .orange }
        if !component.gaps.isEmpty { return .yellow }
        if component.state == "ready" { return BurinColors.accent }
        if component.state == "empty" { return .secondary }
        return .red
    }

    private var inspectorHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Layered Context Stack")
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                Spacer()
                Button("Reload snapshot") { Task { await reloadSnapshot() } }
            }
            if let snapshot = contextSnapshot {
                let timestamp = DateFormatter.localizedString(
                    from: snapshot.assembledAt,
                    dateStyle: .none,
                    timeStyle: .medium
                )
                HStack(spacing: 12) {
                    inspectorBadge(
                        label: String(localized: "\(snapshot.totalTokens) / \(snapshot.totalCeiling) tokens"),
                        color: snapshot.anyOverBudget ? .orange : BurinColors.accent
                    )
                    if snapshot.anyOverBudget {
                        inspectorBadge(label: String(localized: "1+ layer over budget"), color: .orange)
                    }
                    Text("Snapshot taken \(timestamp)")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                    Spacer()
                }
            } else {
                Text("Snapshot taken — never")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
            }
            Text("Harn emits these layers in live ladder order. Empty bodies mean the live turn did not assemble content for that layer.")
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
        }
    }

    private func inspectorLayer(_ layer: HarnContextLayerSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(layer.title)
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                Spacer()
                inspectorBadge(
                    label: String(localized: "\(layer.estimatedTokens) / \(layer.tokenCeiling) tok"),
                    color: layer.overBudget ? .orange : BurinColors.accent
                )
                if layer.overBudget {
                    inspectorBadge(label: String(localized: "over budget"), color: .orange)
                }
            }
            ScrollView(.vertical) {
                Text(layer.body.isEmpty ? String(localized: "(empty)") : layer.body)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .frame(maxHeight: 200)
            .background(BurinColors.sectionBackground)
            .continuousCornerRadius(BurinCornerRadius.sm)
        }
    }

    private func inspectorBadge(label: String, color: Color) -> some View {
        Text(label)
            .font(.burin(BurinFontSize.label, weight: .medium))
            .foregroundColor(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.85))
            .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private func debugSection(_ title: String, _ body: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.burin(BurinFontSize.body, weight: .semibold))
            Text(body.isEmpty ? String(localized: "(empty)") : body)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(BurinColors.sectionBackground)
                .continuousCornerRadius(BurinCornerRadius.sm)
        }
    }

    private func reloadSnapshot() async {
        // Loading the memories takes longer, so show the rest first.
        if readiness == nil {
            readiness = await ProjectContextReadiness.capture(projectRoot: projectRoot, librarianRegistry: nil)
        }
        let registry = await LibrarianRegistryBuilder.makeAppRegistry()
        await reloadReadiness(registry: registry)
        let snapshots = await registry.query(
            LibrarianQuery(lane: .layeredContext, projectRoot: projectRoot)
        ).compactMap { record -> HarnContextSnapshot? in
            if case let .layeredContext(value) = record { return value }
            return nil
        }
        contextSnapshot = snapshots.first
        statusMessage = contextSnapshot == nil
            ? nil
            : String(localized: "Loaded live Harn snapshot. Layers: \(contextSnapshot?.layers.count ?? 0).")
    }

    private func reloadReadiness(registry: LibrarianRegistry? = nil) async {
        let resolvedRegistry: LibrarianRegistry
        if let registry {
            resolvedRegistry = registry
        } else {
            resolvedRegistry = await LibrarianRegistryBuilder.makeAppRegistry()
        }
        // A failed read is reported as unavailable, never as an empty store.
        let memories: ProjectMemoryListing
        do {
            memories = try await ProjectMemoryClient(projectRoot: projectRoot).list()
        } catch {
            memories = ProjectMemoryListing(
                memories: [],
                unavailableScopes: AgentMemoryScope.allCases,
                unavailableReason: error.localizedDescription
            )
        }
        readiness = await ProjectContextReadiness.capture(
            projectRoot: projectRoot,
            librarianRegistry: resolvedRegistry,
            memories: memories
        )
    }

    private func analyzeNow() {
        onAnalyzeNow?()
        statusMessage = String(localized: "Analyze requested.")
        Task { await reloadReadiness() }
    }

    private func retryGaps() {
        onRetryGaps?()
        statusMessage = String(localized: "Retry requested for known context gaps.")
        Task { await reloadReadiness() }
    }
}

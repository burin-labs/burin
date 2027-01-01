//
//  CrystallizationCandidateDetailView.swift
//  burin
//
//  Detail surface for a single Harn crystallization candidate bundle.
//  Renders the manifest, source traces, side effects, capabilities, secrets,
//  shadow status, eval pack reference, and promotion/rollback metadata.
//
//  Buttons that need editor navigation post `.openFileInEditor` so the
//  generated `workflow.harn` opens with normal prompt-provenance behavior
//  (see `EditorView+Observers.swift`).
//

import AppKit
import SwiftUI
import BurinCore

struct CrystallizationCandidateDetailView: View {
    let entry: CrystallizationInboxEntry
    @ObservedObject var store: CrystallizationInboxStore
    @State private var shadowExecution: CrystallizationShadowExecution?
    @State private var shadowRunInFlight: Bool = false
    @State private var shadowError: String?

    private var manifest: CrystallizationBundleManifest { entry.record.manifest }
    private var item: CrystallizationInboxItem { .workflow(entry) }
    private var existingDecision: CrystallizationDecisionEntry? { store.decision(for: item) }
    private var compositionOrigin: CrystallizationCompositionOrigin? {
        entry.record.compositionOrigin()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BurinSpacing.md) {
                CrystallizationDetailTitleBlock(
                    manifest: manifest,
                    isCompositionDerived: compositionOrigin != nil
                )
                CrystallizationDetailMetadataGrid(manifest: manifest)
                if !manifest.warnings.isEmpty {
                    CrystallizationDetailListBlock(
                        title: L10n.CrystallizationReview.warningsSection,
                        accent: .orange,
                        items: manifest.warnings
                    )
                }
                if !manifest.rejectionReasons.isEmpty {
                    CrystallizationDetailListBlock(
                        title: L10n.CrystallizationReview.rejectionsSection,
                        accent: .red,
                        items: manifest.rejectionReasons
                    )
                }
                if let compositionOrigin {
                    CrystallizationDetailCompositionOriginBlock(origin: compositionOrigin)
                }
                CrystallizationDetailStepsBlock(manifest: manifest)
                CrystallizationDetailSideEffectsBlock(manifest: manifest)
                CrystallizationDetailChipBlock(
                    title: L10n.CrystallizationReview.capabilitiesSection,
                    values: manifest.capabilities,
                    color: BurinColors.accent
                )
                CrystallizationDetailChipBlock(
                    title: L10n.CrystallizationReview.secretsSection,
                    values: manifest.requiredSecrets,
                    color: .orange
                )
                CrystallizationDetailSourceTracesBlock(entry: entry)
                CrystallizationDetailSavingsBlock(manifest: manifest)
                CrystallizationDetailShadowBlock(
                    manifest: manifest,
                    execution: shadowExecution,
                    inFlight: shadowRunInFlight,
                    runError: shadowError,
                    onRunShadow: { Task { await runShadow() } }
                )
                if let evalPack = manifest.evalPack {
                    CrystallizationDetailEvalPackBlock(
                        evalPack: evalPack,
                        absolutePath: entry.record.evalPackPath
                    )
                }
                CrystallizationDetailPromotionBlock(manifest: manifest)
                CrystallizationDetailRedactionBlock(manifest: manifest)
                CrystallizationDecisionBlock(
                    decision: existingDecision,
                    onClear: { store.clearDecision(for: item) }
                )
                CrystallizationDetailActionsBlock(
                    workflowPath: entry.record.workflowPath,
                    onAccept: { store.acceptWorkflow(entry: entry) },
                    onReject: { store.rejectItem(item, reason: nil) },
                    onSnooze: { until in store.snoozeItem(item, until: until) }
                )
            }
            .padding(BurinSpacing.md)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func runShadow() async {
        if shadowRunInFlight { return }
        shadowRunInFlight = true
        shadowError = nil
        let runner = CrystallizationShadowRunner()
        do {
            shadowExecution = try await runner.runShadow(bundleDirectory: entry.directory)
        } catch {
            shadowError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
        shadowRunInFlight = false
    }
}

// MARK: - Title

struct CrystallizationDetailTitleBlock: View {
    let manifest: CrystallizationBundleManifest
    var isCompositionDerived: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(manifest.title.isEmpty ? manifest.workflow.name : manifest.title)
                    .font(.burin(BurinFontSize.headline, weight: .semibold))
                Spacer()
                if isCompositionDerived {
                    CrystallizationCompositionBadge()
                }
                CrystallizationKindBadge(kind: manifest.kind)
                CrystallizationRiskBadge(level: manifest.riskLevel)
            }
            Text(manifest.candidateId)
                .font(.burin(BurinFontSize.micro, design: .monospaced))
                .foregroundColor(.secondary)
                .textSelection(.enabled)
        }
    }
}

struct CrystallizationCompositionBadge: View {
    var body: some View {
        Text(L10n.CrystallizationReview.compositionBadge.uppercased())
            .font(.burin(BurinFontSize.micro, weight: .bold))
            .foregroundColor(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.teal)
            .continuousCornerRadius(BurinCornerRadius.xs)
            .help(L10n.CrystallizationReview.compositionBadgeHelp)
            .accessibilityIdentifier("crystallization.compositionBadge")
    }
}

struct CrystallizationKindBadge: View {
    let kind: CrystallizationBundleKind

    var body: some View {
        let label: String
        let color: Color
        switch kind {
        case .candidate:
            label = L10n.CrystallizationReview.kindCandidate
            color = BurinColors.accent
        case .planOnly:
            label = L10n.CrystallizationReview.kindPlanOnly
            color = .green
        case .rejected:
            label = L10n.CrystallizationReview.kindRejected
            color = .red
        }
        return Text(label)
            .font(.burin(BurinFontSize.micro, weight: .bold))
            .foregroundColor(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color)
            .continuousCornerRadius(BurinCornerRadius.xs)
    }
}

struct CrystallizationRiskBadge: View {
    let level: String

    var body: some View {
        let color: Color
        switch level.lowercased() {
        case "low": color = .green
        case "high": color = .red
        default: color = .orange
        }
        return Text(level.uppercased())
            .font(.burin(BurinFontSize.micro, weight: .bold))
            .foregroundColor(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.12))
            .continuousCornerRadius(BurinCornerRadius.xs)
    }
}

// MARK: - Metadata grid

struct CrystallizationDetailMetadataGrid: View {
    let manifest: CrystallizationBundleManifest

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            metadataRow(L10n.CrystallizationReview.externalKeyLabel, value: manifest.externalKey)
            metadataRow(L10n.CrystallizationReview.workflowNameLabel, value: manifest.workflow.name)
            metadataRow(
                L10n.CrystallizationReview.packageLabel,
                value: "\(manifest.workflow.packageName) @ \(manifest.workflow.packageVersion)"
            )
            if let team = manifest.team, !team.isEmpty {
                metadataRow(L10n.CrystallizationReview.teamLabel, value: team)
            }
            if let repo = manifest.repo, !repo.isEmpty {
                metadataRow(L10n.CrystallizationReview.repoLabel, value: repo)
            }
            metadataRow(
                L10n.CrystallizationReview.confidenceLabel,
                value: L10n.CrystallizationReview.confidencePercent(manifest.confidence)
            )
            metadataRow(
                L10n.CrystallizationReview.generatorLabel,
                value: "\(manifest.generator.tool) \(manifest.generator.version)"
            )
            metadataRow(L10n.CrystallizationReview.generatedAtLabel, value: manifest.generatedAt)
        }
    }

    private func metadataRow(_ label: String, value: String) -> some View {
        CrystallizationMetadataRow(label: label, value: value)
    }
}

struct CrystallizationMetadataRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.burin(BurinFontSize.micro, weight: .semibold))
                .foregroundColor(.secondary)
                .frame(width: 130, alignment: .leading)
            Text(value)
                .font(.burin(BurinFontSize.body, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Section helpers

struct CrystallizationDetailSectionCard<Content: View>: View {
    let title: String
    var accent: Color = BurinColors.accent
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.xs) {
            HStack {
                Text(title)
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                    .foregroundColor(accent)
                Spacer()
            }
            VStack(alignment: .leading, spacing: 4) {
                content()
            }
            .padding(BurinSpacing.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(BurinColors.surfaceSubtle.opacity(0.5))
            .continuousCornerRadius(BurinCornerRadius.sm)
        }
    }
}

struct CrystallizationDetailListBlock: View {
    let title: String
    let accent: Color
    let items: [String]

    var body: some View {
        CrystallizationDetailSectionCard(title: title, accent: accent) {
            ForEach(items, id: \.self) { item in
                Text("• \(item)")
                    .font(.burin(BurinFontSize.body))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

// MARK: - Steps

struct CrystallizationDetailStepsBlock: View {
    let manifest: CrystallizationBundleManifest

    var body: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.sm) {
            Text(L10n.CrystallizationReview.stepsSection)
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
            if !manifest.deterministicSteps.isEmpty {
                CrystallizationStepGroup(
                    title: L10n.CrystallizationReview.deterministicHeader,
                    steps: manifest.deterministicSteps,
                    accent: BurinColors.accent
                )
            }
            if !manifest.fuzzySteps.isEmpty {
                CrystallizationStepGroup(
                    title: L10n.CrystallizationReview.fuzzyHeader,
                    steps: manifest.fuzzySteps,
                    accent: .orange
                )
            }
        }
    }
}

struct CrystallizationStepGroup: View {
    let title: String
    let steps: [CrystallizationBundleStep]
    let accent: Color

    var body: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.xs) {
            Text(title)
                .font(.burin(BurinFontSize.body, weight: .semibold))
                .foregroundColor(accent)
            ForEach(steps) { step in
                CrystallizationStepRow(step: step, accent: accent)
            }
        }
    }
}

struct CrystallizationStepRow: View {
    let step: CrystallizationBundleStep
    let accent: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("#\(step.index)")
                    .font(.burin(BurinFontSize.micro, weight: .semibold))
                    .foregroundColor(.secondary)
                Text(step.name)
                    .font(.burin(BurinFontSize.body, weight: .medium, design: .monospaced))
                Spacer()
                Text(step.kind)
                    .font(.burin(BurinFontSize.micro))
                    .foregroundColor(.secondary)
            }
            if !step.parameterRefs.isEmpty {
                Text("params: \(step.parameterRefs.joined(separator: ", "))")
                    .font(.burin(BurinFontSize.micro, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            if !step.capabilities.isEmpty {
                Text("caps: \(step.capabilities.joined(separator: ", "))")
                    .font(.burin(BurinFontSize.micro, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            if !step.requiredSecrets.isEmpty {
                Text("secrets: \(step.requiredSecrets.joined(separator: ", "))")
                    .font(.burin(BurinFontSize.micro, design: .monospaced))
                    .foregroundColor(.orange)
            }
            if let approval = step.approval, approval.required {
                Text("approval: \(approval.boundary ?? "required")")
                    .font(.burin(BurinFontSize.micro))
                    .foregroundColor(.red)
            }
            if !step.reviewNotes.isEmpty {
                ForEach(step.reviewNotes, id: \.self) { note in
                    Text("note: \(note)")
                        .font(.burin(BurinFontSize.micro))
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(BurinSpacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BurinColors.surfaceSubtle.opacity(0.5))
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.sm)
                .stroke(accent.opacity(0.4), lineWidth: 1)
        )
        .continuousCornerRadius(BurinCornerRadius.sm)
    }
}

// MARK: - Side effects / chips

struct CrystallizationDetailSideEffectsBlock: View {
    let manifest: CrystallizationBundleManifest

    var body: some View {
        CrystallizationDetailSectionCard(title: L10n.CrystallizationReview.sideEffectsSection) {
            if manifest.sideEffects.isEmpty {
                Text("—")
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ForEach(manifest.sideEffects, id: \.self) { effect in
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.up.right.circle")
                            .foregroundColor(.orange)
                        Text("\(effect.kind) → \(effect.target)")
                            .font(.burin(BurinFontSize.body, design: .monospaced))
                        if let cap = effect.capability {
                            Text("[\(cap)]")
                                .font(.burin(BurinFontSize.micro))
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                    }
                }
            }
        }
    }
}

struct CrystallizationDetailChipBlock: View {
    let title: String
    let values: [String]
    let color: Color

    var body: some View {
        CrystallizationDetailSectionCard(title: title) {
            if values.isEmpty {
                Text("—")
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(values, id: \.self) { value in
                            Text(value)
                                .font(.burin(BurinFontSize.micro, weight: .semibold, design: .monospaced))
                                .foregroundColor(color)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(color.opacity(0.12))
                                .continuousCornerRadius(BurinCornerRadius.xs)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Source traces

struct CrystallizationDetailSourceTracesBlock: View {
    let entry: CrystallizationInboxEntry

    private var manifest: CrystallizationBundleManifest { entry.record.manifest }

    var body: some View {
        CrystallizationDetailSectionCard(title: L10n.CrystallizationReview.sourcesSection) {
            if manifest.sourceTraces.isEmpty {
                Text("—")
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ForEach(manifest.sourceTraces) { trace in
                    CrystallizationSourceTraceRow(trace: trace, bundleDirectory: entry.directory)
                }
            }
        }
    }
}

struct CrystallizationSourceTraceRow: View {
    let trace: CrystallizationBundleSourceTrace
    let bundleDirectory: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(trace.traceId)
                    .font(.burin(BurinFontSize.body, weight: .medium, design: .monospaced))
                Spacer()
                if let receipt = trace.sourceReceiptId {
                    Button { CrystallizationDetailActions.copyToClipboard(receipt) } label: {
                        Label(receipt, systemImage: "doc.on.clipboard")
                            .font(.burin(BurinFontSize.micro, design: .monospaced))
                    }
                    .buttonStyle(.plain)
                    .help(L10n.CrystallizationReview.copyReceiptId)
                }
            }
            Text(trace.sourceHash)
                .font(.burin(BurinFontSize.micro, design: .monospaced))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            HStack(spacing: 8) {
                if let fixturePath = trace.fixturePath {
                    let absFixture = (bundleDirectory as NSString).appendingPathComponent(fixturePath)
                    Button { CrystallizationDetailActions.openFileInEditor(absFixture) } label: {
                        Label(L10n.CrystallizationReview.openSourceTrace, systemImage: "doc.text")
                            .font(.burin(BurinFontSize.micro))
                    }
                    .buttonStyle(.burinStandard)
                    .controlSize(.small)
                }
                if let url = trace.sourceUrl, !url.isEmpty {
                    Button { CrystallizationDetailActions.openSourceUrl(url) } label: {
                        Label(L10n.CrystallizationReview.openSourceUrl, systemImage: "link")
                            .font(.burin(BurinFontSize.micro))
                    }
                    .buttonStyle(.burinStandard)
                    .controlSize(.small)
                }
                Spacer()
            }
        }
        .padding(BurinSpacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BurinColors.surfaceSubtle.opacity(0.5))
        .continuousCornerRadius(BurinCornerRadius.sm)
    }
}

// MARK: - Savings & shadow

struct CrystallizationDetailSavingsBlock: View {
    let manifest: CrystallizationBundleManifest

    var body: some View {
        CrystallizationDetailSectionCard(title: L10n.CrystallizationReview.savingsSection) {
            VStack(alignment: .leading, spacing: 4) {
                CrystallizationMetadataRow(
                    label: L10n.CrystallizationReview.modelCallsAvoidedLabel,
                    value: "\(manifest.savings.modelCallsAvoided)"
                )
                CrystallizationMetadataRow(
                    label: L10n.CrystallizationReview.costSavingsLabel,
                    value: String(format: "$%.4f", manifest.savings.estimatedCostUsdAvoided)
                )
                CrystallizationMetadataRow(
                    label: L10n.CrystallizationReview.latencySavingsLabel,
                    value: "\(manifest.savings.wallMsAvoided) ms"
                )
                CrystallizationMetadataRow(
                    label: L10n.CrystallizationReview.remainingModelCallsLabel,
                    value: "\(manifest.savings.remainingModelCalls)"
                )
            }
        }
    }
}

struct CrystallizationDetailShadowBlock: View {
    let manifest: CrystallizationBundleManifest
    let execution: CrystallizationShadowExecution?
    let inFlight: Bool
    let runError: String?
    let onRunShadow: () -> Void

    var body: some View {
        CrystallizationDetailSectionCard(title: L10n.CrystallizationReview.shadowSection) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: manifest.shadow.pass ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .foregroundColor(manifest.shadow.pass ? .green : .red)
                    Text(manifest.shadow.pass
                         ? L10n.CrystallizationReview.shadowPass
                         : L10n.CrystallizationReview.shadowFail)
                        .font(.burin(BurinFontSize.body, weight: .semibold))
                    Spacer()
                    Button(action: onRunShadow) {
                        if inFlight {
                            HStack(spacing: 4) {
                                ProgressView().controlSize(.small)
                                Text(L10n.CrystallizationReview.shadowRunning)
                            }
                        } else {
                            Label(L10n.CrystallizationReview.runShadowButton, systemImage: "play.circle")
                        }
                    }
                    .buttonStyle(.burinStandard)
                    .controlSize(.small)
                    .disabled(inFlight)
                    .accessibilityIdentifier("crystallization.runShadow")
                }
                Text(String(
                    format: L10n.CrystallizationReview.shadowComparedFormat,
                    manifest.shadow.comparedTraces
                ))
                    .font(.burin(BurinFontSize.micro))
                    .foregroundColor(.secondary)
                ForEach(manifest.shadow.failures, id: \.self) { failure in
                    Text("• \(failure)")
                        .font(.burin(BurinFontSize.micro))
                        .foregroundColor(.red)
                }
                if let runError {
                    Text(runError)
                        .font(.burin(BurinFontSize.micro))
                        .foregroundColor(.red)
                }
                if let execution {
                    Divider().padding(.vertical, 2)
                    Text(L10n.CrystallizationReview.shadowReplayHeader)
                        .font(.burin(BurinFontSize.micro, weight: .semibold))
                        .foregroundColor(.secondary)
                    HStack(spacing: 8) {
                        Image(systemName: execution.passed ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                            .foregroundColor(execution.passed ? .green : .red)
                        Text(execution.passed
                             ? L10n.CrystallizationReview.shadowPass
                             : L10n.CrystallizationReview.shadowFail)
                            .font(.burin(BurinFontSize.body, weight: .semibold))
                        Spacer()
                        Text(String(format: L10n.CrystallizationReview.shadowExitCodeFormat, Int(execution.exitCode)))
                            .font(.burin(BurinFontSize.micro, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                    Text(String(
                        format: L10n.CrystallizationReview.shadowComparedFormat,
                        execution.comparedTraces
                    ))
                        .font(.burin(BurinFontSize.micro))
                        .foregroundColor(.secondary)
                    if !execution.stderr.isEmpty {
                        Text(execution.stderr)
                            .font(.burin(BurinFontSize.micro, design: .monospaced))
                            .foregroundColor(.red)
                            .textSelection(.enabled)
                    }
                    if !execution.stdout.isEmpty {
                        Text(execution.stdout)
                            .font(.burin(BurinFontSize.micro, design: .monospaced))
                            .foregroundColor(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }
}

// MARK: - Eval pack / promotion / redaction / actions

struct CrystallizationDetailEvalPackBlock: View {
    let evalPack: CrystallizationBundleEvalPackRef
    let absolutePath: String?

    var body: some View {
        CrystallizationDetailSectionCard(title: L10n.CrystallizationReview.evalPackLabel) {
            VStack(alignment: .leading, spacing: 6) {
                Text(evalPack.path)
                    .font(.burin(BurinFontSize.body, design: .monospaced))
                if let link = evalPack.link, !link.isEmpty {
                    Text(link)
                        .font(.burin(BurinFontSize.micro))
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                }
                if let abs = absolutePath {
                    Button { CrystallizationDetailActions.openFileInEditor(abs) } label: {
                        Label(L10n.CrystallizationReview.evalPackOpen, systemImage: "tray.full")
                    }
                    .buttonStyle(.burinStandard)
                    .controlSize(.small)
                }
            }
        }
    }
}

struct CrystallizationDetailPromotionBlock: View {
    let manifest: CrystallizationBundleManifest

    var body: some View {
        CrystallizationDetailSectionCard(title: L10n.CrystallizationReview.promotionSection) {
            VStack(alignment: .leading, spacing: 4) {
                if let owner = manifest.promotion.owner, !owner.isEmpty {
                    CrystallizationMetadataRow(label: L10n.CrystallizationReview.ownerLabel, value: owner)
                }
                if let approver = manifest.promotion.approver, !approver.isEmpty {
                    CrystallizationMetadataRow(label: L10n.CrystallizationReview.approverLabel, value: approver)
                }
                if let author = manifest.promotion.author, !author.isEmpty {
                    CrystallizationMetadataRow(label: L10n.CrystallizationReview.authorLabel, value: author)
                }
                CrystallizationMetadataRow(
                    label: L10n.CrystallizationReview.rolloutPolicyLabel,
                    value: manifest.promotion.rolloutPolicy
                )
                if let rollback = manifest.promotion.rollbackTarget, !rollback.isEmpty {
                    CrystallizationMetadataRow(
                        label: L10n.CrystallizationReview.rollbackTargetLabel,
                        value: rollback
                    )
                }
                CrystallizationMetadataRow(
                    label: L10n.CrystallizationReview.workflowVersionLabel,
                    value: manifest.promotion.workflowVersion
                )
            }
        }
    }
}

struct CrystallizationDetailRedactionBlock: View {
    let manifest: CrystallizationBundleManifest

    var body: some View {
        CrystallizationDetailSectionCard(title: L10n.CrystallizationReview.redactionSection) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: manifest.redaction.applied ? "lock.shield.fill" : "lock.open")
                        .foregroundColor(manifest.redaction.applied ? .green : .orange)
                    Text(manifest.redaction.applied
                         ? L10n.CrystallizationReview.redactionApplied
                         : L10n.CrystallizationReview.redactionNotApplied)
                        .font(.burin(BurinFontSize.body, weight: .semibold))
                }
                if !manifest.redaction.summary.isEmpty {
                    Text(manifest.redaction.summary)
                        .font(.burin(BurinFontSize.micro))
                        .foregroundColor(.secondary)
                }
                if !manifest.redaction.rules.isEmpty {
                    Text("rules: \(manifest.redaction.rules.joined(separator: ", "))")
                        .font(.burin(BurinFontSize.micro, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                if manifest.redaction.fixtureCount > 0 {
                    Text("\(manifest.redaction.fixtureCount) redacted fixture(s) in bundle")
                        .font(.burin(BurinFontSize.micro))
                        .foregroundColor(.secondary)
                }
            }
        }
    }
}

struct CrystallizationDetailActionsBlock: View {
    let workflowPath: String?
    let onAccept: () -> Void
    let onReject: () -> Void
    let onSnooze: (Date) -> Void

    var body: some View {
        HStack(spacing: BurinSpacing.sm) {
            if let workflowPath {
                Button { CrystallizationDetailActions.openFileInEditor(workflowPath) } label: {
                    Label(L10n.CrystallizationReview.openWorkflow, systemImage: "doc.plaintext")
                }
                .buttonStyle(.burinStandard)
                .controlSize(.regular)
                .accessibilityIdentifier("crystallization.openWorkflow")
            }
            Spacer()
            Menu(L10n.CrystallizationReview.snoozeMenuTitle) {
                Button(L10n.CrystallizationReview.snoozeOneDay) {
                    onSnooze(Date().addingTimeInterval(60 * 60 * 24))
                }
                Button(L10n.CrystallizationReview.snoozeOneWeek) {
                    onSnooze(Date().addingTimeInterval(60 * 60 * 24 * 7))
                }
                Button(L10n.CrystallizationReview.snoozeOneMonth) {
                    onSnooze(Date().addingTimeInterval(60 * 60 * 24 * 30))
                }
            }
            .menuStyle(.borderlessButton)
            .controlSize(.small)
            .accessibilityIdentifier("crystallization.snoozeMenu")
            Button(action: onReject) {
                Label(L10n.CrystallizationReview.rejectButton, systemImage: "xmark.circle")
            }
            .buttonStyle(.burinStandard)
            .controlSize(.regular)
            .accessibilityIdentifier("crystallization.reject")
            Button(action: onAccept) {
                Label(L10n.CrystallizationReview.acceptButton, systemImage: "checkmark.circle")
            }
            .buttonStyle(.burinPrimary)
            .controlSize(.regular)
            .accessibilityIdentifier("crystallization.accept")
        }
        .padding(.top, BurinSpacing.xs)
    }
}

struct CrystallizationDecisionBlock: View {
    let decision: CrystallizationDecisionEntry?
    let onClear: () -> Void

    var body: some View {
        if let decision {
            CrystallizationDetailSectionCard(title: L10n.CrystallizationReview.decisionsSection) {
                VStack(alignment: .leading, spacing: 4) {
                    decisionStatusRow(decision.decision)
                    Text("decided \(formatted(decision.decidedAt))")
                        .font(.burin(BurinFontSize.micro))
                        .foregroundColor(.secondary)
                    Button(action: onClear) {
                        Label(L10n.CrystallizationReview.clearDecisionButton, systemImage: "arrow.uturn.backward")
                    }
                    .buttonStyle(.burinStandard)
                    .controlSize(.small)
                    .accessibilityIdentifier("crystallization.clearDecision")
                }
            }
        }
    }

    @ViewBuilder
    private func decisionStatusRow(_ decision: CrystallizationDecision) -> some View {
        switch decision {
        case .accepted(let destinationPath):
            HStack(spacing: 6) {
                Image(systemName: "checkmark.seal.fill")
                    .foregroundColor(.green)
                Text(L10n.CrystallizationReview.decisionAcceptedBadge.capitalized)
                    .font(.burin(BurinFontSize.body, weight: .semibold))
            }
            if let destinationPath {
                CrystallizationMetadataRow(
                    label: L10n.CrystallizationReview.acceptedDestinationLabel,
                    value: destinationPath
                )
            }
        case .rejected(let reason):
            HStack(spacing: 6) {
                Image(systemName: "xmark.octagon.fill")
                    .foregroundColor(.red)
                Text(L10n.CrystallizationReview.decisionRejectedBadge.capitalized)
                    .font(.burin(BurinFontSize.body, weight: .semibold))
            }
            if let reason, !reason.isEmpty {
                CrystallizationMetadataRow(
                    label: L10n.CrystallizationReview.rejectedReasonLabel,
                    value: reason
                )
            }
        case .snoozed(let until):
            HStack(spacing: 6) {
                Image(systemName: "moon.zzz.fill")
                    .foregroundColor(.orange)
                Text(L10n.CrystallizationReview.decisionSnoozedBadge(until))
                    .font(.burin(BurinFontSize.body, weight: .semibold))
            }
        }
    }

    private func formatted(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}

// MARK: - Action helpers

enum CrystallizationDetailActions {
    static func openFileInEditor(_ absolutePath: String) {
        NotificationCenter.default.post(
            name: .openFileInEditor,
            object: nil,
            userInfo: ["filePath": absolutePath, Notification.isFromPerson: true]
        )
    }

    static func openSourceUrl(_ value: String) {
        if let url = URL(string: value), url.scheme != nil {
            NSWorkspace.shared.open(url)
            return
        }
        if FileManager.default.fileExists(atPath: value) {
            openFileInEditor(value)
        }
    }

    static func copyToClipboard(_ value: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(value, forType: .string)
    }
}

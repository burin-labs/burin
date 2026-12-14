//
//  CrystallizationCompositionOriginView.swift
//  burin
//
//  Renders the Code Mode composition lineage of a crystallization
//  candidate — snippet/binding hashes, per-run audit, and child tool
//  operations recovered from the bundle's redacted fixtures — so
//  reviewers can clearly distinguish bundles mined from composition
//  runs from those mined from ordinary tool transcripts. See
//  [#748] and [harn#1622] for the upstream contract.
//

import SwiftUI
import BurinCore

struct CrystallizationDetailCompositionOriginBlock: View {
    let origin: CrystallizationCompositionOrigin

    var body: some View {
        CrystallizationDetailSectionCard(
            title: L10n.CrystallizationReview.compositionOriginSection,
            accent: .teal
        ) {
            VStack(alignment: .leading, spacing: 4) {
                summaryRows
                if !origin.runs.isEmpty {
                    Divider().padding(.vertical, 4)
                    Text(L10n.CrystallizationReview.compositionRunsHeader)
                        .font(.burin(BurinFontSize.body, weight: .semibold))
                        .foregroundColor(.teal)
                    ForEach(origin.runs) { run in
                        CrystallizationCompositionRunRow(run: run)
                    }
                }
            }
        }
        .accessibilityIdentifier("crystallization.compositionOrigin")
    }

    @ViewBuilder
    private var summaryRows: some View {
        CrystallizationMetadataRow(
            label: L10n.CrystallizationReview.compositionRunsLabel,
            value: "\(origin.runCount)"
        )
        CrystallizationMetadataRow(
            label: L10n.CrystallizationReview.compositionLanguagesLabel,
            value: origin.languages.isEmpty ? "—" : origin.languages.joined(separator: ", ")
        )
        CrystallizationMetadataRow(
            label: L10n.CrystallizationReview.compositionCeilingLabel,
            value: origin.requestedSideEffectCeilings.isEmpty
                ? "—"
                : origin.requestedSideEffectCeilings.joined(separator: ", ")
        )
        CrystallizationMetadataRow(
            label: L10n.CrystallizationReview.compositionSnippetHashLabel,
            value: origin.snippetHashes.isEmpty ? "—" : origin.snippetHashes.joined(separator: ", ")
        )
        CrystallizationMetadataRow(
            label: L10n.CrystallizationReview.compositionBindingHashLabel,
            value: origin.bindingManifestHashes.isEmpty
                ? "—"
                : origin.bindingManifestHashes.joined(separator: ", ")
        )
        if !origin.compositionSchemaVersions.isEmpty {
            CrystallizationMetadataRow(
                label: L10n.CrystallizationReview.compositionSchemaVersionLabel,
                value: origin.compositionSchemaVersions.map(String.init).joined(separator: ", ")
            )
        }
        CrystallizationMetadataRow(
            label: L10n.CrystallizationReview.compositionChildToolsLabel,
            value: origin.childToolNames.isEmpty ? "—" : origin.childToolNames.joined(separator: ", ")
        )
        CrystallizationMetadataRow(
            label: L10n.CrystallizationReview.compositionAllOkLabel,
            value: origin.allRunsOk
                ? L10n.CrystallizationReview.compositionRunStatusOk
                : L10n.CrystallizationReview.compositionRunStatusFailed
        )
    }
}

private struct CrystallizationCompositionRunRow: View {
    let run: CrystallizationCompositionRun

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: run.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .foregroundColor(run.ok ? .green : .red)
                Text(run.runId)
                    .font(.burin(BurinFontSize.body, weight: .medium, design: .monospaced))
                Spacer()
                Text(run.traceId)
                    .font(.burin(BurinFontSize.micro, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            if let category = run.failureCategory, !category.isEmpty {
                Text("failure: \(category)")
                    .font(.burin(BurinFontSize.micro))
                    .foregroundColor(.red)
            }
            if run.childOperations.isEmpty {
                Text("\(run.childCount) child operation(s) — no audit recovered")
                    .font(.burin(BurinFontSize.micro))
                    .foregroundColor(.secondary)
            } else {
                Text(L10n.CrystallizationReview.compositionChildOperationsHeader)
                    .font(.burin(BurinFontSize.micro, weight: .semibold))
                    .foregroundColor(.secondary)
                ForEach(run.childOperations.sorted { $0.operationIndex < $1.operationIndex }) { child in
                    CrystallizationCompositionChildRow(child: child)
                }
            }
        }
        .padding(BurinSpacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BurinColors.surfaceSubtle.opacity(0.5))
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.sm)
                .stroke(Color.teal.opacity(0.4), lineWidth: 1)
        )
        .continuousCornerRadius(BurinCornerRadius.sm)
    }
}

private struct CrystallizationCompositionChildRow: View {
    let child: CrystallizationCompositionChildOperation

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Text("#\(child.operationIndex)")
                .font(.burin(BurinFontSize.micro, weight: .semibold))
                .foregroundColor(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(child.toolName)
                    .font(.burin(BurinFontSize.body, design: .monospaced))
                Text(child.toolCallId)
                    .font(.burin(BurinFontSize.micro, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if let level = child.requestedSideEffectLevel, !level.isEmpty {
                Text(level)
                    .font(.burin(BurinFontSize.micro, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            if let status = child.status, !status.isEmpty {
                Text(status)
                    .font(.burin(BurinFontSize.micro, design: .monospaced))
                    .foregroundColor(.secondary)
            }
        }
    }
}

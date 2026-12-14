//
//  CrystallizationCandidateReport.swift
//  BurinCore
//
//  Headless renderer that turns a `CrystallizationBundleRecord` into
//  text suitable for the host/TUI inspect surfaces. The IDE renders the
//  same data through SwiftUI views in `Views/Crystallization/`; both
//  surfaces share the bundle decoder so changes to the schema flow
//  through one place.
//

import Foundation

public enum CrystallizationCandidateReport {

    /// Render the crystallization candidate as a multi-section plain-text
    /// report covering the deterministic plan, fuzzy checkpoints,
    /// approvals, side effects, capabilities, secrets, savings, shadow
    /// status, fixtures, and promotion metadata. Mirrors the data the
    /// IDE's `CrystallizationCandidateDetailView` exposes.
    public static func render(_ record: CrystallizationBundleRecord) -> String {
        let manifest = record.manifest
        let compositionOrigin = record.compositionOrigin()
        var lines: [String] = []

        lines.append("Candidate \(manifest.title.isEmpty ? manifest.workflow.name : manifest.title)")
        lines.append(
            "id \(manifest.candidateId), external \(manifest.externalKey), kind \(manifest.kind.rawValue), risk \(manifest.riskLevel)"
        )
        if compositionOrigin != nil {
            lines.append("origin composition_run (Code Mode crystallization candidate)")
        }
        lines.append(
            String(
                format: "confidence %.2f, generated %@",
                manifest.confidence,
                manifest.generatedAt
            )
        )
        lines.append(
            "workflow \(manifest.workflow.name) v\(manifest.workflow.packageVersion), package \(manifest.workflow.packageName)"
        )
        if let team = manifest.team, !team.isEmpty { lines.append("team \(team)") }
        if let repo = manifest.repo, !repo.isEmpty { lines.append("repo \(repo)") }
        lines.append("bundle dir \(record.directory)")

        if let compositionOrigin {
            appendSection(into: &lines, title: "Source composition") {
                renderCompositionOrigin(compositionOrigin)
            }
        }

        appendSection(into: &lines, title: "Deterministic plan") {
            renderSteps(manifest.deterministicSteps)
        }
        appendSection(into: &lines, title: "Agentic checkpoints") {
            renderSteps(manifest.fuzzySteps)
        }
        appendSection(into: &lines, title: "Approvals") {
            renderApprovals(manifest)
        }
        appendSection(into: &lines, title: "Side effects") {
            renderSideEffects(manifest.sideEffects)
        }
        appendSection(into: &lines, title: "Capabilities") {
            manifest.capabilities.isEmpty ? ["- none"] : manifest.capabilities.map { "- \($0)" }
        }
        appendSection(into: &lines, title: "Required secrets") {
            manifest.requiredSecrets.isEmpty ? ["- none"] : manifest.requiredSecrets.map { "- \($0)" }
        }
        appendSection(into: &lines, title: "Source traces") {
            renderSourceTraces(manifest.sourceTraces)
        }
        appendSection(into: &lines, title: "Savings") {
            renderSavings(manifest.savings)
        }
        appendSection(into: &lines, title: "Shadow") {
            renderShadow(manifest.shadow)
        }
        appendSection(into: &lines, title: "Fixtures") {
            renderFixtures(manifest.fixtures, paths: record.fixturePaths)
        }
        appendSection(into: &lines, title: "Promotion") {
            renderPromotion(manifest.promotion)
        }
        appendSection(into: &lines, title: "Redaction") {
            renderRedaction(manifest.redaction)
        }
        if !manifest.warnings.isEmpty {
            appendSection(into: &lines, title: "Warnings") {
                manifest.warnings.map { "- \($0)" }
            }
        }
        if !manifest.rejectionReasons.isEmpty {
            appendSection(into: &lines, title: "Rejection reasons") {
                manifest.rejectionReasons.map { "- \($0)" }
            }
        }

        if record.evalPackPath != nil {
            appendSection(into: &lines, title: "Eval pack") {
                ["- \(record.evalPackPath ?? "")"]
            }
        }

        return lines.joined(separator: "\n")
    }

    private static func appendSection(
        into lines: inout [String],
        title: String,
        body: () -> [String]
    ) {
        let rows = body()
        guard !rows.isEmpty else { return }
        lines.append("")
        lines.append(title)
        lines.append(contentsOf: rows)
    }

    private static func renderSteps(_ steps: [CrystallizationBundleStep]) -> [String] {
        guard !steps.isEmpty else { return ["- none"] }
        return steps.sorted { $0.index < $1.index }.map { step in
            var summary = "- \(step.index). [\(step.kind)] \(step.name)"
            if !step.parameterRefs.isEmpty {
                summary += ", params \(step.parameterRefs.joined(separator: ", "))"
            }
            if let approval = step.approval, approval.required {
                summary += ", approval required"
                if let approver = approval.approver, !approver.isEmpty {
                    summary += " (\(approver))"
                }
            }
            if !step.capabilities.isEmpty {
                summary += ", capabilities \(step.capabilities.joined(separator: ", "))"
            }
            return summary
        }
    }

    private static func renderApprovals(_ manifest: CrystallizationBundleManifest) -> [String] {
        let approvalSteps = manifest.allSteps.filter { $0.approval?.required == true }
        guard !approvalSteps.isEmpty else { return ["- none required"] }
        return approvalSteps.map { step in
            let approval = step.approval
            var line = "- \(step.index). \(step.name)"
            if let prompt = approval?.prompt, !prompt.isEmpty {
                line += ", \(prompt)"
            }
            if let boundary = approval?.boundary, !boundary.isEmpty {
                line += ", boundary \(boundary)"
            }
            if let approver = approval?.approver, !approver.isEmpty {
                line += ", approver \(approver)"
            }
            return line
        }
    }

    private static func renderSideEffects(_ sideEffects: [CrystallizationSideEffect]) -> [String] {
        guard !sideEffects.isEmpty else { return ["- none"] }
        return sideEffects.map { effect in
            var line = "- \(effect.kind) → \(effect.target)"
            if let capability = effect.capability, !capability.isEmpty {
                line += ", capability \(capability)"
            }
            if let mutation = effect.mutation, !mutation.isEmpty {
                line += ", mutation \(mutation)"
            }
            return line
        }
    }

    private static func renderSourceTraces(_ traces: [CrystallizationBundleSourceTrace]) -> [String] {
        guard !traces.isEmpty else { return ["- none"] }
        return traces.map { trace in
            var line = "- \(trace.traceId), hash \(trace.sourceHash.prefix(12))"
            if let url = trace.sourceUrl, !url.isEmpty {
                line += ", \(url)"
            }
            if let fixture = trace.fixturePath, !fixture.isEmpty {
                line += ", fixture \(fixture)"
            }
            return line
        }
    }

    private static func renderSavings(_ savings: CrystallizationSavingsEstimate) -> [String] {
        [
            "- model calls avoided: \(savings.modelCallsAvoided)",
            "- input tokens avoided: \(savings.inputTokensAvoided)",
            "- output tokens avoided: \(savings.outputTokensAvoided)",
            String(format: "- estimated cost USD avoided: %.4f", savings.estimatedCostUsdAvoided),
            "- wall ms avoided: \(savings.wallMsAvoided)",
            String(format: "- cpu runtime cost USD: %.4f", savings.cpuRuntimeCostUsd),
            "- remaining model calls: \(savings.remainingModelCalls)"
        ]
    }

    private static func renderShadow(_ shadow: CrystallizationShadowRunReport) -> [String] {
        var lines = [
            "- pass: \(shadow.pass)",
            "- compared traces: \(shadow.comparedTraces)"
        ]
        if !shadow.failures.isEmpty {
            lines.append("- failures:")
            lines.append(contentsOf: shadow.failures.map { "  • \($0)" })
        }
        if !shadow.traces.isEmpty {
            lines.append("- traces:")
            for trace in shadow.traces {
                lines.append("  • \(trace.traceId) → \(trace.pass ? "pass" : "fail")")
                for detail in trace.details {
                    lines.append("    • \(detail)")
                }
            }
        }
        return lines
    }

    private static func renderFixtures(_ fixtures: [CrystallizationBundleFixtureRef], paths: [String]) -> [String] {
        guard !fixtures.isEmpty else { return ["- none"] }
        return zip(fixtures, paths).map { fixture, path in
            "- \(fixture.traceId) → \(path), \(fixture.redacted ? "redacted" : "raw")"
        }
    }

    private static func renderPromotion(_ promotion: CrystallizationBundlePromotion) -> [String] {
        var lines = [
            "- rollout policy: \(promotion.rolloutPolicy)",
            "- workflow version: \(promotion.workflowVersion)",
            "- package: \(promotion.packageName)",
            "- created at: \(promotion.createdAt)"
        ]
        if let owner = promotion.owner, !owner.isEmpty { lines.append("- owner: \(owner)") }
        if let approver = promotion.approver, !approver.isEmpty { lines.append("- approver: \(approver)") }
        if let author = promotion.author, !author.isEmpty { lines.append("- author: \(author)") }
        if let rollback = promotion.rollbackTarget, !rollback.isEmpty {
            lines.append("- rollback target: \(rollback)")
        }
        return lines
    }

    private static func renderCompositionOrigin(
        _ origin: CrystallizationCompositionOrigin
    ) -> [String] {
        var lines = [
            "- runs: \(origin.runCount)",
            "- languages: \(origin.languages.isEmpty ? "—" : origin.languages.joined(separator: ", "))",
            "- side-effect ceiling: \(origin.requestedSideEffectCeilings.isEmpty ? "—" : origin.requestedSideEffectCeilings.joined(separator: ", "))",
            "- snippet hash: \(origin.snippetHashes.isEmpty ? "—" : origin.snippetHashes.joined(separator: ", "))",
            "- binding manifest hash: \(origin.bindingManifestHashes.isEmpty ? "—" : origin.bindingManifestHashes.joined(separator: ", "))",
            "- child tools: \(origin.childToolNames.isEmpty ? "—" : origin.childToolNames.joined(separator: ", "))",
            "- all runs ok: \(origin.allRunsOk)"
        ]
        if !origin.runs.isEmpty {
            lines.append("- runs:")
            for run in origin.runs {
                lines.append("  • \(run.runId) (\(run.traceId)), children \(run.childOperations.count)/\(run.childCount), ok \(run.ok)")
                for child in run.childOperations.sorted(by: { $0.operationIndex < $1.operationIndex }) {
                    var line = "    • \(child.operationIndex). \(child.toolName) [\(child.toolCallId)]"
                    if let level = child.requestedSideEffectLevel, !level.isEmpty {
                        line += ", ceiling \(level)"
                    }
                    if let status = child.status, !status.isEmpty {
                        line += ", status \(status)"
                    }
                    lines.append(line)
                }
            }
        }
        return lines
    }

    private static func renderRedaction(_ redaction: CrystallizationBundleRedactionSummary) -> [String] {
        var lines = [
            "- applied: \(redaction.applied)",
            "- summary: \(redaction.summary)",
            "- fixture count: \(redaction.fixtureCount)"
        ]
        if !redaction.rules.isEmpty {
            lines.append("- rules: \(redaction.rules.joined(separator: ", "))")
        }
        return lines
    }
}

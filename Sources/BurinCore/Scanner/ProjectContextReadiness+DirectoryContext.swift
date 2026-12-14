//
//  ProjectContextReadiness+DirectoryContext.swift
//  BurinCore
//
//  Directory-context readiness and documentation-drift projection.
//

import Foundation

extension ProjectContextReadiness {
    static func contextDigestComponent(
        projectRoot: String,
        metadataStore: DirectoryMetadataStore,
        intake: ProjectIntakeStatus,
        drift: ContextDigestDriftInventory
    ) -> ProjectContextReadinessComponent {
        let inventory = ContextDigestInventory.capture(
            projectRoot: projectRoot,
            metadataStore: metadataStore
        )
        let manifestArtifacts = ContextDigestManifest.load(projectRoot: projectRoot)?.artifacts ?? []
        var artifactsByFile: [String: ContextDigestManifest.Artifact] = [:]
        for artifact in manifestArtifacts where artifactsByFile[artifact.file] == nil {
            artifactsByFile[artifact.file] = artifact
        }
        let names = inventory.names
        let staleNames = Set(inventory.staleNames)
        let state = names.isEmpty ? "missing" : (staleNames.isEmpty && drift.driftCount == 0) ? "ready" : "stale"
        let gaps = names.isEmpty
            ? ["Generate context digests so learned conventions can enter prompts as stable artifacts."]
            : staleDigestGaps(staleNames.count) + contextDigestDriftGaps(drift)

        let kind = ContextArtifactKind.contextDigest
        return ProjectContextReadinessComponent(
            id: kind.componentId,
            title: kind.componentTitle,
            state: state,
            summary: contextDigestSummary(intake: intake, drift: drift),
            count: names.count,
            stale: !staleNames.isEmpty || drift.driftCount > 0,
            gaps: gaps,
            artifacts: names.prefix(10).map { name in
                contextDigestArtifact(
                    name: name,
                    projectRoot: projectRoot,
                    artifact: artifactsByFile[name],
                    isStale: staleNames.contains(name),
                    driftCount: drift.records.filter { $0.artifactFile == name }.count
                )
            }
        )
    }

    private static func contextDigestArtifact(
        name: String,
        projectRoot: String,
        artifact: ContextDigestManifest.Artifact?,
        isStale: Bool,
        driftCount: Int
    ) -> ProjectContextReadinessArtifact {
        let relativePath = ".burin/context-digests/\(name)"
        let title = artifact.map {
            "\($0.outputRole.capitalized) directory context for \($0.pathScope)"
        } ?? firstMarkdownTitle(projectRoot: projectRoot, relativePath: relativePath) ?? name
        let detail = artifact.map {
            [
                "language=\($0.language)",
                "role=\($0.outputRole)",
                "scope=\($0.pathScope)",
                "tokens=\($0.tokenCount)",
                driftCount > 0 ? "drift=\(driftCount)" : nil
            ].compactMap { $0 }.joined(separator: ", ")
        } ?? "Generated convention digest"

        return ProjectContextReadinessArtifact(
            id: "digest:\(name.replacingOccurrences(of: ".md", with: ""))",
            kind: .contextDigest,
            title: title,
            source: artifact?.source ?? "context_digest_generator",
            freshness: isStale || driftCount > 0 ? "stale" : "ready",
            relativePath: relativePath,
            detail: detail,
            provenance: artifact.map { "metadata:\($0.sourceMetadataDirectories.joined(separator: ","))" }
        )
    }

    private static func staleDigestGaps(_ count: Int) -> [String] {
        guard count > 0 else { return [] }
        let plural = count == 1 ? "" : "s"
        return ["Refresh \(count) context digest\(plural) after metadata changes."]
    }

    private static func contextDigestDriftGaps(_ drift: ContextDigestDriftInventory) -> [String] {
        guard drift.driftCount > 0 else { return [] }
        let plural = drift.driftCount == 1 ? "" : "s"
        return [
            "Review \(drift.driftCount) stale or unverified directory-context claim\(plural)."
        ]
    }

    private static func contextDigestSummary(
        intake: ProjectIntakeStatus,
        drift: ContextDigestDriftInventory
    ) -> String {
        let plural = intake.contextDigestCount == 1 ? "" : "s"
        var parts = ["\(intake.contextDigestCount) digest\(plural)"]
        if intake.staleContextDigestCount > 0 {
            parts.append("\(intake.staleContextDigestCount) stale")
        }
        if drift.driftCount > 0 {
            parts.append("\(drift.driftCount) drift")
        }
        return parts.joined(separator: ", ")
    }

    private static func firstMarkdownTitle(projectRoot: String, relativePath: String) -> String? {
        let path = (projectRoot as NSString).appendingPathComponent(relativePath)
        guard let body = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        return body
            .components(separatedBy: .newlines)
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }?
            .replacingOccurrences(of: "^#+\\s*", with: "", options: .regularExpression)
    }
}

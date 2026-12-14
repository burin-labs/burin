//
//  ConversationExporter.swift
//  burin
//
//  Exports a conversation to a markdown file. Includes debug entries when
//  debug mode is enabled. Triggered by Cmd+Shift+E.
//

import Foundation

import BurinCore

struct ConversationExporter {

    static func exportMarkdown(entries: [ChatEntry], includeDebug: Bool) -> String {
        let formatter = ISO8601DateFormatter()
        var md = "# Conversation transcript\n"
        md += "Exported: \(formatter.string(from: Date()))\n\n"

        for entry in entries {
            if entry.isInternalStep && !includeDebug { continue }
            if entry.kind == .pipelinePhase && !includeDebug { continue }

            md += formatEntry(entry)

            if let usage = entry.tokenUsage {
                md += "_Tokens: \(usage.inputTokens) in / \(usage.outputTokens) out_\n\n"
            }
        }
        return md
    }

    private static func formatEntry(_ entry: ChatEntry) -> String {
        switch entry.kind {
        case .userMessage:
            return "## User\n\n\(entry.text)\n\n"

        case .assistantText:
            return "## Assistant\n\n\(entry.text)\n\n"

        case .plannerQuestion:
            let answer = entry.toolResult.map { "\n\nAnswer: \($0)" } ?? ""
            return "## Planner Question\n\n\(entry.text)\(answer)\n\n"

        case .plannerPlan:
            return "## Planner Plan\n\n```json\n\(entry.text)\n```\n\n"

        case .toolCall:
            var result = "### Tool: \(entry.toolName ?? "unknown")\n"
            if let input = entry.toolInput { result += "Input: `\(input)`\n" }
            if let json = entry.toolInputJson { result += "```json\n\(json)\n```\n" }
            if let toolResult = entry.toolResult {
                result += "```\n\(toolResult)\n```\n"
            }
            return result + "\n"

        case .thinkingStep:
            return "<details><summary>Thinking</summary>\n\n\(entry.text)\n\n</details>\n\n"

        case .pipelinePhase:
            if entry.isInternalStep {
                var result = "### Debug: \(entry.toolName ?? "step") — \(entry.text)\n"
                if let detail = entry.debugDetail {
                    result += "```\n\(detail)\n```\n"
                }
                return result + "\n"
            } else {
                return "> Phase: \(entry.text)\n\n"
            }

        case .subAgentActivity:
            return "> Sub-agent: \(entry.text)\n\n"

        case .explorationResult:
            return "> Exploration: \(entry.text)\n\n"

        case .artifact:
            return artifactMarkdown(entry)
        }
    }

    /// Export an agent-emitted artifact. Mermaid round-trips as a fenced
    /// ```mermaid block so re-import renders it live; every other kind
    /// exports its Harn-supplied degraded `fallback` text.
    private static func artifactMarkdown(_ entry: ChatEntry) -> String {
        guard let artifact = entry.artifact else {
            return "> Artifact: \(entry.text)\n\n"
        }
        let heading = artifact.title ?? "Artifact (\(artifact.kind.rawValue))"
        if let code = artifact.mermaidCode, !code.isEmpty {
            return "### \(heading)\n\n```mermaid\n\(code)\n```\n\n"
        }
        if case .file = artifact.kind {
            return fileArtifactMarkdown(artifact, heading: heading)
        }
        let body = artifact.fallback.isEmpty ? "(no preview available)" : artifact.fallback
        return "### \(heading)\n\n```\n\(body)\n```\n\n"
    }

    private static func fileArtifactMarkdown(_ artifact: ArtifactEntry, heading: String) -> String {
        var lines = ["### \(heading)", ""]
        let label = artifact.fileName ?? heading
        if let uri = artifact.fileURI {
            lines.append("- File: [\(label)](\(uri))")
        } else if let path = artifact.filePath {
            lines.append("- File: `\(path)`")
        } else {
            lines.append("- File: \(label)")
        }
        lines.append("- MIME: `\(artifact.mimeType)`")
        if let sizeBytes = artifact.fileSizeBytes {
            lines.append("- Size: \(sizeBytes) bytes")
        }
        if let sha256 = artifact.fileSHA256 {
            lines.append("- SHA-256: `\(sha256)`")
        }
        if let description = artifact.fileDescription {
            lines.append("")
            lines.append(description)
        }
        return lines.joined(separator: "\n") + "\n\n"
    }

}

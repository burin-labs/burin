//
//  MarkdownPlanLiveCompose.swift
//  BurinApp
//
//  Runs the editable markdown-plan inference one-shot through Harn.
//

import Foundation
import BurinCore

enum MarkdownPlanLiveCompose {
    static func infer(
        projectRoot: String,
        title: String,
        body: String = "",
        richness: MarkdownPlanRichness,
        links: [MarkdownPlanLink] = []
    ) async -> MarkdownPlanDocument? {
        let input = MarkdownPlanInferenceInput(
            title: title,
            body: body,
            richness: richness,
            links: links
        )
        let extraEnvironment = await HarnLLMEnvironment.build()
        // The runner is built inside the `@Sendable` driver closure so the
        // closure captures only Sendable values (`projectRoot`,
        // `extraEnvironment`) rather than the non-Sendable runner itself.
        let driver: MarkdownPlanDriver = { prompt, schema in
            let runner = LightweightPipelineRunner(
                projectRoot: projectRoot,
                extraEnvironment: extraEnvironment
            )
            let raw = (try? await runner.run(
                pipeline: "oneshot/compose-markdown-plan",
                input: .dict([
                    "prompt": .string(prompt),
                    "schema": HarnValue.fromACPValue(schema)
                ])
            )) ?? ""
            let cleaned = stripCodeFences(raw)
            guard let data = cleaned.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data),
                  let value = ACPValue(jsonObject: json) else {
                throw MarkdownPlanComposerError.malformedResponse(
                    "compose-markdown-plan pipeline returned unparseable output"
                )
            }
            return value
        }
        return try? await MarkdownPlanComposer().infer(input: input, via: driver)
    }

    static func fallbackDocument(
        title: String,
        body: String,
        richness: MarkdownPlanRichness,
        links: [MarkdownPlanLink] = []
    ) -> MarkdownPlanDocument {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = trimmedTitle.isEmpty ? "Plan" : trimmedTitle
        var lines = [
            "# \(displayTitle)",
            "",
            "## Steps",
            "- [ ] Research the current implementation.",
            "- [ ] Make the smallest scoped change that satisfies the goal.",
            "- [ ] Verify the behavior end to end."
        ]
        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedBody.isEmpty {
            lines.append("")
            lines.append("## Context")
            lines.append(trimmedBody)
        }
        return MarkdownPlanDocument(
            title: displayTitle,
            bodyMarkdown: lines.joined(separator: "\n"),
            sourceTitle: title,
            sourceBody: body,
            richness: richness,
            links: links
        )
    }

    static func stripCodeFences(_ text: String) -> String {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("```") else { return trimmed }
        if let firstNewline = trimmed.firstIndex(of: "\n") {
            trimmed = String(trimmed[trimmed.index(after: firstNewline)...])
        } else {
            trimmed = String(trimmed.dropFirst(3).drop(while: { $0.isLetter || $0.isNumber }))
        }
        if trimmed.hasSuffix("```") {
            trimmed = String(trimmed.dropLast(3))
        }
        return trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

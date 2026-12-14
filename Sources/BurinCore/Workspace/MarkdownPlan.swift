//
//  MarkdownPlan.swift
//  BurinCore
//
//  Editable markdown plans. The markdown is the user-owned source of truth;
//  this file projects it onto Harn's canonical harn.plan.v1 artifact shape so
//  edited order and constraints feed the existing agent execution path.
//

import Foundation

public enum MarkdownPlanRichness: String, Codable, Sendable, CaseIterable {
    case broad
    case shovelReady = "shovel_ready"

    public var displayTitle: String {
        switch self {
        case .broad: return "Broad"
        case .shovelReady: return "Shovel-ready"
        }
    }
}

public struct MarkdownPlanLink: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case ticket
        case canvas
        case page
    }

    public let kind: Kind
    public let title: String
    public let uri: String
    public let detail: String?

    public var id: String { uri }

    public init(kind: Kind, title: String, uri: String, detail: String? = nil) {
        self.kind = kind
        self.title = title
        self.uri = uri
        self.detail = detail
    }
}

public struct MarkdownPlanDocument: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public var title: String
    public var bodyMarkdown: String
    public var sourceTitle: String?
    public var sourceBody: String?
    public var richness: MarkdownPlanRichness
    public var links: [MarkdownPlanLink]
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        title: String,
        bodyMarkdown: String,
        sourceTitle: String? = nil,
        sourceBody: String? = nil,
        richness: MarkdownPlanRichness = .shovelReady,
        links: [MarkdownPlanLink] = [],
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.bodyMarkdown = bodyMarkdown
        self.sourceTitle = sourceTitle
        self.sourceBody = sourceBody
        self.richness = richness
        self.links = links
        self.updatedAt = updatedAt
    }

    public func updatingMarkdown(_ markdown: String, updatedAt: Date = Date()) -> MarkdownPlanDocument {
        var copy = self
        copy.bodyMarkdown = markdown
        copy.updatedAt = updatedAt
        return copy
    }
}

public struct MarkdownPlanProjection: Sendable, Equatable {
    public struct Step: Sendable, Equatable {
        public let id: String
        public let content: String
        public let status: DayPlanStepStatus

        public init(id: String, content: String, status: DayPlanStepStatus) {
            self.id = id
            self.content = content
            self.status = status
        }
    }

    public let title: String
    public let markdown: String
    public let steps: [Step]
    public let constraints: [String]
    public let openQuestions: [String]
    public let verificationCommands: [String]
    public let links: [MarkdownPlanLink]

    public init(
        title: String,
        markdown: String,
        steps: [Step],
        constraints: [String],
        openQuestions: [String],
        verificationCommands: [String],
        links: [MarkdownPlanLink]
    ) {
        self.title = title
        self.markdown = markdown
        self.steps = steps
        self.constraints = constraints
        self.openQuestions = openQuestions
        self.verificationCommands = verificationCommands
        self.links = links
    }
}

public enum MarkdownPlanParser {
    public static func project(
        markdown: String,
        title fallbackTitle: String = "Editable markdown plan",
        links: [MarkdownPlanLink] = []
    ) -> MarkdownPlanProjection {
        let lines = markdown.components(separatedBy: .newlines)
        var currentHeading = ""
        var inferredTitle = fallbackTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        var steps: [MarkdownPlanProjection.Step] = []
        var constraints: [String] = []
        var questions: [String] = []
        var verification: [String] = []
        var seenStepIDs: [String: Int] = [:]

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let heading = heading(from: trimmed) {
                currentHeading = heading.text
                if heading.level == 1 || inferredTitle.isEmpty || inferredTitle == "Editable markdown plan" {
                    inferredTitle = heading.text
                }
                continue
            }
            guard !isIndentedListItem(line) else { continue }
            guard let item = listItem(trimmed) else { continue }
            switch section(for: currentHeading) {
            case .constraints:
                constraints.append(item.text)
            case .questions:
                questions.append(item.text)
            case .verification:
                verification.append(item.text)
            case .steps:
                let baseID = stableStepID(item.text)
                let duplicateCount = seenStepIDs[baseID, default: 0]
                seenStepIDs[baseID] = duplicateCount + 1
                let id = duplicateCount == 0 ? baseID : "\(baseID)-\(duplicateCount + 1)"
                steps.append(MarkdownPlanProjection.Step(
                    id: id,
                    content: item.text,
                    status: item.status
                ))
            }
        }

        return MarkdownPlanProjection(
            title: inferredTitle.isEmpty ? "Editable markdown plan" : inferredTitle,
            markdown: markdown,
            steps: steps,
            constraints: constraints,
            openQuestions: questions,
            verificationCommands: verification,
            links: links
        )
    }

    public static func markdown(from plan: DayPlan) -> String {
        var lines: [String] = []
        let objective = plan.objective.trimmingCharacters(in: .whitespacesAndNewlines)
        lines.append("# \(objective.isEmpty ? "Day Plan" : objective)")
        lines.append("")
        lines.append("## Steps")
        for item in plan.items {
            let marker = item.status == .completed ? "- [x]" : "- [ ]"
            lines.append("\(marker) \(item.summary)")
            var sidecar = [
                "root: \(item.root.path)",
                "risk: \(item.riskClass.rawValue)",
                "cost: \(item.estimatedCostClass.rawValue)"
            ]
            if !item.dependencies.isEmpty {
                sidecar.append("deps: \(item.dependencies.joined(separator: ", "))")
            }
            if !item.fileScope.isEmpty {
                sidecar.append("files: \(item.fileScope.joined(separator: ", "))")
            }
            lines.append("  - \(sidecar.joined(separator: "; "))")
        }
        return lines.joined(separator: "\n")
    }

    private enum Section {
        case steps
        case constraints
        case questions
        case verification
    }

    private struct ParsedListItem {
        let text: String
        let status: DayPlanStepStatus
    }

    private struct ParsedHeading {
        let level: Int
        let text: String
    }

    private static func heading(from line: String) -> ParsedHeading? {
        guard line.hasPrefix("#") else { return nil }
        let level = line.prefix(while: { $0 == "#" }).count
        let heading = line.drop(while: { $0 == "#" })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return heading.isEmpty ? nil : ParsedHeading(level: level, text: heading)
    }

    private static func section(for heading: String) -> Section {
        let normalized = heading.lowercased()
        if normalized.contains("constraint")
            || normalized.contains("requirement")
            || normalized.contains("guardrail") {
            return .constraints
        }
        if normalized.contains("question") || normalized.contains("unknown") {
            return .questions
        }
        if normalized.contains("verify")
            || normalized.contains("verification")
            || normalized.contains("validation")
            || normalized.contains("test") {
            return .verification
        }
        return .steps
    }

    private static func listItem(_ line: String) -> ParsedListItem? {
        guard !line.isEmpty else { return nil }
        if let task = taskListItem(line) {
            return task
        }
        if let unordered = dropPrefix(from: line, prefixes: ["- ", "* ", "+ "]) {
            return cleanedListItem(unordered, status: .pending)
        }
        if let ordered = orderedListItem(line) {
            return cleanedListItem(ordered, status: .pending)
        }
        return nil
    }

    private static func isIndentedListItem(_ line: String) -> Bool {
        guard line.first?.isWhitespace == true else { return false }
        return listItem(line.trimmingCharacters(in: .whitespaces)) != nil
    }

    private static func taskListItem(_ line: String) -> ParsedListItem? {
        let lowercased = line.lowercased()
        for prefix in ["- [ ] ", "* [ ] ", "+ [ ] "] where lowercased.hasPrefix(prefix) {
            return cleanedListItem(String(line.dropFirst(prefix.count)), status: .pending)
        }
        for prefix in ["- [x] ", "* [x] ", "+ [x] "] where lowercased.hasPrefix(prefix) {
            return cleanedListItem(String(line.dropFirst(prefix.count)), status: .completed)
        }
        return nil
    }

    private static func orderedListItem(_ line: String) -> String? {
        var index = line.startIndex
        var sawDigit = false
        while index < line.endIndex, line[index].isNumber {
            sawDigit = true
            index = line.index(after: index)
        }
        guard sawDigit,
              index < line.endIndex,
              line[index] == "." || line[index] == ")"
        else {
            return nil
        }
        index = line.index(after: index)
        guard index < line.endIndex, line[index].isWhitespace else { return nil }
        return String(line[index...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func dropPrefix(from line: String, prefixes: [String]) -> String? {
        for prefix in prefixes where line.hasPrefix(prefix) {
            return String(line.dropFirst(prefix.count))
        }
        return nil
    }

    private static func cleanedListItem(
        _ text: String,
        status: DayPlanStepStatus
    ) -> ParsedListItem? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : ParsedListItem(text: trimmed, status: status)
    }

    private static func stableStepID(_ text: String) -> String {
        let slug = text.lowercased()
            .unicodeScalars
            .map { scalar -> Character in
                CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : "-"
            }
            .reduce(into: "") { partial, character in
                if character == "-", partial.last == "-" {
                    return
                }
                partial.append(character)
            }
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return slug.isEmpty ? "step" : String(slug.prefix(48))
    }
}

public enum MarkdownPlanReminder {
    public static let tag = "markdown_plan"

    public static func planArtifact(
        markdown: String,
        title: String = "Editable markdown plan",
        links: [MarkdownPlanLink] = []
    ) -> ACPValue {
        let projection = MarkdownPlanParser.project(markdown: markdown, title: title, links: links)
        return .object([
            "_type": .string("plan_artifact"),
            "schema_version": .string("harn.plan.v1"),
            "id": .string(tag),
            "tool": .string("markdown_plan"),
            "title": .string(projection.title),
            "summary": .string(projection.title),
            "steps": .array(projection.steps.map(planStep)),
            "assumptions": .array(projection.constraints.map(ACPValue.string)),
            "open_questions": .array(projection.openQuestions.map(ACPValue.string)),
            "verification_commands": .array(projection.verificationCommands.map(ACPValue.string)),
            "approval": .object(["state": .string("approved")])
        ])
    }

    public static func reminderBody(_ document: MarkdownPlanDocument) -> String {
        let artifact = planArtifactJSON(document)
        let links = linkMarkdown(document.links)
        return """
        Active editable markdown plan. Execute the harn.plan.v1 PlanArtifact, respecting the markdown order and constraints.

        PlanArtifact:
        \(artifact)

        Markdown source:
        \(document.bodyMarkdown)
        \(links)
        """
    }

    public static func reminderSpec(_ document: MarkdownPlanDocument) -> ReminderSpec {
        ReminderSpec(
            contentOrigin: .host,
            id: tag,
            body: reminderBody(document),
            tags: [tag],
            dedupeKey: tag,
            ttlTurns: nil,
            preserveOnCompact: true,
            propagate: .session,
            roleHint: .ephemeralCache
        )
    }

    public static func executionPrompt(_ document: MarkdownPlanDocument) -> String {
        """
        The user approved the editable markdown plan below. Execute it now. Respect the edited step order and constraints exactly.

        \(document.bodyMarkdown)
        """
    }

    private static func planStep(_ step: MarkdownPlanProjection.Step) -> ACPValue {
        .object([
            "id": .string(step.id),
            "content": .string(step.content),
            "status": .string(step.status.rawValue),
            "priority": .null
        ])
    }

    private static func planArtifactJSON(_ document: MarkdownPlanDocument) -> String {
        guard let object = planArtifact(
            markdown: document.bodyMarkdown,
            title: document.title,
            links: document.links
        ).jsonObject,
            JSONSerialization.isValidJSONObject(object),
            let data = try? JSONSerialization.data(
                withJSONObject: object,
                options: [.prettyPrinted, .sortedKeys]
            ),
            let text = String(data: data, encoding: .utf8) else {
            return #"{"_type":"plan_artifact","schema_version":"harn.plan.v1","steps":[]}"#
        }
        return text
    }

    private static func linkMarkdown(_ links: [MarkdownPlanLink]) -> String {
        guard !links.isEmpty else { return "" }
        let rendered = links.map { link in
            "- \(link.kind.rawValue): [\(link.title)](\(link.uri))"
        }
        return "\nLinked planning context:\n" + rendered.joined(separator: "\n")
    }
}

public struct MarkdownPlanInferenceInput: Sendable, Equatable {
    public let title: String
    public let body: String
    public let richness: MarkdownPlanRichness
    public let links: [MarkdownPlanLink]

    public init(
        title: String,
        body: String = "",
        richness: MarkdownPlanRichness = .shovelReady,
        links: [MarkdownPlanLink] = []
    ) {
        self.title = title
        self.body = body
        self.richness = richness
        self.links = links
    }
}

public typealias MarkdownPlanDriver = @Sendable (
    _ prompt: String,
    _ schema: ACPValue
) async throws -> ACPValue

public enum MarkdownPlanComposerError: Error, Equatable, Sendable {
    case driverFailed(String)
    case malformedResponse(String)
}

public actor MarkdownPlanComposer {
    private let now: @Sendable () -> Date

    public init(now: @Sendable @escaping () -> Date = { Date() }) {
        self.now = now
    }

    public func infer(
        input: MarkdownPlanInferenceInput,
        via driver: MarkdownPlanDriver
    ) async throws -> MarkdownPlanDocument {
        let prompt = renderPrompt(input)
        let schema = renderSchema()
        let raw: ACPValue
        do {
            raw = try await driver(prompt, schema)
        } catch {
            throw MarkdownPlanComposerError.driverFailed(error.localizedDescription)
        }
        guard case let .object(object) = raw,
              let markdown = object["markdown"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !markdown.isEmpty else {
            throw MarkdownPlanComposerError.malformedResponse("missing markdown")
        }
        let title = object["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle: String
        if let title, !title.isEmpty {
            resolvedTitle = title
        } else {
            resolvedTitle = input.title
        }
        return MarkdownPlanDocument(
            title: resolvedTitle,
            bodyMarkdown: markdown,
            sourceTitle: input.title,
            sourceBody: input.body,
            richness: input.richness,
            links: input.links,
            updatedAt: now()
        )
    }

    func renderPrompt(_ input: MarkdownPlanInferenceInput) -> String {
        let richnessInstruction: String
        switch input.richness {
        case .broad:
            richnessInstruction = "Use broad product strokes: goals, constraints, major phases, and open questions."
        case .shovelReady:
            richnessInstruction = "Make it shovel-ready for an engineer: concrete ordered steps, files or surfaces to inspect, constraints, and verification."
        }
        var lines: [String] = []
        lines.append("Infer an editable markdown plan for a coding workbench.")
        lines.append(richnessInstruction)
        lines.append("Return markdown only in the structured `markdown` field.")
        lines.append("")
        lines.append("Ticket title:")
        lines.append(input.title.trimmingCharacters(in: .whitespacesAndNewlines))
        if !input.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("")
            lines.append("Ticket body:")
            lines.append(input.body.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if !input.links.isEmpty {
            lines.append("")
            lines.append("Available local links:")
            for link in input.links {
                lines.append("- \(link.kind.rawValue): \(link.title) <\(link.uri)>")
            }
        }
        return lines.joined(separator: "\n")
    }

    func renderSchema() -> ACPValue {
        .object([
            "type": .string("object"),
            "required": .array([.string("markdown")]),
            "properties": .object([
                "title": .object(["type": .string("string")]),
                "markdown": .object(["type": .string("string")])
            ])
        ])
    }
}

public final class MarkdownPlanStore: @unchecked Sendable {
    private let projectRoot: URL
    private let fileManager: FileManager

    public init(projectRoot: URL, fileManager: FileManager = .default) {
        self.projectRoot = projectRoot
        self.fileManager = fileManager
    }

    public func save(_ document: MarkdownPlanDocument) throws {
        try BurinGitignoreManager.ensureProjectBurinSubdirectory(
            projectRoot: projectRoot.path,
            relativePath: "plans"
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(document)
        try data.write(to: fileURL(for: document.id), options: .atomic)
    }

    public func load(id: String) throws -> MarkdownPlanDocument? {
        let url = fileURL(for: id)
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        return try decoder.decode(MarkdownPlanDocument.self, from: data)
    }

    public func list(limit: Int = 50) -> [MarkdownPlanDocument] {
        guard let urls = try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return urls
            .filter { $0.pathExtension == "json" }
            .sorted(by: { lhs, rhs in
                modificationDate(lhs) > modificationDate(rhs)
            })
            .prefix(limit)
            .compactMap { url in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? decoder.decode(MarkdownPlanDocument.self, from: data)
            }
    }

    private var directoryURL: URL {
        projectRoot
            .appendingPathComponent(".burin", isDirectory: true)
            .appendingPathComponent("plans", isDirectory: true)
    }

    private var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private func fileURL(for id: String) -> URL {
        directoryURL.appendingPathComponent(safeFileStem(id)).appendingPathExtension("json")
    }

    private func modificationDate(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            ?? Date.distantPast
    }

    private func safeFileStem(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let stem = raw.unicodeScalars.map { scalar -> Character in
            allowed.contains(scalar) ? Character(scalar) : "-"
        }
        let rendered = String(stem).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return rendered.isEmpty ? UUID().uuidString : rendered
    }
}

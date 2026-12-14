import Foundation

public struct ToolWords: Sendable {
    public let present: String
    public let past: String
    public let noun: String
    public let plural: String
    public let phrase: String
}

public struct ToolPresentationInfo: Sendable {
    public let words: ToolWords
    public let displayLabel: String
    public let traceLabel: String?
    public let iconName: String
    public let fileBacked: Bool
    public let directoryBacked: Bool
    public let showsExpandedDetails: Bool
    public let actionLabel: String
}

private struct ToolPathSchema: Decodable {
    let pathParameters: [String]
    enum CodingKeys: String, CodingKey { case pathParameters = "path_params" }
}

public struct ToolPolicyFacts: Decodable, Sendable {
    public let kind: ACPToolKind
    public let sideEffect: HarnSideEffectLevel
    public let pathParameters: [String]

    enum CodingKeys: String, CodingKey {
        case kind
        case sideEffect = "side_effect_level"
        case pathSchema = "arg_schema"
    }

    init(kind: ACPToolKind, sideEffect: HarnSideEffectLevel, pathParameters: [String]) {
        self.kind = kind
        self.sideEffect = sideEffect
        self.pathParameters = pathParameters
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        kind = try values.decode(ACPToolKind.self, forKey: .kind)
        sideEffect = try values.decode(HarnSideEffectLevel.self, forKey: .sideEffect)
        pathParameters = try values.decodeIfPresent(ToolPathSchema.self, forKey: .pathSchema)?.pathParameters ?? []
    }

    func workspaceTargets(in arguments: [String: ACPValue]) -> [String]? {
        var paths: [String] = []
        for parameter in pathParameters {
            guard !parameter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            guard let value = arguments[parameter] else { continue }
            let values: [ACPValue]
            if let array = value.arrayValue { values = array } else { values = [value] }
            for value in values {
                guard let path = value.stringValue,
                      !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                paths.append(path)
            }
        }
        return paths.isEmpty ? nil : paths
    }
}

public enum ToolPolicyFactsError: Error {
    case unknownTool
    case malformedAnnotations
}

struct ToolDescriptor: Sendable {
    let title: String?
    let kind: ACPToolKind
    let sideEffect: HarnSideEffectLevel
    let pathParameters: [String]
    let presentation: ToolPresentationInfo
}

/// Policy facts never come from display aliases, name segments, or fallback words.
public enum ToolPolicy {
    public static func hostToolName(for name: String) -> String? {
        let canonical = ToolCatalog.hostInvocationAliases[name] ?? name
        return canonical == "ask_user" ? canonical : nil
    }

    public static func facts(
        for name: String,
        annotations: ACPValue? = nil
    ) -> Result<ToolPolicyFacts, ToolPolicyFactsError> {
        if let annotations {
            guard let data = try? JSONEncoder().encode(annotations),
                  let facts = try? JSONDecoder().decode(ToolPolicyFacts.self, from: data) else {
                return .failure(.malformedAnnotations)
            }
            return .success(facts)
        }
        let canonical = ToolNames.normalize(name, aliases: ToolCatalog.invocationAliases)
        guard let entry = ToolCatalog.entries[name] ?? ToolCatalog.entries[canonical] else {
            return .failure(.unknownTool)
        }
        return .success(ToolPolicyFacts(kind: entry.kind, sideEffect: entry.sideEffect, pathParameters: entry.pathParameters))
    }
}

enum ToolNames {
    static func normalize(_ name: String, aliases: [String: String]) -> String {
        var normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for _ in 0..<4 {
            var stripped = false
            for prefix in ToolCatalog.namespacePrefixes where normalized.hasPrefix(prefix) && normalized.count > prefix.count {
                normalized.removeFirst(prefix.count)
                normalized = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
                stripped = true
            }
            if !stripped { break }
        }
        return aliases[normalized] ?? normalized
    }
}

/// Thin native projection of the shared tool registry's words and rendering hints.
public enum ToolPresentation {
    public static var canonicalSurface: Set<String> { Set(ToolCatalog.entries.keys) }

    public static func canonicalName(_ name: String) -> String {
        ToolNames.normalize(name, aliases: ToolCatalog.presentationAliases)
    }

    public static func title(for name: String) -> String? {
        (ToolCatalog.entries[name] ?? ToolCatalog.entries[canonicalName(name)])?.title
    }

    public static func info(for name: String) -> ToolPresentationInfo {
        let spelling = ToolNames.normalize(name, aliases: [:])
        let canonical = canonicalName(name)
        if let entry = ToolCatalog.entries[spelling] ?? ToolCatalog.entries[canonical] {
            if let words = ToolCatalog.displayWords[spelling] {
                return ToolPresentationInfo(
                    words: words, displayLabel: entry.presentation.displayLabel, traceLabel: entry.presentation.traceLabel,
                    iconName: entry.presentation.iconName,
                    fileBacked: entry.presentation.fileBacked, directoryBacked: entry.presentation.directoryBacked,
                    showsExpandedDetails: entry.presentation.showsExpandedDetails,
                    actionLabel: ToolCatalog.nativeActions[spelling] ?? entry.presentation.actionLabel
                )
            }
            return entry.presentation
        }
        return ToolPresentationInfo(
            words: ToolWords(present: "Running \(canonical)", past: canonical, noun: canonical, plural: "calls", phrase: canonical),
            displayLabel: canonical, traceLabel: canonical, iconName: "wrench", fileBacked: false, directoryBacked: false,
            showsExpandedDetails: false, actionLabel: ToolCatalog.nativeActions[spelling] ?? "Running \(canonical)"
        )
    }
}

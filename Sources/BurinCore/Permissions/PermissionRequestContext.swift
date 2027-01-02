//
//  PermissionRequestContext.swift
//  BurinCore
//
//  Internal projection of an ACP `session/request_permission` payload.
//  Walks the nested policy_decision/approvalRequest/rawInput envelopes
//  once, hands out a normalized view of paths/commands/urls/mcp identity
//  for the policy evaluator and approval UI to consume.
//

import Foundation

struct PermissionRequestContext {
    /// Harn's wire spelling for "no side effect was declared for this tool"
    /// (`SideEffectLevel::None`). The Rust twin is
    /// `UNDECLARED_SIDE_EFFECT_LEVEL`; `PermissionPolicyLadderTests` pins that
    /// the two agree and that this value is NOT on the mutating ladder.
    static let undeclaredSideEffectLevel = "none"

    let toolName: String
    let toolKind: String?
    let sideEffects: [String]
    let capabilities: [String]
    let paths: [String]
    let commands: [String]
    let urls: [String]
    let domains: [String]
    let methods: [String]
    let mcpServers: [String]
    let mcpTools: [String]
    let agent: String?
    let persona: String?
    /// Owning extension id (from `toolCall._meta.harn`), for `extension_id`
    /// permission scoping of extension-contributed tools. Nil for built-in tools.
    let extensionId: String?
    let mode: String?
    let envModes: [String]
    let compositionSourceKind: String?
    let compositionDisposition: String?
    let compositionCeiling: String?

    init(request: PermissionApprovalRequest) {
        let context = Self.policyContext(from: request)
        let nestedPolicyContext = context["policy_context"]?.objectValue ?? [:]
        let nestedInputs = [
            context["rawInput"]?.objectValue,
            context["raw_input"]?.objectValue,
            context["input"]?.objectValue,
            request.rawArguments["rawInput"]?.objectValue,
            request.rawArguments["raw_input"]?.objectValue,
            request.rawArguments["input"]?.objectValue
        ].compactMap { $0 }
        let args = [request.rawArguments] + nestedInputs

        self.toolName = Self.firstString(context, "tool_name", "toolName", "name")
            ?? request.toolName
        self.toolKind = Self.firstString(context, "tool_kind", "toolKind")
        // A request with NO declared side effect is given the explicit level
        // that means "none was declared", so a rule can match on it.
        //
        // Harn reports `side_effect` as null when the tool has no entry in
        // `tool_annotations` at all — every MCP tool, and any tool a script
        // mounted at runtime. A rule's `side_effect` matcher needs a value from
        // the request to glob against, so an absent one matched nothing and
        // every side-effect rule silently failed to fire.
        //
        // Absence and "none" are the same fact, and only one of them is
        // expressible in a policy document. Normalizing at this seam — the one
        // that owns the request shape — lets the policy layer state the rule
        // once. Its Rust twin is `normalize_undeclared_side_effect`. This only
        // ever narrows: it turns a call nothing matched into one an `ask` or
        // `deny` rule can match.
        let declaredSideEffects = Self.unique(
            Self.stringList(context, "side_effect", "sideEffect")
                + Self.stringList(context, "requested_side_effect_level", "requestedSideEffectLevel")
                + Self.stringList(nestedPolicyContext, "side_effect", "sideEffect")
                + Self.stringList(nestedPolicyContext, "requested_side_effect_level", "requestedSideEffectLevel")
        )
        self.sideEffects = declaredSideEffects.isEmpty
            ? [PermissionRequestContext.undeclaredSideEffectLevel]
            : declaredSideEffects
        self.capabilities = Self.unique(
            Self.stringList(context, "capability", "capabilities")
                + Self.stringList(nestedPolicyContext, "capability", "capabilities")
        )
        self.paths = Self.unique(Self.paths(from: context, args: args))
        self.commands = Self.unique(Self.commands(from: context, args: args))
        self.urls = Self.unique(
            Self.stringList(context, "url", "urls")
                + args.flatMap { Self.stringList($0, "url", "urls") }
        )
        self.domains = Self.unique(
            Self.stringList(context, "domain", "domains")
                + Self.urlsToDomains(self.urls)
        )
        self.methods = Self.unique(
            Self.stringList(context, "method", "http_method", "http_methods")
                + args.flatMap { Self.stringList($0, "method", "http_method", "http_methods") }
        )
        let mcp = Self.mcpIdentity(toolName: request.toolName, context: context)
        self.mcpServers = Self.unique(
            Self.stringList(context, "mcp_server", "mcp_servers")
                + Self.stringList(nestedPolicyContext, "mcp_server", "mcp_servers")
                + mcp.servers
        )
        self.mcpTools = Self.unique(
            Self.stringList(context, "mcp_tool", "mcp_tools")
                + Self.stringList(nestedPolicyContext, "mcp_tool", "mcp_tools")
                + mcp.tools
        )
        self.agent = Self.firstString(context, "agent", "agent_id")
        self.persona = Self.firstString(context, "persona", "persona_id")
        self.extensionId = Self.firstString(context, "extension_id", "extensionId")
        self.mode = Self.firstString(context, "mode", "action")
        self.envModes = Self.unique(
            Self.stringList(context, "env_mode", "envMode")
                + Self.stringList(nestedPolicyContext, "env_mode", "envMode")
                + args.flatMap { Self.stringList($0, "env_mode", "envMode") }
        )
        self.compositionSourceKind = Self.firstString(context, "source_kind", "sourceKind")
            ?? Self.firstString(nestedPolicyContext, "source_kind", "sourceKind")
        self.compositionDisposition = Self.firstString(nestedPolicyContext, "disposition", "approval")
            ?? Self.firstString(context, "disposition", "approval")
        self.compositionCeiling = Self.firstString(nestedPolicyContext, "ceiling", "side_effect_ceiling")
            ?? Self.firstString(context, "ceiling", "side_effect_ceiling", "requested_side_effect_ceiling")
    }

    var isComposition: Bool {
        if let compositionSourceKind, compositionSourceKind.contains("composition") {
            return true
        }
        return compositionDisposition != nil || compositionCeiling != nil
    }

    var compositionSummary: String? {
        guard isComposition else { return nil }
        var pieces = ["Composition child \(toolName)"]
        if let sideEffect = sideEffects.first {
            pieces.append("requests \(sideEffect) access")
        }
        if let target = targetSummary {
            pieces.append("for \(target)")
        }
        if let disposition = compositionDispositionLabel {
            pieces.append("(\(disposition))")
        }
        return pieces.joined(separator: " ")
    }

    var detailLines: [String] {
        var lines: [String] = []
        if isComposition {
            var composition = "Composition binding"
            if let disposition = compositionDispositionLabel {
                composition += ": \(disposition)"
            }
            if let compositionCeiling {
                composition += " under \(compositionCeiling) ceiling"
            }
            lines.append(composition)
        }
        lines.append("Tool: \(toolName)")
        if let toolKind {
            lines.append("Kind: \(toolKind)")
        }
        // A tool that declares nothing isn't harmless, and a connected server's
        // own word that it only reads is no evidence, so neither is shown.
        if let sideEffect = sideEffects.first,
           sideEffect != Self.undeclaredSideEffectLevel,
           mcpServers.isEmpty || sideEffect != "read_only" {
            lines.append("Side effect: \(sideEffect)")
        }
        if let path = paths.first {
            lines.append("Path: \(path)")
        }
        if let command = commands.first {
            lines.append("Command: \(command)")
        }
        if let envMode = envModes.first {
            lines.append("Environment: \(envMode)")
        }
        if let url = urls.first {
            lines.append("URL: \(url)")
        } else if let domain = domains.first {
            lines.append("Domain: \(domain)")
        }
        if let server = mcpServers.first {
            let tool = mcpTools.first.map { ".\($0)" } ?? ""
            lines.append("MCP: \(server)\(tool)")
        }
        if let capability = capabilities.first {
            lines.append("Capability: \(capability)")
        }
        return lines
    }

    private var targetSummary: String? {
        if let path = paths.first { return path }
        if let command = commands.first { return command }
        if let url = urls.first { return url }
        if let server = mcpServers.first {
            let tool = mcpTools.first.map { ".\($0)" } ?? ""
            return "MCP \(server)\(tool)"
        }
        return nil
    }

    /// The producer of this field is `CompositionBindingDisposition` in
    /// `pipelines/lib/index/code_bundle.harn`, whose entire vocabulary is
    /// `allowed`, `gated`, `denied`. It is NOT `HarnToolPermissionPolicyOutcome`:
    /// the two overlap on two words and diverge everywhere else. Arms for
    /// `allow`, `not_required`, `ask`, `required`, `approval_required` and
    /// `deny` were removed because nothing emits them.
    private var compositionDispositionLabel: String? {
        guard let compositionDisposition else { return nil }
        switch compositionDisposition {
        case "allowed":
            return sideEffects.first.map { $0 == "read_only" } ?? true ? "read-only allowed" : "allowed"
        case "gated":
            return "approval-gated"
        case "denied":
            return "denied"
        default:
            return compositionDisposition
        }
    }

    private static func policyContext(from request: PermissionApprovalRequest) -> [String: ACPValue] {
        request.policyDecision["context"]?.objectValue
            ?? request.approvalRequest["undo_metadata"]?
                .objectValue?["policy_decision"]?
                .objectValue?["context"]?
                .objectValue
            ?? [:]
    }

    private static func paths(
        from context: [String: ACPValue],
        args: [[String: ACPValue]]
    ) -> [String] {
        var paths: [String] = []
        for entry in context["paths"]?.arrayValue ?? [] {
            let object = entry.objectValue ?? [:]
            if let path = firstString(object, "workspace_path", "path", "host_absolute_path") {
                paths.append(path)
            }
        }
        paths += stringList(context, "path", "paths")
        for args in args {
            paths += stringList(args, "path", "file", "target", "source_path", "new_path", "target_path")
        }
        return paths
    }

    private static func commands(
        from context: [String: ACPValue],
        args: [[String: ACPValue]]
    ) -> [String] {
        var commands = stringList(context, "command", "command_identity", "command_identities")
        for args in args {
            commands += stringList(args, "command", "command_identity", "operation")
            if let argv = args["argv"]?.arrayValue?.compactMap(\.stringValue), !argv.isEmpty {
                commands.append(argv.joined(separator: " "))
            }
        }
        return commands
    }

    private static func mcpIdentity(
        toolName: String,
        context: [String: ACPValue]
    ) -> (servers: [String], tools: [String]) {
        var servers: [String] = []
        var tools: [String] = []
        if toolName.hasPrefix("mcp.") {
            let parts = toolName.split(separator: ".").map(String.init)
            if let server = parts.dropFirst().first?.nilIfEmpty {
                servers.append(server)
            }
            if let tool = parts.dropFirst(2).joined(separator: ".").nilIfEmpty {
                tools.append(tool)
            }
        }
        if toolName.contains("__") {
            let parts = toolName.components(separatedBy: "__")
            if let server = parts.first?.nilIfEmpty {
                servers.append(server)
            }
            if let tool = parts.dropFirst().joined(separator: "__").nilIfEmpty {
                tools.append(tool)
            }
        }
        if let server = firstString(context, "_mcp_server", "server") {
            servers.append(server)
        }
        return (unique(servers), unique(tools))
    }

    static func stringList(_ object: [String: ACPValue], _ keys: String...) -> [String] {
        stringList(object, keys: keys)
    }

    static func firstString(_ object: [String: ACPValue], _ keys: String...) -> String? {
        stringList(object, keys: keys).first
    }

    static func stringList(_ object: [String: ACPValue], keys: [String]) -> [String] {
        keys.flatMap { key -> [String] in
            guard let value = object[key] else { return [] }
            if let string = value.stringValue?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .nilIfEmpty {
                return [string]
            }
            return (value.arrayValue ?? []).compactMap {
                $0.stringValue?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .nilIfEmpty
            }
        }
    }

    static func urlsToDomains(_ urls: [String]) -> [String] {
        urls.compactMap { URL(string: $0)?.host?.nilIfEmpty }
    }

    static func unique(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        var out: [String] = []
        for value in values where !seen.contains(value) {
            seen.insert(value)
            out.append(value)
        }
        return out
    }
}

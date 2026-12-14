//
//  ToolSummary.swift
//  BurinCore
//
//  Single source of truth for one-line tool-call summaries across all
//  transcript surfaces (host, TUI, IDE).
//
//  Rules are name-specific first, then kind-based, so adding a new
//  per-name override never requires touching the kind fallbacks.
//
//  Cross-platform: Foundation only. Must compile on macOS, Linux, Windows.
//

import Foundation

public enum ToolSummarizer {

    // MARK: - Input summary

    /// One-line summary of a tool call's input arguments, capped at 80 chars.
    ///
    /// - Parameters:
    ///   - name: Raw tool name (e.g. `"read_file"`, `"lsp_definition"`).
    ///   - input: Decoded argument object from the ACP envelope.
    ///   - kind: Canonical ACP kind when available; derived from `name` otherwise.
    public static func summarizeInput(
        name: String,
        input: ACPValue,
        kind: ACPToolKind? = nil
    ) -> String {
        let args = input.objectValue ?? [:]
        // Check the raw name first so aliases (run_test→run, apply_structured_edit→edit,
        // inspect_test_results→look) don't hide the more specific formatting rules.
        if let result = nameRule(name, args: args) {
            return cap(result)
        }
        let canonical = ToolPresentation.canonicalName(name)
        if canonical != name, let result = nameRule(canonical, args: args) {
            return cap(result)
        }
        let resolvedKind = kind ?? ToolPresentationRegistry.kind(forName: canonical)
        return cap(kindRule(resolvedKind, args: args))
    }

    /// Convenience bridge for callers that supply a `[String: Any]` dictionary.
    public static func summarizeInput(
        name: String,
        input: [String: Any],
        kind: ACPToolKind? = nil
    ) -> String {
        let acpInput = ACPValue(jsonObject: input) ?? .object([:])
        return summarizeInput(name: name, input: acpInput, kind: kind)
    }

    // MARK: - Output summary

    /// One-line summary of a tool call's output for the rolled-up transcript
    /// row (e.g. `"12 matches"`, `"exit 0 · 124ms"`, `"lines 12–34"`).
    /// Conservative: never dumps raw JSON. Returns `""` when the output carries
    /// no summarisable information.
    public static func summarizeOutput(
        rawOutput: ACPValue?,
        kind: ACPToolKind,
        name: String = "",
        durationMs: UInt64? = nil
    ) -> String {
        guard let output = rawOutput else { return "" }
        let args = output.objectValue ?? [:]
        switch kind {
        case .execute:
            return summarizeExecuteOutput(output: output, args: args, durationMs: durationMs)
        case .search:
            return summarizeSearchOutput(output: output, args: args)
        case .read:
            return summarizeReadOutput(output: output, args: args)
        case .edit:
            return summarizeEditOutput(args: args, name: name)
        case .fetch:
            return summarizeFetchOutput(output: output, args: args)
        case .think, .delete, .move, .other:
            return summarizeDefaultOutput(output: output)
        }
    }

    // MARK: - Error summary

    /// One-line summary of a categorized tool failure, leading with the
    /// `error_category` so renderers can triage at a glance.
    public static func summarizeError(_ error: ToolCallError) -> String {
        let category = error.category.displayLabel
        let message = error.message.trimmingCharacters(in: .whitespacesAndNewlines)
        let short = String(message.prefix(60))
        let ellipsis = message.count > 60 ? "…" : ""
        return "[\(category)] \(short)\(ellipsis)"
    }

    // MARK: - Name-specific rules

    private static func nameRule(_ name: String, args: [String: ACPValue]) -> String? {
        if let summary = navigationNameRule(name, args: args) { return summary }
        if let summary = editingNameRule(name, args: args) { return summary }
        return auxiliaryNameRule(name, args: args)
    }

    private static func navigationNameRule(_ name: String, args: [String: ACPValue]) -> String? {
        switch name {
        case "look":
            return args["path"]?.stringValue ?? args["file"]?.stringValue
                ?? args["folder"]?.stringValue ?? "project files"
        case "search":    return nameRuleSearch(args: args)
        case "scan_workspace": return nameRuleScanWorkspace(args: args)
        case "glob":      return nameRuleGlob(args: args)
        case "web_search": return quoted(args["query"]?.stringValue)
        case "web_fetch": return args["url"]?.stringValue ?? ""
        case "run", "verify": return nameRuleRun(args: args, name: name)
        case "poll_command", "wait_command", "kill_command":
            return ""
        case "lsp_definition", "lsp_references", "lsp_hover":
            return nameRuleLSP(args: args)
        case "current_model":
            return "runtime model"
        case "current_provider":
            return "runtime provider"
        case "current_context_window":
            return "context window"
        case "current_harn_version":
            return "Harn version"
        case "current_harness":
            return "runtime harness"
        default: return nil
        }
    }

    private static func editingNameRule(_ name: String, args: [String: ACPValue]) -> String? {
        switch name {
        case "apply_structured_edit":
            return arrow(args["path"]?.stringValue, args["target"]?.stringValue)
        case "implement_section":
            return arrow(args["path"]?.stringValue, args["target"]?.stringValue.map { "\"\($0)\"" })
        case "run_codemod": return nameRuleCodemod(args: args)
        case "run_test":          return nameRuleRunTest(args: args)
        case "git_history":       return nameRuleGitHistory(args: args)
        default: return nil
        }
    }

    private static func auxiliaryNameRule(_ name: String, args: [String: ACPValue]) -> String? {
        switch name {
        case "discover_tools":    return nameRuleDiscoverTools(args: args)
        case "bundle":            return nameRuleBundle(args: args)
        case "agent_progress":    return nameRuleAgentProgress(args: args)
        case "load_skill":
            return args["name"]?.stringValue
                ?? args["skill"]?.stringValue
                ?? "skill body"
        case "ask_user_question": return String((args["question"]?.stringValue ?? "").prefix(60))
        // The plan card carries the plan; a row detail of "plan" only repeats the name.
        case "emit_plan":         return ""
        case "inspect_test_results": return "level \(args["level"]?.intValue ?? 0)"
        default: return nil
        }
    }

    private static func nameRuleRun(args: [String: ACPValue], name: String) -> String {
        let command = commandText(args)
        if !command.isEmpty {
            return String(command.prefix(60))
        }
        if let intent = args["intent"]?.stringValue, !intent.isEmpty {
            let qualifier = args["filter"]?.stringValue ?? args["target"]?.stringValue ?? ""
            return qualifier.isEmpty ? intent : "\(intent): \(qualifier)"
        }
        // No command in the arguments: the row shows no detail, never a placeholder.
        return ""
    }

    private static func nameRuleSearch(args: [String: ACPValue]) -> String {
        // `query` is the tool's own parameter; `pattern` is an accepted alias.
        let pattern = args["query"]?.stringValue ?? args["pattern"]?.stringValue ?? ""
        if let path = args["path"]?.stringValue { return "\(pattern) in \(path)" }
        return pattern
    }

    private static func nameRuleScanWorkspace(args: [String: ACPValue]) -> String {
        "\(pathScope(args)), \(ruleLabel(args: args, fallback: "rule"))"
    }

    private static func nameRuleCodemod(args: [String: ACPValue]) -> String {
        let mode = (args["dry_run"]?.boolValue ?? true) ? "preview" : "apply"
        return "\(mode) \(pathScope(args)), \(ruleLabel(args: args, fallback: "codemod"))"
    }

    private static func ruleLabel(args: [String: ACPValue], fallback: String) -> String {
        args["rule_id"]?.stringValue
            ?? args["rule_path"]?.stringValue
            ?? args["rule_pack"]?.stringValue
            ?? args["pattern"]?.stringValue
            ?? inlineRuleLabel(args)
            ?? fallback
    }

    private static func pathScope(_ args: [String: ACPValue]) -> String {
        firstString(args["path"])
            ?? firstString(args["paths"])
            ?? firstString(args["path_scope"])
            ?? firstString(args["scope"])
            ?? "."
    }

    private static func inlineRuleLabel(_ args: [String: ACPValue]) -> String? {
        if args["rule"]?.stringValue != nil
            || args["rule_toml"]?.stringValue != nil
            || args["rule_src"]?.stringValue != nil {
            return "inline rule"
        }
        return nil
    }

    private static func firstString(_ value: ACPValue?) -> String? {
        guard let array = value?.arrayValue else { return value?.stringValue }
        return array.compactMap(\.stringValue).first
    }

    private static func nameRuleGlob(args: [String: ACPValue]) -> String {
        let pattern = args["pattern"]?.stringValue
            ?? args["query"]?.stringValue
            ?? args["path"]?.stringValue
            ?? ""
        if let folder = args["folder"]?.stringValue, !folder.isEmpty {
            return "\(folder) \(pattern)"
        }
        return pattern
    }

    private static func nameRuleLSP(args: [String: ACPValue]) -> String {
        guard let path = args["path"]?.stringValue else { return "" }
        let line = (args["line"]?.intValue ?? 0) + 1
        return "\(path):\(line)"
    }

    private static func nameRuleRunTest(args: [String: ACPValue]) -> String {
        if let file = args["file"]?.stringValue { return file }
        if let testName = args["name"]?.stringValue { return "'\(testName)'" }
        return "all tests"
    }

    private static func nameRuleGitHistory(args: [String: ACPValue]) -> String {
        let blame = args["blame"]?.boolValue ?? false
        let path = args["path"]?.stringValue
        return blame ? "blame \(path ?? "")" : (path ?? "project log")
    }

    private static func nameRuleDiscoverTools(args: [String: ACPValue]) -> String {
        if let cats = args["categories"]?.arrayValue {
            let names = cats.compactMap { $0.stringValue }
            return names.isEmpty ? "categories" : names.joined(separator: ", ")
        }
        return "categories"
    }

    private static func nameRuleBundle(args: [String: ACPValue]) -> String {
        guard let ops = args["ops"]?.arrayValue else {
            return "bundled reads"
        }
        return ops.count == 1 ? "1 bundled read" : "\(ops.count) bundled reads"
    }

    private static func nameRuleAgentProgress(args: [String: ACPValue]) -> String {
        if let message = args["message"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !message.isEmpty {
            return String(message.prefix(60))
        }
        guard let entries = args["entries"]?.arrayValue else {
            return "progress update"
        }
        if entries.count == 1,
           let content = entries.first?.objectValue?["content"]?.stringValue,
           !content.isEmpty {
            return String(content.prefix(60))
        }
        return entries.count == 1 ? "1 progress entry" : "\(entries.count) progress entries"
    }

    // MARK: - Kind-based fallback rules

    private static func kindRule(_ kind: ACPToolKind, args: [String: ACPValue]) -> String {
        switch kind {
        case .read, .edit, .delete:
            return args["path"]?.stringValue
                ?? args["file"]?.stringValue
                ?? args["folder"]?.stringValue
                ?? ""

        case .move:
            return arrow(
                args["path"]?.stringValue ?? args["source"]?.stringValue,
                args["destination"]?.stringValue ?? args["target"]?.stringValue
            )

        case .search:
            return quoted(args["pattern"]?.stringValue ?? args["query"]?.stringValue)

        case .execute:
            return String(commandText(args).prefix(60))

        case .fetch:
            return args["url"]?.stringValue ?? ""

        case .think:
            let text = args["question"]?.stringValue
                ?? args["prompt"]?.stringValue
                ?? args["content"]?.stringValue
                ?? ""
            return String(text.prefix(60))

        case .other:
            guard !args.isEmpty else { return "" }
            return args.keys.sorted().prefix(2).joined(separator: ", ")
        }
    }

    // MARK: - Output detail helpers

    private static func summarizeExecuteOutput(
        output: ACPValue,
        args: [String: ACPValue],
        durationMs: UInt64?
    ) -> String {
        if let exitCode = args["exit_code"]?.intValue {
            let suffix = durationMs.map { ", \(formatMs($0))" } ?? ""
            return "exit \(exitCode)\(suffix)"
        }
        let content = output.stringValue ?? args["output"]?.stringValue ?? ""
        if let range = content.range(of: #"exit (\d+)"#, options: .regularExpression) {
            return String(content[range])
        }
        return summarizeDefaultOutput(output: output)
    }

    private static func summarizeSearchOutput(output: ACPValue, args: [String: ACPValue]) -> String {
        if let count = args["count"]?.intValue ?? args["matches_count"]?.intValue {
            return count == 1 ? "1 match" : "\(count) matches"
        }
        if let summary = args["summary"]?.objectValue,
           let count = summary["matches"]?.intValue {
            return count == 1 ? "1 match" : "\(count) matches"
        }
        if let matches = args["matches"]?.arrayValue {
            let n = matches.count
            return n == 1 ? "1 match" : "\(n) matches"
        }
        return summarizeDefaultOutput(output: output)
    }

    private static func summarizeReadOutput(output: ACPValue, args: [String: ACPValue]) -> String {
        if let path = args["path"]?.stringValue {
            if let start = args["start_line"]?.intValue, let end = args["end_line"]?.intValue {
                return "\(path), lines \(start)–\(end)"
            }
            return path
        }
        return summarizeDefaultOutput(output: output)
    }

    private static func summarizeEditOutput(args: [String: ACPValue], name: String) -> String {
        if name == "run_codemod", let summary = args["summary"]?.objectValue {
            let dryRun = args["dry_run"]?.boolValue ?? false
            if dryRun, let changed = summary["changed"]?.intValue {
                return changed == 1 ? "would change 1 file" : "would change \(changed) files"
            }
            if let applied = summary["applied"]?.intValue {
                return applied == 1 ? "rewrote 1 file" : "rewrote \(applied) files"
            }
        }
        if let changedLines = args["changed_lines"]?.intValue {
            return changedLines == 1
                ? "changed 1 line"
                : "changed \(changedLines) lines"
        }
        if let count = args["files_written"]?.intValue {
            return count == 1 ? "wrote 1 file" : "wrote \(count) files"
        }
        return ""
    }

    private static func summarizeFetchOutput(output: ACPValue, args: [String: ACPValue]) -> String {
        if let urlString = args["url"]?.stringValue,
           let host = URL(string: urlString)?.host {
            return host
        }
        return summarizeDefaultOutput(output: output)
    }

    private static func summarizeDefaultOutput(output: ACPValue) -> String {
        guard let text = output.stringValue, !text.isEmpty else { return "" }
        let firstLine = text.split(separator: "\n", maxSplits: 1)
            .first.map(String.init) ?? text
        return String(firstLine.prefix(80))
    }

    // MARK: - Command text

    /// The command a `run`-shaped call will execute, as one shell-readable line.
    /// Accepts every argument shape `run` accepts (`command`/`cmd` string,
    /// `argv` or list `command`, `commands` batch). Empty when none is present.
    /// `spec/command-argument-vectors.json` holds the shared cases the TUI also meets.
    public static func commandText(_ args: [String: ACPValue]) -> String {
        if let line = singleCommandText(args) { return line }
        guard let batch = args["commands"]?.arrayValue else { return "" }
        let lines = batch.compactMap { entry -> String? in
            if let text = entry.stringValue { return text.isEmpty ? nil : text }
            return entry.objectValue.flatMap(singleCommandText)
        }
        guard let first = lines.first else { return "" }
        return lines.count == 1 ? first : "\(first) and \(lines.count - 1) more"
    }

    private static func singleCommandText(_ args: [String: ACPValue]) -> String? {
        for key in ["command", "cmd", "argv"] {
            if let text = args[key]?.stringValue, !text.isEmpty { return text }
            if let argv = args[key]?.arrayValue {
                let words = argv.compactMap(\.stringValue)
                if !words.isEmpty { return words.map(shellQuoted).joined(separator: " ") }
            }
        }
        return nil
    }

    private static func shellQuoted(_ word: String) -> String {
        let plain = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_@%+=:,./-")
        if !word.isEmpty, word.unicodeScalars.allSatisfy(plain.contains) { return word }
        return "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Utilities

    private static func quoted(_ text: String?) -> String {
        guard let text, !text.isEmpty else { return "" }
        return "'\(text)'"
    }

    private static func arrow(_ from: String?, _ to: String?) -> String {
        guard let from, !from.isEmpty else { return "" }
        guard let to, !to.isEmpty else { return from }
        return "\(from) → \(to)"
    }

    private static func cap(_ s: String) -> String {
        guard s.count > 80 else { return s }
        return String(s.prefix(79)) + "…"
    }

    private static func formatMs(_ ms: UInt64) -> String {
        if ms < 1_000 { return "\(ms)ms" }
        let seconds = Double(ms) / 1_000
        return seconds < 10
            ? String(format: "%.1fs", seconds)
            : "\(Int(seconds))s"
    }
}

// MARK: - ToolCallError display label

extension ToolCallError.Category {
    /// Short human-readable label used in error summaries.
    public var displayLabel: String {
        switch self {
        case .schemaValidation: return "schema"
        case .toolError: return "tool error"
        case .mcpServerError: return "MCP"
        case .hostBridgeError: return "bridge"
        case .permissionDenied: return "denied"
        case .rejectedLoop: return "rejected"
        case .parseAborted: return "unreadable"
        case .timeout: return "timeout"
        case .network: return "network"
        case .environment: return "environment"
        case .resourceBusy: return "busy"
        case .cancelled: return "cancelled"
        case .abandonedAtLoopExit: return "abandoned"
        case .unknown: return "error"
        }
    }
}

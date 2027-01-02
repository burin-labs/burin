//
//  RuleFile.swift
//  BurinCore
//
//  Parser and live store for user-authored `.burin/reminders/*.toml`
//  declarative reminder rules.
//

import Foundation
import TOMLDecoder

private let reminderRuleLogger = BurinLogger(subsystem: "com.burin.code", category: "ReminderRules")

public struct ReminderRuleMatch: Equatable, Sendable {
    public let pathGlob: String?
    public let toolGlob: String?
    public let outputSizeMin: Int?
    public let afterSeconds: Int?
    public let thresholdPct: Double?

    public init(
        pathGlob: String? = nil,
        toolGlob: String? = nil,
        outputSizeMin: Int? = nil,
        afterSeconds: Int? = nil,
        thresholdPct: Double? = nil
    ) {
        self.pathGlob = pathGlob
        self.toolGlob = toolGlob
        self.outputSizeMin = outputSizeMin
        self.afterSeconds = afterSeconds
        self.thresholdPct = thresholdPct
    }
}

public struct UserReminderRule: Equatable, Sendable {
    public let id: String
    public let event: String
    public let match: ReminderRuleMatch
    public let body: String
    public let tags: [String]
    public let dedupeKey: String?
    public let ttlTurns: Int?
    public let preserveOnCompact: Bool
    public let propagate: ReminderPropagate
    public let roleHint: ReminderRoleHint
    public let sourcePath: String

    public init(
        id: String,
        event: String,
        match: ReminderRuleMatch = ReminderRuleMatch(),
        body: String,
        tags: [String] = [],
        dedupeKey: String? = nil,
        ttlTurns: Int? = nil,
        preserveOnCompact: Bool = false,
        propagate: ReminderPropagate = .session,
        roleHint: ReminderRoleHint = .developer,
        sourcePath: String = ""
    ) {
        self.id = id
        self.event = event
        self.match = match
        self.body = body
        self.tags = tags
        self.dedupeKey = dedupeKey
        self.ttlTurns = ttlTurns
        self.preserveOnCompact = preserveOnCompact
        self.propagate = propagate
        self.roleHint = roleHint
        self.sourcePath = sourcePath
    }

    public var reminderTags: [String] {
        var resolved = ["reminder_rule", id]
        for tag in tags where !resolved.contains(tag) {
            resolved.append(tag)
        }
        return resolved
    }

    public var reminderDedupeKey: String {
        dedupeKey ?? "reminder-rule/\(id)"
    }

    public func harnValue() -> HarnValue {
        var matchPayload: [String: HarnValue] = [:]
        if let pathGlob = match.pathGlob { matchPayload["path_glob"] = .string(pathGlob) }
        if let toolGlob = match.toolGlob { matchPayload["tool_glob"] = .string(toolGlob) }
        if let outputSizeMin = match.outputSizeMin { matchPayload["output_size_min"] = .int(outputSizeMin) }
        if let afterSeconds = match.afterSeconds { matchPayload["after_seconds"] = .int(afterSeconds) }
        if let thresholdPct = match.thresholdPct { matchPayload["threshold_pct"] = .float(thresholdPct) }

        var payload: [String: HarnValue] = [
            "id": .string(id),
            "event": .string(event),
            "match": .dict(matchPayload),
            "body": .string(body),
            "tags": .list(reminderTags.map { .string($0) }),
            "dedupe_key": .string(reminderDedupeKey),
            "preserve_on_compact": .bool(preserveOnCompact),
            "propagate": .string(propagate.rawValue),
            "role_hint": .string(roleHint.rawValue),
            "source_path": .string(sourcePath)
        ]
        if let ttlTurns {
            payload["ttl_turns"] = .int(ttlTurns)
        }
        return .dict(payload)
    }

    func reminder(for request: HookExecutionRequest) -> ReminderSpec? {
        guard event == request.event.rawValue else { return nil }
        guard matches(request: request) else { return nil }
        return ReminderSpec(
            contentOrigin: .host,
            body: Self.renderTemplate(body, payload: request.payload, event: request.event.rawValue),
            tags: reminderTags,
            dedupeKey: reminderDedupeKey,
            ttlTurns: ttlTurns,
            preserveOnCompact: preserveOnCompact,
            propagate: propagate,
            roleHint: roleHint
        )
    }

    private func matches(request: HookExecutionRequest) -> Bool {
        if let toolGlob = match.toolGlob {
            guard let toolName = request.toolName, GlobMatcher(pattern: toolGlob).matches(toolName) else {
                return false
            }
        }
        if let pathGlob = match.pathGlob {
            let matcher = GlobMatcher(pattern: pathGlob)
            let paths = candidatePaths(from: request)
            guard paths.contains(where: matcher.matches) else {
                return false
            }
        }
        if let outputSizeMin = match.outputSizeMin {
            guard outputSize(from: request.payload) >= outputSizeMin else {
                return false
            }
        }
        if let afterSeconds = match.afterSeconds {
            guard idleSeconds(from: request.payload) >= Double(afterSeconds) else {
                return false
            }
        }
        if let thresholdPct = match.thresholdPct {
            guard budgetRatio(from: request.payload) >= normalizedThreshold(thresholdPct) else {
                return false
            }
        }
        return true
    }

    private func candidatePaths(from request: HookExecutionRequest) -> [String] {
        let merged = request.candidatePaths + HookPayloadPaths.candidates(from: request.payload)
        return Array(Set(merged.flatMap(Self.pathVariants))).sorted()
    }

    private static func pathVariants(_ path: String) -> [String] {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return [trimmed, URL(fileURLWithPath: trimmed).lastPathComponent].filter { !$0.isEmpty }
    }

    private func outputSize(from payload: [String: Any]) -> Int {
        var candidates: [Int] = []
        for key in ["output_size", "output_size_bytes", "original_size", "final_size"] {
            if let value = payload[key] as? Int {
                candidates.append(value)
            }
        }
        if let toolResponse = payload["tool_response"] as? [String: Any] {
            for key in ["output_size", "output_size_bytes", "original_size", "final_size"] {
                if let value = toolResponse[key] as? Int {
                    candidates.append(value)
                }
            }
            if let text = toolResponse["text"] as? String {
                candidates.append(text.utf8.count)
            }
        }
        return candidates.max() ?? 0
    }

    private func idleSeconds(from payload: [String: Any]) -> Double {
        if let seconds = payload["after_seconds"] as? Double { return seconds }
        if let seconds = payload["after_seconds"] as? Int { return Double(seconds) }
        if let seconds = payload["idle_seconds"] as? Double { return seconds }
        if let seconds = payload["idle_seconds"] as? Int { return Double(seconds) }
        if let milliseconds = payload["wake_interval_ms"] as? Double { return milliseconds / 1000.0 }
        if let milliseconds = payload["wake_interval_ms"] as? Int { return Double(milliseconds) / 1000.0 }
        return 0
    }

    private func budgetRatio(from payload: [String: Any]) -> Double {
        if let pct = payload["threshold_pct"] as? Double { return normalizedThreshold(pct) }
        if let pct = payload["threshold_pct"] as? Int { return normalizedThreshold(Double(pct)) }
        let used = numeric(payload["tokens_used"])
        let window = numeric(payload["context_window"])
        guard let used, let window, window > 0 else { return 0 }
        return used / window
    }

    private func numeric(_ value: Any?) -> Double? {
        switch value {
        case let int as Int: return Double(int)
        case let double as Double: return double
        case let string as String: return Double(string)
        default: return nil
        }
    }

    private func normalizedThreshold(_ value: Double) -> Double {
        value > 1 ? value / 100.0 : value
    }

    private static func renderTemplate(_ template: String, payload: [String: Any], event: String) -> String {
        guard template.contains("{{") else { return template }
        let regex = try? NSRegularExpression(pattern: #"\{\{\s*([^}]+?)\s*\}\}"#)
        guard let regex else { return template }
        var rendered = template
        let matches = regex.matches(
            in: template,
            range: NSRange(template.startIndex..<template.endIndex, in: template)
        )
        for match in matches.reversed() {
            guard match.numberOfRanges >= 2,
                  let fullRange = Range(match.range(at: 0), in: rendered),
                  let expressionRange = Range(match.range(at: 1), in: template) else {
                continue
            }
            let expression = String(template[expressionRange])
            let replacement = templateValue(expression: expression, payload: payload, event: event)
            rendered.replaceSubrange(fullRange, with: replacement)
        }
        return rendered
    }

    private static func templateValue(expression: String, payload: [String: Any], event: String) -> String {
        let trimmed = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "event" { return event }
        if trimmed == "event.name" { return event }
        if trimmed == "session_id", let sessionID = payload["session_id"] as? String {
            return sessionID
        }

        let path: [String]
        if trimmed.hasPrefix("event.") {
            path = trimmed.dropFirst("event.".count).split(separator: ".").map(String.init)
        } else if trimmed.hasPrefix("payload.") {
            path = trimmed.dropFirst("payload.".count).split(separator: ".").map(String.init)
        } else {
            path = trimmed.split(separator: ".").map(String.init)
        }
        guard !path.isEmpty else { return "" }
        return render(value: lookup(path: path, in: payload))
    }

    private static func lookup(path: [String], in payload: [String: Any]) -> Any? {
        var current: Any? = payload
        for component in path {
            if let dict = current as? [String: Any] {
                current = dict[component]
            } else if let array = current as? [Any], let index = Int(component), array.indices.contains(index) {
                current = array[index]
            } else {
                return nil
            }
        }
        return current
    }

    private static func render(value: Any?) -> String {
        switch value {
        case let string as String: return string
        case let int as Int: return String(int)
        case let double as Double: return String(double)
        case let bool as Bool: return bool ? "true" : "false"
        case .some(let value): return "\(value)"
        case nil: return ""
        }
    }
}

public struct ReminderRuleDiagnostic: Error, Equatable, Sendable {
    public let path: String
    public let message: String

    public init(path: String, message: String) {
        self.path = path
        self.message = message
    }

    public func harnValue() -> HarnValue {
        .dict([
            "path": .string(path),
            "message": .string(message),
            "severity": .string("error")
        ])
    }

    public func reminderSpec(projectRoot: String) -> ReminderSpec {
        let displayPath = Self.relativePath(path, projectRoot: projectRoot)
        return ReminderSpec(
            contentOrigin: .host,
            body: "Reminder rule error in \(displayPath): \(message)",
            tags: ["reminder_rule", "diagnostic"],
            dedupeKey: "reminder-rule/diagnostic/\(displayPath)",
            ttlTurns: 2,
            preserveOnCompact: false,
            propagate: .session,
            roleHint: .developer
        )
    }

    private static func relativePath(_ path: String, projectRoot: String) -> String {
        let root = projectRoot.hasSuffix("/") ? projectRoot : projectRoot + "/"
        guard path.hasPrefix(root) else { return path }
        return String(path.dropFirst(root.count))
    }
}

public struct ReminderRulesSnapshot: Equatable, Sendable {
    public let projectRoot: String
    public let rules: [UserReminderRule]
    public let diagnostics: [ReminderRuleDiagnostic]

    public init(
        projectRoot: String = "",
        rules: [UserReminderRule] = [],
        diagnostics: [ReminderRuleDiagnostic] = []
    ) {
        self.projectRoot = projectRoot
        self.rules = rules
        self.diagnostics = diagnostics
    }

    public static let empty = ReminderRulesSnapshot()

    public func harnValue() -> HarnValue {
        .dict([
            "project_root": .string(projectRoot),
            "rules": .list(rules.map { $0.harnValue() }),
            "diagnostics": .list(diagnostics.map { $0.harnValue() })
        ])
    }
}

public enum ReminderRuleFile {
    public static let directoryRelativePath = ".burin/reminders"
    public static let harnEvaluatedEvents: Set<String> = [
        "PostToolUse",
        "OnBudgetThreshold",
        "SessionIdle",
        "PostCompact",
        "FileEdited",
        "PreCompact",
        "PostTurn",
        "PermissionAsked",
        "PermissionReplied",
        "SessionError",
        "PreFinish",
        "PostFinish"
    ]
    public static let hostEvaluatedEvents: Set<String> = [
        "PreToolUse",
        "UserPromptSubmit",
        "Stop",
        "SubagentStop",
        "SessionStart",
        "SessionEnd"
    ]

    private static let eventAliases: [String: String] = [
        "post_tool_use": "PostToolUse",
        "on_budget_threshold": "OnBudgetThreshold",
        "session_idle": "SessionIdle",
        "post_compact": "PostCompact",
        "session_start": "SessionStart",
        "session_end": "SessionEnd",
        "user_prompt_submit": "UserPromptSubmit",
        "pre_compact": "PreCompact",
        "post_turn": "PostTurn",
        "permission_asked": "PermissionAsked",
        "permission_replied": "PermissionReplied",
        "file_edited": "FileEdited",
        "session_error": "SessionError",
        "pre_finish": "PreFinish",
        "post_finish": "PostFinish",
        "pre_tool_use": "PreToolUse",
        "stop": "Stop",
        "subagent_stop": "SubagentStop"
    ]

    public static func parse(source: String, path: String) -> Result<UserReminderRule, ReminderRuleDiagnostic> {
        do {
            let root = try TOMLTable(source: source)
            guard root.contains(key: "reminder"),
                  let reminder = try? root.table(forKey: "reminder") else {
                return .failure(.init(path: path, message: "missing required [reminder] table"))
            }
            guard let id = string(reminder, key: "id") else {
                return .failure(.init(path: path, message: "reminder.id must be a non-empty string"))
            }
            guard let rawEvent = string(reminder, key: "event"),
                  let event = canonicalEventName(rawEvent) else {
                return .failure(.init(path: path, message: "reminder.event must be a supported HookEvent name"))
            }
            guard harnEvaluatedEvents.contains(event) || hostEvaluatedEvents.contains(event) else {
                return .failure(.init(path: path, message: "\(event) does not support declarative reminders"))
            }
            guard let body = string(reminder, key: "body") else {
                return .failure(.init(path: path, message: "reminder.body must be a non-empty string"))
            }
            let matchTable = (try? reminder.table(forKey: "match")) ?? (try? root.table(forKey: "match"))
            let match = parseMatch(matchTable)
            if let error = validate(match: match) {
                return .failure(.init(path: path, message: error))
            }
            let roleHint = parseRoleHint(reminder, path: path)
            if case .failure(let diagnostic) = roleHint {
                return .failure(diagnostic)
            }
            let propagate = parsePropagate(reminder, path: path)
            if case .failure(let diagnostic) = propagate {
                return .failure(diagnostic)
            }
            guard case .success(let roleHintValue) = roleHint,
                  case .success(let propagateValue) = propagate else {
                return .failure(.init(path: path, message: "failed to parse reminder metadata"))
            }
            let ttlTurns = integer(reminder, keys: ["ttl_turns", "ttl"])
            if let ttlTurns, ttlTurns < 1 {
                return .failure(.init(path: path, message: "reminder.ttl_turns must be greater than zero"))
            }
            return .success(UserReminderRule(
                id: id,
                event: event,
                match: match,
                body: body,
                tags: stringArray(reminder, key: "tags"),
                dedupeKey: string(reminder, keys: ["dedupe_key", "dedupe"]),
                ttlTurns: ttlTurns,
                preserveOnCompact: bool(reminder, keys: ["preserve_on_compact", "preserve"]) ?? false,
                propagate: propagateValue,
                roleHint: roleHintValue,
                sourcePath: path
            ))
        } catch {
            return .failure(.init(path: path, message: "invalid TOML: \(error.localizedDescription)"))
        }
    }

    private static func canonicalEventName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if harnEvaluatedEvents.contains(trimmed) || hostEvaluatedEvents.contains(trimmed) {
            return trimmed
        }
        return eventAliases[trimmed.lowercased()]
    }

    private static func parseMatch(_ table: TOMLTable?) -> ReminderRuleMatch {
        guard let table else { return ReminderRuleMatch() }
        return ReminderRuleMatch(
            pathGlob: string(table, key: "path_glob"),
            toolGlob: string(table, key: "tool_glob"),
            outputSizeMin: integer(table, key: "output_size_min"),
            afterSeconds: integer(table, key: "after_seconds"),
            thresholdPct: double(table, key: "threshold_pct")
        )
    }

    private static func validate(match: ReminderRuleMatch) -> String? {
        if let outputSizeMin = match.outputSizeMin, outputSizeMin < 0 {
            return "match.output_size_min must be greater than or equal to zero"
        }
        if let afterSeconds = match.afterSeconds, afterSeconds < 0 {
            return "match.after_seconds must be greater than or equal to zero"
        }
        if let thresholdPct = match.thresholdPct, thresholdPct <= 0 || thresholdPct > 100 {
            return "match.threshold_pct must be in the range 0-1 or 1-100"
        }
        return nil
    }

    private static func parseRoleHint(
        _ table: TOMLTable,
        path: String
    ) -> Result<ReminderRoleHint, ReminderRuleDiagnostic> {
        guard let raw = string(table, key: "role_hint") else { return .success(.developer) }
        guard let value = ReminderRoleHint(rawValue: raw) else {
            return .failure(.init(path: path, message: "reminder.role_hint has unsupported value '\(raw)'"))
        }
        return .success(value)
    }

    private static func parsePropagate(
        _ table: TOMLTable,
        path: String
    ) -> Result<ReminderPropagate, ReminderRuleDiagnostic> {
        guard let raw = string(table, key: "propagate") else { return .success(.session) }
        guard let value = ReminderPropagate(rawValue: raw) else {
            return .failure(.init(path: path, message: "reminder.propagate has unsupported value '\(raw)'"))
        }
        return .success(value)
    }

    private static func string(_ table: TOMLTable, key: String) -> String? {
        guard table.contains(key: key),
              let value = try? table.string(forKey: key) else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func integer(_ table: TOMLTable, key: String) -> Int? {
        guard table.contains(key: key),
              let value = try? table.integer(forKey: key) else { return nil }
        return Int(value)
    }

    private static func integer(_ table: TOMLTable, keys: [String]) -> Int? {
        keys.lazy.compactMap { integer(table, key: $0) }.first
    }

    private static func double(_ table: TOMLTable, key: String) -> Double? {
        guard table.contains(key: key) else { return nil }
        if let value = try? table.float(forKey: key) {
            return value
        }
        if let value = try? table.integer(forKey: key) {
            return Double(value)
        }
        return nil
    }

    private static func bool(_ table: TOMLTable, key: String) -> Bool? {
        guard table.contains(key: key) else { return nil }
        return try? table.bool(forKey: key)
    }

    private static func bool(_ table: TOMLTable, keys: [String]) -> Bool? {
        keys.lazy.compactMap { bool(table, key: $0) }.first
    }

    private static func string(_ table: TOMLTable, keys: [String]) -> String? {
        keys.lazy.compactMap { string(table, key: $0) }.first
    }

    private static func stringArray(_ table: TOMLTable, key: String) -> [String] {
        guard table.contains(key: key),
              let array = try? table.array(forKey: key) else { return [] }
        var result: [String] = []
        for index in 0..<array.count {
            guard let value = try? array.string(atIndex: index) else { continue }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                result.append(trimmed)
            }
        }
        return result
    }
}

protocol ReminderRuleFileWatching: AnyObject {
    var onChange: (([String]) -> Void)? { get set }
    func start()
    func stop()
}

extension FileSystemWatcher: ReminderRuleFileWatching {}

public final class ReminderRuleStore: @unchecked Sendable {
    private struct State {
        var snapshot = ReminderRulesSnapshot.empty
    }

    typealias WatcherFactory = (
        _ path: String,
        _ excludedDirs: Set<String>,
        _ debounceInterval: TimeInterval
    ) -> ReminderRuleFileWatching

    private let state = MutexBox(initialState: State())
    private let fileManager: FileManager
    private let watchFileChanges: Bool
    private let watchDebounceInterval: TimeInterval
    private let watcherFactory: WatcherFactory
    private var watcher: ReminderRuleFileWatching?

    public init(
        fileManager: FileManager = .default,
        watchFileChanges: Bool = true
    ) {
        self.fileManager = fileManager
        self.watchFileChanges = watchFileChanges
        self.watchDebounceInterval = 0.35
        self.watcherFactory = Self.defaultWatcherFactory
    }

    init(
        fileManager: FileManager = .default,
        watchFileChanges: Bool = true,
        watchDebounceInterval: TimeInterval = 0.35,
        watcherFactory: @escaping WatcherFactory = ReminderRuleStore.defaultWatcherFactory
    ) {
        self.fileManager = fileManager
        self.watchFileChanges = watchFileChanges
        self.watchDebounceInterval = watchDebounceInterval
        self.watcherFactory = watcherFactory
    }

    deinit {
        watcher?.stop()
    }

    public func load(projectRoot: String) {
        let snapshot = Self.loadSnapshot(projectRoot: projectRoot, fileManager: fileManager)
        state.withLock { $0.snapshot = snapshot }
        configureWatcher(projectRoot: projectRoot)
        if !snapshot.diagnostics.isEmpty {
            reminderRuleLogger.warning("Loaded reminder rules with \(snapshot.diagnostics.count) diagnostic(s)")
        }
    }

    public func clear(projectRoot: String = "") {
        watcher?.stop()
        watcher = nil
        state.withLock { $0.snapshot = ReminderRulesSnapshot(projectRoot: projectRoot) }
    }

    /// The folder's rules, or none until it is trusted.
    public func snapshot() -> ReminderRulesSnapshot {
        let current = state.withLock { $0.snapshot }
        return WorkspaceTrustStore.shared.allowsProjectPrograms(in: current.projectRoot)
            ? current : ReminderRulesSnapshot(projectRoot: current.projectRoot)
    }

    public func hostEvaluatedReminders(for request: HookExecutionRequest) -> [ReminderSpec] {
        guard ReminderRuleFile.hostEvaluatedEvents.contains(request.event.rawValue) else {
            return []
        }
        return snapshot().rules.compactMap { $0.reminder(for: request) }
    }

    public func diagnosticReminders(for event: HookEvent) -> [ReminderSpec] {
        guard event == .sessionStart || event == .userPromptSubmit else {
            return []
        }
        let current = snapshot()
        return current.diagnostics.map { $0.reminderSpec(projectRoot: current.projectRoot) }
    }

    private func configureWatcher(projectRoot: String) {
        watcher?.stop()
        watcher = nil
        guard watchFileChanges, !projectRoot.isEmpty else { return }

        var excludedDirs = FileSystemWatcher.defaultExcludedDirs
        excludedDirs.remove(".burin")
        let watcher = watcherFactory(projectRoot, excludedDirs, watchDebounceInterval)
        watcher.onChange = { [weak self] paths in
            guard paths.contains(where: { Self.isReminderRulePath($0, projectRoot: projectRoot) }) else {
                return
            }
            self?.reload(projectRoot: projectRoot)
        }
        watcher.start()
        self.watcher = watcher
    }

    private func reload(projectRoot: String) {
        let snapshot = Self.loadSnapshot(projectRoot: projectRoot, fileManager: fileManager)
        state.withLock { $0.snapshot = snapshot }
    }

    private static func loadSnapshot(projectRoot: String, fileManager: FileManager) -> ReminderRulesSnapshot {
        let dir = remindersDirectory(projectRoot: projectRoot)
        guard let entries = try? fileManager.contentsOfDirectory(
            at: URL(fileURLWithPath: dir),
            includingPropertiesForKeys: nil
        ) else {
            return ReminderRulesSnapshot(projectRoot: projectRoot)
        }

        var rules: [UserReminderRule] = []
        var diagnostics: [ReminderRuleDiagnostic] = []
        for url in entries where url.pathExtension == "toml" {
            let path = url.path
            guard let data = fileManager.contents(atPath: path),
                  let source = String(data: data, encoding: .utf8) else {
                diagnostics.append(.init(path: path, message: "file is not readable UTF-8 text"))
                continue
            }
            switch ReminderRuleFile.parse(source: source, path: path) {
            case .success(let rule):
                rules.append(rule)
            case .failure(let diagnostic):
                diagnostics.append(diagnostic)
            }
        }
        return ReminderRulesSnapshot(
            projectRoot: projectRoot,
            rules: rules.sorted { $0.id < $1.id },
            diagnostics: diagnostics.sorted { $0.path < $1.path }
        )
    }

    private static func remindersDirectory(projectRoot: String) -> String {
        (projectRoot as NSString).appendingPathComponent(ReminderRuleFile.directoryRelativePath)
    }

    private static func isReminderRulePath(_ path: String, projectRoot: String) -> Bool {
        let normalizedPath = URL(fileURLWithPath: path).standardizedFileURL.path
        let directory = URL(fileURLWithPath: remindersDirectory(projectRoot: projectRoot))
            .standardizedFileURL.path
        return normalizedPath.hasPrefix(directory + "/") && normalizedPath.hasSuffix(".toml")
    }

    static func defaultWatcherFactory(
        path: String,
        excludedDirs: Set<String>,
        debounceInterval: TimeInterval
    ) -> ReminderRuleFileWatching {
        FileSystemWatcher(path: path, excludedDirs: excludedDirs, debounceInterval: debounceInterval)
    }
}

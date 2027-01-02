//
//  ReviewBotConfig.swift
//  BurinCore
//
//  Per-repo review-bot configuration. Lives in
//  `<projectRoot>/.burin/review-bot.toml` and tunes how the review
//  captain integrates with PR-creation flows: whether it runs at all,
//  whether it blocks the PR open on a blocking finding, whether the
//  rendered findings are appended to the PR body, how many self_review
//  rounds are allowed, and which persona-policy file is consulted.
//

import Foundation
import TOMLDecoder

public struct ReviewBotConfig: Equatable, Sendable {
    /// When `false`, every host integration treats the review bot as
    /// disabled — the persona is never invoked from the PR-creation
    /// flow. Useful for repos that aren't ready to hook the bot into
    /// their workflow but still ship a review_captain package.
    public let enabled: Bool

    /// Block the PR open if any finding has severity `blocking`.
    /// `false` is "warn-only" mode where the findings still go to the
    /// PR body but the open is not gated.
    public let gateOnBlocking: Bool

    /// Append a rendered findings summary to the PR body before
    /// invoking `gh pr create`.
    public let attachToBody: Bool

    /// Maximum number of `self_review` LLM rounds the persona is
    /// permitted to run. The persona caps at its own `MAX_MAX_ROUNDS`
    /// so very high values are silently clamped.
    public let maxRounds: Int

    /// Skip the LLM stage and only run deterministic checks
    /// (secret_scan, risky-path, missing-tests).
    public let dryRun: Bool

    /// Path to a per-repo policy JSON consumed by the persona
    /// (`risky_paths`, `test_globs`). Resolved relative to the project
    /// root when not absolute.
    public let policyPath: String?

    /// Optional substring allow-list; when non-empty, only files whose
    /// path contains one of these substrings get sent to the persona.
    /// Lets repos scope the bot to specific directories.
    public let fileAllowList: [String]

    public init(
        enabled: Bool = true,
        gateOnBlocking: Bool = true,
        attachToBody: Bool = true,
        maxRounds: Int = 1,
        dryRun: Bool = false,
        policyPath: String? = nil,
        fileAllowList: [String] = []
    ) {
        self.enabled = enabled
        self.gateOnBlocking = gateOnBlocking
        self.attachToBody = attachToBody
        self.maxRounds = max(1, maxRounds)
        self.dryRun = dryRun
        self.policyPath = policyPath
        self.fileAllowList = fileAllowList
    }

    public static let `default` = ReviewBotConfig()

    /// Filter an arbitrary list of file paths down to those allowed by
    /// `fileAllowList`. Empty allow-list means "all files allowed".
    public func filter(_ files: [String]) -> [String] {
        guard !fileAllowList.isEmpty else { return files }
        return files.filter { path in
            fileAllowList.contains { path.contains($0) }
        }
    }
}

public enum ReviewBotConfigLoader {
    /// Load a trusted `<projectRoot>/.burin/review-bot.toml`. Missing file →
    /// `.default`; malformed file → `.default` (errors are swallowed
    /// because the bot is best-effort and shouldn't break PR creation).
    public static func load(
        projectRoot: String?,
        fileManager: FileManager = .default
    ) -> ReviewBotConfig {
        guard let projectRoot, !projectRoot.isEmpty,
              WorkspaceTrustStore.shared.allowsProjectPrograms(in: projectRoot) else { return .default }
        let path = (projectRoot as NSString)
            .appendingPathComponent(".burin/review-bot.toml")
        guard fileManager.fileExists(atPath: path),
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let source = String(data: data, encoding: .utf8) else {
            return .default
        }
        return parse(toml: source)
    }

    static func parse(toml source: String) -> ReviewBotConfig {
        guard let root = try? TOMLTable(source: source) else { return .default }
        let defaults = ReviewBotConfig.default
        return ReviewBotConfig(
            enabled: boolOrDefault(root, key: "enabled", default: defaults.enabled),
            gateOnBlocking: boolOrDefault(root, key: "gate_on_blocking", default: defaults.gateOnBlocking),
            attachToBody: boolOrDefault(root, key: "attach_to_body", default: defaults.attachToBody),
            maxRounds: intOrDefault(root, key: "max_rounds", default: defaults.maxRounds),
            dryRun: boolOrDefault(root, key: "dry_run", default: defaults.dryRun),
            policyPath: stringOrNil(root, key: "policy_path"),
            fileAllowList: stringArrayOrEmpty(root, key: "file_allow_list")
        )
    }

    private static func boolOrDefault(_ table: TOMLTable, key: String, default fallback: Bool) -> Bool {
        guard table.contains(key: key),
              let value = try? table.bool(forKey: key) else { return fallback }
        return value
    }

    private static func intOrDefault(_ table: TOMLTable, key: String, default fallback: Int) -> Int {
        guard table.contains(key: key),
              let value = try? table.integer(forKey: key) else { return fallback }
        return Int(value)
    }

    private static func stringOrNil(_ table: TOMLTable, key: String) -> String? {
        guard table.contains(key: key),
              let value = try? table.string(forKey: key) else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func stringArrayOrEmpty(_ table: TOMLTable, key: String) -> [String] {
        guard table.contains(key: key),
              let array = try? table.array(forKey: key) else { return [] }
        var result: [String] = []
        for i in 0..<array.count {
            if let str = try? array.string(atIndex: i) {
                result.append(str)
            }
        }
        return result
    }
}

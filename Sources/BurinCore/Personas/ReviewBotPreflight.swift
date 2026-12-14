//
//  ReviewBotPreflight.swift
//  BurinCore
//
//  Self-review-before-open orchestration. The IDE / CLI calls this
//  before pushing a branch and opening a pull request. It loads the
//  per-repo `.burin/review-bot.toml`, asks the `review_captain` Harn
//  persona for a verdict on the diff, and returns a `decision` the
//  caller honours: open the PR as planned, append findings to the body,
//  or block until the user acknowledges.
//
//  Kept in BurinCore (not BurinApp) so headless surfaces — CLI pre-PR
//  flows and future cloud-trigger paths — share the exact same loop the
//  IDE runs. The behaviour is policy-only; the decoded receipt comes
//  straight from the Harn persona so adding a new finding source means
//  no Swift changes here.
//

import Foundation

public struct ReviewBotPreflightOutcome: Sendable, Equatable {
    public enum Decision: Sendable, Equatable {
        /// Skip preflight entirely: bot disabled, no diff, or no
        /// `review_captain` package installed. Caller proceeds without
        /// any modification.
        case skipped(reason: SkipReason)
        /// Persona returned a non-blocking verdict. Caller may use
        /// `bodyAddendum` to enrich the PR body.
        case proceed
        /// Persona surfaced a blocking finding and the policy gates on
        /// blocking. Caller must not open the PR.
        case blocked
    }

    public enum SkipReason: Sendable, Equatable {
        case disabledByConfig
        case emptyDiff
        case binaryUnavailable
        case manifestUnavailable
        case invocationFailed(String)
    }

    public let decision: Decision
    /// Markdown snippet ready to append to the PR body. Empty when the
    /// preflight was skipped or the persona reported no findings.
    public let bodyAddendum: String
    /// The decoded persona receipt when one is available. `nil` when
    /// the preflight never invoked the persona (skipped paths) or
    /// invocation failed.
    public let receipt: ReviewCaptainResult?
    /// One-line user-facing summary suitable for IDE toasts / CLI logs.
    public let summary: String

    public init(
        decision: Decision,
        bodyAddendum: String,
        receipt: ReviewCaptainResult?,
        summary: String
    ) {
        self.decision = decision
        self.bodyAddendum = bodyAddendum
        self.receipt = receipt
        self.summary = summary
    }
}

public struct ReviewBotPreflightRequest: Sendable, Equatable {
    public let repo: String
    public let prNumber: Int
    public let headSha: String
    public let baseSha: String
    public let diff: String
    public let changedFiles: [String]

    public init(
        repo: String,
        prNumber: Int,
        headSha: String,
        baseSha: String,
        diff: String,
        changedFiles: [String]
    ) {
        self.repo = repo
        self.prNumber = prNumber
        self.headSha = headSha
        self.baseSha = baseSha
        self.diff = diff
        self.changedFiles = changedFiles
    }
}

public final class ReviewBotPreflight: @unchecked Sendable {
    public static let bodyAddendumHeader = "## Self-review (review_captain)"

    private let host: ReviewCaptainHost
    private let config: ReviewBotConfig

    public init(host: ReviewCaptainHost, config: ReviewBotConfig) {
        self.host = host
        self.config = config
    }

    public convenience init(projectRoot: String?) {
        let host = ReviewCaptainHost(projectRoot: projectRoot)
        let config = ReviewBotConfigLoader.load(projectRoot: projectRoot)
        self.init(host: host, config: config)
    }

    public func run(_ request: ReviewBotPreflightRequest) async -> ReviewBotPreflightOutcome {
        guard config.enabled else {
            return ReviewBotPreflightOutcome(
                decision: .skipped(reason: .disabledByConfig),
                bodyAddendum: "",
                receipt: nil,
                summary: "review-bot disabled by .burin/review-bot.toml"
            )
        }
        let trimmedDiff = request.diff.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedDiff.isEmpty {
            return ReviewBotPreflightOutcome(
                decision: .skipped(reason: .emptyDiff),
                bodyAddendum: "",
                receipt: nil,
                summary: "review-bot skipped empty diff"
            )
        }

        let filteredFiles = config.filter(request.changedFiles)
        let captainRequest = ReviewCaptainRequest(
            repo: request.repo,
            prNumber: request.prNumber,
            headSha: request.headSha,
            baseSha: request.baseSha,
            diff: request.diff,
            changedFiles: filteredFiles,
            maxRounds: config.maxRounds,
            dryRun: config.dryRun,
            rubricPreset: "code",
            policyPath: config.policyPath
        )

        do {
            let receipt = try await host.review(captainRequest)
            let addendum = config.attachToBody
                ? Self.renderBodyAddendum(receipt)
                : ""
            let decision: ReviewBotPreflightOutcome.Decision
            if receipt.blocking, config.gateOnBlocking {
                decision = .blocked
            } else {
                decision = .proceed
            }
            return ReviewBotPreflightOutcome(
                decision: decision,
                bodyAddendum: addendum,
                receipt: receipt,
                summary: receipt.summary
            )
        } catch ReviewCaptainHostError.binaryNotFound {
            return ReviewBotPreflightOutcome(
                decision: .skipped(reason: .binaryUnavailable),
                bodyAddendum: "",
                receipt: nil,
                summary: "review-bot skipped: harn binary not found"
            )
        } catch ReviewCaptainHostError.manifestNotFound {
            return ReviewBotPreflightOutcome(
                decision: .skipped(reason: .manifestUnavailable),
                bodyAddendum: "",
                receipt: nil,
                summary: "review-bot skipped: review_captain Harn package not found"
            )
        } catch {
            return ReviewBotPreflightOutcome(
                decision: .skipped(reason: .invocationFailed(error.localizedDescription)),
                bodyAddendum: "",
                receipt: nil,
                summary: "review-bot skipped: \(error.localizedDescription)"
            )
        }
    }

    /// Render the receipt as a deterministic markdown block suitable
    /// for appending to a PR body. The header is exposed so callers
    /// can detect existing self-review blocks and replace them when a
    /// PR is reopened.
    public static func renderBodyAddendum(_ receipt: ReviewCaptainResult) -> String {
        var lines: [String] = []
        lines.append(bodyAddendumHeader)
        lines.append("")
        lines.append("- Verdict: `\(receipt.verdict.rawValue)`")
        lines.append("- Rounds: \(receipt.rounds)")
        if let skipped = receipt.selfReviewSkippedReason, !skipped.isEmpty {
            lines.append("- Self-review skipped: \(skipped)")
        }
        if !receipt.summary.isEmpty {
            lines.append("- Summary: \(receipt.summary)")
        }
        if !receipt.findings.isEmpty {
            lines.append("")
            lines.append("### Findings")
            for finding in receipt.findings {
                let location = finding.lineStart.map { "L\($0)" } ?? ""
                let header = "- **[\(finding.severity)] \(finding.title)** (\(finding.source) \(location))".trimmingCharacters(in: .whitespaces)
                lines.append(header)
                if !finding.detail.isEmpty {
                    lines.append("  - \(finding.detail)")
                }
                if let suggestion = finding.suggestion, !suggestion.isEmpty {
                    lines.append("  - Suggestion: \(suggestion)")
                }
            }
        }
        if !receipt.riskyPaths.isEmpty {
            lines.append("")
            lines.append("### Risky paths")
            for path in receipt.riskyPaths {
                lines.append("- `\(path)`")
            }
        }
        if !receipt.missingTests.isEmpty {
            lines.append("")
            lines.append("### Files without companion tests in this diff")
            for path in receipt.missingTests {
                lines.append("- `\(path)`")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Replace any pre-existing self-review block with `addendum`,
    /// appending if none exists. Used by callers that may re-render
    /// the PR body across iterations.
    public static func mergeIntoBody(_ existingBody: String?, addendum: String) -> String {
        let trimmed = (existingBody ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !addendum.isEmpty else { return trimmed }
        if trimmed.isEmpty { return addendum }
        if let range = trimmed.range(of: bodyAddendumHeader) {
            let head = trimmed[..<range.lowerBound]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if head.isEmpty { return addendum }
            return "\(head)\n\n\(addendum)"
        }
        return "\(trimmed)\n\n\(addendum)"
    }
}

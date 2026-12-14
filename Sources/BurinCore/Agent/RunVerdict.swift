import Foundation

/// What a verify or run result says about itself, read only from the typed
/// envelope (`data.run_outcome`, `data.test_outcome`, `data.verifier_unavailable`).
/// The producer's `text` is guidance for the model and never reaches a reader.
public struct RunVerdict: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case verified
        case failed
        /// The check could not establish a pass or a fail.
        case unverified
    }

    public let kind: Kind
    /// One plain sentence a person can read without opening the row.
    public let headline: String
    /// The command the runner executed, when the envelope names it.
    public let command: String?

    /// Labeled facts for the "Show details" disclosure, in reading order.
    public let details: [Detail]

    public struct Detail: Equatable, Sendable {
        public let label: String
        public let value: String
    }

    public init(kind: Kind, headline: String, command: String?, details: [Detail] = []) {
        self.kind = kind
        self.headline = headline
        self.command = command
        self.details = details
    }

    public init?(rawOutput: ACPValue?) {
        guard let data = rawOutput?["data"], data["run_outcome"] != nil else { return nil }
        let outcome = data["run_outcome"]
        let status = outcome?["command_status"]?.stringValue ?? "unknown"
        // A command still running has no verdict yet.
        guard status != "running" else { return nil }
        let command = outcome?["command"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        let exitCode = outcome?["exit_code"]?.intValue
        let tests = data["test_outcome"]
        let unavailable = data["verifier_unavailable"]?.stringValue?.isEmpty == false
        let (kind, headline) = unavailable
            ? (Kind.unverified, "No check was available, so the change wasn't verified")
            : Self.judge(status: status, exitCode: exitCode, tests: tests)
        var details: [Detail] = []
        if let command { details.append(Detail(label: "Command", value: command)) }
        if let exitCode { details.append(Detail(label: "Exit code", value: String(exitCode))) }
        if let total = tests?["total"]?.intValue {
            let passed = tests?["passed"]?.intValue ?? 0
            let failed = tests?["failed"]?.intValue ?? 0
            details.append(Detail(label: "Tests", value: "\(total) found, \(passed) passed, \(failed) failed"))
        }
        self.init(kind: kind, headline: headline, command: command, details: details)
    }

    /// The verdict a finished command and its typed test outcome add up to.
    private static func judge(status: String, exitCode: Int?, tests: ACPValue?) -> (Kind, String) {
        let testStatus = tests?["status"]?.stringValue
        let execution = tests?["execution"]?.stringValue
        if testStatus == "did_not_run" || execution == "zero" {
            return (.unverified, "No tests ran, so the change wasn't verified")
        }
        if execution == "unproven" {
            // The runner exited 0 without proof that any test executed; that is not proof that none did.
            return (.unverified, "The run couldn't prove any tests executed, so the change wasn't verified")
        }
        if testStatus == "failed" {
            let failed = (tests?["failed"]?.intValue ?? 0) + (tests?["errors"]?.intValue ?? 0)
            return (.failed, failed > 0 ? "\(failed) \(failed == 1 ? "test" : "tests") failed" : "Tests failed")
        }
        switch status {
        case "succeeded": return (.verified, testStatus == "passed" ? "Tests passed" : "Check passed")
        case "failed": return (.failed, exitCode.map { "Check failed (exit \($0))" } ?? "Check failed")
        case "timed_out": return (.failed, "Check timed out")
        case "killed": return (.failed, "Check was stopped")
        case "spawn_failed": return (.failed, "Check could not start")
        case "blocked", "consent_denied":
            return (.unverified, "Check wasn't allowed to run, so the change wasn't verified")
        default: return (.unverified, "The check gave no result, so the change wasn't verified")
        }
    }
}

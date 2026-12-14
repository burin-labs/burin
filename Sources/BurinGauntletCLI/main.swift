import BurinCore
import Foundation

/// Thin argv shell over `FirstRunGauntlet`. Every decision this binary makes
/// about what a first run means lives in BurinCore, so the IDE can adopt the
/// same preflight without a second implementation.
@main
struct BurinGauntletCLI {
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.contains("--help") || arguments.contains("-h") {
            writeStandardOutput(Options.usage + "\n")
            exit(0)
        }

        let options: Options
        do {
            options = try Options(arguments: arguments)
        } catch {
            writeStandardError("burin-gauntlet: \(error.localizedDescription)\n")
            exit(2)
        }

        let gauntlet = FirstRunGauntlet(options: options.gauntletOptions)
        let report = await gauntlet.run()

        for stage in report.stages {
            writeStandardError(stage.humanLine + "\n")
        }
        writeStandardError(
            "\(report.stagesPassed) passed, \(report.stagesFailed) failed, "
                + "\(report.stagesSkipped) skipped "
                + "(\(report.stagesExecuted) executed) in "
                + String(format: "%.1fs", report.durationSeconds) + "\n"
        )
        if !report.coverage.uncoveredCredentialTiers.isEmpty {
            writeStandardError(
                "not covered: "
                    + report.coverage.uncoveredCredentialTiers.joined(separator: "; ") + "\n"
            )
        }

        // The machine-readable summary is the only thing on stdout, so a caller
        // can pipe it straight into a parser without filtering the prose.
        if let line = try? report.jsonLine() {
            writeStandardOutput(line + "\n")
        } else {
            writeStandardError("burin-gauntlet: could not encode the report\n")
            exit(3)
        }

        exit(report.exitCode)
    }

    private struct Options {
        let gauntletOptions: FirstRunGauntletOptions

        static let usage = """
        usage: burin-gauntlet [options]

        Runs the first-run gauntlet: the sequence a person would otherwise
        discover by opening the IDE for the first time. Offline and free by
        default — the model is replayed from a fixture.

        Stages, in order:
          harn_binary             a Harn runtime is installed and executes
          runtime_projection      the bundled projection is present and whole
          credential_grant        discovered credentials survive projection
          session_new             an ACP session opens against the runtime
          first_turn              a turn runs and a tool changes the workspace
          typed_failure_surfacing a broken run names its cause
          live_provider_turn      one real turn on a selected keyless local provider, or with --live

        Options:
          --project <path>   drive an existing workspace instead of a scratch one
          --provider <name>  select one provider; a keyless local provider runs a free live turn
          --env-file <path>  read provider credentials from this file
          --harn <path>      use an explicit harn binary
          --timeout <secs>   ceiling for each agent turn (default 180)
          --keep-scratch     leave the scratch workspace on disk
          --live             opt into a real-provider turn on a hosted route.
                             Hosted routes can spend money and require a granted credential.
          -h, --help         print this message

        Human-readable stage lines go to stderr; stdout carries one JSON line.
        Exit code is 0 when nothing failed, otherwise 10 + the failing stage's
        index, so a caller can tell which product moment broke.
        """

        init(arguments: [String]) throws {
            var values: [String: String] = [:]
            var flags: Set<String> = []
            var index = 0
            while index < arguments.count {
                let argument = arguments[index]
                guard argument.hasPrefix("--") else {
                    throw UsageError("unexpected argument \"\(argument)\"")
                }
                let key = String(argument.dropFirst(2))
                if Self.booleanFlags.contains(key) {
                    flags.insert(key)
                    index += 1
                    continue
                }
                guard Self.valueFlags.contains(key) else {
                    throw UsageError("unknown option \"--\(key)\"")
                }
                guard index + 1 < arguments.count else {
                    throw UsageError("--\(key) needs a value")
                }
                values[key] = arguments[index + 1]
                index += 2
            }

            var timeout: TimeInterval = 180
            if let raw = values["timeout"] {
                // `TimeInterval("inf")` succeeds and is greater than zero, so a
                // positivity check alone accepts a ceiling that never expires —
                // which is the one thing a timeout must not be.
                guard let parsed = TimeInterval(raw),
                      parsed.isFinite,
                      parsed > 0,
                      parsed <= Self.maximumTurnTimeoutSeconds else {
                    throw UsageError(
                        "--timeout needs a finite number of seconds between 1 and "
                            + "\(Int(Self.maximumTurnTimeoutSeconds))"
                    )
                }
                timeout = parsed
            }
            if let envFile = values["env-file"],
               !FileManager.default.fileExists(atPath: envFile) {
                throw UsageError("--env-file \(envFile) does not exist")
            }

            gauntletOptions = FirstRunGauntletOptions(
                projectRoot: values["project"],
                provider: values["provider"],
                envFile: values["env-file"],
                includeLiveProviderSmoke: flags.contains("live"),
                harnBinaryPath: values["harn"],
                turnTimeoutSeconds: timeout,
                keepScratch: flags.contains("keep-scratch")
            )
        }

        /// One hour. Well past any legitimate preflight turn, and short enough
        /// that a mistyped ceiling cannot hang a CI runner until the job wall.
        private static let maximumTurnTimeoutSeconds: TimeInterval = 3600

        private static let booleanFlags: Set<String> = ["live", "keep-scratch"]
        private static let valueFlags: Set<String> = [
            "project", "provider", "env-file", "harn", "timeout"
        ]
    }

    private struct UsageError: Error, LocalizedError {
        let message: String

        init(_ message: String) {
            self.message = message
        }

        var errorDescription: String? {
            "\(message)\n\n\(Options.usage)"
        }
    }

    private static func writeStandardError(_ value: String) {
        FileHandle.standardError.write(Data(value.utf8))
    }

    private static func writeStandardOutput(_ value: String) {
        FileHandle.standardOutput.write(Data(value.utf8))
    }
}

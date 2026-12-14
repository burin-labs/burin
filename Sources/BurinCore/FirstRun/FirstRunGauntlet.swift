//
//  FirstRunGauntlet.swift
//  BurinCore
//
//  Drives the canonical first-run sequence a human would otherwise discover by
//  sitting down in front of the IDE: install the runtime, project it, resolve
//  credentials, open a session, take a turn, and read the failure.
//
//  It lives in BurinCore rather than in the CLI so every host can run the same
//  preflight. The CLI is a thin argv shell over `run()`.
//

import Foundation
import LSPClient
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// How the gauntlet should be run.
public struct FirstRunGauntletOptions: Sendable {
    /// Workspace to drive the turn against. When nil the gauntlet provisions a
    /// disposable project under the system temporary directory, so a run never
    /// mutates a checkout the operator cares about.
    public var projectRoot: String?
    /// Provider to report credential coverage for. When nil the catalog's
    /// default selection is used.
    public var provider: String?
    /// Explicit env file to read provider credentials from, in place of the
    /// app's durable store, which no executable target can reach.
    public var envFile: String?
    /// Opt into a hosted real-provider turn. Explicit keyless local routes run one for free.
    public var includeLiveProviderSmoke: Bool
    /// Explicit harn binary. When nil the production search order applies.
    public var harnBinaryPath: String?
    /// Ceiling for the agent turn stages.
    public var turnTimeoutSeconds: TimeInterval
    /// Leave the scratch workspace on disk for inspection.
    public var keepScratch: Bool

    public init(
        projectRoot: String? = nil,
        provider: String? = nil,
        envFile: String? = nil,
        includeLiveProviderSmoke: Bool = false,
        harnBinaryPath: String? = nil,
        turnTimeoutSeconds: TimeInterval = 180,
        keepScratch: Bool = false
    ) {
        self.projectRoot = projectRoot
        self.provider = provider
        self.envFile = envFile
        self.includeLiveProviderSmoke = includeLiveProviderSmoke
        self.harnBinaryPath = harnBinaryPath
        self.turnTimeoutSeconds = turnTimeoutSeconds
        self.keepScratch = keepScratch
    }
}

/// Facts one stage establishes for the stages after it. Passing these forward
/// explicitly keeps each stage's precondition visible instead of hidden in
/// mutable instance state.
struct FirstRunGauntletContext {
    var harnBinaryPath: String?
    var harnVersion: String?
    var entryPipelinePath: String?
    var workspace: FirstRunGauntletWorkspace?
    /// Providers whose credential the credential stage projected into a grant,
    /// so the live stage can refuse a route with no grant before it spends.
    /// `nil` until the stage has run or when it skipped.
    var grantedProviders: Set<String>?
    /// Opaque keyring references staged for this gauntlet run. Raw credential
    /// values never belong in this context or in a Harn child environment.
    var projectedCredentialEnvironment: [String: String] = [:]
}

public final class FirstRunGauntlet {
    let options: FirstRunGauntletOptions
    let fileManager: FileManager

    public init(options: FirstRunGauntletOptions, fileManager: FileManager = .default) {
        self.options = options
        self.fileManager = fileManager
    }

    /// Run every stage, skipping only those whose own prerequisites failed.
    ///
    /// One run should name every broken thing it can still observe. Halting the
    /// whole sequence at the first failure would report a broken keyring and
    /// leave a broken turn undiscovered until the next round trip. A stage that
    /// never ran is `skipped` with `precedingStageFailed`, never a silent
    /// omission, and the exit code still identifies the *first* failure in
    /// stage order.
    public func run() async -> FirstRunGauntletReport {
        let started = Date()
        var context = FirstRunGauntletContext()
        var results: [FirstRunGauntletStageResult] = []

        for stage in FirstRunGauntletStageID.allCases {
            let unmet = stage.prerequisites.compactMap { prerequisite in
                results.first { $0.id == prerequisite && $0.status != .passed }
            }
            if !unmet.isEmpty {
                // A prerequisite that failed and one that was skipped are
                // different reports. Calling both "preceding stage failed"
                // would tell an operator something is broken when a stage was
                // merely not applicable to this run.
                results.append(
                    FirstRunGauntletStageResult(
                        id: stage,
                        status: .skipped,
                        skipReason: .forUnmetPrerequisites(unmet.map(\.status)),
                        detail: "not attempted: "
                            + unmet.map { "\($0.id.rawValue) \($0.status.rawValue)" }
                                .joined(separator: ", "),
                        durationSeconds: 0
                    )
                )
                continue
            }
            let result = await runStage(stage, context: &context)
            results.append(result)
        }

        cleanUpCredentialGrant(context: &context)
        if !options.keepScratch {
            context.workspace?.cleanUp()
        }

        return FirstRunGauntletReport(
            mode: liveProviderSmokeRequested ? "live" : "offline",
            harnVersion: context.harnVersion,
            projectRoot: context.workspace?.projectRoot ?? options.projectRoot ?? "",
            stages: results,
            coverage: .current,
            durationSeconds: Date().timeIntervalSince(started)
        )
    }

    private func runStage(
        _ stage: FirstRunGauntletStageID,
        context: inout FirstRunGauntletContext
    ) async -> FirstRunGauntletStageResult {
        let started = Date()
        let outcome: StageOutcome
        switch stage {
        case .harnBinary:
            outcome = probeHarnBinary(context: &context)
        case .runtimeProjection:
            outcome = await probeRuntimeProjection(context: &context)
        case .credentialGrant:
            outcome = await probeCredentialGrant(context: &context)
        case .sessionNew:
            outcome = await probeSessionNew(context: &context)
        case .firstTurn:
            outcome = await probeFirstTurn(context: &context)
        case .typedFailureSurfacing:
            outcome = await probeTypedFailureSurfacing(context: &context)
        case .liveProviderTurn:
            outcome = await probeLiveProviderTurn(context: &context)
        }
        return outcome.result(id: stage, durationSeconds: Date().timeIntervalSince(started))
    }

    // MARK: - Stage outcome

    /// A stage's verdict before it is stamped with an id and a duration.
    struct StageOutcome {
        let status: FirstRunGauntletStatus
        let cause: FirstRunGauntletCause?
        let skipReason: FirstRunGauntletSkipReason?
        let detail: String
        let facts: [String: String]

        static func pass(_ detail: String, facts: [String: String] = [:]) -> StageOutcome {
            StageOutcome(status: .passed, cause: nil, skipReason: nil, detail: detail, facts: facts)
        }

        static func fail(
            _ cause: FirstRunGauntletCause,
            _ detail: String,
            facts: [String: String] = [:]
        ) -> StageOutcome {
            StageOutcome(status: .failed, cause: cause, skipReason: nil, detail: detail, facts: facts)
        }

        static func skip(
            _ reason: FirstRunGauntletSkipReason,
            _ detail: String,
            facts: [String: String] = [:]
        ) -> StageOutcome {
            StageOutcome(status: .skipped, cause: nil, skipReason: reason, detail: detail, facts: facts)
        }

        func result(
            id: FirstRunGauntletStageID,
            durationSeconds: Double
        ) -> FirstRunGauntletStageResult {
            FirstRunGauntletStageResult(
                id: id,
                status: status,
                cause: cause,
                skipReason: skipReason,
                detail: detail,
                durationSeconds: durationSeconds,
                facts: facts
            )
        }
    }
}

/// Bounded subprocess execution for the validator commands the gauntlet
/// delegates to.
///
/// Output goes to temporary files rather than pipes: `harn check` on the full
/// pipeline graph emits more than a pipe buffer holds, and a pipe that is only
/// drained after `waitUntilExit` deadlocks at exactly that point.
enum FirstRunGauntletCommand {
    struct Result {
        let exitCode: Int32
        let output: String
        let timedOut: Bool

        var succeeded: Bool { exitCode == 0 && !timedOut }
    }

    static func run(
        executable: String,
        arguments: [String],
        currentDirectory: String? = nil,
        environment: [String: String]? = nil,
        timeoutSeconds: Double = 300
    ) -> Result {
        let fileManager = FileManager.default
        let outputURL = fileManager.temporaryDirectory
            .appendingPathComponent("burin-gauntlet-\(UUID().uuidString).log")
        // Checked, not discarded. `createFile` is `@discardableResult` only on
        // Darwin, and a caller that ignores it turns "the temporary directory
        // is not writable" into the same message as "the command produced no
        // output" — the untyped failure this whole gauntlet exists to prevent.
        guard fileManager.createFile(atPath: outputURL.path, contents: nil) else {
            return Result(
                exitCode: -1,
                output: "cannot create a capture file at \(outputURL.path)",
                timedOut: false
            )
        }
        defer { try? fileManager.removeItem(at: outputURL) }
        guard let handle = try? FileHandle(forWritingTo: outputURL) else {
            return Result(exitCode: -1, output: "cannot open capture file", timedOut: false)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let currentDirectory {
            process.currentDirectoryURL = URL(fileURLWithPath: currentDirectory)
        }
        if let environment {
            process.environment = environment
        }
        process.standardOutput = handle
        process.standardError = handle

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try ChildProcessLaunch.launch(process)
        } catch {
            try? handle.close()
            return Result(exitCode: -1, output: error.localizedDescription, timedOut: false)
        }

        // SIGTERM, then SIGKILL. A validator that ignores SIGTERM would
        // otherwise outlive this call, keep writing to a capture file the
        // `defer` above is about to delete, and leave the timeout reporting a
        // truncation as if it were the command's real output.
        var timedOut = false
        if exited.wait(timeout: .now() + timeoutSeconds) != .success {
            timedOut = true
            process.terminate()
            if exited.wait(timeout: .now() + 5) != .success {
                #if canImport(Darwin)
                let killed = Darwin.kill(process.processIdentifier, SIGKILL) == 0
                #elseif canImport(Glibc)
                let killed = Glibc.kill(process.processIdentifier, SIGKILL) == 0
                #else
                let killed = false
                #endif
                if killed {
                    _ = exited.wait(timeout: .now() + 5)
                }
            }
        }
        try? handle.close()

        let output = (try? String(contentsOf: outputURL, encoding: .utf8)) ?? ""
        return Result(
            exitCode: timedOut ? -2 : process.terminationStatus,
            output: output,
            timedOut: timedOut
        )
    }

    /// The last few meaningful lines of a command's output, for a one-line
    /// stage detail that still names the real cause.
    static func tail(_ output: String, lines: Int = 3) -> String {
        let meaningful = output
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return meaningful.suffix(lines).joined(separator: " / ")
    }
}

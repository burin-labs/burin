//
//  FirstSessionFailureVocabularyTests.swift
//  BurinAppTests
//
//  #6669 sites 3-7: five first-session failure paths handed the reader the
//  reporting subsystem's own words — an internal `.harn` filename, raw `git`
//  stderr, an exit code with a Rust panic, an HTTP status, and a four-line
//  shell transcript.
//

import BurinCore
import XCTest
@testable import BurinApp

@MainActor
final class FirstSessionFailureVocabularyTests: XCTestCase {

    /// Vocabulary a reader running the app cannot act on: internal filenames,
    /// repo-relative scripts, package managers, environment variables, and the
    /// raw output of whatever failed.
    private func leaks(in message: String) -> [String] {
        var found: [String] = []
        for needle in [".harn", "scripts/", "brew ", "exit ", "fatal:", "stderr", "SIGKILL"] where message.contains(needle) {
            found.append(needle)
        }
        if message.range(of: "[A-Z][A-Z0-9]{3,}_[A-Z0-9_]+", options: .regularExpression) != nil {
            found.append("environment variable")
        }
        return found
    }

    // MARK: - Site 3: the workflow behind the turn

    func testMissingPipelineTellsTheUserAboutTheBuildNotTheFilename() {
        let error = AgentPipelinePathResolutionError.pipelineMissing(pipelineName: "mode/auto")
        let shown = try? XCTUnwrap(error.errorDescription)

        XCTAssertEqual(leaks(in: shown ?? ""), [], "shown to the reader: \(shown ?? "")")
        // The fact is not lost — it moves to the diagnostic.
        XCTAssertEqual(error.diagnostic, "no pipeline resolved for mode/auto.harn")
        // Same condition as a missing runtime binary, so the same remedy, from
        // the one place that owns it.
        XCTAssertEqual(error.remedy, HarnPromptFailureNotice.runtimeSetupRemedy)
    }

    func testPersonaFailureKeepsItsCauseInTheDiagnostic() {
        let error = AgentPipelinePathResolutionError.personaUnavailable(
            diagnostic: "package burin.persona.reviewer not found in /tmp/x.harn"
        )
        XCTAssertEqual(leaks(in: error.errorDescription ?? ""), [])
        XCTAssertTrue(error.diagnostic?.contains("burin.persona.reviewer") == true)
    }

    // MARK: - Site 4: the first-run wizard's one error slot

    func testGitFailureDoesNotReachTheWizardAsGitOutput() {
        var logged: [String] = []
        let message = FirstRunProblem.message(
            for: FirstRunProblem.demoProjectSetupFailed(
                diagnostic: "git init exited 128: fatal: not a git repository"
            ),
            log: { logged.append($0) }
        )

        XCTAssertEqual(leaks(in: message), [], "shown to the reader: \(message)")
        XCTAssertTrue(message.contains("demo project"), "does not say what failed: \(message)")
        // The raw output is kept, just not shown.
        XCTAssertEqual(logged.count, 1)
        XCTAssertTrue(logged[0].contains("fatal: not a git repository"))
    }

    /// The reported defect verbatim: a bare `CocoaError` renders as "The file
    /// doesn't exist." — no subject, no remedy — on the one screen a new user
    /// cannot skip.
    func testAnUnrecognizedFailureStillNamesAWayForward() {
        var logged: [String] = []
        let message = FirstRunProblem.message(for: CocoaError(.fileNoSuchFile), log: { logged.append($0) })

        XCTAssertNotEqual(message, CocoaError(.fileNoSuchFile).localizedDescription)
        XCTAssertTrue(message.contains("Burin"), "no subject: \(message)")
        XCTAssertTrue(message.contains("try again") || message.contains("open a folder"), "no way forward: \(message)")
        XCTAssertEqual(logged.count, 1, "the underlying error was dropped instead of logged")
    }

    func testDemoProjectMissingFromBuildNamesTheBuildAndARemedy() {
        let problem = FirstRunProblem.demoProjectMissingFromBuild(diagnostic: "no DemoProject resource in /A.app")
        XCTAssertEqual(leaks(in: problem.errorDescription ?? ""), [])
        XCTAssertTrue(problem.summary.contains("demo project"))
        XCTAssertFalse(problem.remedy.isEmpty)
    }

    // MARK: - Sites 6 and 7: the local runtimes

    private var everyLocalRuntimeProblem: [LocalRuntimeProblem] {
        var problems: [LocalRuntimeProblem] = []
        for kind: LocalRuntimeKind in [.ollama, .llamaServer] {
            problems.append(.notRunning(kind: kind, diagnostic: "GET /v1/models returned 503"))
            problems.append(.unreadableModelList(kind: kind, diagnostic: "unexpected payload"))
            problems.append(.modelNotServed(kind: kind, model: "qwen3.6", available: ["llama3.2"]))
            problems.append(.modelNotServed(kind: kind, model: "qwen3.6", available: []))
            problems.append(.couldNotStart(
                kind: kind,
                diagnostic: "scripts/local-llama-qwen36.sh exited with status 1"
            ))
        }
        return problems
    }

    func testNoLocalRuntimeProblemShowsItsProbeOutput() {
        for problem in everyLocalRuntimeProblem {
            let message = LocalRuntimeNotice.message(for: problem)
            XCTAssertEqual(leaks(in: message), [], "\(problem) shown as: \(message)")
            XCTAssertFalse(message.isEmpty)
        }
    }

    /// The paired positive: the probe's own wording is kept, so the fix moved
    /// the detail rather than deleting it.
    func testEveryProblemStillCarriesItsDiagnostic() {
        for problem in everyLocalRuntimeProblem {
            XCTAssertFalse(problem.diagnostic.isEmpty, "\(problem) lost its diagnostic")
            XCTAssertTrue(
                problem.diagnostic.contains(problem.kind.rawValue),
                "\(problem) diagnostic does not say which runtime"
            )
        }
    }

    /// The specific disagreement the work order named: the status banner and
    /// the chat path described the same probe result differently, and the
    /// banner was the one that was right. They now read from one owner.
    func testChatAndBannerSayTheSameThingWhenOllamaIsDown() {
        let fromChat = LocalRuntimeNotice.message(
            for: .notRunning(kind: .ollama, diagnostic: "Could not connect to the server.")
        )
        XCTAssertEqual(fromChat, L10n.LLMPanelExt.ollamaNotRunning)
        XCTAssertEqual(LocalRuntimeNotice.notRunning(.ollama), L10n.LLMPanelExt.ollamaNotRunning)
    }

    /// llama-server serves only what it was launched with, so naming a model it
    /// does have is the actionable remedy — where there is one.
    func testLlamaServerOffersWhatItIsActuallyServing() {
        let withAlternative = LocalRuntimeNotice.message(
            for: .modelNotServed(kind: .llamaServer, model: "qwen3.6", available: ["gemma3-12b"])
        )
        XCTAssertTrue(withAlternative.contains("gemma3-12b"), "did not offer the served model: \(withAlternative)")

        let withNothing = LocalRuntimeNotice.message(
            for: .modelNotServed(kind: .llamaServer, model: "qwen3.6", available: [])
        )
        XCTAssertFalse(withNothing.contains("gemma3-12b"))
        XCTAssertTrue(withNothing.contains("qwen3.6"))
    }

    /// Ollama can fetch a model it does not have, so its remedy is the
    /// download — the one existing string that already said this well.
    func testOllamaMissingModelKeepsThePullRemedy() {
        let message = LocalRuntimeNotice.message(
            for: .modelNotServed(kind: .ollama, model: "devstral-small-2:24b", available: ["llama3.2"])
        )
        XCTAssertEqual(message, L10n.LLMPanelExt.modelNotFound("devstral-small-2:24b"))
    }
}

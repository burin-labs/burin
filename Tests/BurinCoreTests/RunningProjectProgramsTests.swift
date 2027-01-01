#if canImport(Darwin)
import AcceptanceSupport
@testable import BurinCore
import XCTest

final class RunningProjectProgramsTests: XCTestCase {
    private var scratch: URL!
    private let trust = WorkspaceTrustStore.shared

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProjectPrograms-\(UUID().uuidString)").resolvingSymlinksInPath()
        for name in ["one", "two"] {
            try FileManager.default.createDirectory(at: project(name), withIntermediateDirectories: true)
            trust.setTrustLevel(.trusted, forProjectRoot: project(name).path)
        }
    }

    override func tearDown() {
        for name in ["one", "two"] {
            trust.setTrustLevel(.untrusted, forProjectRoot: project(name).path)
            RunningProjectPrograms.shared.endWhereTrustIsGone()
            trust.forget(projectRoot: project(name).path)
        }
        try? FileManager.default.removeItem(at: scratch)
    }

    private func project(_ name: String) -> URL { scratch.appendingPathComponent(name) }

    /// A program that will not stop when asked, and one it started in a group of its own.
    private func run(in name: String) -> Task<Result<SubprocessDrainResult, any Error>, Never> {
        let folder = project(name).path
        let script = """
        trap '' TERM HUP INT
        perl -e 'setpgrp(0, 0); $SIG{TERM} = "IGNORE"; open(F, ">", "below"); print F $$; close F; sleep 60' &
        echo $$ > self
        while \(StandInProgram.testIsRunning); do sleep 0.05; done
        """
        return Task.detached {
            Result {
                try SubprocessDrain.run(
                    executable: "/bin/sh", arguments: ["-c", script], currentDirectory: folder,
                    environment: nil, timeout: 60, fromProject: folder
                )
            }
        }
    }

    private func started(in name: String) async throws -> [StartedPrograms.Program] {
        let end = Date().addingTimeInterval(10)
        while Date() < end {
            let found = ["self", "below"].compactMap { file in
                (try? String(contentsOf: project(name).appendingPathComponent(file), encoding: .utf8))
                    .flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                    .flatMap(StartedPrograms.Program.init)
            }
            if found.count == 2 { return found }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw CocoaError(.fileNoSuchFile)
    }

    func testAProgramEndsWithTheTrustOfItsFolderAndNoOther() async throws {
        let (one, two) = (run(in: "one"), run(in: "two"))
        let (ends, stays) = (try await started(in: "one"), try await started(in: "two"))

        RunningProjectPrograms.shared.endWhereTrustIsGone()
        XCTAssertTrue((ends + stays).allSatisfy(\.isRunning), "a trusted folder's program ended")

        trust.setTrustLevel(.untrusted, forProjectRoot: project("one").path)
        let asked = Date()
        RunningProjectPrograms.shared.endWhereTrustIsGone()
        switch await one.value {
        case .failure(SubprocessDrainError.lostTrust): break
        case let other: XCTFail("\(other)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(asked), 2)
        XCTAssertFalse(ends.contains(where: \.isRunning), "it went on")
        XCTAssertTrue(stays.allSatisfy(\.isRunning), "a program of another folder ended")

        trust.setTrustLevel(.untrusted, forProjectRoot: project("two").path)
        RunningProjectPrograms.shared.endWhereTrustIsGone()
        _ = await two.value
    }

    /// As a formatter that rewrites a file in place.
    func testAProgramThatIsWritingGetsALimitedTimeToFinish() async throws {
        let folder = project("one").path
        for (script, finishes) in [("printf half > file; sleep 1; printf whole > file", true), ("printf half > file; sleep 60", false)] {
            trust.setTrustLevel(.trusted, forProjectRoot: folder)
            try? FileManager.default.removeItem(atPath: folder + "/file")
            let program = Task.detached {
                Result {
                    try SubprocessDrain.run(
                        executable: "/bin/sh", arguments: ["-c", script], currentDirectory: folder,
                        environment: nil, timeout: 60, fromProject: folder, timeToFinish: 4
                    )
                }
            }
            let text = { (try? String(contentsOfFile: folder + "/file", encoding: .utf8)) ?? "" }
            let limit = Date().addingTimeInterval(10)
            while text() != "half", Date() < limit { try await Task.sleep(for: .milliseconds(20)) }

            trust.setTrustLevel(.untrusted, forProjectRoot: folder)
            let asked = Date()
            RunningProjectPrograms.shared.endWhereTrustIsGone()
            switch await program.value {
            case .success: XCTAssertTrue(finishes, "it went on")
            case .failure(SubprocessDrainError.lostTrust): XCTAssertFalse(finishes, "it was ended while it was writing")
            case let .failure(other): XCTFail("\(other)")
            }
            XCTAssertEqual(text(), finishes ? "whole" : "half")
            XCTAssertLessThan(Date().timeIntervalSince(asked), 10)
        }
    }

    func testAProgramThatStartsAsTheTrustGoesEndsToo() async throws {
        trust.setTrustLevel(.untrusted, forProjectRoot: project("one").path)
        switch await run(in: "one").value {
        case .failure(SubprocessDrainError.lostTrust): break
        case let other: XCTFail("\(other)")
        }
    }
}
#endif

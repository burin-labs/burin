//
//  StudioRunProcess.swift
//  burin
//
//  One `burin headless agent` child that records a run, started from the IDE
//  for a new recording or for a replay with edits.
//

import BurinCore
import Foundation

struct StudioRunProcess {
    struct Ending {
        let exitCode: Int32
        let stopped: Bool
        let output: String
    }

    let tape: URL
    private let invocation: BoundedCLIProcessInvocation

    /// `arguments` follow `burin headless agent --record-tape <directory>`.
    init(binary: String, projectRoot: String, directory: URL, arguments: [String]) {
        tape = directory.appendingPathComponent("run.tape")
        let trust = WorkspaceTrustStore.effectiveTrustLevel(projectRoot: projectRoot) == .trusted ? ["--trust-workspace"] : []
        invocation = BoundedCLIProcessInvocation(
            binaryPath: binary,
            arguments: ["headless", "--project", projectRoot, "--print-json"] + trust
                + ["agent", "--record-tape", directory.path] + arguments,
            projectRoot: projectRoot, environment: ProcessInfo.processInfo.environment,
            timeoutSeconds: 4 * 60 * 60, maximumLineBytes: 16 << 20
        )
    }

    /// Runs the child to its end, and reports the model calls recorded so far
    /// each second. Cancelling the calling task stops the child.
    func run(progress: @escaping @MainActor (Int) -> Void) async -> Ending {
        let tape = tape
        let follower = Task {
            var counter = RecordedCallCounter(tape: tape)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                let before = counter.calls
                counter = await Task.detached(priority: .utility) { [counter] in counter.reading() }.value
                if counter.calls != before, !Task.isCancelled { await progress(counter.calls) }
            }
        }
        let output = MutexBox<[String]>(initialState: [])
        let result = await BoundedCLIProcessRunner.runStreamingStandardOutput(invocation) { line in
            output.withLock { $0.append(line) }
        }
        follower.cancel()
        return Ending(exitCode: result.exitCode, stopped: Task.isCancelled,
                      output: output.withLock { $0.joined(separator: "\n") })
    }

    /// A new directory among the project's recorded runs, named for the time.
    /// Only the person can read it: the runtime sees to that for the directory
    /// itself, and this for the folders above it.
    static func directory(projectRoot: String, prefix: String) -> URL {
        let parent = TestbenchTapeDiscovery.folder(projectRoot: projectRoot)
        for folder in [parent.deletingLastPathComponent(), parent] { try? SecureDirectory.ensure(at: folder.path) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return parent.appendingPathComponent("\(prefix)-\(formatter.string(from: Date()))", isDirectory: true)
    }
}

/// Counts the model calls in a recording that is still being written, and reads
/// only what was added since the last look.
struct RecordedCallCounter: Sendable {
    let tape: URL
    private(set) var calls = 0
    /// Where the next unread line starts.
    private(set) var offset: UInt64 = 0

    init(tape: URL) { self.tape = tape }

    private struct Line: Decodable {
        struct Kind: Decodable { let kind: String }
        let kind: Kind
    }

    /// This count with the lines that are complete by now. An unfinished last
    /// line waits for the next look, as does a recording that is not there yet.
    func reading() -> Self {
        var next = self
        guard let file = try? FileHandle(forReadingFrom: tape) else { return next }
        defer { try? file.close() }
        guard (try? file.seek(toOffset: offset)) != nil, let added = try? file.readToEnd(),
              let end = added.lastIndex(of: 0x0A) else { return next }
        for line in added[..<end].split(separator: 0x0A)
        where (try? JSONDecoder().decode(Line.self, from: line))?.kind.kind == "llm_call" {
            next.calls += 1
        }
        next.offset += UInt64(end - added.startIndex + 1)
        return next
    }
}

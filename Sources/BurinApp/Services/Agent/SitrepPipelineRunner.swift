import BurinCore
import Foundation
import os
import LSPClient

/// One-shot runner for the `agent/sitrep` Harn pipeline. Spawns the
/// vendored `harn` binary, pipes the current transcript in as the host
/// pipeline input, and decodes the JSON envelope the pipeline returns
/// into a `SitrepCard` for the UI to render.
///
/// This is deliberately separate from `HarnVMBridge` — that bridge owns
/// the long-lived ACP session driving the active agent loop, and we
/// must not perturb its state here. Instead we spin up a short-lived
/// child harn process, hand it the transcript on stdin (as JSON), and
/// throw the result away when we're done.
@MainActor
final class SitrepPipelineRunner {
    static let shared = SitrepPipelineRunner()

    private let logger = Logger(subsystem: "com.burin.code", category: "SitrepPipelineRunner")

    // Concurrency: at most one in-flight sitrep per session at a time.
    // A new request supersedes any in-flight one — we don't want a
    // slow provider to leave a stale card on screen.
    private var inFlight: Task<SitrepCard?, Never>?

    private init() {}

    func run(
        manager: ConversationManager,
        audience: String,
        maxTokens: Int
    ) async -> SitrepCard? {
        inFlight?.cancel()
        let snapshot = transcriptSnapshot(from: manager)
        guard !snapshot.messages.isEmpty else {
            return nil
        }
        let task = Task<SitrepCard?, Never> { [weak self] in
            await self?.invoke(transcript: snapshot, audience: audience, maxTokens: maxTokens) ?? nil
        }
        inFlight = task
        return await task.value
    }

    // MARK: - Implementation

    private struct TranscriptSnapshot {
        let messages: [[String: String]]
    }

    private func transcriptSnapshot(from manager: ConversationManager) -> TranscriptSnapshot {
        var messages: [[String: String]] = []
        for entry in manager.entries {
            let role: String
            switch entry.kind {
            case .userMessage:
                role = "user"
            case .assistantText:
                role = "assistant"
            default:
                continue
            }
            let text = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            messages.append(["role": role, "content": text])
        }
        return TranscriptSnapshot(messages: messages)
    }

    private func invoke(
        transcript: TranscriptSnapshot,
        audience: String,
        maxTokens: Int
    ) async -> SitrepCard? {
        guard let binary = HarnVMBridge.findHarnBinary(config: HarnVMConfig()) else {
            logger.notice("sitrep skipped: harn binary not found")
            return nil
        }
        guard let pipelinePath = Bundle.main.path(
            forResource: "sitrep",
            ofType: "harn",
            inDirectory: "pipelines/agent"
        ) ?? bundledPipelineFallback() else {
            logger.notice("sitrep skipped: agent/sitrep.harn not in bundle")
            return nil
        }
        let payload: [String: Any] = [
            "transcript": ["messages": transcript.messages],
            "audience": audience,
            "max_tokens": maxTokens
        ]
        guard let jsonInput = try? JSONSerialization.data(
            withJSONObject: payload,
            options: [.sortedKeys]
        ) else {
            return nil
        }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [logger] in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: binary)
                process.arguments = [
                    "run", pipelinePath, "--",
                    "--stdin-input", "true"
                ]
                let stdin = Pipe()
                let stdout = Pipe()
                let stderr = Pipe()
                process.standardInput = stdin
                process.standardOutput = stdout
                process.standardError = stderr
                do {
                    process.environment = try HarnVMBridge.harnModelProcessEnvironment(
                        extra: HarnVMBridge.runtimeEnvironment(projectRoot: FileManager.default.currentDirectoryPath)
                    )
                    try ChildProcessLaunch.launch(process)
                } catch {
                    logger.notice("sitrep child failed to launch: \(error.localizedDescription)")
                    continuation.resume(returning: nil)
                    return
                }
                stdin.fileHandleForWriting.write(jsonInput)
                try? stdin.fileHandleForWriting.close()
                process.waitUntilExit()
                let outputData = stdout.fileHandleForReading.readDataToEndOfFile()
                guard process.terminationStatus == 0 else {
                    let errText = String(
                        data: stderr.fileHandleForReading.readDataToEndOfFile(),
                        encoding: .utf8
                    ) ?? ""
                    logger.notice("sitrep child exited \(process.terminationStatus): \(errText.prefix(400))")
                    continuation.resume(returning: nil)
                    return
                }
                let trimmed = String(data: outputData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard let lastLine = trimmed.split(separator: "\n").last,
                      let lineData = String(lastLine).data(using: .utf8) else {
                    continuation.resume(returning: nil)
                    return
                }
                do {
                    let card = try JSONDecoder().decode(SitrepCard.self, from: lineData)
                    continuation.resume(returning: card)
                } catch {
                    logger.notice("sitrep decode error: \(error.localizedDescription)")
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// Fallback path lookup for unit-test / preview environments where
    /// `Bundle.main` doesn't resolve the BurinCore resource bundle.
    private func bundledPipelineFallback() -> String? {
        for bundle in Bundle.allBundles {
            if let path = bundle.path(
                forResource: "sitrep",
                ofType: "harn",
                inDirectory: "pipelines/agent"
            ) {
                return path
            }
        }
        return nil
    }
}

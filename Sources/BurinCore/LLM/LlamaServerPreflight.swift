//
//  LlamaServerPreflight.swift
//  BurinCore
//
//  Reachability check for a local `llama-server` (llama.cpp OpenAI-compat)
//  instance. Mirrors OllamaPreflight but targets llama.cpp's wire format:
//  `/v1/models` returns `{ "data": [{ "id": "<alias>" }, ... ] }` and the
//  model is always loaded when the process is up, so there is no preload
//  step — launching the server (see `scripts/local-llama-qwen36.sh`) already
//  mmap'd the GGUF. If we can't reach the endpoint, we tell the user how
//  to start it rather than silently failing into a generic HTTP error at
//  the first chat completion.
//  Retained per docs/port-plan/01-llm-providers-audit.md until Harn owns this
//  local OpenAI-compatible readiness probe.
//

import Foundation
import LSPClient
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum LlamaServerPreflight {

    public static let defaultBaseURL = "http://127.0.0.1:8001"
    public static let autoStartEnvVar = "BURIN_AUTO_START_LLAMACPP"
    public static let launcherScriptRelativePath = "scripts/local-llama-qwen36.sh"

    /// Check if llama-server is reachable and the requested alias is served.
    /// Returns a user-facing error string, or nil on success.
    ///
    /// When the server is unreachable, `repoRoot` is provided, and auto-start
    /// is opted in, `scripts/local-llama-qwen36.sh start` is invoked once
    /// before retrying readiness for up to 60s. Callers that pass no
    /// `repoRoot` (default nil) never auto-start, since there is nothing to
    /// launch the script from. The default is to report the blocker and let
    /// the user start the server deliberately (see `startServer`).
    public static func preflight(
        model: String,
        baseURL: String = LlamaServerPreflight.defaultBaseURL,
        repoRoot: String? = nil
    ) async -> LocalRuntimeProblem? {
        let resolved = baseURL.replacingOccurrences(of: "://localhost:", with: "://127.0.0.1:")
        guard let blocker = await checkReachable(model: model, resolvedBase: resolved) else {
            return nil
        }
        guard shouldAutoStart(), let root = repoRoot else {
            return blocker
        }
        return await startServer(model: model, baseURL: baseURL, repoRoot: root)
    }

    /// Launch llama-server from `repoRoot` and wait until it serves `model`.
    ///
    /// This is the one place a llama-server process is spawned. The
    /// user-initiated "Start local server" action and the opt-in auto-start
    /// path both come through here, so they cannot drift in what they launch
    /// or how long they wait. Returns nil once the server is ready, or the
    /// problem that stopped it.
    public static func startServer(
        model: String,
        baseURL: String = LlamaServerPreflight.defaultBaseURL,
        repoRoot: String
    ) async -> LocalRuntimeProblem? {
        let resolved = baseURL.replacingOccurrences(of: "://localhost:", with: "://127.0.0.1:")
        if let launchError = launchServer(repoRoot: repoRoot) {
            return launchError
        }
        return await waitForReady(model: model, resolvedBase: resolved)
    }

    /// Whether to auto-launch llama-server when it is unreachable.
    ///
    /// Opt-in only, the same default as the Rust TUI/headless surface
    /// (`local_llama_server::should_auto_start`); the shared declaration lives
    /// in `Resources/environment-registry.json`. Spawning a process is a
    /// user-visible side effect, so an unset or unrecognized value leaves it
    /// off and the IDE offers an explicit start action instead (bc#6475).
    public static func shouldAutoStart(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        BurinEnvironmentFlag.parse(environment[autoStartEnvVar]) ?? false
    }

    /// Classifies why llama-server cannot serve `model`, or nil when it is
    /// ready.
    ///
    /// The unreachable arm used to return a four-line shell transcript — a
    /// package-manager line, a model download, a repo-relative script path, and
    /// an environment variable — as user-facing copy. None of it is actionable
    /// in a `.app`, and all of it now travels as a diagnostic (#6669).
    private static func checkReachable(model: String, resolvedBase: String) async -> LocalRuntimeProblem? {
        guard let url = URL(string: "\(resolvedBase)/v1/models") else {
            return .notRunning(kind: .llamaServer, diagnostic: "invalid base URL \(resolvedBase)")
        }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                return .notRunning(
                    kind: .llamaServer,
                    diagnostic: "GET \(resolvedBase)/v1/models returned \(code)"
                )
            }
            let ids = parseModelIds(from: data)
            if ids.isEmpty {
                return .unreadableModelList(
                    kind: .llamaServer,
                    diagnostic: "unexpected /v1/models payload from \(resolvedBase)"
                )
            }
            let found = ids.contains { $0 == model || $0.hasPrefix(model) }
            if !found {
                return .modelNotServed(kind: .llamaServer, model: model, available: ids)
            }
            return nil
        } catch {
            return .notRunning(
                kind: .llamaServer,
                diagnostic: "\(resolvedBase): \(error.localizedDescription)"
            )
        }
    }

    static func launchServer(repoRoot: String) -> LocalRuntimeProblem? {
        // The launcher script is the project's own code.
        guard WorkspaceTrustStore.shared.allowsProjectPrograms(in: repoRoot) else {
            return .couldNotStart(kind: .llamaServer, diagnostic: "\(repoRoot) is not trusted")
        }
        let script = (repoRoot as NSString).appendingPathComponent(launcherScriptRelativePath)
        guard FileManager.default.isExecutableFile(atPath: script) else {
            return .couldNotStart(
                kind: .llamaServer,
                diagnostic: "\(script) is not executable (chmod +x)"
            )
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: script)
        process.arguments = ["start"]
        process.currentDirectoryURL = URL(fileURLWithPath: repoRoot)
        do {
            try ChildProcessLaunch.launch(process)
            process.waitUntilExit()
            if process.terminationStatus != 0 {
                return .couldNotStart(
                    kind: .llamaServer,
                    diagnostic: "\(script) exited with status \(process.terminationStatus)"
                )
            }
            return nil
        } catch {
            return .couldNotStart(kind: .llamaServer, diagnostic: error.localizedDescription)
        }
    }

    private static func waitForReady(model: String, resolvedBase: String) async -> LocalRuntimeProblem? {
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            if await checkReachable(model: model, resolvedBase: resolvedBase) == nil {
                return nil
            }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }
        return .couldNotStart(
            kind: .llamaServer,
            diagnostic: "did not become ready within 60s of auto-start at \(resolvedBase)"
        )
    }

    public static func parseModelIds(from data: Data) -> [String] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        if let data = json["data"] as? [[String: Any]] {
            return data.compactMap { $0["id"] as? String }
        }
        if let models = json["models"] as? [[String: Any]] {
            return models.compactMap { ($0["id"] as? String) ?? ($0["name"] as? String) }
        }
        return []
    }
}

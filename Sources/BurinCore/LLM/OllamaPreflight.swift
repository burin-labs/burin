//
//  OllamaPreflight.swift
//  BurinCore
//
//  Standalone Ollama reachability check and model preloading.
//  Extracted from the former OllamaProvider — these HTTP calls verify
//  that Ollama is running and warm-load the model before pipeline execution.
//  Retained per docs/port-plan/01-llm-providers-audit.md until Harn owns the
//  local Ollama readiness and warmup UX.
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum OllamaPreflight {

    public enum Observation: Sendable, Equatable {
        case available
        case unavailable(LocalRuntimeProblem)
        case unknown(LocalRuntimeProblem?)

        public var problem: LocalRuntimeProblem? {
            switch self {
            case .available, .unknown(nil): return nil
            case .unavailable(let problem), .unknown(let problem?): return problem
            }
        }

        public var routeProbe: ProviderRegistry.RouteProbe {
            switch self {
            case .available: return .available
            case .unavailable: return .unavailable
            case .unknown: return .unknown
            }
        }
    }

    public struct ObservedRoute: Sendable {
        public let modelID: String
        public let baseURL: String
        public let outcome: Observation

        public init(modelID: String, baseURL: String, outcome: Observation) {
            self.modelID = modelID
            self.baseURL = baseURL
            self.outcome = outcome
        }
    }

    /// Preserve unmeasured probes separately from an observed unavailable route.
    public static func observe(
        model: String,
        baseURL: String = OllamaRuntimeSettings.resolvedBaseURL()
    ) async -> Observation {
        let resolved = baseURL.replacingOccurrences(of: "://localhost:", with: "://127.0.0.1:")
        guard let url = URL(string: "\(resolved)/api/tags") else {
            return .unknown(.notRunning(kind: .ollama, diagnostic: "invalid base URL \(baseURL)"))
        }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                return .unavailable(.notRunning(
                    kind: .ollama,
                    diagnostic: "GET \(resolved)/api/tags returned \(code)"
                ))
            }
            guard let names = installedModelNames(fromTags: data) else {
                return .unknown(.unreadableModelList(
                    kind: .ollama,
                    diagnostic: "unexpected /api/tags payload from \(resolved)"
                ))
            }
            // Membership is the host core's rule, shared with the terminal and
            // the banner. A catalog that cannot answer leaves the check to
            // Ollama itself rather than guessing with a second rule here.
            let inventory = ProviderRegistry.LocalModelInventory(["ollama": names])
            let installed = try? await ProviderRegistry.shared.contains(
                provider: "ollama", modelID: model, localInventory: inventory
            )
            if installed == false {
                return .unavailable(.modelNotServed(kind: .ollama, model: model, available: names))
            }
            return installed == nil ? .unknown(nil) : .available
        } catch {
            let problem = LocalRuntimeProblem.notRunning(kind: .ollama, diagnostic: error.localizedDescription)
            if let error = error as? URLError, error.code == .cannotConnectToHost {
                return .unavailable(problem)
            }
            return .unknown(problem)
        }
    }

    /// The model names in an `/api/tags` response, or nil when the list cannot
    /// be read. A row without a name makes the whole list unreadable: dropping
    /// it would report a measured absence the runtime never stated.
    public static func installedModelNames(fromTags data: Data) -> [String]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = object["models"] as? [[String: Any]] else {
            return nil
        }
        var names: [String] = []
        for row in models {
            guard let name = (row["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else {
                return nil
            }
            names.append(name)
        }
        return names
    }

    /// Preload the model into memory so the first LLM call doesn't block.
    /// Sends an empty generate request which triggers Ollama to load the model.
    /// Times out after 120s to avoid blocking forever on very large models.
    public static func preloadModel(
        model: String,
        baseURL: String = OllamaRuntimeSettings.resolvedBaseURL()
    ) async {
        let resolved = baseURL.replacingOccurrences(of: "://localhost:", with: "://127.0.0.1:")
        guard let url = URL(string: "\(resolved)/api/generate") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 135
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let keepAlive = OllamaRuntimeSettings.resolvedKeepAliveValue()
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "model": model,
            "prompt": "",
            "keep_alive": keepAlive
        ])
        writeToStandardError("[ollama] Preloading model \(model)...\n")
        _ = try? await URLSession.shared.data(for: request)
        writeToStandardError("[ollama] Model \(model) preloaded\n")
    }
}

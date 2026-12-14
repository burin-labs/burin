//
//  LocalAgentServerSettings.swift
//  burin
//
//  Persistent configuration for the native attach surface that talks
//  to a `burin serve` instance. Base URL and protocol version live in
//  UserDefaults; the optional bearer token lives behind the IDE bridge.
//

import Foundation
import BurinCore

enum LocalAgentServerSettings {
    static let defaultBaseURL = "http://127.0.0.1:8787"
    private static let baseURLKey = "burin_localAgentServerBaseURL"
    private static let credentialKey = "local-agent-server-token"
    private static let runtimeModeKey = "burin_harnRuntimeMode"

    static var baseURLString: String {
        if let env = ProcessInfo.processInfo.environment["BURIN_LOCAL_AGENT_SERVER_URL"], !env.isEmpty {
            return env
        }
        if let stored = UserDefaults.standard.string(forKey: baseURLKey), !stored.isEmpty {
            return stored
        }
        return defaultBaseURL
    }

    static var baseURL: URL? {
        URL(string: baseURLString)
    }

    /// How the IDE drives long-running agent loops. Default is
    /// `externalServe` so an IDE quit does not kill a 20+ minute run.
    /// `BURIN_HARN_RUNTIME_MODE` env var takes precedence for CI / debug.
    static var runtimeMode: HarnRuntimeMode {
        get {
            if let env = ProcessInfo.processInfo.environment["BURIN_HARN_RUNTIME_MODE"],
               let parsed = HarnRuntimeMode(rawValue: env.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return parsed
            }
            if let stored = UserDefaults.standard.string(forKey: runtimeModeKey),
               let parsed = HarnRuntimeMode(rawValue: stored) {
                return parsed
            }
            return HarnRuntimeMode.defaultMode
        }
        set {
            if newValue == HarnRuntimeMode.defaultMode {
                UserDefaults.standard.removeObject(forKey: runtimeModeKey)
            } else {
                UserDefaults.standard.set(newValue.rawValue, forKey: runtimeModeKey)
            }
        }
    }

    @MainActor
    static func apiToken() async -> String? {
        if let env = ProcessInfo.processInfo.environment["HARN_SERVE_API_KEY"], !env.isEmpty {
            return env
        }
        let stored = await BurinCredentialClient.shared.get(credentialKey) ?? ""
        return stored.isEmpty ? nil : stored
    }

    @MainActor
    static func save(baseURL: String, token: String) async {
        let trimmedURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedURL.isEmpty || trimmedURL == defaultBaseURL {
            UserDefaults.standard.removeObject(forKey: baseURLKey)
        } else {
            UserDefaults.standard.set(trimmedURL, forKey: baseURLKey)
        }
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedToken.isEmpty {
            await BurinCredentialClient.shared.delete(credentialKey)
        } else {
            await BurinCredentialClient.shared.set(credentialKey, value: trimmedToken)
        }
    }
}

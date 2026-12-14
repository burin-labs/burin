import Foundation

/// Shared input assembly for native and headless agent sessions.
public enum AgentPipelineInput {
    /// Surface-specific fields can override defaults; the person's settings win last.
    public static func build(
        task: String,
        model: (id: String, provider: String),
        mode: String,
        webToolsEnabled: Bool,
        dryRun: Bool,
        fields: [String: HarnValue] = [:],
        settings: AgentSettings = .load(),
        signals: SignalsSettings = .load()
    ) -> [String: HarnValue] {
        var payload: [String: HarnValue] = [
            "user_state_root": .string(BurinPlatformPaths.userStateDirectory),
            "selected_model": .string(model.id),
            "selected_provider": .string(model.provider),
            "selected_mode": .string(mode),
            "web_tools_enabled": .bool(webToolsEnabled),
            "dry_run": .bool(dryRun)
        ]
        let task = task.trimmingCharacters(in: .whitespacesAndNewlines)
        if !task.isEmpty { payload["task"] = .string(task) }
        payload.merge(fields) { _, overlay in overlay }
        for (key, value) in settings.pipelineInputFields {
            payload[key] = .bool(value)
        }
        payload["signals"] = signals.pipelineInputValue
        return payload
    }
}

//
//  HooksService.swift
//  burin
//
//  Main-actor wrapper over BurinCore's settings-backed HooksEngine.
//

import BurinCore
import Foundation
import os

private let logger = Logger(subsystem: "com.burin.code", category: "HooksService")

@MainActor
final class HooksService: ObservableObject {
    static let shared = HooksService()

    @Published private(set) var hooks: [HookDefinition] = []
    @Published private(set) var telemetryByEvent: [HookEvent: HookTelemetrySnapshot] = [:]
    @Published private(set) var reminderRuleDiagnostics: [ReminderRuleDiagnostic] = []
    @Published var lastHookOutput: String?

    private let engine = HooksEngine()

    private init() {}

    func loadHooks(projectRoot: String, workspaceTrust: WorkspaceTrustLevel? = nil) {
        engine.loadHooks(projectRoot: projectRoot, workspaceTrust: workspaceTrust)
        hooks = engine.hooks
        telemetryByEvent = engine.telemetrySnapshot()
        reminderRuleDiagnostics = engine.userReminderRulesSnapshot().diagnostics
    }

    func resetTelemetry() {
        engine.resetTelemetry()
        telemetryByEvent = engine.telemetrySnapshot()
    }

    // swiftlint:disable:next function_parameter_count
    func saveHook(
        projectRoot: String,
        scope: HookConfigSource,
        event: HookEvent,
        matcher: String?,
        filePattern: String?,
        command: String
    ) throws {
        try engine.saveHook(
            projectRoot: projectRoot,
            scope: scope,
            event: event,
            matcher: matcher,
            filePattern: filePattern,
            command: command
        )
        loadHooks(projectRoot: projectRoot)
    }

    func executeHook(_ request: HookExecutionRequest) async -> HookExecutionResponse {
        let response = await engine.execute(request)
        telemetryByEvent = engine.telemetrySnapshot()
        reminderRuleDiagnostics = engine.userReminderRulesSnapshot().diagnostics
        let reminderSummary = response.reminders.map(\.body).joined(separator: "\n")
        let combined = ([reminderSummary] + response.warnings)
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        lastHookOutput = combined.isEmpty ? response.blockedMessage : combined
        return response
    }

    func executeHooks(
        event: HookEvent,
        context: [String: String] = [:]
    ) async -> HookResult {
        let result = await engine.executeHooks(event: event, context: context)
        telemetryByEvent = engine.telemetrySnapshot()
        reminderRuleDiagnostics = engine.userReminderRulesSnapshot().diagnostics
        switch result {
        case .proceed:
            lastHookOutput = nil
        case .reminders(let reminders):
            lastHookOutput = reminders.map(\.body).joined(separator: "\n")
        case .blocked(let message):
            lastHookOutput = message
        }
        return result
    }

    func userReminderRulesSnapshot() -> ReminderRulesSnapshot {
        engine.userReminderRulesSnapshot()
    }

    func samplePayload(
        event: HookEvent,
        projectRoot: String,
        toolName: String? = nil,
        selectedPath: String? = nil,
        command: String? = nil,
        model: String? = nil
    ) -> [String: Any] {
        engine.samplePayload(
            event: event,
            projectRoot: projectRoot,
            toolName: toolName,
            selectedPath: selectedPath,
            command: command,
            model: model
        )
    }

    func testCommand(
        event: HookEvent,
        payload: sending [String: Any],
        command: String,
        matcher: String? = nil,
        filePattern: String? = nil,
        restrictions: HookCommandRestrictions? = nil
    ) async -> HookExecutionResponse {
        let response = await engine.testCommand(
            event: event,
            payload: payload,
            command: command,
            matcher: matcher,
            filePattern: filePattern,
            restrictions: restrictions
        )
        let reminderSummary = response.reminders.map(\.body).joined(separator: "\n")
        lastHookOutput = response.blockedMessage
            ?? ([reminderSummary] + response.warnings)
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
        return response
    }

    func logInvalidConfiguration(_ message: String) {
        logger.error("\(message)")
    }
}

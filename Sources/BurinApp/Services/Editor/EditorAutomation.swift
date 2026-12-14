//
//  EditorAutomation.swift
//  burin
//
//  Deterministic launch/test settings for UI smoke automation. This gives us a
//  CI-safe way to launch the real app bundle, open a known project/file, submit
//  a prompt through the composer, and assert shell + agent progress under the
//  native editor runtime.
//

import ApplicationServices
import Foundation
import os
import BurinCore

private let editorAutomationLogger = Logger(subsystem: "com.burin.code", category: "EditorAutomation")

enum EditorAutomationSettings {
    static let enabledKey = "BURIN_UI_AUTOMATION"
    static let projectPathKey = "BURIN_UI_TEST_PROJECT_PATH"
    static let filePathKey = "BURIN_UI_TEST_FILE_PATH"
    static let statePathKey = "BURIN_UI_TEST_STATE_PATH"
    static let promptKey = "BURIN_UI_TEST_PROMPT"
    static let promptOnProjectOpenKey = "BURIN_UI_TEST_PROMPT_ON_PROJECT_OPEN"
    static let mockFixturePathKey = "BURIN_UI_TEST_MOCK_FIXTURE"
    static let replyMarkerKey = "BURIN_UI_TEST_REPLY_MARKER"
    static let cancelAfterSubmitKey = "BURIN_UI_TEST_CANCEL_AFTER_SUBMIT"
    static let streamChunkCountKey = "BURIN_UI_TEST_STREAM_CHUNK_COUNT"
    static let mainQueueProbePathKey = "BURIN_UI_TEST_MAIN_QUEUE_PROBE_PATH"
    static let mainQueueProbeControlKey = "BURIN_UI_TEST_MAIN_QUEUE_PROBE_CONTROL_MS"
    static let approvalDecisionKey = "BURIN_UI_TEST_APPROVAL_DECISION"
    static let approvalLogPathKey = "BURIN_UI_TEST_APPROVAL_LOG"
    static let followUpCountKey = "BURIN_UI_TEST_FOLLOW_UP_COUNT"
    static let followUpPromptKey = "BURIN_UI_TEST_FOLLOW_UP_PROMPT"
    static let alternateFreshRuntimeKey = "BURIN_UI_TEST_ALTERNATE_FRESH_RUNTIME"
    static let steerPromptKey = "BURIN_UI_TEST_STEER_PROMPT"

    static let defaultReplyMarker = "UI_SMOKE_PROMPT_REPLY"

    static var isEnabled: Bool {
        env(enabledKey) == "1" || env(statePathKey) != nil
    }

    static var projectPath: String? {
        normalizedPath(env(projectPathKey))
    }

    static var promptOnProjectOpen: Bool {
        isEnabled && env(promptOnProjectOpenKey) == "1"
    }

    static var projectBindingDraftControl: String? {
        isEnabled ? env("BURIN_UI_TEST_PROJECT_BINDING_DRAFT") : nil
    }

    static func recordProjectBindingControl(_ stage: String, value: String) {
        guard isEnabled,
              let path = normalizedPath(env("BURIN_UI_TEST_PROJECT_BINDING_RECEIPT")) else { return }
        let url = URL(fileURLWithPath: path)
        var values: [String: String] = [:]
        if let data = try? Data(contentsOf: url),
           let previous = try? JSONDecoder().decode([String: String].self, from: data) {
            values = previous
        }
        values[stage] = value
        if let data = try? JSONEncoder().encode(values) {
            try? data.write(to: url, options: .atomic)
        }
    }

    static var filePath: String? {
        normalizedPath(env(filePathKey))
    }

    /// The project sidebar tab to show at launch, by its title (for example `Replay`).
    static var sidebarTab: ProjectSidebarTab? {
        isEnabled ? env("BURIN_UI_TEST_SIDEBAR_TAB").flatMap(ProjectSidebarTab.init(rawValue:)) : nil
    }

    static var statePath: String? {
        normalizedPath(env(statePathKey))
    }

    static var mainQueueProbePath: String? {
        isEnabled ? normalizedPath(env(mainQueueProbePathKey)) : nil
    }

    static var mainQueueProbeControlMs: Int {
        min(100, max(0, Int(env(mainQueueProbeControlKey) ?? "") ?? 0))
    }

    /// When set, automation submits this prompt through the real composer path
    /// after the shell snapshot is ready.
    static var prompt: String? {
        guard let value = env(promptKey)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty
        else {
            return nil
        }
        return value
    }

    static var mockFixturePath: String? {
        normalizedPath(env(mockFixturePathKey))
    }

    /// Messages sent after the first one settles, each through the composer.
    /// Lets a smoke measure a conversation's later turns, not only its first.
    static var followUpCount: Int {
        min(30, max(0, Int(env(followUpCountKey) ?? "") ?? 0))
    }

    /// Text of follow-up `index` (1-based). A non-empty
    /// `BURIN_UI_TEST_FOLLOW_UP_PROMPT` is sent verbatim by every follow-up, so a
    /// conversation can carry a second, distinct request; otherwise the first
    /// prompt is repeated with a numbered suffix.
    static func followUpText(firstPrompt: String, index: Int) -> String {
        if let override = env(followUpPromptKey)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return override
        }
        return "\(firstPrompt) (follow-up \(index))"
    }

    /// Text typed into the composer while the first turn is running, once its
    /// first tool call shows. Typing mid-turn is a steer, so this drives the
    /// same path a person uses to redirect the agent.
    static var steerPrompt: String? {
        let value = env(steerPromptKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    /// The initial turn starts fresh; odd follow-ups reuse that process and
    /// even follow-ups retire it. Each pair contains a fresh turn followed by
    /// a warm turn in one app.
    static var alternateFreshRuntime: Bool {
        env(alternateFreshRuntimeKey) == "1"
    }

    static var replyMarker: String {
        let value = env(replyMarkerKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value, !value.isEmpty else { return defaultReplyMarker }
        return value
    }

    /// When true, cancel the in-flight turn shortly after submit so the smoke
    /// can assert that cancellation does not advertise a partial checkpoint.
    static var cancelAfterSubmit: Bool {
        env(cancelAfterSubmitKey) == "1"
    }

    /// Count of synthetic `x` fragments used as a presentation load generator.
    /// Opt-in: unset means zero, so automation that drives a real model never
    /// prints the load generator into the user's transcript.
    static var syntheticStreamingBurstCount: Int {
        normalizedStreamingBurstCount(env(streamChunkCountKey))
    }

    static func normalizedStreamingBurstCount(_ rawValue: String?) -> Int {
        max(0, Int(rawValue ?? "") ?? 0)
    }

    /// True when automation will prepend the synthetic burst. This is a
    /// presentation-coalescing fixture, not provider streaming evidence, so it
    /// only runs against a mock fixture reply.
    static var syntheticStreamingBurst: Bool {
        isEnabled && mockFixturePath != nil && syntheticStreamingBurstCount != 0
    }

    /// Distinctive body from the mock fixture's reply record. The smoke
    /// observes this — not the env reply marker — so arrival cannot be
    /// satisfied by harness-minted text.
    static func fixtureOwnedReplyNeedle() -> String? {
        guard let path = mockFixturePath,
              let contents = try? String(contentsOfFile: path, encoding: .utf8)
        else {
            return nil
        }
        return fixtureOwnedReplyNeedle(fromFixtureJSONL: contents)
    }

    static func fixtureOwnedReplyNeedle(fromFixtureJSONL contents: String) -> String? {
        for line in contents.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let data = trimmed.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["id"] as? String == "reply",
                  let text = object["text"] as? String
            else {
                continue
            }
            return visibleReplyNeedle(in: text)
        }
        return nil
    }

    static func visibleReplyNeedle(in fixtureText: String) -> String? {
        if let start = fixtureText.range(of: "<user_response>"),
           let end = fixtureText.range(of: "</user_response>"),
           start.upperBound < end.lowerBound {
            let inner = fixtureText[start.upperBound..<end.lowerBound]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !inner.isEmpty {
                return String(inner)
            }
        }
        let trimmed = fixtureText.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// `allow` or `deny`: automation answers every approval card the way a
    /// person clicking it would, through the same queue the card renders from.
    static var approvalDecision: Bool? {
        guard isEnabled else { return nil }
        switch env(approvalDecisionKey) {
        case "allow": return true
        case "deny": return false
        default: return nil
        }
    }

    /// One JSON line per answered card, so a smoke can prove the card was raised.
    static var approvalLogPath: String? {
        isEnabled ? normalizedPath(env(approvalLogPathKey)) : nil
    }

    static func appendApprovalRecord(_ request: PermissionApprovalRequest, approved: Bool, path: String) {
        let record: [String: Any] = [
            "tool": request.toolName,
            "command": request.rawArguments["command"]?.stringValue ?? "",
            "risk_labels": request.policyDecision["risk_labels"]?.arrayValue?.compactMap(\.stringValue) ?? [],
            "workspace_trust": request.isWorkspaceTrustAsk,
            "approved": approved
        ]
        guard var line = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) else { return }
        line.append(0x0A)
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(line)
            try? handle.close()
        } else {
            try? line.write(to: URL(fileURLWithPath: path))
        }
    }

    static func writeSnapshot(_ snapshot: EditorAutomationSnapshot) {
        guard let statePath else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        do {
            let data = try encoder.encode(snapshot)
            try data.write(to: URL(fileURLWithPath: statePath), options: .atomic)
        } catch {
            editorAutomationLogger.error("Failed to write automation snapshot to \(statePath, privacy: .private(mask: .hash)): \(error.localizedDescription)")
        }
    }

    private static func env(_ key: String) -> String? {
        ProcessInfo.processInfo.environment[key]
    }

    private static func normalizedPath(_ rawValue: String?) -> String? {
        guard let rawValue, !rawValue.isEmpty else { return nil }
        if rawValue.hasPrefix("/") {
            return (rawValue as NSString).standardizingPath
        }
        return URL(fileURLWithPath: rawValue).standardizedFileURL.path
    }
}

struct EditorAutomationSnapshot: Codable, Equatable {
    let engine: String
    let fileTreeVisible: Bool
    let tabBarVisible: Bool
    let worktreePickerVisible: Bool
    let editorVisible: Bool
    let llmPanelVisible: Bool
    let terminalVisible: Bool
    let rootPath: String?
    let selectedFilePath: String?
    let openTabCount: Int
    /// Monotonic main-actor pulse so the outer smoke can prove the UI thread
    /// stayed responsive while pre-turn checkpoint capture runs.
    let mainActorHeartbeat: Int
    /// Completed Accessibility API round-trips against this process. Unlike
    /// the heartbeat, this proves AppKit can still serve the window hierarchy.
    let accessibilityProbeSequence: Int
    let accessibilityProbeLatencyMs: Int?
    let accessibilityWindowReachable: Bool
    /// Chunks received by presentation, including the synthetic automation burst.
    let streamingReceivedChunkCount: Int
    let streamingFlushCount: Int
    let streamingMaxBufferedChunkCount: Int
    /// True when the snapshot was taken under the synthetic presentation burst.
    let syntheticStreamingBurst: Bool
    let promptConfigured: Bool
    let mockFixtureConfigured: Bool
    let promptSubmitted: Bool
    let cancelRequested: Bool
    let userTurnPersisted: Bool
    let harnTurnStarted: Bool
    let assistantReplyObserved: Bool
    let visibleAssistantReplyObserved: Bool
    /// The panel shows Burin's line about how the turn ended (a failure, a
    /// stop, or an empty finish) under its own post-run filter.
    let turnOutcomeNoticeVisible: Bool
    let isProcessing: Bool
    let replyMarker: String?
    let automationFilePath: String?
    /// One record per message automation sent, in order. Uptime is
    /// `ProcessInfo.systemUptime`, the same monotonic clock an ACP relay can stamp.
    let automationTurns: [EditorAutomationTurnRecord]
    var conversationOwnerID: String?
    var submittedOwnerID: String?
    var draftConversationID: String?
    var activeConversationID: String?
    var runRecordPath: String?
    /// The Harn session the conversation represents. An agent-lane turn runs in
    /// the Burin runtime and records no workflow run, so this is its only handle.
    var canonicalSessionID: String?
}

struct EditorAutomationTurnRecord: Codable, Equatable {
    let index: Int
    let freshRuntime: Bool
    let submittedUptime: TimeInterval
    var settledUptime: TimeInterval?
}

/// Mutable automation progress shared by the editor shell observers.
@MainActor
enum EditorAutomationRuntime {
    private(set) static var mainActorHeartbeat = 0
    private(set) static var accessibilityProbeSequence = 0
    private(set) static var accessibilityProbeLatencyMs: Int?
    private(set) static var accessibilityWindowReachable = false
    private(set) static var promptSubmitted = false
    private(set) static var promptSubmitStarted = false
    private static var submittedOwner: ObjectIdentifier?
    static var submittedOwnerID: String? { submittedOwner.map { String(describing: $0) } }
    private(set) static var cancelRequested = false
    private(set) static var turns: [EditorAutomationTurnRecord] = []
    private(set) static var submittedExecutionGeneration: UUID?
    private static var submittedPrompt: String?
    private(set) static var followUpsStarted = false
    private(set) static var steerStarted = false
    private static var heartbeatTimer: DispatchSourceTimer?
    private static var mainQueueProbe: MainQueueLatencyProbe?
    private static var snapshotPublisher: (@MainActor () -> Void)?
    private static var accessibilityProbeInFlight = false

    static func bumpHeartbeat() {
        mainActorHeartbeat += 1
        if mainActorHeartbeat.isMultiple(of: 5) {
            startAccessibilityProbeIfNeeded()
        }
    }

    private static func startAccessibilityProbeIfNeeded() {
        guard !accessibilityProbeInFlight else { return }
        accessibilityProbeInFlight = true
        let pid = ProcessInfo.processInfo.processIdentifier
        Task.detached(priority: .utility) {
            let result = performAccessibilityProbe(pid: pid)
            await MainActor.run {
                accessibilityProbeSequence += 1
                accessibilityProbeLatencyMs = result.latencyMs
                accessibilityWindowReachable = result.windowReachable
                accessibilityProbeInFlight = false
                snapshotPublisher?()
            }
        }
    }

    nonisolated private static func performAccessibilityProbe(pid: pid_t) -> AccessibilityProbeResult {
        let startedAt = ContinuousClock.now
        let application = AXUIElementCreateApplication(pid)
        var windowsValue: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(
            application,
            kAXWindowsAttribute as CFString,
            &windowsValue
        )
        let windows = windowsValue as? [AXUIElement] ?? []
        let elapsed = startedAt.duration(to: .now).components
        let latencyMs = Int(elapsed.seconds * 1_000)
            + Int(elapsed.attoseconds / 1_000_000_000_000_000)
        return AccessibilityProbeResult(
            latencyMs: max(0, latencyMs),
            windowReachable: error == .success && !windows.isEmpty
        )
    }

    static func markPromptSubmitted() {
        promptSubmitted = true
        editorAutomationLogger.info("UI automation prompt submitted through composer path")
    }

    static func markPromptSubmitStarted(owner: ConversationManager) {
        promptSubmitStarted = true
        submittedOwner = ObjectIdentifier(owner)
    }

    static func markCancelRequested() {
        cancelRequested = true
    }

    static func submitTurn(_ prompt: String, freshRuntime: Bool, conversation: ConversationManager) {
        let prompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let prior = conversation.executionGeneration
        submittedOwner = ObjectIdentifier(conversation)
        submittedPrompt = prompt
        turns.append(EditorAutomationTurnRecord(
            index: turns.count, freshRuntime: freshRuntime,
            submittedUptime: ProcessInfo.processInfo.systemUptime
        ))
        NotificationCenter.default.post(name: .focusAIChatInput, object: conversation, userInfo: [
            AssistiveCommandUserInfoKey.insertText: prompt,
            AssistiveCommandUserInfoKey.appendText: false,
            AssistiveCommandUserInfoKey.submit: true,
            AssistiveCommandUserInfoKey.submitSynchronously: true
        ])
        submittedExecutionGeneration = conversation.executionGeneration != prior
            && conversation.acceptedAssistantTurn?.task == prompt ? conversation.executionGeneration : nil
    }

    static func submittedTurnHasSettled(in conversation: ConversationManager) -> Bool {
        guard submittedOwner == ObjectIdentifier(conversation),
              let submittedExecutionGeneration,
              conversation.executionGeneration == submittedExecutionGeneration,
              !conversation.admittingTurn, !conversation.isProcessing else { return false }
        return conversation.entries.contains {
            $0.kind == .userMessage && $0.text == submittedPrompt
                && conversation.activeExecutionRequestIDs.contains($0.id)
        }
    }

    static func recordTurnSettled() {
        guard !turns.isEmpty, turns[turns.count - 1].settledUptime == nil else { return }
        turns[turns.count - 1].settledUptime = ProcessInfo.processInfo.systemUptime
    }

    static func markFollowUpsStarted() {
        followUpsStarted = true
    }

    static func markSteerStarted() {
        steerStarted = true
    }

    /// GCD timer on the main queue so heartbeat proves main-thread liveness.
    static func canPublishSnapshot(owner: ConversationManager) -> Bool {
        submittedOwner == nil || submittedOwner == ObjectIdentifier(owner)
    }

    static func publishSnapshot() {
        snapshotPublisher?()
    }

    static func ensureHeartbeatPublisher(owner: ConversationManager, onTick: @escaping @MainActor () -> Void) {
        guard canPublishSnapshot(owner: owner) else { return }
        snapshotPublisher = onTick
        if mainQueueProbe == nil, let path = EditorAutomationSettings.mainQueueProbePath {
            mainQueueProbe = MainQueueLatencyProbe(
                outputPath: path,
                controlStallMs: EditorAutomationSettings.mainQueueProbeControlMs
            )
            mainQueueProbe?.start()
        }
        guard heartbeatTimer == nil else { return }

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
        timer.setEventHandler {
            // Hop through Task instead of assumeIsolated: DispatchQueue.main is
            // not always treated as the MainActor runtime executor.
            Task { @MainActor in
                bumpHeartbeat()
                publishSnapshot()
            }
        }
        heartbeatTimer = timer
        timer.resume()
        editorAutomationLogger.info("UI automation main-actor heartbeat started")
        if let statePath = EditorAutomationSettings.statePath {
            let marker = (statePath as NSString).deletingLastPathComponent + "/heartbeat-started"
            try? "started\n".write(toFile: marker, atomically: true, encoding: .utf8)
        }
    }

    static func resetForTests() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        mainQueueProbe?.cancel()
        mainQueueProbe = nil
        snapshotPublisher = nil
        mainActorHeartbeat = 0
        accessibilityProbeSequence = 0
        accessibilityProbeLatencyMs = nil
        accessibilityWindowReachable = false
        accessibilityProbeInFlight = false
        promptSubmitted = false
        promptSubmitStarted = false
        submittedOwner = nil
        cancelRequested = false
        turns = []
        followUpsStarted = false
        submittedExecutionGeneration = nil
        submittedPrompt = nil
        steerStarted = false
    }
}

/// Optional native UI-smoke instrument. A background timer posts one ping at
/// a time to the main queue and records how long it waits to be served. This
/// measures main-queue service latency, not rendered frame duration.
private final class MainQueueLatencyProbe: @unchecked Sendable {
    private let outputPath: String
    private let controlStallMs: Int
    private let queue = DispatchQueue(label: "com.burin.code.main-queue-probe", qos: .userInitiated)
    private let lock = NSLock()
    /// Timer and control work item are owned by `queue`.
    private var timer: DispatchSourceTimer?
    private var controlWorkItem: DispatchWorkItem?
    private var pending = false
    private var finished = false
    private var samples = 0
    private var overFrameSamples = 0
    private var maxLatencyNs: UInt64 = 0

    init(outputPath: String, controlStallMs: Int) {
        self.outputPath = outputPath
        self.controlStallMs = controlStallMs
    }

    func start() {
        queue.async { [self] in
            lock.lock()
            let cancelled = finished
            lock.unlock()
            guard !cancelled else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            self.timer = timer
            timer.schedule(deadline: .now() + .seconds(5), repeating: .milliseconds(2))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            queue.asyncAfter(deadline: .now() + .seconds(15)) { [weak self] in self?.finish() }
        }
    }

    func cancel() {
        lock.lock()
        let alreadyFinished = finished
        finished = true
        lock.unlock()
        guard !alreadyFinished else { return }
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            controlWorkItem?.cancel()
            controlWorkItem = nil
            write(active: false, cancelled: true)
        }
    }

    private func tick() {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        let firstTick = samples == 0 && !pending
        guard !pending else { lock.unlock(); return }
        pending = true
        lock.unlock()
        if firstTick {
            write(active: true)
            if controlStallMs > 0 {
                let control = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    lock.lock()
                    let cancelled = finished
                    lock.unlock()
                    guard !cancelled else { return }
                    Thread.sleep(forTimeInterval: Double(controlStallMs) / 1_000)
                }
                controlWorkItem = control
                DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(1), execute: control)
            }
        }
        let sentAt = DispatchTime.now().uptimeNanoseconds
        DispatchQueue.main.async { [weak self] in self?.recordPing(sentAt: sentAt) }
    }

    private func recordPing(sentAt: UInt64) {
        let delay = DispatchTime.now().uptimeNanoseconds - sentAt
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        samples += 1
        // One frame at 60 Hz. Count samples as well as the maximum so a
        // single outlier stays visible instead of becoming a pass/fail bit.
        if delay > 16_666_667 { overFrameSamples += 1 }
        maxLatencyNs = max(maxLatencyNs, delay)
        pending = false
    }

    private func finish() {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        lock.unlock()
        timer?.cancel()
        timer = nil
        controlWorkItem?.cancel()
        controlWorkItem = nil
        write(active: false)
    }

    private func write(active: Bool, cancelled: Bool = false) {
        lock.lock()
        let count = samples
        let overFrameCount = overFrameSamples
        let maximum = maxLatencyNs
        lock.unlock()
        let result: [String: Any] = [
            "active": active,
            "cancelled": cancelled,
            "samples": count,
            "overFrameSamples": overFrameCount,
            "maxMainQueueLatencyMs": Double(maximum) / 1_000_000,
            "controlStallMs": controlStallMs
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]) else { return }
        try? data.write(to: URL(fileURLWithPath: outputPath), options: .atomic)
    }
}

private struct AccessibilityProbeResult: Sendable {
    let latencyMs: Int
    let windowReachable: Bool
}

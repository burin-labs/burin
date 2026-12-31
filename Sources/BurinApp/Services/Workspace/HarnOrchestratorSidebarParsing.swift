//
//  HarnOrchestratorSidebarParsing.swift
//  burin
//

import BurinCore
import Foundation

// swiftlint:disable nesting

struct InspectJSONPayload: Decodable {
    struct Snapshot: Codable {
        let status: String?
        let bind: String?
    }

    struct Metrics: Codable {
        let received: Int?
        let dispatched: Int?
        let failed: Int?
        let dlq: Int?
        let inFlight: Int?
        let lastReceivedMs: Int64?

        enum CodingKeys: String, SnakeCaseCodingKey {
            case received, dispatched, failed, dlq, inFlight, lastReceivedMs
        }
    }

    struct CostBudget: Codable {
        let limitUSD: Double?
        let usedUSD: Double?

        enum CodingKeys: String, SnakeCaseCodingKey { case limitUSD, usedUSD }
    }

    struct RateLimitUtil: Codable {
        let windowSec: Int?
        let count: Int?
        let limit: Int?

        enum CodingKeys: String, SnakeCaseCodingKey { case windowSec, count, limit }
    }

    struct FlowControl: Codable {
        let mode: String?
        let throttleExpr: String?
        let rateLimitExpr: String?
        let debounceExpr: String?
        let singletonExpr: String?
        let batchExpr: String?
        let priorityExpr: String?
        let maxConcurrent: Int?
        let costBudget: CostBudget?
        let queueDepthByKey: [String: Int]?
        let rateLimitUtil: RateLimitUtil?

        enum CodingKeys: String, SnakeCaseCodingKey {
            case mode, throttleExpr, rateLimitExpr, debounceExpr, singletonExpr, batchExpr, priorityExpr,
                maxConcurrent, costBudget, queueDepthByKey, rateLimitUtil
        }
    }

    struct Binding: Codable {
        let id: String
        let provider: String?
        let kind: String?
        let state: String?
        let version: Int?
        let handlerKind: String?
        let metrics: Metrics?
        let flowControl: FlowControl?

        enum CodingKeys: String, SnakeCaseCodingKey {
            case id, provider, kind, state, version, handlerKind, metrics, flowControl
        }
    }

    struct Activation: Codable {
        let provider: String
        let bindingCount: Int?

        enum CodingKeys: String, SnakeCaseCodingKey { case provider, bindingCount }
    }

    struct RecentDispatch: Codable {
        let kind: String?
        let status: String?
        let occurredAtMs: Int64?
        let triggerId: String?
        let eventId: String?
        let traceID: String?
        let runPath: String?
        let attempt: Int?
        let replayOfEventId: String?
        let handlerKind: String?
        let targetURI: String?
        let error: String?
        let result: JSONValue?

        enum CodingKeys: String, SnakeCaseCodingKey {
            case kind, status, occurredAtMs, triggerId, eventId, traceID, runPath, attempt, replayOfEventId,
                handlerKind, targetURI, error, result
        }
    }

    let snapshot: Snapshot?
    let bindings: [Binding]?
    let triggers: [Binding]?
    let activations: [Activation]
    let recentDispatches: [RecentDispatch]?

    enum CodingKeys: String, SnakeCaseCodingKey {
        case snapshot, bindings, triggers, activations, recentDispatches
    }

    var resolvedBindings: [Binding] {
        if let bindings, !bindings.isEmpty {
            return bindings
        }
        return triggers ?? []
    }
}

struct FlowControlApproximationJSONPayload: Decodable {
    struct Trigger: Decodable {
        let queueDepthByKey: [String: Int]?
        let rateLimitUtil: InspectJSONPayload.RateLimitUtil?
        let costBudget: InspectJSONPayload.CostBudget?

        enum CodingKeys: String, SnakeCaseCodingKey { case queueDepthByKey, rateLimitUtil, costBudget }
    }

    let triggers: [String: Trigger]
}

private struct DlqJSONPayload: Decodable {
    struct RetryAttempt: Codable {
        let attempt: Int?
        let at: String?
        let status: String?
        let error: String?
    }

    struct Entry: Codable {
        let id: String
        let eventId: String
        let bindingId: String
        let provider: String?
        let kind: String?
        let state: String?
        let error: String?
        let errorClass: String?
        let event: JSONValue?
        let retryHistory: [RetryAttempt]?

        enum CodingKeys: String, SnakeCaseCodingKey {
            case id, eventId, bindingId, provider, kind, state, error, errorClass, event, retryHistory
        }
    }

    let dispatcherDlqDepth: Int?
    let pendingEntries: Int?
    let entries: [Entry]

    enum CodingKeys: String, SnakeCaseCodingKey { case dispatcherDlqDepth, pendingEntries, entries }
}

private struct ReplayJSONPayload: Codable {
    let bindingId: String?
    let bindingVersion: Int?
    let eventId: String?
    let status: String?
    let replayOfEventId: String?
    let dlqEntryId: String?
    let error: String?
    let result: JSONValue?

    enum CodingKeys: String, SnakeCaseCodingKey {
        case bindingId, bindingVersion, eventId, status, replayOfEventId, dlqEntryId, error, result
    }
}

private struct QueueJSONPayload: Decodable {
    struct Dispatcher: Decodable {
        let strandedEnvelopes: [StrandedEnvelope]?

        enum CodingKeys: String, SnakeCaseCodingKey { case strandedEnvelopes }
    }

    struct StrandedEnvelope: Codable {
        let inboxOffset: Int64?
        let eventId: String?
        let triggerId: String?
        let bindingVersion: Int?
        let provider: String?
        let kind: String?
        let receivedAt: String?

        enum CodingKeys: String, SnakeCaseCodingKey {
            case inboxOffset, eventId, triggerId, bindingVersion, provider, kind, receivedAt
        }
    }

    struct WorkerQueue: Codable {
        let queue: String?
        let ready: Int?
        let inFlight: Int?

        enum CodingKeys: String, SnakeCaseCodingKey { case queue, ready, inFlight }
    }

    let dispatcher: Dispatcher?
    let workerQueues: [WorkerQueue]?

    enum CodingKeys: String, SnakeCaseCodingKey { case dispatcher, workerQueues }
}

// swiftlint:enable nesting

extension HarnOrchestratorSidebarStore {

    static func parseJSONInspectOutput(_ output: String) throws -> HarnSidebarInspectResult {
        let payload = try decode(InspectJSONPayload.self, from: output)
        let triggers = payload.resolvedBindings.map { binding in
            HarnTriggerSummary(
                id: binding.id,
                provider: binding.provider ?? "-",
                kind: binding.kind ?? "-",
                state: binding.state ?? "-",
                version: binding.version ?? 0,
                handlerKind: binding.handlerKind ?? "-",
                received: binding.metrics?.received ?? 0,
                dispatched: binding.metrics?.dispatched ?? 0,
                failed: binding.metrics?.failed ?? 0,
                dlq: binding.metrics?.dlq ?? 0,
                inFlight: binding.metrics?.inFlight ?? 0,
                lastReceivedMs: binding.metrics?.lastReceivedMs,
                flowControl: flowControl(from: binding.flowControl),
                rawJSON: prettyJSON(binding)
            )
        }

        let runs = (payload.recentDispatches ?? []).compactMap { run -> HarnDispatchRun? in
            guard let eventId = run.eventId else { return nil }
            let status = run.status
                ?? run.kind?.replacingOccurrences(of: "dispatch_", with: "")
                ?? "-"
            let triggerId = run.triggerId ?? "-"
            return HarnDispatchRun(
                id: "\(eventId):\(run.occurredAtMs ?? 0)",
                status: status,
                kind: run.kind ?? "-",
                triggerId: triggerId,
                eventId: eventId,
                traceID: run.traceID,
                runPath: run.runPath,
                occurredAtMs: run.occurredAtMs,
                attempt: run.attempt,
                replayOfEventId: run.replayOfEventId,
                error: run.error,
                resultSummary: shortSummary(for: run.result),
                rawJSON: prettyJSON(run),
                readableResult: readableResult(for: run.result)
            )
        }
        .sorted(by: { ($0.occurredAtMs ?? Int64.min) > ($1.occurredAtMs ?? Int64.min) })

        return HarnSidebarInspectResult(
            snapshotStatus: payload.snapshot?.status,
            bind: payload.snapshot?.bind,
            triggers: triggers,
            runs: runs,
            providesRuns: payload.recentDispatches != nil
        )
    }

    static func parseJSONDLQOutput(_ output: String) throws -> HarnSidebarDlqResult {
        let payload = try decode(DlqJSONPayload.self, from: output)
        let entries = payload.entries.map { entry in
            let retryHistory = (entry.retryHistory ?? []).map { attempt in
                HarnDlqAttempt(
                    id: "\(attempt.attempt ?? 0):\(attempt.at ?? "")",
                    attempt: attempt.attempt ?? 0,
                    at: attempt.at ?? "-",
                    status: attempt.status ?? "-",
                    error: attempt.error
                )
            }

            let eventObject = entry.event?.objectValue ?? [:]
            let providerPayload = eventObject["provider_payload"] ?? .object([:])
            let receivedAt = eventObject["received_at"]?.stringValue

            let resolvedError = entry.error ?? "-"
            let resolvedClass = entry.errorClass ?? HarnDlqErrorClassifier.classify(resolvedError)
            return HarnDlqEntry(
                id: entry.id,
                eventId: entry.eventId,
                triggerId: entry.bindingId,
                provider: entry.provider ?? "-",
                kind: entry.kind ?? "-",
                state: entry.state ?? "-",
                error: resolvedError,
                errorClass: resolvedClass,
                receivedAt: receivedAt,
                attemptCount: retryHistory.count,
                payloadPretty: prettyJSON(providerPayload),
                eventPretty: prettyJSON(entry.event ?? .object([:])),
                retryHistory: retryHistory.sorted(by: { $0.at > $1.at }),
                rawJSON: prettyJSON(entry)
            )
        }
        .sorted(by: { ($0.receivedAt ?? "") > ($1.receivedAt ?? "") })

        return HarnSidebarDlqResult(entries: entries)
    }

    static func parseJSONReplayOutput(_ output: String) throws -> HarnSidebarReplayResult {
        let payload = try decode(ReplayJSONPayload.self, from: output)
        guard let bindingId = payload.bindingId, let eventId = payload.eventId else {
            throw NSError(
                domain: "HarnSidebarJSON",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Replay response omitted binding_id or event_id."]
            )
        }
        return HarnSidebarReplayResult(
            bindingId: bindingId,
            bindingVersion: payload.bindingVersion,
            eventId: eventId,
            status: payload.status ?? "-",
            replayOfEventId: payload.replayOfEventId,
            dlqEntryId: payload.dlqEntryId,
            error: payload.error.nilIfDash,
            resultSummary: shortSummary(for: payload.result),
            rawJSON: prettyJSON(payload),
            readableResult: readableResult(for: payload.result)
        )
    }

    static func parseJSONQueueOutput(_ output: String) throws -> HarnSidebarQueueResult {
        let payload = try decode(QueueJSONPayload.self, from: output)
        let strandedEnvelopes: [HarnStrandedEnvelope] = (payload.dispatcher?.strandedEnvelopes ?? [])
            .compactMap { envelope -> HarnStrandedEnvelope? in
            guard let eventId = envelope.eventId else { return nil }
            return HarnStrandedEnvelope(
                inboxOffset: envelope.inboxOffset ?? 0,
                eventId: eventId,
                triggerId: envelope.triggerId,
                bindingVersion: envelope.bindingVersion,
                provider: envelope.provider ?? "-",
                kind: envelope.kind ?? "-",
                receivedAt: envelope.receivedAt,
                rawJSON: prettyJSON(envelope)
            )
        }
        .sorted(by: { ($0.receivedAt ?? "") > ($1.receivedAt ?? "") })

        let workerQueues = (payload.workerQueues ?? []).map { queue in
            HarnWorkerQueueSummary(
                queue: queue.queue ?? "-",
                ready: queue.ready ?? 0,
                inFlight: queue.inFlight ?? 0,
                rawJSON: prettyJSON(queue)
            )
        }
        .sorted(by: { $0.queue.localizedStandardCompare($1.queue) == .orderedAscending })

        return HarnSidebarQueueResult(
            strandedEnvelopes: strandedEnvelopes,
            workerQueues: workerQueues
        )
    }

    static func workflowNotificationPayloads(
        runs: [HarnDispatchRun],
        dlqEntries: [HarnDlqEntry],
        strandedEnvelopes: [HarnStrandedEnvelope],
        hitlRequests: [HitlRequestSummary],
        handoffRequests: [HandoffRequestSummary]
    ) -> [WorkflowNotificationPayload] {
        let payloads = hitlRequests.map(WorkflowNotificationPayload.hitl)
            + handoffRequests.map(WorkflowNotificationPayload.handoff)
            + dlqEntries.map(WorkflowNotificationPayload.dlq)
            + strandedEnvelopes.map(WorkflowNotificationPayload.catchup)
            + runs.compactMap(WorkflowNotificationPayload.run)
        return payloads.sorted {
            ($0.occurredAt ?? .distantPast) > ($1.occurredAt ?? .distantPast)
        }
    }

    static func parseTrustRecordsOutput(_ output: String) throws -> [TrustRecordSummary] {
        TrustRecordSummary.latest(try TrustRecordSummary.decode(from: output), limit: trustRecordDisplayLimit)
    }

    // swiftlint:disable function_body_length
    static func parseLegacyInspectOutput(_ output: String) throws -> HarnSidebarInspectResult {
        let sections = splitLegacySections(output)
        let triggers = (sections["Triggers"] ?? []).compactMap { line -> HarnTriggerSummary? in
            guard line != "none" else { return nil }
            let id = line.prefix { !$0.isWhitespace }
            let rest = String(line.dropFirst(id.count)).trimmingCharacters(in: .whitespaces)
            let provider = extractField("provider", in: rest, nextKeys: ["kind", "state", "version"]) ?? "-"
            let kind = extractField("kind", in: rest, nextKeys: ["state", "version"]) ?? "-"
            let state = extractField("state", in: rest, nextKeys: ["version"]) ?? "-"
            let version = Int(extractField("version", in: rest, nextKeys: []) ?? "0") ?? 0
            let raw: [String: String] = [
                "id": String(id),
                "provider": provider,
                "kind": kind,
                "state": state,
                "version": String(version)
            ]
            return HarnTriggerSummary(
                id: String(id),
                provider: provider,
                kind: kind,
                state: state,
                version: version,
                handlerKind: "-",
                received: 0,
                dispatched: 0,
                failed: 0,
                dlq: 0,
                inFlight: 0,
                lastReceivedMs: nil,
                flowControl: nil,
                rawJSON: prettyJSON(raw)
            )
        }

        var bind: String?
        var snapshotStatus: String?
        for line in sections["Snapshot"] ?? [] where line != "none" {
            if line.hasPrefix("status=") {
                snapshotStatus = line.replacingOccurrences(of: "status=", with: "")
            } else if line.hasPrefix("bind=") {
                let value = line.replacingOccurrences(of: "bind=", with: "")
                bind = value == "-" ? nil : value
            }
        }

        let runs = (sections["Recent dispatches"] ?? []).compactMap { line -> HarnDispatchRun? in
            guard line != "none" else { return nil }
            let kind = String(line.prefix { !$0.isWhitespace })
            let rest = String(line.dropFirst(kind.count)).trimmingCharacters(in: .whitespaces)
            let triggerId = extractField("trigger", in: rest, nextKeys: ["event", "attempt", "replay_of"]) ?? "-"
            let eventId = extractField("event", in: rest, nextKeys: ["attempt", "replay_of"]) ?? "-"
            if eventId == "-" {
                return nil
            }
            let attempt = Int(extractField("attempt", in: rest, nextKeys: ["replay_of"]) ?? "")
            let replayOf = extractField("replay_of", in: rest, nextKeys: []).nilIfDash
            let status = kind.replacingOccurrences(of: "dispatch_", with: "")
            let raw: [String: String] = [
                "kind": kind,
                "trigger": triggerId,
                "event": eventId,
                "attempt": attempt.map(String.init) ?? "-",
                "replay_of": replayOf ?? "-"
            ]
            return HarnDispatchRun(
                id: "\(eventId):legacy",
                status: status,
                kind: kind,
                triggerId: triggerId,
                eventId: eventId,
                traceID: nil,
                runPath: nil,
                occurredAtMs: nil,
                attempt: attempt,
                replayOfEventId: replayOf,
                error: nil,
                resultSummary: nil,
                rawJSON: prettyJSON(raw)
            )
        }

        return HarnSidebarInspectResult(
            snapshotStatus: snapshotStatus,
            bind: bind,
            triggers: triggers,
            runs: runs,
            providesRuns: sections.keys.contains("Recent dispatches")
        )
    }
    // swiftlint:enable function_body_length

    static func parseLegacyDLQOutput(_ output: String) throws -> HarnSidebarDlqResult {
        let sections = splitLegacySections(output)
        let entries = (sections["DLQ"] ?? []).compactMap { line -> HarnDlqEntry? in
            guard
                line != "none",
                !line.hasPrefix("dispatcher_dlq_depth="),
                !line.hasPrefix("pending_entries=")
            else {
                return nil
            }

            let id = String(line.prefix { !$0.isWhitespace })
            let rest = String(line.dropFirst(id.count)).trimmingCharacters(in: .whitespaces)
            let bindingId = extractField("binding", in: rest, nextKeys: ["event", "error"]) ?? "-"
            let eventId = extractField("event", in: rest, nextKeys: ["error"]) ?? "-"
            let error = extractField("error", in: rest, nextKeys: []) ?? "-"
            let raw: [String: String] = [
                "id": id,
                "binding_id": bindingId,
                "event_id": eventId,
                "error": error
            ]
            return HarnDlqEntry(
                id: id,
                eventId: eventId,
                triggerId: bindingId,
                provider: "-",
                kind: "-",
                state: "-",
                error: error,
                errorClass: HarnDlqErrorClassifier.classify(error),
                receivedAt: nil,
                attemptCount: 0,
                payloadPretty: "{}",
                eventPretty: prettyJSON(raw),
                retryHistory: [],
                rawJSON: prettyJSON(raw)
            )
        }

        return HarnSidebarDlqResult(entries: entries)
    }

    static func parseLegacyReplayOutput(_ output: String) throws -> HarnSidebarReplayResult {
        let lines = output
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        var fields: [String: String] = [:]
        for line in lines where line.hasPrefix("- ") {
            let content = String(line.dropFirst(2))
            if let equalsIndex = content.firstIndex(of: "=") {
                let key = String(content[..<equalsIndex])
                let value = String(content[content.index(after: equalsIndex)...])
                fields[key] = value
            }
        }

        guard let bindingId = fields["binding_id"], let eventId = fields["event_id"] else {
            throw NSError(
                domain: "HarnSidebarLegacy",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Replay result omitted binding_id or event_id."]
            )
        }

        return HarnSidebarReplayResult(
            bindingId: bindingId,
            bindingVersion: Int(fields["binding_version"] ?? ""),
            eventId: eventId,
            status: fields["status"] ?? "-",
            replayOfEventId: fields["replay_of_event_id"].nilIfDash,
            dlqEntryId: fields["dlq_entry_id"].nilIfDash,
            error: fields["error"].nilIfDash,
            resultSummary: fields["result"].nilIfDash,
            rawJSON: prettyJSON(fields),
            readableResult: fields["result"].nilIfDash.flatMap { $0.hasPrefix("{") || $0.hasPrefix("[") ? nil : $0 }
        )
    }

    static func splitLegacySections(_ output: String) -> [String: [String]] {
        var sections: [String: [String]] = [:]
        var currentSection: String?

        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }

            if line.hasSuffix(":") {
                currentSection = String(line.dropLast())
                if sections[currentSection!] == nil {
                    sections[currentSection!] = []
                }
                continue
            }

            guard let currentSection, line.hasPrefix("- ") else { continue }
            sections[currentSection, default: []].append(String(line.dropFirst(2)))
        }

        return sections
    }

    static func extractField(_ key: String, in text: String, nextKeys: [String]) -> String? {
        guard let range = text.range(of: "\(key)=") else { return nil }
        let start = range.upperBound
        var end = text.endIndex
        for nextKey in nextKeys {
            if let nextRange = text.range(of: " \(nextKey)=", range: start..<text.endIndex), nextRange.lowerBound < end {
                end = nextRange.lowerBound
            }
        }
        let value = text[start..<end].trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }

    static func decode<T: Decodable>(_ type: T.Type, from text: String) throws -> T {
        let decoder = JSONDecoder()
        return try decoder.decode(T.self, from: Data(text.utf8))
    }

    static func prettyJSON<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard
            let data = try? encoder.encode(value),
            let text = String(data: data, encoding: .utf8)
        else {
            return String(describing: value)
        }
        return text
    }

    /// Text the workflow wrote for a person, or nil when the result is only data.
    static func readableResult(for value: JSONValue?) -> String? {
        let text: String?
        switch value {
        case .string(let string):
            text = string
        case .object(let fields):
            text = ["summary", "message", "text", "title"].lazy.compactMap { key -> String? in
                guard case .string(let string)? = fields[key] else { return nil }
                return Optional(string).nilIfDash
            }.first
        default:
            text = nil
        }
        return text.nilIfDash
    }

    static func shortSummary(for value: JSONValue?) -> String? {
        guard let value else { return nil }
        let rendered = prettyJSON(value)
        if rendered.count > 160 {
            return String(rendered.prefix(160)) + "…"
        }
        return rendered
    }

    static func flowControl(from payload: InspectJSONPayload.FlowControl?) -> HarnTriggerFlowControl? {
        guard let payload else { return nil }

        let queueDepthByKey = payload.queueDepthByKey?
            .filter { $0.value > 0 }
            .map { HarnTriggerQueueDepth(key: $0.key, depth: $0.value) }
        let rateLimitUtilization = payload.rateLimitUtil.map {
            HarnTriggerRateLimitUtilization(
                windowSeconds: $0.windowSec,
                count: $0.count,
                limit: $0.limit,
                isApproximate: false
            )
        }
        let costBudget = payload.costBudget.map {
            HarnTriggerCostBudget(
                limitUSD: $0.limitUSD,
                usedUSD: $0.usedUSD,
                isApproximate: false
            )
        }

        let flowControl = HarnTriggerFlowControl(
            mode: payload.mode,
            throttleExpression: payload.throttleExpr,
            rateLimitExpression: payload.rateLimitExpr,
            debounceExpression: payload.debounceExpr,
            singletonExpression: payload.singletonExpr,
            batchExpression: payload.batchExpr,
            priorityExpression: payload.priorityExpr,
            maxConcurrent: payload.maxConcurrent,
            queueDepthByKey: queueDepthByKey,
            rateLimitUtilization: rateLimitUtilization,
            costBudget: costBudget,
            usesApproximation: false
        )

        return flowControl.hasAnyConfiguredState ? flowControl : nil
    }

    static func flowControlApproximation(
        from payload: FlowControlApproximationJSONPayload.Trigger
    ) -> HarnTriggerFlowControlApproximation {
        let queueDepthByKey = payload.queueDepthByKey?
            .filter { $0.value > 0 }
            .map { HarnTriggerQueueDepth(key: $0.key, depth: $0.value) }
        let rateLimitUtilization = payload.rateLimitUtil.map {
            HarnTriggerRateLimitUtilization(
                windowSeconds: $0.windowSec,
                count: $0.count,
                limit: $0.limit,
                isApproximate: true
            )
        }
        let costBudget = payload.costBudget.map {
            HarnTriggerCostBudget(
                limitUSD: $0.limitUSD,
                usedUSD: $0.usedUSD,
                isApproximate: true
            )
        }

        return HarnTriggerFlowControlApproximation(
            queueDepthByKey: queueDepthByKey,
            rateLimitUtilization: rateLimitUtilization,
            costBudget: costBudget
        )
    }

    static func flowControlApproximationQuery(
        minOccurredAtMs: Int64,
        nowMs: Int64,
        windowSeconds: Int
    ) -> String {
        """
        WITH recent AS (
          SELECT kind, payload, headers, occurred_at_ms
          FROM events
          WHERE kind IN ('trigger.dispatched', 'trigger.throttled', 'trigger.rate_limited')
            AND occurred_at_ms >= \(minOccurredAtMs)
          ORDER BY occurred_at_ms DESC
          LIMIT 5000
        )
        SELECT json_object(
          'now_ms', \(nowMs),
          'window_seconds', \(windowSeconds),
          'events', COALESCE(
            json_group_array(
              json_object(
                'kind', kind,
                'payload', CASE WHEN json_valid(payload) THEN json(payload) ELSE json('{}') END,
                'headers', CASE WHEN json_valid(headers) THEN json(headers) ELSE json('{}') END,
                'occurred_at_ms', occurred_at_ms
              )
            ),
            json('[]')
          )
        )
        FROM recent;
        """
    }

    static func flowControlApproximationScriptURL() -> URL? {
        BurinAppResources.bundle.url(
            forResource: "trigger-flow-control-approximation",
            withExtension: "harn",
            subdirectory: "harn-scripts"
        ) ?? Bundle.main.url(
            forResource: "trigger-flow-control-approximation",
            withExtension: "harn",
            subdirectory: "harn-scripts"
        )
    }

    static func isUnsupportedJSONError(_ output: String) -> Bool {
        let normalized = output.lowercased()
        return normalized.contains("--json")
            && (normalized.contains("unexpected") || normalized.contains("wasn't expected"))
    }

}

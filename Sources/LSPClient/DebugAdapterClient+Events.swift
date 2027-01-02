//
//  DebugAdapterClient+Events.swift
//  LSPClient
//
//  Event handling and response parsing for the Debug Adapter Protocol client.
//

import Foundation

// MARK: - Response and Event Handling

extension DebugAdapterClient {

    func handleMessage(_ json: [String: Any]) async {
        guard let type = json["type"] as? String else { return }

        switch type {
        case "response":
            handleResponse(json)
        case "event":
            handleEvent(json)
        case "request":
            await handleServerRequest(json)
        default:
            break
        }
    }

    /// Dispatch a server-initiated request (DAP reverse request, e.g.
    /// `harnHostCall`, `runInTerminal`). The handler is async; we always
    /// reply, with `success: true` + body or `success: false` + message —
    /// per the DAP reverse-request convention. Unknown commands when no
    /// handler is registered fail cleanly so the adapter never hangs.
    private func handleServerRequest(_ json: [String: Any]) async {
        guard let command = json["command"] as? String,
              let requestSeq = json["seq"] as? Int else { return }
        let arguments = json["arguments"] as? [String: Any]

        guard let handler = serverRequestHandler else {
            sendServerRequestReply(
                requestSeq: requestSeq,
                command: command,
                outcome: .failure(message: "No client handler registered for reverse request '\(command)'")
            )
            return
        }

        let outcome = await handler(command, arguments.map(SendableJSON.init))
        sendServerRequestReply(
            requestSeq: requestSeq,
            command: command,
            outcome: outcome
        )
    }

    private func handleResponse(_ json: [String: Any]) {
        guard let requestSeq = json["request_seq"] as? Int,
              let continuation = pendingRequests.removeValue(forKey: requestSeq) else { return }

        let success = json["success"] as? Bool ?? false
        if success {
            continuation.resume(returning: SendableJSON(json))
        } else {
            let message = json["message"] as? String ?? "Unknown DAP error"
            continuation.resume(throwing: DAPError.serverError(message))
        }
    }

    private func handleEvent(_ json: [String: Any]) {
        guard let event = json["event"] as? String else { return }
        let body = json["body"] as? [String: Any] ?? [:]

        switch event {
        case "initialized":
            initializedHandler?()
        case "stopped":
            handleStoppedEvent(body)
        case "terminated":
            terminatedHandler?()
        case "exited":
            exitedHandler?(body["exitCode"] as? Int ?? -1)
        case "output":
            handleOutputEvent(body)
        case "breakpoint":
            handleBreakpointEvent(body)
        case "thread":
            handleThreadEvent(body)
        case "continued":
            handleContinuedEvent(body)
        default:
            break
        }
    }

    private func handleStoppedEvent(_ body: [String: Any]) {
        let stopped = DAPStoppedEvent(
            reason: body["reason"] as? String ?? "unknown",
            threadId: body["threadId"] as? Int ?? 0,
            description: body["description"] as? String,
            text: body["text"] as? String,
            allThreadsStopped: body["allThreadsStopped"] as? Bool,
            preserveFocusHint: body["preserveFocusHint"] as? Bool
        )
        stoppedHandler?(stopped)
    }

    private func handleOutputEvent(_ body: [String: Any]) {
        let output = DAPOutputEvent(
            category: body["category"] as? String,
            output: body["output"] as? String ?? "",
            source: parseSource(body["source"]),
            line: body["line"] as? Int
        )
        outputHandler?(output)
    }

    private func handleBreakpointEvent(_ body: [String: Any]) {
        guard let bp = body["breakpoint"] as? [String: Any] else { return }
        breakpointHandler?(DAPBreakpointEvent(
            reason: body["reason"] as? String ?? "changed",
            breakpoint: parseBreakpoint(bp)
        ))
    }

    func parseBreakpoint(_ fields: [String: Any]) -> DAPBreakpoint {
        DAPBreakpoint(
            id: fields["id"] as? Int,
            source: parseSource(fields["source"]),
            verified: fields["verified"] as? Bool ?? false,
            line: fields["line"] as? Int,
            message: fields["message"] as? String
        )
    }

    private func handleThreadEvent(_ body: [String: Any]) {
        threadHandler?(DAPThreadEvent(
            reason: body["reason"] as? String ?? "changed",
            threadId: body["threadId"] as? Int
        ))
    }

    private func handleContinuedEvent(_ body: [String: Any]) {
        continuedHandler?(DAPContinuedEvent(
            threadId: body["threadId"] as? Int,
            allThreadsContinued: body["allThreadsContinued"] as? Bool
        ))
    }

    func parseSource(_ value: Any?) -> DAPSource? {
        guard let dict = value as? [String: Any] else { return nil }
        return DAPSource(name: dict["name"] as? String, path: dict["path"] as? String)
    }
}

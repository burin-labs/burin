//
//  HarnAgentsTaskStreamBridge.swift
//  BurinCore
//
//  Reconnecting task-stream client for Harn Agents API managed tasks.
//  The bridge translates SSE records into ACP `session/update`
//  notifications and leaves rendering/supervision to existing ACP
//  consumers.
//

import Foundation
import AsyncHTTPClient
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct HarnAgentsTaskStreamConfiguration: Sendable {
    public var streamURL: URL
    public var bearerToken: String?
    public var protocolVersion: String
    public var initialLastEventID: String?
    public var closesOnTerminalEvent: Bool
    public var reconnectBaseDelayNanoseconds: UInt64
    public var reconnectMaxDelayNanoseconds: UInt64
    public var maxReconnectAttempts: Int?

    public init(
        streamURL: URL,
        bearerToken: String? = nil,
        protocolVersion: String = HarnAgentsProtocol.version,
        initialLastEventID: String? = nil,
        closesOnTerminalEvent: Bool = true,
        reconnectBaseDelayNanoseconds: UInt64 = 250_000_000,
        reconnectMaxDelayNanoseconds: UInt64 = 5_000_000_000,
        maxReconnectAttempts: Int? = nil
    ) {
        self.streamURL = streamURL
        self.bearerToken = bearerToken
        self.protocolVersion = protocolVersion
        self.initialLastEventID = initialLastEventID
        self.closesOnTerminalEvent = closesOnTerminalEvent
        self.reconnectBaseDelayNanoseconds = reconnectBaseDelayNanoseconds
        self.reconnectMaxDelayNanoseconds = reconnectMaxDelayNanoseconds
        self.maxReconnectAttempts = maxReconnectAttempts
    }

    public static func taskStream(
        baseURL: URL,
        taskID: String,
        bearerToken: String? = nil,
        protocolVersion: String = HarnAgentsProtocol.version
    ) -> HarnAgentsTaskStreamConfiguration {
        let encodedTaskID = taskID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? taskID
        let base = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return HarnAgentsTaskStreamConfiguration(
            streamURL: URL(string: "\(base)/v1/tasks/\(encodedTaskID)/stream") ?? baseURL,
            bearerToken: bearerToken,
            protocolVersion: protocolVersion
        )
    }

    public static func sessionEventsStream(
        baseURL: URL,
        sessionID: String,
        bearerToken: String? = nil,
        protocolVersion: String = HarnAgentsProtocol.version,
        afterEventID: String? = nil
    ) -> HarnAgentsTaskStreamConfiguration {
        let encodedSessionID = sessionID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionID
        let base = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let streamURL = URL(string: "\(base)/v1/sessions/\(encodedSessionID)/events/stream") ?? baseURL
        return HarnAgentsTaskStreamConfiguration(
            streamURL: streamURL,
            bearerToken: bearerToken,
            protocolVersion: protocolVersion,
            initialLastEventID: afterEventID,
            closesOnTerminalEvent: false
        )
    }
}

public final class HarnAgentsTaskStreamBridge: @unchecked Sendable {
    public typealias NotificationHandler = @Sendable (ACPNotification) async -> Void

    private let configuration: HarnAgentsTaskStreamConfiguration
    private let httpClient: HTTPClient
    private let translator: HarnAgentsEventTranslator
    private let onNotification: NotificationHandler
    private var task: Task<Void, Error>?

    public init(
        configuration: HarnAgentsTaskStreamConfiguration,
        httpClient: HTTPClient = .shared,
        translator: HarnAgentsEventTranslator = HarnAgentsEventTranslator(),
        onNotification: @escaping NotificationHandler
    ) {
        self.configuration = configuration
        self.httpClient = httpClient
        self.translator = translator
        self.onNotification = onNotification
    }

    deinit {
        cancel()
    }

    public func start() {
        guard task == nil else { return }
        // Streaming is a product-owned background operation. Detachment keeps
        // caller task-local state (including XCTest issue capture) out of the
        // long-lived reconnect loop while preserving its typed result for
        // `waitUntilFinished()`.
        task = Task.detached { [self] in try await run() }
    }

    public func waitUntilFinished() async throws {
        try await task?.value
    }

    public func cancel() {
        task?.cancel()
        task = nil
    }

    public func run() async throws {
        var lastEventID = configuration.initialLastEventID
        var attempts = 0
        var reconnectDelay = configuration.reconnectBaseDelayNanoseconds

        while !Task.isCancelled {
            do {
                var sawEvent = false
                for try await event in try await openStream(lastEventID: lastEventID) {
                    try Task.checkCancellation()
                    sawEvent = true
                    let translated = translator.translate(event)
                    if let eventID = translated.lastEventID, !eventID.isEmpty {
                        lastEventID = eventID
                    }
                    if let notification = translated.notification {
                        await onNotification(notification)
                    }
                    if translated.isTerminal && configuration.closesOnTerminalEvent {
                        return
                    }
                }
                if sawEvent {
                    attempts = 0
                    reconnectDelay = configuration.reconnectBaseDelayNanoseconds
                }
                try await reconnectSleep(
                    attempts: &attempts,
                    reconnectDelay: &reconnectDelay
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try await reconnectSleep(
                    attempts: &attempts,
                    reconnectDelay: &reconnectDelay
                )
            }
        }
    }

    private func reconnectSleep(
        attempts: inout Int,
        reconnectDelay: inout UInt64
    ) async throws {
        attempts += 1
        if let maxReconnectAttempts = configuration.maxReconnectAttempts,
           attempts > maxReconnectAttempts {
            throw HarnAgentsTaskStreamError.reconnectLimitExceeded
        }
        try await Task.sleep(nanoseconds: reconnectDelay)
        reconnectDelay = min(
            reconnectDelay.saturatingMultiplication(by: 2),
            configuration.reconnectMaxDelayNanoseconds
        )
    }

    private func openStream(lastEventID: String?) async throws -> AsyncThrowingStream<HarnAgentsSSEEvent, Error> {
        var request = URLRequest(url: streamURL(after: lastEventID))
        request.httpMethod = "GET"
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(configuration.protocolVersion, forHTTPHeaderField: "Harn-Agents-Protocol-Version")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        if let bearerToken = configuration.bearerToken, !bearerToken.isEmpty {
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        if let lastEventID, !lastEventID.isEmpty {
            request.setValue(lastEventID, forHTTPHeaderField: "Last-Event-ID")
        }

        let response = try await httpClient.execute(
            httpRequest(from: request),
            deadline: .distantFuture
        )
        guard (200..<300).contains(Int(response.status.code)) else {
            throw HarnAgentsTaskStreamError.httpStatus(Int(response.status.code))
        }

        return AsyncThrowingStream { continuation in
            let task = Task {
                var parser = StatefulHarnAgentsSSEParser()
                var lineDecoder = HarnAgentsSSELineDecoder()
                do {
                    for try await buffer in response.body {
                        try Task.checkCancellation()
                        let chunk = Data(buffer.readableBytesView)
                        let lines = try lineDecoder.append(chunk)
                        for line in lines {
                            for event in parser.append(line + "\n") {
                                continuation.yield(event)
                            }
                        }
                    }
                    if let line = try lineDecoder.finish() {
                        for event in parser.append(line + "\n") {
                            continuation.yield(event)
                        }
                    }
                    if let tail = parser.finish() {
                        continuation.yield(tail)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in
                task.cancel()
            }
        }
    }

    private func streamURL(after lastEventID: String?) -> URL {
        guard let lastEventID, !lastEventID.isEmpty else {
            return configuration.streamURL
        }
        guard var components = URLComponents(url: configuration.streamURL, resolvingAgainstBaseURL: false) else {
            return configuration.streamURL
        }
        var items = components.queryItems ?? []
        if !items.contains(where: { $0.name == "after" || $0.name == "cursor" }) {
            items.append(URLQueryItem(name: "after", value: lastEventID))
        }
        components.queryItems = items
        return components.url ?? configuration.streamURL
    }

    private func httpRequest(from request: URLRequest) -> HTTPClientRequest {
        var httpRequest = HTTPClientRequest(url: request.url?.absoluteString ?? configuration.streamURL.absoluteString)
        httpRequest.method = .GET
        for (name, value) in request.allHTTPHeaderFields ?? [:] {
            httpRequest.headers.add(name: name, value: value)
        }
        return httpRequest
    }
}

public enum HarnAgentsTaskStreamError: LocalizedError, Equatable {
    case invalidResponse
    case httpStatus(Int)
    case reconnectLimitExceeded
    case invalidUTF8

    public var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "Harn Agents task stream returned a non-HTTP response."
        case .httpStatus(let status):
            return "Harn Agents task stream returned HTTP \(status)."
        case .reconnectLimitExceeded:
            return "Harn Agents task stream reconnect limit exceeded."
        case .invalidUTF8:
            return "Harn Agents task stream contained invalid UTF-8."
        }
    }
}

struct HarnAgentsSSELineDecoder {
    private var pending = Data()

    mutating func append(_ data: Data) throws -> [String] {
        pending.append(data)
        var lines: [String] = []

        while let newlineIndex = pending.firstIndex(of: 0x0A) {
            var lineData = Data(pending[..<newlineIndex])
            if lineData.last == 0x0D {
                lineData.removeLast()
            }
            guard let line = String(data: lineData, encoding: .utf8) else {
                throw HarnAgentsTaskStreamError.invalidUTF8
            }
            lines.append(line)
            pending.removeSubrange(...newlineIndex)
        }

        return lines
    }

    mutating func finish() throws -> String? {
        guard !pending.isEmpty else { return nil }
        var lineData = pending
        pending.removeAll(keepingCapacity: true)
        if lineData.last == 0x0D {
            lineData.removeLast()
        }
        guard let line = String(data: lineData, encoding: .utf8) else {
            throw HarnAgentsTaskStreamError.invalidUTF8
        }
        return line
    }
}

private extension UInt64 {
    func saturatingMultiplication(by rhs: UInt64) -> UInt64 {
        let (value, overflow) = multipliedReportingOverflow(by: rhs)
        return overflow ? UInt64.max : value
    }
}

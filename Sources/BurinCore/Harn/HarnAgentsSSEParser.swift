//
//  HarnAgentsSSEParser.swift
//  BurinCore
//
//  Minimal Server-Sent Events parser for Harn Agents API task streams.
//  Keeps networking concerns out of the event translator so tests can
//  cover the wire grammar without a live service.
//

import Foundation

public struct HarnAgentsSSEEvent: Sendable, Equatable {
    public var id: String?
    public var event: String?
    public var data: String
    public var retryMilliseconds: Int?

    public init(
        id: String? = nil,
        event: String? = nil,
        data: String,
        retryMilliseconds: Int? = nil
    ) {
        self.id = id
        self.event = event
        self.data = data
        self.retryMilliseconds = retryMilliseconds
    }
}

public struct HarnAgentsSSEParser: Sendable {
    public init() {}

    public func parse(_ text: String) -> [HarnAgentsSSEEvent] {
        var parser = StatefulHarnAgentsSSEParser()
        var events = parser.append(text)
        if let tail = parser.finish() {
            events.append(tail)
        }
        return events
    }
}

public struct StatefulHarnAgentsSSEParser: Sendable {
    private var pendingText = ""
    private var eventId: String?
    private var eventName: String?
    private var dataLines: [String] = []
    private var retryMilliseconds: Int?

    public init() {}

    public mutating func append(_ text: String) -> [HarnAgentsSSEEvent] {
        pendingText += text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        var events: [HarnAgentsSSEEvent] = []
        while let newlineRange = pendingText.range(of: "\n") {
            let line = String(pendingText[..<newlineRange.lowerBound])
            pendingText.removeSubrange(pendingText.startIndex...newlineRange.lowerBound)
            if let event = consumeLine(line) {
                events.append(event)
            }
        }
        return events
    }

    public mutating func finish() -> HarnAgentsSSEEvent? {
        if !pendingText.isEmpty {
            let line = pendingText
            pendingText = ""
            if let event = consumeLine(line) {
                return event
            }
        }
        return dispatchEvent()
    }

    private mutating func consumeLine(_ line: String) -> HarnAgentsSSEEvent? {
        if line.isEmpty {
            return dispatchEvent()
        }
        if line.hasPrefix(":") {
            return nil
        }

        let field: String
        let value: String
        if let colon = line.firstIndex(of: ":") {
            field = String(line[..<colon])
            var rawValue = String(line[line.index(after: colon)...])
            if rawValue.first == " " {
                rawValue.removeFirst()
            }
            value = rawValue
        } else {
            field = line
            value = ""
        }

        switch field {
        case "id":
            eventId = value
        case "event":
            eventName = value
        case "data":
            dataLines.append(value)
        case "retry":
            retryMilliseconds = Int(value)
        default:
            break
        }
        return nil
    }

    private mutating func dispatchEvent() -> HarnAgentsSSEEvent? {
        guard !dataLines.isEmpty else {
            eventName = nil
            retryMilliseconds = nil
            return nil
        }
        let event = HarnAgentsSSEEvent(
            id: eventId,
            event: eventName,
            data: dataLines.joined(separator: "\n"),
            retryMilliseconds: retryMilliseconds
        )
        eventName = nil
        dataLines.removeAll(keepingCapacity: true)
        retryMilliseconds = nil
        return event
    }
}

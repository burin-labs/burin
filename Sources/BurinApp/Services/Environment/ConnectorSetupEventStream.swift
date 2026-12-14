//
//  ConnectorSetupEventStream.swift
//  BurinApp
//
//  Strict native consumer for Harn's generated connector-setup event stream.
//

import BurinCore
import Foundation

struct ConnectorSetupPresentation: Equatable {
    enum Phase: Equatable {
        case preparing
        case awaitingCredential
        case running
        case succeeded
        case failed
    }

    let connector: String
    let serviceName: String
    let phase: Phase
    let message: String

    var isBusy: Bool {
        phase == .preparing || phase == .running
    }

    var needsCredential: Bool {
        phase == .awaitingCredential
    }
}

enum ConnectorSetupEventStreamError: Error, Equatable {
    case oversizedEnvelope
    case malformedEnvelope
    case wrongSchema
    case wrongConnector
    case invalidSequence
    case invalidTerminalEvent
    case oversizedCopy
    case unsafeCopy
    case eventAfterTerminal
}

/// Stateful validator for one Harn setup process. The process reader invokes
/// this object from one background queue today; the lock makes that ownership
/// structural if the runner changes later.
final class ConnectorSetupEventStream: @unchecked Sendable {
    static let schema = "harn.connector_setup.event.v1"
    private static let maximumEnvelopeBytes = 64 * 1024
    private static let maximumCopyBytes = 2 * 1024

    private let expectedConnector: String
    private let lock = NSLock()
    private var lastSequence = 0
    private var reachedTerminalEvent = false

    init(expectedConnector: String) {
        self.expectedConnector = expectedConnector
    }

    func accept(line: String) -> Result<HarnConnectorSetupEvent, ConnectorSetupEventStreamError> {
        guard line.utf8.count <= Self.maximumEnvelopeBytes else {
            return .failure(.oversizedEnvelope)
        }
        let event: HarnConnectorSetupEvent
        do {
            event = try HarnJsonEnvelopeDecoder.decode(HarnConnectorSetupEvent.self, from: line)
        } catch {
            return .failure(.malformedEnvelope)
        }
        guard event.schema == Self.schema else { return .failure(.wrongSchema) }
        guard event.connector == expectedConnector else { return .failure(.wrongConnector) }
        guard event.message.utf8.count <= Self.maximumCopyBytes,
              (event.recovery?.utf8.count ?? 0) <= Self.maximumCopyBytes
        else {
            return .failure(.oversizedCopy)
        }
        guard Self.isSafeProductCopy(event.message),
              event.recovery.map(Self.isSafeProductCopy) ?? true
        else {
            return .failure(.unsafeCopy)
        }
        guard !event.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.invalidTerminalEvent)
        }
        guard Self.hasValidLifecycleFields(event) else {
            return .failure(.invalidTerminalEvent)
        }

        return lock.withLock {
            guard !reachedTerminalEvent else { return .failure(.eventAfterTerminal) }
            guard event.sequence > 0, event.sequence > lastSequence else {
                return .failure(.invalidSequence)
            }
            lastSequence = event.sequence
            if event.status != .inProgress {
                reachedTerminalEvent = true
            }
            return .success(event)
        }
    }

    var hasTerminalEvent: Bool {
        lock.withLock { reachedTerminalEvent }
    }

    private static func hasValidLifecycleFields(_ event: HarnConnectorSetupEvent) -> Bool {
        switch event.status {
        case .inProgress:
            return event.stage != .ready && event.errorCode == nil && event.recovery == nil
        case .succeeded:
            return event.stage == .ready && event.errorCode == nil && event.recovery == nil
        case .failed, .cancelled, .timedOut:
            return event.errorCode != nil
                && !(event.recovery?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }
    }

    private static func isSafeProductCopy(_ value: String) -> Bool {
        value.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }
}

final class ConnectorSetupStreamResult: @unchecked Sendable {
    private let lock = NSLock()
    private var terminalEvent: HarnConnectorSetupEvent?
    private var protocolViolation = false

    func record(_ result: Result<HarnConnectorSetupEvent, ConnectorSetupEventStreamError>) {
        lock.withLock {
            switch result {
            case let .success(event) where event.status != .inProgress:
                terminalEvent = event
            case .success:
                break
            case .failure:
                protocolViolation = true
            }
        }
    }

    var snapshot: (terminalEvent: HarnConnectorSetupEvent?, protocolViolation: Bool) {
        lock.withLock { (terminalEvent, protocolViolation) }
    }
}

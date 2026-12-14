//
//  AgentContextProjectionLogTests.swift
//  BurinCoreTests
//

import Foundation
import XCTest
@testable import BurinCore

final class AgentContextProjectionLogTests: XCTestCase {

    func testConcurrentAppendsUseMonotonicEventIDs() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentContextProjectionLogTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        typealias Mutation = AgentContextValueMutation<Int>
        let log = AgentContextProjectionLog<Mutation>(
            root: root,
            sessionID: "agent/context session",
            kind: .custom("TestEvent"),
            tags: ["test"]
        )
        let errors = MutexBox<[Error]>(initialState: [])

        DispatchQueue.concurrentPerform(iterations: 32) { index in
            do {
                _ = try log.append(.replace(index))
            } catch {
                errors.withLock { $0.append(error) }
            }
        }

        let appendErrors = errors.withLock { $0 }
        XCTAssertTrue(appendErrors.isEmpty, "append errors: \(appendErrors)")
        let events = log.readEvents()
        XCTAssertEqual(events.count, 32)
        XCTAssertEqual(events.map(\.eventID), Array(1...32).map(UInt64.init))
        XCTAssertEqual(events.dropFirst().map(\.parentEventID), Array(1...31).map { Optional(UInt64($0)) })
        XCTAssertEqual(Set(events.map(\.recordHash)).count, 32)
        XCTAssertEqual(log.eventsFileURL.lastPathComponent, "agent-context-session.jsonl")
    }

    /// Proves the Swift `record_hash` is byte-identical to harn v0.9.16's
    /// `std/session-store`. The golden hashes below were produced by appending
    /// the equivalent events with the pinned `harn` binary:
    ///
    ///     session_store_append(
    ///       "burin.agent_context.memories.project",
    ///       {operation: "upsert", record: {id: "m1", pinned: true, scope: "project",
    ///          status: "accepted", tags: ["a", "b"],
    ///          text: "Keep memories compact / tidy",
    ///          updatedAt: "2026-07-05T00:00:00Z"}},
    ///       {root, kind_type: "AgentMemory"})           // -> E1_HASH
    ///     session_store_append(.., {operation: "delete", id: "m1"}, ..)  // -> E2_HASH
    ///
    /// The hash is `"sha256:" + sha256(json_stringify({session_id, event_id,
    /// payload, prev_hash}))` — note the forward slash in the text stays
    /// unescaped and `kind` is NOT part of the hash.
    func testRecordHashIsByteIdenticalToHarnSessionStore() throws {
        struct Record: Codable, Sendable {
            let id: String
            let pinned: Bool
            let scope: String
            let status: String
            let tags: [String]
            let text: String
            let updatedAt: String
        }
        typealias Mutation = AgentContextCollectionMutation<Record>

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("HarnSessionHashParity-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let log = AgentContextProjectionLog<Mutation>(
            root: root,
            sessionID: "burin.agent_context.memories.project",
            kind: .custom("AgentMemory"),
            actor: "burin-core",
            tags: ["agent_context", "memory", "project"]
        )

        let record = Record(
            id: "m1",
            pinned: true,
            scope: "project",
            status: "accepted",
            tags: ["a", "b"],
            text: "Keep memories compact / tidy",
            updatedAt: "2026-07-05T00:00:00Z"
        )
        let first = try log.append(.upsert(record))
        XCTAssertNil(first.prevHash)
        XCTAssertEqual(
            first.recordHash,
            "sha256:d4a440667fb162a4c28289450b37d7f7094a65ba6b471721cf2e13ad9c8119fb",
            "Swift record_hash must byte-match harn v0.9.16 std/session-store for the same upsert event"
        )

        let second = try log.append(.delete(id: "m1"))
        XCTAssertEqual(second.prevHash, first.recordHash)
        XCTAssertEqual(
            second.recordHash,
            "sha256:234ca0eb58ecb163bfc44615820a77c89f0155bf8cad20be1127b8b861863a9c",
            "Swift record_hash must byte-match harn for a chained delete event (prev_hash folded in)"
        )
    }

    func testReadPayloadsPreservesMixedISO8601DatesAndSkipsMalformedRecords() throws {
        struct Payload: Codable, Sendable {
            var lastInjectedAt: Date
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentContextProjectionLogTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        typealias Mutation = AgentContextValueMutation<Payload>
        let log = AgentContextProjectionLog<Mutation>(
            root: root,
            sessionID: "fractional-date",
            kind: .custom("TestEvent")
        )
        try FileManager.default.createDirectory(
            at: log.eventsFileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let line = [
            #"{"actor":"harn","event_id":1,"headers":{},"#,
            #""kind":{"kind":"custom","type":"TestEvent"},"parent_event_id":null,"#,
            #""payload":{"operation":"replace","value":{"lastInjectedAt":"2026-06-27T20:08:05.492Z"}},"#,
            #""prev_hash":null,"record_hash":"sha256:test","session_id":"fractional-date","#,
            #""tags":[],"tenant_id":null,"ts":"2026-06-27T20:08:05.492Z","ts_ms":1782590885492}"#
        ].joined()
        let timestamps = [
            "2026-06-27T20:08:05.492Z",
            "2026-06-27T20:08:05Z",
            "invalid-date",
            "2026-06-27T13:08:05.492-07:00",
            "2026-06-27T13:08:05-07:00",
            "invalid-final-date"
        ]
        let lines = timestamps.map { timestamp in
            line.replacingOccurrences(of: "2026-06-27T20:08:05.492Z", with: timestamp)
        }
        try (lines.joined(separator: "\n") + "\n")
            .write(to: log.eventsFileURL, atomically: true, encoding: .utf8)

        let payloads = log.readPayloads()
        XCTAssertEqual(payloads.count, 4)
        let expected: [TimeInterval] = [1782590885.492, 1782590885, 1782590885.492, 1782590885]
        for (payload, timestamp) in zip(payloads, expected) {
            let value = try XCTUnwrap(payload.value)
            XCTAssertEqual(value.lastInjectedAt.timeIntervalSince1970, timestamp, accuracy: 0.001)
        }
        let lastPayload = try XCTUnwrap(log.readLastPayload()?.value)
        XCTAssertEqual(lastPayload.lastInjectedAt.timeIntervalSince1970, 1782590885, accuracy: 0.001)
    }
}

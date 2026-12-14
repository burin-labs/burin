//
//  HookReminderEnvelopeTests.swift
//  BurinCoreTests
//
//  Covers hook stdout parsed into typed `ReminderSpec` envelopes for
//  Harn `system_reminder` injection (harn#1816).
//

import XCTest
@testable import BurinCore

final class HookReminderEnvelopeTests: XCTestCase {

    /// Plain-text stdout (`echo "..."`) is the legacy hook shape. The
    /// cutover keeps these working: a single non-JSON line becomes a
    /// one-turn dev-channel reminder with hook+event tags so renderers can
    /// group it without forcing a rewrite of every existing hook command.
    func testPlainTextStdoutBecomesSingleDevChannelReminder() {
        let engine = HooksEngine()
        let reminders = engine.parseHookStdoutReminders(
            stdout: "extra guidance",
            event: .userPromptSubmit,
            hookCommand: "echo extra guidance"
        )
        XCTAssertEqual(reminders.count, 1)
        XCTAssertEqual(reminders[0].body, "extra guidance")
        XCTAssertEqual(reminders[0].roleHint, .developer)
        XCTAssertEqual(reminders[0].ttlTurns, 1)
        XCTAssertEqual(reminders[0].propagate, .session)
        XCTAssertTrue(reminders[0].tags.contains("hook"))
        XCTAssertTrue(reminders[0].tags.contains("UserPromptSubmit"))
    }

    /// Canonical envelope: a JSON object with `reminders: [...]` carries
    /// full lifecycle metadata. Authors opting into this shape unlock TTL,
    /// dedupe, propagation, and `preserve_on_compact`.
    func testJSONEnvelopeYieldsTypedReminderSpecs() throws {
        let envelope = """
        {
          "reminders": [
            {
              "body": "Unsaved secrets in .env",
              "tags": ["secrets", "danger"],
              "dedupe_key": "edit/secrets",
              "ttl_turns": 3,
              "preserve_on_compact": true,
              "propagate": "all",
              "role_hint": "system"
            }
          ]
        }
        """
        let engine = HooksEngine()
        let reminders = engine.parseHookStdoutReminders(
            stdout: envelope,
            event: .preToolUse,
            hookCommand: "/usr/local/bin/secrets-guard"
        )
        XCTAssertEqual(reminders.count, 1)
        let spec = try XCTUnwrap(reminders.first)
        XCTAssertEqual(spec.body, "Unsaved secrets in .env")
        XCTAssertEqual(spec.tags, ["secrets", "danger"])
        XCTAssertEqual(spec.dedupeKey, "edit/secrets")
        XCTAssertEqual(spec.ttlTurns, 3)
        XCTAssertTrue(spec.preserveOnCompact)
        XCTAssertEqual(spec.propagate, .all)
        XCTAssertEqual(spec.roleHint, .system)
    }

    /// Multi-entry envelopes preserve order so hook authors get a
    /// predictable lane sequence in the transcript.
    func testJSONEnvelopeMultipleEntriesPreserveOrder() {
        let envelope = """
        {
          "reminders": [
            {"body": "first", "role_hint": "system"},
            {"body": "second", "role_hint": "developer"}
          ]
        }
        """
        let engine = HooksEngine()
        let reminders = engine.parseHookStdoutReminders(
            stdout: envelope,
            event: .stop,
            hookCommand: "stop-checker"
        )
        XCTAssertEqual(reminders.map(\.body), ["first", "second"])
        XCTAssertEqual(reminders.map(\.roleHint), [.system, .developer])
    }

    /// The canonical envelope may intentionally emit zero reminders.
    func testJSONEnvelopeAcceptsEmptyReminderArray() {
        let engine = HooksEngine()
        XCTAssertTrue(engine.parseHookStdoutReminders(
            stdout: "{\"reminders\":[]}",
            event: .userPromptSubmit,
            hookCommand: "noop-json"
        ).isEmpty)
    }

    /// Empty stdout (whitespace only) emits nothing. Hook authors who
    /// want a no-op just exit 0 with nothing on stdout.
    func testEmptyStdoutEmitsNoReminders() {
        let engine = HooksEngine()
        XCTAssertTrue(engine.parseHookStdoutReminders(
            stdout: "   \n  \n",
            event: .sessionStart,
            hookCommand: "noop"
        ).isEmpty)
    }
}

//
//  QuickSteerSheetTests.swift
//  BurinAppTests
//
//  Vocabulary acceptance for the quick-steer sheet (#6632): every control says
//  what will happen to the message, and no wire-level slot names survive into
//  the sheet.
//

import BurinCore
import SwiftUI
import ViewInspector
import XCTest
@testable import BurinApp

@MainActor
final class QuickSteerSheetTests: XCTestCase {
    private func sheet(
        modes: [ReminderDeliveryMode] = ReminderDeliveryMode.allCases
    ) -> QuickSteerSheet {
        QuickSteerSheet(
            availableModes: modes,
            onCancel: {},
            onSubmit: { _, _ in }
        )
    }

    private func texts(in view: some View) throws -> [String] {
        try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
    }

    /// The exact strings the reporter's screenshot showed. "Dedupe key" and
    /// "TTL" are wire slots on `ReminderSpec`, not questions a user can answer.
    func testNoImplementationVocabularySurvivesInTheSheet() throws {
        let rendered = try texts(in: sheet()).joined(separator: "\n")
        for jargon in ["Dedupe", "dedupe", "TTL", "ttl", "Interrupt", "Audit only", "audit_only", "interrupt_immediate", "finish_step"] {
            XCTAssertFalse(
                rendered.contains(jargon),
                "\(jargon) still reaches the sheet:\n\(rendered)"
            )
        }
    }

    /// Each mode has to say what the agent will *do* with the message, which is
    /// exactly what the three bare segment labels did not.
    func testEveryDeliveryModeExplainsWhatHappensToTheMessage() {
        for mode in ReminderDeliveryMode.allCases {
            let presentation = mode.presentation
            XCTAssertFalse(presentation.label.isEmpty, "\(mode) has no label")
            XCTAssertFalse(presentation.detail.isEmpty, "\(mode) has no explanation")
            XCTAssertTrue(
                presentation.detail.hasSuffix("."),
                "\(mode) explanation should read as a sentence: \(presentation.detail)"
            )
            XCTAssertFalse(
                presentation.label.contains("_"),
                "\(mode) label leaked the wire value: \(presentation.label)"
            )
        }
    }

    /// A note the agent will never read is saved, not sent.
    func testNeverDeliveredNotesAreSaved() {
        let audit = ReminderDeliveryMode.auditOnly.presentation
        XCTAssertEqual(audit.submitTitle, L10n.Steering.saveNote)

        for mode in [ReminderDeliveryMode.interruptImmediate, .finishStep] {
            XCTAssertEqual(mode.presentation.submitTitle, L10n.Steering.send)
        }
    }

    func testSheetRendersTheDeliveryQuestionAndTheSelectedExplanation() throws {
        let rendered = try texts(in: sheet())
        XCTAssertTrue(rendered.contains(L10n.Steering.title), "missing title: \(rendered)")
        XCTAssertTrue(rendered.contains(L10n.Steering.messagePrompt), "missing message prompt: \(rendered)")
        XCTAssertTrue(rendered.contains(L10n.Steering.deliveryHeading), "missing delivery heading: \(rendered)")
        // Default selection is "right away", so its explanation is on screen.
        XCTAssertTrue(
            rendered.contains(ReminderDeliveryMode.interruptImmediate.presentation.detail),
            "missing selected-mode explanation: \(rendered)"
        )
    }

    /// Expiry copy counts turns in words, not a `ttlTurns` integer.
    func testExpiryCopyIsPluralizedInPlainWords() {
        XCTAssertEqual(L10n.Steering.expiresAfter(1), "after one turn")
        XCTAssertEqual(L10n.Steering.expiresAfter(3), "after 3 turns")
        XCTAssertEqual(L10n.Steering.expiresAfterTurns(1), "expires after one turn")
        XCTAssertEqual(L10n.Steering.expiresAfterTurns(2), "expires after 2 turns")
    }
}

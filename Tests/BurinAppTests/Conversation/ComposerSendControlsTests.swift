//
//  ComposerSendControlsTests.swift
//  BurinAppTests
//
//  Follow-up to #6632/#6611: the reporter read the send arrow as oversized
//  and off-centre.
//

import SwiftUI
import ViewInspector
import XCTest
@testable import BurinApp
import BurinCore

@MainActor
final class ComposerSendControlsTests: XCTestCase {
    private func controls(
        isProcessing: Bool = false,
        canSend: Bool = true,
        canSteerActiveRun: Bool = true
    ) -> ComposerSendControls {
        ComposerSendControls(
            isProcessing: isProcessing,
            canSend: canSend,
            canSteerActiveRun: canSteerActiveRun,
            submitHint: "return",
            sendAccentColor: .accentColor,
            onSend: {},
            onStop: {}
        )
    }

    func testLocalRunShowsSeparateGuidanceAndStopActions() throws {
        var sent = 0
        var stopped = 0
        let view = ComposerSendControls(
            isProcessing: true,
            canSend: true,
            canSteerActiveRun: true,
            submitHint: "return",
            sendAccentColor: .accentColor,
            onSend: { sent += 1 },
            onStop: { stopped += 1 }
        )
        let buttons = try view.inspect().findAll(ViewType.Button.self)
        let guidance = try XCTUnwrap(buttons.first {
            (try? $0.accessibilityLabel().string()) == L10n.Steering.sendGuidance
        })
        let stop = try XCTUnwrap(buttons.first {
            (try? $0.accessibilityLabel().string()) == L10n.LLMPanelExt.stopGeneration
        })

        try guidance.tap()
        try stop.tap()

        XCTAssertEqual(sent, 1)
        XCTAssertEqual(stopped, 1)
        XCTAssertFalse(stop.isDisabled())
    }

    func testEmptyDraftKeepsStopEnabledWithoutShowingSendGuidance() throws {
        let view = controls(isProcessing: true, canSend: false, canSteerActiveRun: true)
        let buttons = try view.inspect().findAll(ViewType.Button.self)

        XCTAssertEqual(buttons.count, 1, "an empty draft must not expose a send action")
        XCTAssertEqual(
            try buttons[0].accessibilityLabel().string(),
            L10n.LLMPanelExt.stopGeneration
        )
        XCTAssertFalse(buttons[0].isDisabled(), "Stop must remain enabled without a draft")
    }

    func testUnsteerableRunDoesNotOfferGuidance() throws {
        let view = controls(isProcessing: true, canSend: true, canSteerActiveRun: false)
        let buttons = try view.inspect().findAll(ViewType.Button.self)

        XCTAssertEqual(buttons.count, 1, "a run that cannot be steered offers only stop")
        XCTAssertEqual(
            try buttons[0].accessibilityLabel().string(),
            L10n.LLMPanelExt.stopGeneration
        )
    }

    func testIdleSendInvokesSendAction() throws {
        var sent = 0
        let view = ComposerSendControls(
            isProcessing: false,
            canSend: true,
            canSteerActiveRun: false,
            submitHint: "return",
            sendAccentColor: .accentColor,
            onSend: { sent += 1 },
            onStop: {}
        )

        try view.inspect().find(ViewType.Button.self).tap()

        XCTAssertEqual(sent, 1)
    }

    /// The "much larger" half of the report. Send used to be `iconPrimary`
    /// (22pt) beside a 13pt field; every control in the
    /// cluster now shares one size, and it is not the outsized one.
    func testEveryControlSharesOneGlyphSizeAndItIsNotIconPrimary() {
        XCTAssertEqual(ComposerSendControls.glyphSize, BurinFontSize.iconAction)
        XCTAssertNotEqual(ComposerSendControls.glyphSize, BurinFontSize.iconPrimary)
        XCTAssertLessThan(ComposerSendControls.glyphSize, BurinFontSize.iconPrimary)
    }

    /// Equal square boxes are what let the row bottom-align the controls against
    /// one line of text instead of letting the tallest glyph hang above it.
    func testControlBoxIsSquareAndCloseToOneLineOfComposerText() {
        XCTAssertGreaterThanOrEqual(ComposerSendControls.controlSide, ComposerSendControls.glyphSize)
        // A 13pt field line is ~16-17pt tall; a control box far above that is
        // what produced the visible vertical offset.
        XCTAssertLessThanOrEqual(ComposerSendControls.controlSide, BurinFontSize.iconPrimary)
    }
}

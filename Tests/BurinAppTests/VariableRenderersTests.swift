//
//  VariableRenderersTests.swift
//  BurinAppTests
//

import XCTest
import LSPClient
@testable import BurinApp

final class VariableRenderersTests: XCTestCase {
    func testMessagesMatcherPreferredOverSyntheticDict() {
        let messages = DAPVariable(
            name: "transcript",
            value: "[{\"role\": \"user\", \"content\": \"hi\"}]",
            type: "List",
            variablesReference: 42
        )
        let renderer = VariableRendererRegistry.shared.first(matching: messages)
        XCTAssertNotNil(renderer)
        XCTAssertTrue(renderer is MessagesRenderer)
    }

    func testToolCallMatchedByTypeName() {
        let tool = DAPVariable(
            name: "call",
            value: "{\"tool_name\": \"search\", \"duration_ms\": 120}",
            type: "ToolCall",
            variablesReference: 7
        )
        let renderer = VariableRendererRegistry.shared.first(matching: tool)
        XCTAssertTrue(renderer is ToolCallRenderer)
    }

    func testPlanMatchedByStepsShape() {
        let plan = DAPVariable(
            name: "p",
            value: "{\"steps\": [{\"description\": \"A\"}, {\"description\": \"B\"}]}",
            type: "Dict",
            variablesReference: 3
        )
        let renderer = VariableRendererRegistry.shared.first(matching: plan)
        XCTAssertTrue(renderer is PlanRenderer)
    }

    func testUnrecognizedVariableGetsNoRenderer() {
        let plain = DAPVariable(
            name: "x",
            value: "42",
            type: "int",
            variablesReference: 0
        )
        XCTAssertNil(VariableRendererRegistry.shared.first(matching: plain))
    }

    func testMatchPriorityMessagesBeforeToolCall() {
        // A payload that contains both "role" and "tool_name" should
        // pick the first registered match (MessagesRenderer); this is
        // the documented registry behavior.
        let hybrid = DAPVariable(
            name: "hybrid",
            value: "[{\"role\": \"tool\", \"content\": \"...\", \"tool_name\": \"x\"}]",
            type: "List",
            variablesReference: 1
        )
        let renderer = VariableRendererRegistry.shared.first(matching: hybrid)
        XCTAssertTrue(renderer is MessagesRenderer, "first-match-wins preserves registry order")
    }
}

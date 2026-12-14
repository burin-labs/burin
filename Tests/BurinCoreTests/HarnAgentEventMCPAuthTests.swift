//
//  HarnAgentEventMCPAuthTests.swift
//  BurinCoreTests
//

import XCTest
@testable import BurinCore

final class HarnAgentEventMCPAuthTests: XCTestCase {
    func testHarnAgentEventParsesMCPAuthRequiredPayload() {
        let payload = ACPValue.object([
            "kind": .string("mcp_auth_required"),
            "sessionId": .string("s1"),
            "server": .string("linear"),
            "resource": .string("https://mcp.linear.app/mcp"),
            "scope": .string("read write")
        ])
        guard let event = HarnAgentEventParams(payload) else {
            return XCTFail("expected to parse mcp_auth_required event")
        }
        XCTAssertEqual(event.kind, .mcpAuthRequired)
        XCTAssertEqual(event.displayTitle, "MCP authorization required")
        XCTAssertNil(event.bannerMessage)
        guard let auth = event.mcpAuthRequired else {
            return XCTFail("missing MCP auth payload")
        }
        XCTAssertEqual(auth.server, "linear")
        XCTAssertEqual(auth.resource, "https://mcp.linear.app/mcp")
        XCTAssertEqual(auth.scope, "read write")
    }

    func testHarnAgentEventParsesMCPCatalogChangedPayload() {
        let payload = ACPValue.object([
            "kind": .string("mcp_catalog_changed"),
            "sessionId": .string("s1"),
            "server": .string("linear"),
            "reason": .string("list_changed")
        ])
        guard let event = HarnAgentEventParams(payload) else {
            return XCTFail("expected to parse mcp_catalog_changed event")
        }
        XCTAssertEqual(event.kind, .mcpCatalogChanged)
        XCTAssertEqual(event.displayTitle, "MCP catalog changed")
        // Catalog-changed is a live refresh cue, not a banner-worthy alert.
        XCTAssertNil(event.bannerMessage)
        guard case .mcpCatalogChanged(let change) = event.payload else {
            return XCTFail("expected MCP catalog change payload")
        }
        XCTAssertEqual(change.server, "linear")
        XCTAssertEqual(change.reason, "list_changed")
    }

    func testHarnAgentEventParsesServerlessMCPCatalogChangedPayload() {
        let payload = ACPValue.object([
            "kind": .string("mcp_catalog_changed"),
            "sessionId": .string("s1"),
            "server": .null,
            "reason": .string("list_changed")
        ])
        guard let event = HarnAgentEventParams(payload) else {
            return XCTFail("expected to parse serverless mcp_catalog_changed event")
        }
        guard case .mcpCatalogChanged(let change) = event.payload else {
            return XCTFail("expected serverless MCP catalog change payload")
        }
        XCTAssertNil(change.server)
        XCTAssertEqual(change.reason, "list_changed")
    }
}

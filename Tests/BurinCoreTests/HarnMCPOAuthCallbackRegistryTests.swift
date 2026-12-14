//
//  HarnMCPOAuthCallbackRegistryTests.swift
//  BurinCoreTests
//

import XCTest
@testable import BurinCore

final class HarnMCPOAuthCallbackRegistryTests: XCTestCase {
    func testCallbackRegistryCompletesRegisteredStateOnce() async throws {
        let registry = HarnMCPOAuthCallbackRegistry.shared
        let state = "state-\(UUID().uuidString)"
        let redirect = try XCTUnwrap(URL(string: "burin://mcp/oauth?code=abc&state=\(state)"))
        let capturedRedirect = MutexBox<String?>(initialState: nil)

        await registry.register(state: state) { redirectURL in
            capturedRedirect.withLock { $0 = redirectURL }
            return HarnMCPOAuthCallbackCompletion(
                state: state,
                server: "linear",
                resource: "https://mcp.linear.app/mcp",
                expiresAt: Date(timeIntervalSince1970: 1_800_000_000)
            )
        }

        let outcome = await registry.complete(redirectURL: redirect)
        guard case .completed(let completion) = outcome else {
            return XCTFail("expected registered callback to complete, got \(outcome)")
        }
        XCTAssertEqual(completion.state, state)
        XCTAssertEqual(completion.server, "linear")
        XCTAssertEqual(completion.resource, "https://mcp.linear.app/mcp")
        XCTAssertEqual(completion.expiresAt, Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(capturedRedirect.withLock { $0 }, redirect.absoluteString)

        let secondOutcome = await registry.complete(redirectURL: redirect)
        XCTAssertEqual(secondOutcome, .notHandled)
    }

    func testCallbackRegistryIgnoresUnknownState() async throws {
        let redirect = try XCTUnwrap(URL(string: "burin://mcp/oauth?code=abc&state=missing"))

        let outcome = await HarnMCPOAuthCallbackRegistry.shared.complete(redirectURL: redirect)

        XCTAssertEqual(outcome, .notHandled)
    }

    func testCallbackRegistryRequiresStateParameter() throws {
        let redirect = try XCTUnwrap(URL(string: "burin://mcp/oauth?code=abc"))

        XCTAssertNil(HarnMCPOAuthCallbackRegistry.state(from: redirect))
    }

    func testCallbackRegistryOnlyAcceptsMCPOAuthRedirects() throws {
        let redirect = try XCTUnwrap(URL(string: "burin://session/abc?state=state-1"))

        XCTAssertNil(HarnMCPOAuthCallbackRegistry.state(from: redirect))
    }
}

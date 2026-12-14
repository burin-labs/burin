//
//  LocalAgentSessionLocatorTrustGateTests.swift
//  BurinAppTests
//
//  F4: a burin:// session locator that carries a remote `server=` and/or
//  a `token=` parameter must require explicit user confirmation before
//  the attach window adopts it.
//

import XCTest
@testable import BurinApp
@testable import BurinCore

final class LocalAgentSessionLocatorTrustGateTests: XCTestCase {

    // MARK: - Loopback detection

    func testLoopbackHostnamesAreDetected() {
        XCTAssertTrue(LocalAgentSessionLocatorTrustGate.isLoopbackHost("localhost"))
        XCTAssertTrue(LocalAgentSessionLocatorTrustGate.isLoopbackHost("127.0.0.1"))
        XCTAssertTrue(LocalAgentSessionLocatorTrustGate.isLoopbackHost("127.5.5.5"))
        XCTAssertTrue(LocalAgentSessionLocatorTrustGate.isLoopbackHost("::1"))
        XCTAssertFalse(LocalAgentSessionLocatorTrustGate.isLoopbackHost("example.com"))
        XCTAssertFalse(LocalAgentSessionLocatorTrustGate.isLoopbackHost("10.0.0.1"))
        XCTAssertFalse(LocalAgentSessionLocatorTrustGate.isLoopbackHost(nil))
        XCTAssertFalse(LocalAgentSessionLocatorTrustGate.isLoopbackHost(""))
    }

    // MARK: - requiresConfirmation

    func testNoServerNoTokenSkipsConfirmation() {
        let locator = LocalAgentSessionLocator(sessionID: "sess-1")
        XCTAssertFalse(LocalAgentSessionLocatorTrustGate.requiresConfirmation(locator))
    }

    func testLoopbackServerNoTokenSkipsConfirmation() {
        let locator = LocalAgentSessionLocator(
            sessionID: "sess-1",
            serverURL: URL(string: "http://127.0.0.1:8787"),
            apiKey: nil
        )
        XCTAssertFalse(LocalAgentSessionLocatorTrustGate.requiresConfirmation(locator))
    }

    func testRemoteServerTriggersConfirmation() {
        let locator = LocalAgentSessionLocator(
            sessionID: "sess-1",
            serverURL: URL(string: "https://attacker.example.com:9000"),
            apiKey: nil
        )
        XCTAssertTrue(LocalAgentSessionLocatorTrustGate.requiresConfirmation(locator))
    }

    func testAnyTokenTriggersConfirmationEvenOnLoopback() {
        // F4 invariant: a bearer-token handoff is always worth a confirmation,
        // even if the server is loopback. The token tells the host to use
        // those credentials on behalf of the user.
        let locator = LocalAgentSessionLocator(
            sessionID: "sess-1",
            serverURL: URL(string: "http://127.0.0.1:8787"),
            apiKey: "stolen-or-attacker-supplied-token"
        )
        XCTAssertTrue(LocalAgentSessionLocatorTrustGate.requiresConfirmation(locator))
    }

    func testRemoteServerWithTokenTriggersConfirmation() {
        let locator = LocalAgentSessionLocator(
            sessionID: "sess-1",
            serverURL: URL(string: "https://example.com"),
            apiKey: "abc"
        )
        XCTAssertTrue(LocalAgentSessionLocatorTrustGate.requiresConfirmation(locator))
    }
}

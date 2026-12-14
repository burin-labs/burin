//
//  AuthorChainTests.swift
//  BurinCoreTests
//

@testable import BurinCore
import XCTest

final class AuthorChainTests: XCTestCase {
    private let human = AuthorPrincipal(
        subject: "user:riley",
        name: "Alex Example",
        email: "riley@example.com",
        login: "alex-example",
        isHuman: true
    )
    private let agent = AuthorPrincipal(
        subject: "agent:burin",
        name: "Burin Agent",
        email: "agent@burincode.com",
        login: "burin-agent[bot]",
        isHuman: false
    )

    func testUnassistedChainHasNoAct() {
        let chain = AuthorChain(human: human)
        XCTAssertFalse(chain.isDelegated)
        let object = chain.chainObject
        XCTAssertEqual(object["sub"] as? String, "user:riley")
        XCTAssertNil(object["act"])
    }

    func testSingleAgentNestsUnderHuman() {
        let chain = AuthorChain(human: human, agents: [agent])
        XCTAssertTrue(chain.isDelegated)
        let object = chain.chainObject
        XCTAssertEqual(object["sub"] as? String, "user:riley")
        let act = object["act"] as? [String: Any]
        XCTAssertEqual(act?["sub"] as? String, "agent:burin")
        XCTAssertNil(act?["act"])
    }

    func testMultipleAgentsNestCurrentOutermost() {
        let merge = AuthorPrincipal(
            subject: "agent:merge-captain", name: "Merge Captain",
            email: "mc@bots.example", isHuman: false
        )
        // Current actor first: merge-captain acted most recently, on
        // behalf of the burin agent, on behalf of the human.
        let chain = AuthorChain(human: human, agents: [merge, agent])
        let object = chain.chainObject
        XCTAssertEqual(object["sub"] as? String, "user:riley")
        let outer = object["act"] as? [String: Any]
        XCTAssertEqual(outer?["sub"] as? String, "agent:merge-captain")
        let inner = outer?["act"] as? [String: Any]
        XCTAssertEqual(inner?["sub"] as? String, "agent:burin")
        XCTAssertNil(inner?["act"])
    }

    func testIdentitiesObjectCarriesProfiles() {
        let chain = AuthorChain(human: human, agents: [agent])
        let identities = chain.identitiesObject
        let humanProfile = identities["user:riley"] as? [String: Any]
        XCTAssertEqual(humanProfile?["name"] as? String, "Alex Example")
        XCTAssertEqual(humanProfile?["email"] as? String, "riley@example.com")
        XCTAssertEqual(humanProfile?["github"] as? String, "alex-example")
        XCTAssertEqual(humanProfile?["human"] as? Bool, true)

        let agentProfile = identities["agent:burin"] as? [String: Any]
        XCTAssertEqual(agentProfile?["human"] as? Bool, false)
        XCTAssertEqual(agentProfile?["github"] as? String, "burin-agent[bot]")
    }

    func testProfileOmitsEmptyLogin() {
        let principal = AuthorPrincipal(
            subject: "user:anon", name: "Anon", email: "anon@example.com", isHuman: true
        )
        XCTAssertNil(principal.disclosureProfile["github"])
    }

    func testPrincipalsOrderCurrentFirst() {
        let chain = AuthorChain(human: human, agents: [agent])
        XCTAssertEqual(chain.principals.map(\.subject), ["agent:burin", "user:riley"])
    }
}

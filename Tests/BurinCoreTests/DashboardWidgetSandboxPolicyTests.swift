import XCTest
@testable import BurinCore

final class DashboardWidgetSandboxPolicyTests: XCTestCase {
    func testContentSecurityPolicyLocksDownByDefault() {
        let manifest = makeManifest(networkPolicy: .denyAll)
        let csp = DashboardWidgetSandboxPolicy.contentSecurityPolicy(for: manifest)
        XCTAssertTrue(csp.contains("default-src 'none'"))
        XCTAssertTrue(csp.contains("connect-src 'none'"))
        XCTAssertTrue(csp.contains("frame-src 'none'"))
        XCTAssertTrue(csp.contains("object-src 'none'"))
        XCTAssertTrue(csp.contains("form-action 'none'"))
        XCTAssertTrue(csp.contains("base-uri 'none'"))
    }

    func testContentSecurityPolicyExposesAllowedHosts() {
        let manifest = makeManifest(networkPolicy: DashboardWidgetNetworkPolicy(
            allowedHosts: ["api.example.com", "telemetry.example.com"],
            allowDataURIs: true
        ))
        let csp = DashboardWidgetSandboxPolicy.contentSecurityPolicy(for: manifest)
        XCTAssertTrue(csp.contains("connect-src https://api.example.com https://telemetry.example.com data:"))
    }

    func testContentRuleListBlocksAllByDefault() throws {
        let manifest = makeManifest()
        let json = try DashboardWidgetSandboxPolicy.contentRuleListJSON(for: manifest)
        let rules = try parseRules(json)
        XCTAssertTrue(rules.contains { rule in
            (rule["action"] as? [String: Any])?["type"] as? String == "block"
                && (rule["trigger"] as? [String: Any])?["url-filter"] as? String == ".*"
        })
        XCTAssertTrue(rules.contains { rule in
            (rule["trigger"] as? [String: Any])?["url-filter"] as? String == "^data:"
        })
    }

    func testContentRuleListAllowsExplicitHosts() throws {
        let manifest = makeManifest(networkPolicy: DashboardWidgetNetworkPolicy(
            allowedHosts: ["api.example.com"]
        ))
        let json = try DashboardWidgetSandboxPolicy.contentRuleListJSON(for: manifest)
        let rules = try parseRules(json)
        XCTAssertTrue(rules.contains { rule in
            let trigger = rule["trigger"] as? [String: Any] ?? [:]
            let action = rule["action"] as? [String: Any] ?? [:]
            return (action["type"] as? String) == "ignore-previous-rules"
                && (trigger["url-filter"] as? String)?.contains("api\\.example\\.com") == true
        })
    }

    func testWrappedInlineHTMLInjectsCSPInHead() {
        let manifest = makeManifest()
        let wrapped = DashboardWidgetSandboxPolicy.wrappedInlineHTML(
            for: manifest,
            html: "<html><head><title>x</title></head><body>x</body></html>"
        )
        XCTAssertTrue(wrapped.contains("Content-Security-Policy"))
        XCTAssertTrue(wrapped.contains("default-src 'none'"))
    }

    func testWrappedInlineHTMLWrapsBareFragment() {
        let manifest = makeManifest()
        let wrapped = DashboardWidgetSandboxPolicy.wrappedInlineHTML(
            for: manifest,
            html: "<p>hello</p>"
        )
        XCTAssertTrue(wrapped.contains("<!DOCTYPE html>"))
        XCTAssertTrue(wrapped.contains("Content-Security-Policy"))
        XCTAssertTrue(wrapped.contains("<p>hello</p>"))
    }

    func testResponseDispatchJavaScriptEncodesEnvelope() throws {
        let response = DashboardWidgetBridgeResponse.success(
            id: "id-1",
            result: .object(["echo": .string("pong")])
        )
        let script = try DashboardWidgetSandboxPolicy.responseDispatchJavaScript(response)
        XCTAssertTrue(script.hasPrefix("window.__burinHostResolve("))
        XCTAssertTrue(script.hasSuffix(");"))
        XCTAssertTrue(script.contains("\"id\":\"id-1\""))
    }

    private func parseRules(_ json: String) throws -> [[String: Any]] {
        let data = Data(json.utf8)
        guard let array = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            XCTFail("rule list should be an array")
            return []
        }
        return array
    }

    private func makeManifest(
        networkPolicy: DashboardWidgetNetworkPolicy = .denyAll
    ) -> DashboardWidgetManifest {
        DashboardWidgetManifest(
            widgetID: "demo",
            version: "1.0.0",
            title: "T",
            summary: "S",
            fallback: DashboardWidgetFallback(plainText: "F"),
            provenance: DashboardProvenance(source: .agent),
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            source: .inlineHTML("<p>hi</p>"),
            networkPolicy: networkPolicy,
            contentHash: "abc"
        )
    }
}

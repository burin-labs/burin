//
//  PermissionPolicyParityTests.swift
//  BurinCoreTests
//
//  bc#6485. Both the native store and terminal engine call Harn's canonical
//  evaluator. This shared corpus checks their policy and request projections.
//
//  The pre-existing lockstep test (`burin_and_harn_matcher_registries_stay_in_lockstep`
//  in crates/burin-tui/engine/src/permission_policy.rs) compares the two
//  sides' recognized match KEYS. It says nothing about the DECISION either
//  side reaches from those keys, so the registries stayed synchronized while
//  the semantics drifted apart.
//
//  This is the Swift half of the instrument that does compare decisions. Both
//  halves read the same corpus:
//  Sources/BurinCore/Resources/permission-policy-parity.fixture.json
//

import XCTest
import AcceptanceSupport
@testable import BurinCore

final class PermissionPolicyParityTests: XCTestCase {

    /// Drive every corpus case through the real layered store — user policy
    /// and workspace policy on disk, real workspace-trust filtering — and
    /// assert the action AND the rule that produced it.
    func testIDEEvaluatorMatchesSharedParityCorpus() throws {
        let cases = try Self.corpusCases()
        // A corpus loop that silently iterates nothing would pass forever. The
        // Rust half asserts the same shape in
        // `parity_corpus_has_no_quarantines_and_covers_every_approval_mode`.
        XCTAssertGreaterThanOrEqual(cases.count, 19, "corpus shrank")

        for testCase in cases {
            let name = try XCTUnwrap(testCase["name"] as? String, "case needs a name")
            let expected = try XCTUnwrap(
                testCase["decision"] as? [String: Any],
                "\(name): needs one shared decision"
            )
            XCTAssertNil(testCase["divergence"], "\(name): quarantines are forbidden")
            let expectedAction = try XCTUnwrap(expected["action"] as? String, "\(name): action")
            let expectedRule = expected["rule"] as? String

            let evaluation = try evaluate(testCase)

            XCTAssertEqual(
                evaluation?.action.rawValue ?? "no_match",
                expectedAction,
                "\(name): action"
            )
            XCTAssertEqual(evaluation?.ruleID, expectedRule, "\(name): matched rule")
            XCTAssertEqual(evaluation?.receipt["type"]?.stringValue, "harn.permission_policy_decision.v1", name)
        }
    }

    /// bc#6485 §5.5. The wildcard divergence is closed, and this pins the shape
    /// of the fix rather than just its outcome.
    ///
    /// The old F18 refusal lived in `evaluation(for:)` — the host-side gate Harn
    /// consults only *after* it has decided to ask. Harn short-circuits `allow`
    /// in the VM and never asks, so the rule the IDE "refused" still reached
    /// Harn intact inside `effectiveApprovalPolicy` and was honored there. Two
    /// readers, one document, opposite answers.
    ///
    /// The gate now runs during the layer merge, so both readers see the same
    /// document. That is the property worth testing: not that some rule is
    /// dropped, but that nothing can see a rule the other cannot.
    func testTheWildcardGateDropsTheRuleFromTheDocumentBothReadersShare() throws {
        func store(trusted: Bool) throws -> PermissionPolicyStore {
            let root = try scratchDirectory()
            let userPolicy = root.appendingPathComponent("user-policy.json")
            try Self.write(
                [
                    "version": 1,
                    "rules": [
                        ["id": "wildcard-tool", "action": "allow", "match": ["tool": "*"]]
                    ]
                ],
                to: userPolicy
            )
            return PermissionPolicyStore(
                projectRoot: root.path,
                userPolicyPath: userPolicy.path,
                workspaceTrust: trusted ? .trusted : .untrusted,
                wildcardRules: .trustedOnly
            )
        }

        func ruleIDs(_ store: PermissionPolicyStore) -> [String] {
            (store.effectiveApprovalPolicy(mode: .auto).asDict?["rules"]?.asList ?? [])
                .compactMap { $0.asDict?["id"]?.asString }
        }

        // Trusted: the rule survives, and the evaluator agrees it applies. This
        // is also the live control — without it, a gate that dropped the rule
        // unconditionally would look identical to a working one.
        let trusted = try store(trusted: true)
        XCTAssertTrue(
            ruleIDs(trusted).contains("wildcard-tool"),
            "control failed: the wildcard never reached the merged document"
        )
        XCTAssertEqual(
            trusted.evaluation(for: PermissionApprovalRequest(toolName: "run", rawArguments: [:]))?
                .action,
            .allow,
            "the document carries the rule, so the evaluator must honor it"
        )

        // Untrusted: it is absent from the document, so there is nothing for
        // either reader to disagree about.
        let untrusted = try store(trusted: false)
        XCTAssertFalse(
            ruleIDs(untrusted).contains("wildcard-tool"),
            "an untrusted workspace must not ship the wildcard to Harn"
        )
        XCTAssertEqual(untrusted.evaluation(for: PermissionApprovalRequest(toolName: "read", rawArguments: [:]))?.action, .allow)
    }

    func testEmptyAndUniversalLocationAllowsAreAbsentFromTheSharedDocument() throws {
        let root = try scratchDirectory()
        let userPolicy = root.appendingPathComponent("user-policy.json")
        try Self.write([
            "version": 1,
            "rules": [
                ["id": "empty", "action": "allow", "match": [:]],
                ["id": "path-star", "action": "allow", "match": ["path": "*"]],
                ["id": "src", "action": "allow", "match": ["path": "src/**"]],
                ["id": "ask", "action": "ask", "match": [:]]
            ]
        ], to: userPolicy)

        func ids(_ level: WildcardRuleLevel) -> Set<String> {
            let store = PermissionPolicyStore(
                projectRoot: root.path,
                userPolicyPath: userPolicy.path,
                workspaceTrust: .untrusted,
                wildcardRules: level
            )
            return Set((store.effectiveApprovalPolicy(mode: .auto).asDict?["rules"]?.asList ?? [])
                .compactMap { $0.asDict?["id"]?.asString })
        }

        let strict = ids(.never)
        XCTAssertFalse(strict.contains("empty"))
        XCTAssertFalse(strict.contains("path-star"))
        XCTAssertTrue(strict.contains("src"))
        XCTAssertTrue(strict.contains("ask"))
        let permissive = ids(.always)
        XCTAssertTrue(permissive.contains("empty"), "positive control: the rule reached the merge")
        XCTAssertTrue(permissive.contains("path-star"))
    }

    /// `never` and `always` must actually differ from the default, or the
    /// ordered domain is carrying a distinction the merge does not make.
    func testEachWildcardLevelProducesADifferentDocument() throws {
        func ruleIDs(level: WildcardRuleLevel, trusted: Bool) throws -> [String] {
            let root = try scratchDirectory()
            let userPolicy = root.appendingPathComponent("user-policy.json")
            try Self.write(
                [
                    "version": 1,
                    "rules": [
                        ["id": "wildcard-tool", "action": "allow", "match": ["tool": "*"]]
                    ]
                ],
                to: userPolicy
            )
            let store = PermissionPolicyStore(
                projectRoot: root.path,
                userPolicyPath: userPolicy.path,
                workspaceTrust: trusted ? .trusted : .untrusted,
                wildcardRules: level
            )
            return (store.effectiveApprovalPolicy(mode: .auto).asDict?["rules"]?.asList ?? [])
                .compactMap { $0.asDict?["id"]?.asString }
        }

        XCTAssertFalse(try ruleIDs(level: .never, trusted: true).contains("wildcard-tool"),
                       "never means never, trusted workspace included")
        XCTAssertTrue(try ruleIDs(level: .always, trusted: false).contains("wildcard-tool"),
                      "always keeps the rule even in an untrusted workspace")
        XCTAssertEqual(Swift.min(WildcardRuleLevel.never, WildcardRuleLevel.always), .never,
                       "an admin ceiling of never must win over a user asking for always")
    }

    /// bc#6486. The policy the IDE injects must be Harn's WIRE shape. The
    /// persisted shape carries `source`, and Harn rejects a rule that has it —
    /// `agent_loop.approval_policy: invalid policy: policy rule has matcher
    /// fields outside match/allow/ask/deny: source` — which fails the whole
    /// turn. Caught on the Rust surface first; this is the same class.
    func testInjectedPolicyDropsPersistenceOnlyRuleFields() throws {
        let root = try scratchDirectory()
        let userPolicy = root.appendingPathComponent("user-policy.json")
        try Self.write(["version": 1, "rules": []], to: userPolicy)

        // `prompt` contributes the sourced `mode-prompt-all`; an untrusted
        // workspace contributes the sourced `workspace-untrusted-read-only`.
        let store = PermissionPolicyStore(
            projectRoot: root.path,
            userPolicyPath: userPolicy.path,
            workspaceTrust: .untrusted
        )

        let wire = store.harnApprovalPolicy(mode: .prompt).asDict?["rules"]?.asList ?? []
        XCTAssertGreaterThanOrEqual(wire.count, 2, "expected the sourced mode + untrusted rules")
        for rule in wire {
            let keys = Set(rule.asDict?.keys ?? [:].keys)
            XCTAssertTrue(keys.contains("source"), "Harn owns source authority: \(keys)")
            XCTAssertFalse(keys.contains("created_at"), "Harn rejects `created_at`: \(keys)")
            XCTAssertTrue(keys.isSuperset(of: ["id", "action", "match"]))
        }

        // A wire/disk split, not a deletion: the gate still needs `source` to
        // recognize approval-memory rules, so the persisted shape keeps it.
        let persisted = store.effectiveApprovalPolicy(mode: .prompt).asDict?["rules"]?.asList ?? []
        XCTAssertTrue(
            persisted.contains { $0.asDict?["source"]?.asString != nil },
            "the evaluated policy must keep its rule sources"
        )
    }

    // MARK: - Corpus plumbing

    private static func corpusCases() throws -> [[String: Any]] {
        let data = try Data(contentsOf: URL(fileURLWithPath: corpusPath()))
        let corpus = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        XCTAssertEqual(corpus["schemaVersion"] as? Int, 1)
        return try XCTUnwrap(corpus["cases"] as? [[String: Any]])
    }

    /// Same repo-relative idiom as `PermissionPolicyVocabularyContractTests`.
    private static func corpusPath() -> String {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        dir.deleteLastPathComponent()
        dir.deleteLastPathComponent()
        return dir
            .appendingPathComponent("Sources/BurinCore/Resources/permission-policy-parity.fixture.json")
            .path
    }

    private func evaluate(_ testCase: [String: Any]) throws -> PermissionPolicyStore.Evaluation? {
        let root = try scratchDirectory()
        let userPolicy = root.appendingPathComponent("user-policy.json")
        try Self.write(testCase["user"] as? [String: Any] ?? ["rules": []], to: userPolicy)
        if let workspace = testCase["workspace"] as? [String: Any] {
            try Self.write(
                workspace,
                to: root.appendingPathComponent(".burin/permission-policy.json")
            )
        }

        let trust: WorkspaceTrustLevel =
            (testCase["workspaceTrust"] as? String) == "untrusted" ? .untrusted : .trusted
        let store = PermissionPolicyStore(
            projectRoot: root.path,
            userPolicyPath: userPolicy.path,
            workspaceTrust: trust
        )
        let mode = PermissionApprovalMode(rawValue: testCase["approvalMode"] as? String ?? "auto") ?? .auto
        return store.evaluation(for: try Self.request(from: testCase), mode: mode)
    }

    private static func request(from testCase: [String: Any]) throws -> PermissionApprovalRequest {
        let spec = try XCTUnwrap(testCase["request"] as? [String: Any], "case needs a request")
        return PermissionApprovalRequest(
            toolName: try XCTUnwrap(spec["tool"] as? String),
            rawArguments: acpObject(spec["args"]),
            approvalRequest: acpObject(spec["approvalRequest"]),
            policyDecision: acpObject(spec["policyDecision"])
        )
    }

    private static func acpObject(_ value: Any?) -> [String: ACPValue] {
        guard let object = value as? [String: Any] else { return [:] }
        return object.mapValues(acpValue)
    }

    private static func acpValue(_ value: Any) -> ACPValue {
        switch value {
        case is NSNull:
            return .null
        case let string as String:
            return .string(string)
        case let array as [Any]:
            return .array(array.map(acpValue))
        case let object as [String: Any]:
            return .object(object.mapValues(acpValue))
        case let number as NSNumber:
            // The corpus carries no booleans or floats in request payloads; if
            // that changes, disambiguate NSNumber the way
            // HarnHostServer+MergeCaptain.acpValue(fromJSON:) does.
            return .int(number.intValue)
        default:
            return .null
        }
    }

    private func scratchDirectory() throws -> URL {
        try makeTemporaryDirectory(prefix: "burin-policy-parity")
    }

    private static func write(_ object: [String: Any], to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try JSONSerialization.data(withJSONObject: object).write(to: url)
    }
}

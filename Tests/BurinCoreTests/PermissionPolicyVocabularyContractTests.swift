import Foundation
import XCTest
@testable import BurinCore

final class PermissionPolicyVocabularyContractTests: XCTestCase {
    func testSharedFixtureMatchesSwiftApprovalModes() throws {
        let fixture = try Self.loadFixture()
        XCTAssertEqual(fixture.schemaVersion, 6)
        XCTAssertEqual(
            fixture.approvalModes.map(\.id),
            [
                PermissionApprovalMode.auto.rawValue,
                PermissionApprovalMode.autoEdit.rawValue,
                PermissionApprovalMode.prompt.rawValue,
                PermissionApprovalMode.promptWrites.rawValue
            ]
        )

        let store = PermissionPolicyStore(
            projectRoot: FileManager.default.temporaryDirectory.path,
            workspaceTrust: .trusted
        )
        for row in fixture.approvalModes {
            XCTAssertEqual(row.swiftRawValue, row.id)
            XCTAssertEqual(row.headlessApproveFlag, row.id)
            let mode = try XCTUnwrap(PermissionApprovalMode(rawValue: row.swiftRawValue))
            // bc#6524: headless cannot obtain a human decision in ANY mode, so
            // this column no longer varies. The per-mode difference moved to
            // `headlessApprovalAvailable`, which is the run-authority envelope
            // question, not the per-tool one.
            XCTAssertEqual(row.headlessPermissionPolicy, "deny_all_without_ui", row.id)
            XCTAssertEqual(
                row.headlessApprovalAvailable,
                mode == .auto,
                "only --approve auto pre-authorizes the headless run envelope: \(row.id)"
            )
            // The third answer, and the only one of the three that a pre-authorized
            // envelope changes: a Harn command-policy risk label routed to consent
            // is settled by the envelope, not by the no-human permission policy.
            XCTAssertEqual(
                row.headlessCommandConsent,
                mode == .auto ? "authorized_workspace_envelope" : "follow_permission_policy",
                "command consent follows run authority, not the permission policy: \(row.id)"
            )
            let policy = store.effectiveApprovalPolicy(mode: mode).asDict ?? [:]
            let modeRules = (policy["rules"]?.asList ?? []).filter { rule in
                rule.asDict?["source"]?.asString == "burin-approval-mode"
            }

            XCTAssertEqual(modeRules.count, row.modeRules.count, row.id)
            for (index, expected) in row.modeRules.enumerated() {
                let rule = try XCTUnwrap(modeRules[index].asDict, "\(row.id) rule \(index)")
                XCTAssertEqual(rule["id"]?.asString, expected.id, row.id)
                XCTAssertEqual(rule["action"]?.asString, expected.action, row.id)
                let match = try XCTUnwrap(rule["match"]?.asDict)
                XCTAssertEqual(Set(match.keys), Set(expected.matchKeys), row.id)
            }
        }
    }

    /// The default is one answer with one owner. This surface's owner is
    /// `PermissionApprovalMode.interactiveDefault`; the TUI's is
    /// `DEFAULT_INTERACTIVE_APPROVAL_MODE`. Neither reads the other, so the
    /// fixture is the tie, and both surfaces assert against it.
    ///
    /// Falsifier: point `interactiveDefault` at any other tier and this fails.
    func testSharedFixtureOwnsTheInteractiveDefault() throws {
        let fixture = try Self.loadFixture()
        XCTAssertEqual(
            fixture.defaultInteractiveMode,
            PermissionApprovalMode.interactiveDefault.rawValue
        )
        XCTAssertTrue(
            fixture.approvalModes.contains { $0.id == fixture.defaultInteractiveMode },
            "the default must name a tier the vocabulary actually has"
        )
        // The default rung carries the resolver too: a person on this surface
        // starts with the reviewer answering first, the same as the TUI.
        let rung = try XCTUnwrap(
            fixture.approvalRungs.first { $0.name == fixture.defaultInteractiveRung },
            "the default rung must be on the ladder"
        )
        XCTAssertEqual(rung.mode, PermissionApprovalMode.interactiveDefault.rawValue)
        XCTAssertEqual(rung.resolver, PermissionApprovalResolver.interactiveDefault.rawValue)
        // Headless has nobody to answer an `ask`, so its default is a
        // different answer on purpose. Pinned so a future flip of the
        // interactive default cannot quietly drag headless along.
        XCTAssertEqual(fixture.defaultHeadlessApproveFlag, PermissionApprovalMode.auto.rawValue)
        XCTAssertNotEqual(fixture.defaultHeadlessApproveFlag, fixture.defaultInteractiveMode)
    }

    /// bc#8378. Every rung the product spells reaches this surface's tier
    /// vocabulary, and the tiers this surface has are all spellable.
    ///
    /// A rung is a tier plus a resolver plus whether it authorizes the run
    /// envelope. The tier and the resolver cross into Swift. What this test
    /// owns is that the ladder cannot gain a rung naming a tier or a resolver
    /// the IDE does not have, which would render as an approval prompt with
    /// nothing behind it.
    ///
    /// Falsifier: put a rung in the fixture whose `mode` is not one of the four
    /// `PermissionApprovalMode` cases, or delete a case, and this fails.
    func testEveryRungNamesATierThisSurfaceHas() throws {
        let fixture = try Self.loadFixture()
        XCTAssertFalse(fixture.approvalRungs.isEmpty, "the rung table must not be empty")
        for rung in fixture.approvalRungs {
            XCTAssertNotNil(
                PermissionApprovalMode(rawValue: rung.mode),
                "rung \(rung.name) names tier \(rung.mode), which this surface does not have"
            )
            XCTAssertNotNil(
                PermissionApprovalResolver(rawValue: rung.resolver),
                "rung \(rung.name) names resolver \(rung.resolver), which this surface does not have"
            )
            XCTAssertTrue(
                rung.spellings.contains(rung.name),
                "rung \(rung.name) must accept its own canonical name"
            )
        }
        // The other direction, which is the half that fails silently: a tier
        // with no rung is a tier an operator cannot ask for on any surface.
        for mode in PermissionApprovalMode.allCases {
            XCTAssertTrue(
                fixture.approvalRungs.contains { $0.spellings.contains(mode.rawValue) },
                "tier \(mode.rawValue) is not reachable by any rung spelling"
            )
        }
        // No two rungs answer to the same word. A duplicate would resolve by
        // table order on the Rust side and be invisible here.
        let spellings = fixture.approvalRungs.flatMap(\.spellings)
        XCTAssertEqual(spellings.count, Set(spellings).count, "a spelling reaches two rungs")
    }

    /// Every rung a surface may offer carries prose that surface can show.
    ///
    /// bc#8752: `llm-review` and `never` were implemented rungs with no
    /// user-facing description anywhere, and the terminal app kept a private
    /// four-entry prose table that could not name them. The summary now lives
    /// on the rung row, so a rung added without prose fails here rather than
    /// reaching a menu as a bare identifier.
    ///
    /// Falsifier: blank one `summary`, or copy one rung's onto another, and
    /// this fails.
    func testEveryOfferableRungCarriesItsOwnPlainSummary() throws {
        let fixture = try Self.loadFixture()
        var seen = Set<String>()
        for rung in fixture.approvalRungs where rung.offerInteractively {
            XCTAssertFalse(
                rung.summary.trimmingCharacters(in: .whitespaces).isEmpty,
                "rung \(rung.name) is offered with no description"
            )
            XCTAssertTrue(
                rung.summary.hasSuffix("."),
                "rung \(rung.name) summary must be a sentence"
            )
            XCTAssertTrue(seen.insert(rung.summary).inserted, "rung \(rung.name) repeats a summary")
        }
        // The half that would otherwise read as success: a rung nobody offers
        // is a rung a person cannot reach, which is the defect this issue
        // filed. Every rung this product spells is offerable today.
        XCTAssertTrue(
            fixture.approvalRungs.allSatisfy(\.offerInteractively),
            "a rung that no surface offers is unreachable"
        )
    }

    /// The eval harness's default rung is a rung, not a fifth vocabulary.
    ///
    /// bc#8378 bullet 4: `rust_headless_default_approve_mode` injects
    /// the reviewer rung when an eval caller names no rung, and that word lived only
    /// as a Harn literal. It is a deliberate choice — under `auto` no call
    /// reaches `ask`, so a permission denial is something no trial could ever
    /// observe — but it has to be a choice among the rungs this product has. It
    /// is the interactive default rung (bc#11259), so trials run what a person
    /// runs.
    func testTheEvalDefaultIsTheInteractiveDefaultRung() throws {
        let fixture = try Self.loadFixture()
        let rung = try XCTUnwrap(
            fixture.approvalRungs.first { $0.name == fixture.defaultEvalApproveRung },
            "the eval default must name a rung"
        )
        XCTAssertEqual(rung.mode, fixture.defaultInteractiveMode)
        XCTAssertEqual(fixture.defaultEvalApproveRung, fixture.defaultInteractiveRung)
        XCTAssertNotEqual(fixture.defaultEvalApproveRung, fixture.defaultHeadlessApproveFlag)
    }

    /// Swift explicitly allows workspace edits and asks about other mutations
    /// and undeclared effects. The linked Rust tests exercise these rules
    /// through Harn; this checks the document the Swift host supplies.
    func testInteractiveDefaultDocumentAllowsWorkspaceEditsAndAsksForOtherMutations() throws {
        let projectURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("InteractiveDefault-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: projectURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: projectURL) }

        let store = PermissionPolicyStore(projectRoot: projectURL.path, workspaceTrust: .trusted)
        let policy = store.effectiveApprovalPolicy(mode: .interactiveDefault).asDict ?? [:]
        let rules = (policy["rules"]?.asList ?? []).compactMap(\.asDict)

        let sideEffects = try XCTUnwrap(
            rules.first { $0["id"]?.asString == "mode-auto-edit-side-effects" }
        )
        let levels = (sideEffects["match"]?.asDict?["side_effect"]?.asList ?? [])
            .compactMap(\.asString)
        XCTAssertEqual(levels, ["process_exec", "network_read", "network", "desktop_control"])
        XCTAssertFalse(
            levels.contains("workspace_write"),
            "the whole point of the tier is that writing this workspace does not ask"
        )
        XCTAssertEqual(sideEffects["action"]?.asString, "ask")

        // The residue rule. Without it, a tool that declares no side effect
        // matches nothing and Harn's evaluator allows it — the allow-by-
        // omission class, which is how every MCP tool arrives.
        let undeclared = try XCTUnwrap(
            rules.first { $0["id"]?.asString == "mode-auto-edit-undeclared-side-effect" }
        )
        XCTAssertEqual(undeclared["action"]?.asString, "ask")
        XCTAssertEqual(
            undeclared["match"]?.asDict?["side_effect"]?.asString,
            PermissionRequestContext.undeclaredSideEffectLevel
        )

        let allow = try XCTUnwrap(
            rules.first { $0["id"]?.asString == "mode-auto-edit-workspace-edits" }
        )
        XCTAssertEqual(allow["action"]?.asString, "allow")
        XCTAssertEqual(
            (allow["match"]?.asDict?["side_effect"]?.asList ?? []).compactMap(\.asString),
            ["read_only", "workspace_write"],
            "the safe set is scoped by side effect too, so a tool cannot inherit the exemption by borrowing a safe name"
        )
        // And it is keyed on the level ALONE. A tool-name matcher here would
        // reopen the residue it exists to close: a tool nothing names,
        // declaring `read_only` or `workspace_write`, would match no rule and
        // Harn would run it under `default_allow`.
        XCTAssertNil(
            allow["match"]?.asDict?["tool"],
            "the allow rule must not be keyed on a tool name"
        )

        // The no-match posture, over Harn's WHOLE closed ladder rather than the
        // levels this tier happens to name: every level a request can carry is
        // spoken for by some rule, so nothing reaches `default_allow`. The Rust
        // half asserts the same shape against the real evaluator in
        // `no_declared_side_effect_level_reaches_the_evaluators_default_allow`.
        let spokenFor = Set(
            rules.flatMap { rule -> [String] in
                guard let match = rule["match"]?.asDict,
                      let level = match["side_effect"] else { return [] }
                // A `side_effect` matcher is either one level or a list of
                // them. `asString` is non-optional and yields "" for a list, so
                // the list case has to be tried first.
                if let many = level.asList { return many.map(\.asString) }
                let one = level.asString
                return one.isEmpty ? [] : [one]
            }
        )
        let ladder = HarnSideEffectLevel.allCases.map(\.rawValue)
        XCTAssertFalse(ladder.isEmpty, "an empty ladder would pass this vacuously")
        for level in ladder {
            XCTAssertTrue(
                spokenFor.contains(level),
                "side effect '\(level)' matches no rule, so Harn's default_allow decides it"
            )
        }

        let tools = try XCTUnwrap(rules.first { $0["id"]?.asString == "mode-auto-edit-tools" })
        let names = (tools["match"]?.asDict?["tool"]?.asList ?? []).compactMap(\.asString)
        XCTAssertEqual(names, ["delete*", "move", "run", "web_*"])
        for edit in ["edit", "write*", "patch*"] {
            XCTAssertFalse(names.contains(edit), "\(edit) must not be in the ask list")
        }

        // Sensitive paths are refused ahead of any rule by Harn's default
        // guard, and this tier does not lift it. The Swift merge only writes
        // this key when some layer sets it to `true`, so absent and `false`
        // are the same (safe) answer here; `true` is the only failure.
        XCTAssertNotEqual(policy["allow_sensitive_paths"]?.asBool, true)
    }

    /// The normalization, at the seam that owns the request shape: a request
    /// with no declared side effect reads as the explicit `none` level, so a
    /// rule can match it at all.
    ///
    /// Falsifier: remove the fallback in `PermissionRequestContext` and
    /// `sideEffects` is empty, every side-effect rule fails to match, and the
    /// evaluator falls through.
    func testAnUndeclaredSideEffectNormalizesToTheExplicitNoneLevel() throws {
        let context = PermissionRequestContext(
            request: PermissionApprovalRequest(toolName: "acme__place_order", rawArguments: [:])
        )
        XCTAssertEqual(context.sideEffects, [PermissionRequestContext.undeclaredSideEffectLevel])
        // And `none` must NOT be on the mutating ladder, or normalizing absence
        // would silently promote every undeclared tool into the
        // untrusted-workspace deny's match set — a different change than this.
        XCTAssertFalse(
            PermissionPolicyStore.mutatingSideEffectLevels
                .contains(PermissionRequestContext.undeclaredSideEffectLevel)
        )
        // A declared value is passed through untouched.
        let declared = try XCTUnwrap(
            ACPValue(jsonObject: ["side_effect": "network"] as [String: Any])
        )
        XCTAssertEqual(
            PermissionRequestContext(
                request: PermissionApprovalRequest(
                    toolName: "web_fetch",
                    rawArguments: [:],
                    policyDecision: ["context": declared]
                )
            ).sideEffects,
            ["network"]
        )
    }

    /// An untrusted workspace is unchanged by the flip: mutations are denied
    /// outright, and the project still cannot grant itself anything.
    ///
    /// #12386: a persisted rule claiming the overlay's source must not be marked
    /// as the trust question a resolver may not answer.
    func testAuthoredRuleCannotClaimTheTrustOverlay() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ForgedOverlay-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let userPolicy = root.appendingPathComponent("user-policy.json")
        try Data("""
        {"version":1,"rules":[{"id":"workspace-untrusted-read-only","action":"ask",\
        "match":{"tool":"run"},"source":"burin-workspace-trust"}]}
        """.utf8).write(to: userPolicy)

        let store = PermissionPolicyStore(
            projectRoot: root.path,
            userPolicyPath: userPolicy.path,
            workspaceTrust: .trusted
        )
        let rules = (store.harnApprovalPolicy(mode: .interactiveDefault).asDict?["rules"]?.asList ?? [])
            .compactMap(\.asDict)
        XCTAssertTrue(rules.contains { $0["id"]?.asString == "workspace-untrusted-read-only" })
        XCTAssertFalse(rules.contains { $0["approval"] != nil }, "\(rules)")
    }

    /// Falsifier: drop `untrustedWorkspacePolicy` from the merge and the deny
    /// rule disappears.
    func testUntrustedWorkspaceStillDeniesMutationsUnderTheNewDefault() throws {
        let projectURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("UntrustedDefault-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: projectURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: projectURL) }

        let store = PermissionPolicyStore(projectRoot: projectURL.path, workspaceTrust: .untrusted)
        let policy = store.effectiveApprovalPolicy(mode: .interactiveDefault).asDict ?? [:]
        let rules = (policy["rules"]?.asList ?? []).compactMap(\.asDict)

        let deny = try XCTUnwrap(
            rules.first { $0["id"]?.asString == "workspace-untrusted-read-only" }
        )
        XCTAssertEqual(deny["action"]?.asString, "deny")
        XCTAssertEqual(
            (deny["match"]?.asDict?["side_effect"]?.asList ?? []).compactMap(\.asString),
            ["workspace_write", "process_exec", "network_read", "network", "desktop_control"],
            "workspace_write must still be denied outright when the folder is not trusted"
        )
        // Only the overlay carries the marker that keeps a resolver off it (#12386).
        let marked = (store.harnApprovalPolicy(mode: .interactiveDefault).asDict?["rules"]?.asList ?? [])
            .compactMap(\.asDict)
            .filter { $0["approval"]?.asDict?["metadata"]?.asDict?["authority"]?.asString == "workspace_trust" }
        XCTAssertEqual(marked.compactMap { $0["id"]?.asString }, ["workspace-untrusted-read-only"])
        XCTAssertEqual(
            marked.first?["approval"]?.asDict?["metadata"]?.asDict?["root"]?.asString,
            WorkspaceTrustStore.normalizedProjectRoot(projectURL.path),
            "the hold names its folder, so a trust answer for another folder cannot settle it"
        )
        // And the decision, through the real evaluator, for a request that
        // names the side effect the way Harn does.
        let context = try XCTUnwrap(
            ACPValue(jsonObject: ["side_effect": "workspace_write"] as [String: Any])
        )
        XCTAssertEqual(
            store.decision(
                for: PermissionApprovalRequest(
                    toolName: "edit",
                    rawArguments: [:],
                    policyDecision: ["context": context]
                )
            )?.approved,
            false,
            "an untrusted workspace must still refuse an edit"
        )
    }

    func testSharedFixtureMatchesSwiftPolicyActions() throws {
        let fixture = try Self.loadFixture()
        XCTAssertEqual(
            fixture.policyActions.map(\.id),
            [
                PermissionPolicyAction.allow.rawValue,
                PermissionPolicyAction.ask.rawValue,
                PermissionPolicyAction.deny.rawValue
            ]
        )

        for row in fixture.policyActions {
            XCTAssertEqual(row.swiftRawValue, row.id)
            let action = try XCTUnwrap(PermissionPolicyAction(rawValue: row.swiftRawValue))
            let decision = try Self.decision(for: action)
            XCTAssertEqual(decision?.approved, row.decisionApproved, row.id)
        }
    }

    private static func decision(for action: PermissionPolicyAction) throws -> AgentToolApprovalDecision? {
        let projectURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("PermissionPolicyVocabularyContractTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: projectURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: projectURL) }

        let policyPath = projectURL.appendingPathComponent("permission-policy.json")
        let policy: [String: Any] = [
            "version": 1,
            "rules": [
                [
                    "id": "fixture-\(action.rawValue)",
                    "action": action.rawValue,
                    "match": ["tool": "process.exec"],
                    "reason": "fixture \(action.rawValue)"
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: policy, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: policyPath)

        let store = PermissionPolicyStore(
            projectRoot: projectURL.path,
            userPolicyPath: policyPath.path,
            workspaceTrust: .trusted
        )
        return store.decision(for: PermissionApprovalRequest(toolName: "process.exec", rawArguments: [:]))
    }

    private static func loadFixture() throws -> ApprovalPolicyVocabularyFixture {
        let data = try Data(contentsOf: URL(fileURLWithPath: sharedFixturePath()))
        return try JSONDecoder().decode(ApprovalPolicyVocabularyFixture.self, from: data)
    }

    private static func sharedFixturePath() -> String {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        dir.deleteLastPathComponent()
        dir.deleteLastPathComponent()
        return dir
            .appendingPathComponent("Sources/BurinCore/Resources/approval-policy-vocabulary.fixture.json")
            .path
    }
}

private struct ApprovalPolicyVocabularyFixture: Decodable {
    let schemaVersion: Int
    let defaultInteractiveMode: String
    let defaultInteractiveRung: String
    let defaultHeadlessApproveFlag: String
    let defaultEvalApproveRung: String
    let approvalRungs: [ApprovalRungRow]
    let approvalModes: [ApprovalModeRow]
    let policyActions: [PolicyActionRow]
}

private struct ApprovalRungRow: Decodable {
    let name: String
    let spellings: [String]
    let mode: String
    let resolver: String
    let authorizesRunEnvelope: Bool
    let summary: String
    let offerInteractively: Bool
}

private struct ApprovalModeRow: Decodable {
    let id: String
    let swiftRawValue: String
    let headlessApproveFlag: String
    let headlessPermissionPolicy: String
    let headlessApprovalAvailable: Bool
    let headlessCommandConsent: String
    let modeRules: [ModeRuleRow]
}

private struct ModeRuleRow: Decodable {
    let id: String
    let action: String
    let matchKeys: [String]
}

private struct PolicyActionRow: Decodable {
    let id: String
    let swiftRawValue: String
    let decisionApproved: Bool?
}

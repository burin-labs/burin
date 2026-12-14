import XCTest
import BurinCore
@testable import BurinApp

final class CommandPalettePairReviewTests: XCTestCase {

    func testShortcutLabelsComeFromDefaultKeybindings() {
        let actions = Dictionary(uniqueKeysWithValues: PaletteAction.allActions.map { ($0.id, $0) })
        let expected: [(String, KeybindingAction)] = [
            ("toggleTerminal", .toggleTerminal),
            ("saveFile", .save),
            ("openSettings", .settings),
            ("openFolder", .openFolder),
            ("focusAIChat", .focusAIChat),
            ("sendSelectionToAI", .sendSelectionToAI),
            ("inlineAIEdit", .inlineAIEdit),
            ("previousTab", .previousTab),
            ("nextTab", .nextTab),
            ("runBuild", .runLastBuild),
            ("closeTab", .closeTab),
            ("restartCurrentLSP", .restartLSP)
        ]

        for (id, action) in expected {
            XCTAssertEqual(
                actions[id]?.shortcut,
                KeybindingsManager.defaultBinding(for: action)?.displayString,
                "\(id) must project the authoritative default instead of duplicating it"
            )
        }
    }

    func testPairReviewActionExists() {
        let actions = PaletteAction.allActions
        let pairReview = actions.first { $0.id == "pairReview" }
        XCTAssertNotNil(pairReview, "pairReview action should exist in command palette")
        XCTAssertEqual(pairReview?.notification, .pairReview)
        XCTAssertTrue(pairReview?.title.contains("Pair Review") ?? false)
    }

    func testReviewBranchActionStillExists() {
        let actions = PaletteAction.allActions
        let review = actions.first { $0.id == "reviewBranch" }
        XCTAssertNotNil(review, "reviewBranch action should still exist")
        XCTAssertEqual(review?.notification, .reviewBranch)
    }

    func testLoadSkillActionExists() {
        let actions = PaletteAction.allActions
        let loadSkill = actions.first { $0.id == "loadSkill" }
        XCTAssertNotNil(loadSkill, "loadSkill action should exist in command palette")
        XCTAssertEqual(loadSkill?.notification, .loadSkillFromPalette)
    }

    func testReanchorWorkspaceActionExists() {
        let actions = PaletteAction.allActions
        let reanchor = actions.first { $0.id == "reanchorWorkspace" }
        XCTAssertNotNil(reanchor, "reanchorWorkspace action should exist in command palette")
        XCTAssertEqual(reanchor?.notification, .reanchorWorkspace)
    }

    func testOpenRepoWithHandoffActionExists() {
        let actions = PaletteAction.allActions
        let handoff = actions.first { $0.id == "openRepoWithHandoff" }
        XCTAssertNotNil(handoff, "openRepoWithHandoff action should exist in command palette")
        XCTAssertEqual(handoff?.notification, .openRepoWithHandoff)
    }

    func testQuickSteerActionExists() {
        let actions = PaletteAction.allActions
        let quickSteer = actions.first { $0.id == "quickSteer" }
        XCTAssertNotNil(quickSteer, "quickSteer action should exist in command palette")
        XCTAssertEqual(quickSteer?.notification, .quickSteerCommand)
        XCTAssertEqual(quickSteer?.shortcut, "\u{2325}\u{2318}K")
    }

    func testComposeDayPlanActionExists() {
        let actions = PaletteAction.allActions
        let dayPlan = actions.first { $0.id == "composeDayPlan" }
        XCTAssertNotNil(dayPlan, "composeDayPlan action should exist in command palette")
        XCTAssertEqual(dayPlan?.notification, .composeDayPlan)
    }

    func testRepoAgentActionIsIncludedInCommandPalette() {
        let manifest = PersonaManifest(
            id: "repo-agent-reviewer",
            name: "Reviewer",
            description: "Review code.",
            version: "0.1.0",
            iconName: "person",
            pipeline: "mode/auto",
            autonomy: .edit,
            sideEffect: .repoLocal,
            riskyCapabilities: [],
            triggers: [PersonaTrigger(kind: .manual, label: "Run from sidebar")],
            tools: ["git"],
            budgets: PersonaBudgets(maxTurns: 8),
            modelPolicy: PersonaModelPolicy(preferred: "selected"),
            handoffs: [],
            contextPacks: [],
            evals: [],
            receipts: PersonaReceiptPolicy(required: false),
            fixtures: [
                PersonaFixture(
                    name: RepoAgentDefinition.fixtureName,
                    description: "Repo agent",
                    payload: .dict([:])
                )
            ],
            source: .repo
        )

        let actions = buildCommandPaletteActions(agentManifests: [manifest])
        let action = actions.first { $0.id == "agent.repo-agent-reviewer" }
        XCTAssertEqual(action?.title, "AI: Run Reviewer")
        XCTAssertEqual(action?.persona?.id, manifest.id)
    }
}

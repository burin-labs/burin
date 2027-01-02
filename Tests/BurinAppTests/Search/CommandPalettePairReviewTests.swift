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

    /// The menu bar declares its keys in `burinApp.swift`, which nothing can
    /// read at run time, so this compares the palette with that source.
    func testShortcutsMatchTheMenuBar() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/BurinApp/burinApp.swift"),
            encoding: .utf8
        )
        let item = /menuItem\(notification: \.(\w+), shortcut: "(f\d+|\\?.)"(?:, modifiers: ([^)]*))?\)/
        var menu: [String: Set<Character>] = [:]
        for match in source.matches(of: item) {
            let modifiers = match.3 ?? ".command"
            var keys = Set(match.2.uppercased())
            for (name, symbol) in [("control", "⌃"), ("option", "⌥"), ("shift", "⇧"), ("command", "⌘")]
            where modifiers.contains(".\(name)") {
                keys.formUnion(symbol)
            }
            menu["burin.\(match.1)"] = keys
        }
        XCTAssertGreaterThan(menu.count, 30)

        // Bound by the view that performs them, or remappable without a menu item.
        let boundElsewhere: Set = ["quickSteer", "cycleOutputStyle", "restartCurrentLSP"]
        var compared = 0
        for action in PaletteAction.allActions {
            if let keys = menu[action.notification.rawValue] {
                XCTAssertEqual(Set(action.shortcut ?? ""), keys, "\(action.id) shows a key the menu does not use")
                compared += 1
            } else if !boundElsewhere.contains(action.id) {
                XCTAssertNil(action.shortcut, "\(action.id) shows a key that nothing binds")
            }
        }
        XCTAssertGreaterThan(compared, 20)
    }

    @MainActor
    func testARemappedCommandShowsItsNewKey() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = KeybindingsManager(
            fileStore: KeybindingFileStore(filePath: directory.appendingPathComponent("keybindings.json").path)
        )
        let actions = Dictionary(uniqueKeysWithValues: PaletteAction.allActions.map { ($0.id, $0) })
        let save = try XCTUnwrap(actions["saveFile"])
        let stepOver = try XCTUnwrap(actions["debugStepOver"])
        XCTAssertEqual(save.currentShortcut(in: manager), "⌘S")
        XCTAssertEqual(stepOver.currentShortcut(in: manager), "F6")
        XCTAssertEqual(actions["goToLine"]?.currentShortcut(in: manager), "⌃G")

        manager.updateBinding(action: .save, key: "s", modifiers: [.command, .control])
        XCTAssertEqual(save.currentShortcut(in: manager), "⌃⌘S")
        // The one-handed preset gives F6 to the palette.
        manager.applySingleHandProfile()
        XCTAssertNil(stepOver.currentShortcut(in: manager))
    }

    @MainActor
    func testDebuggerCommandsAppearOnlyWhenTheyWork() {
        let debugger = DebugManager.shared
        let before = (debugger.isDebugging, debugger.isPaused)
        defer { (debugger.isDebugging, debugger.isPaused) = before }
        func shown() -> Set<String> {
            let commands = PaletteAction.availableCommands(in: debugger)
            return Set(buildCommandPaletteActions(available: commands).map(\.id).filter { $0.hasPrefix("debug") })
        }
        (debugger.isDebugging, debugger.isPaused) = (false, false)
        XCTAssertEqual(shown(), [])
        (debugger.isDebugging, debugger.isPaused) = (true, false)
        XCTAssertEqual(shown(), ["debugPause", "debugStop"])
        (debugger.isDebugging, debugger.isPaused) = (true, true)
        XCTAssertEqual(shown(), ["debugContinue", "debugStepOver", "debugStepIn", "debugStepOut", "debugStop"])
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

        let actions = buildCommandPaletteActions(agentManifests: [manifest], available: [])
        let action = actions.first { $0.id == "agent.repo-agent-reviewer" }
        XCTAssertEqual(action?.title, "AI: Run Reviewer")
        XCTAssertEqual(action?.persona?.id, manifest.id)
    }
}

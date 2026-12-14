import XCTest
@testable import BurinCore

final class SlashCommandRegistryTests: XCTestCase {

    func testDefaultCommandSetPresent() {
        let registry = SlashCommandRegistry()
        let names = Set(registry.commands().map(\.name))
        for expected in [
            "/model", "/keys", "/services", "/plan", "/goal", "/undo", "/redo", "/good", "/bad",
            "/compact", "/clear", "/learn", "/library", "/theme", "/help"
        ] {
            XCTAssertTrue(names.contains(expected), "Missing default slash command: \(expected)")
        }
        XCTAssertFalse(names.contains("/monitor-pr"), "Partial/native-only IDE commands must not be emitted as runnable slash commands")
    }

    func testRenderHelpIsDeterministic() {
        let registry = SlashCommandRegistry()
        let rendered1 = registry.renderHelp()
        let rendered2 = registry.renderHelp()
        XCTAssertEqual(rendered1, rendered2)
        XCTAssertTrue(rendered1.contains("/model"))
        XCTAssertTrue(rendered1.contains("/keys"))
        XCTAssertTrue(rendered1.contains("/services"))
        XCTAssertTrue(rendered1.contains("/goal"))
    }

    func testSuggestionsRankNamePrefixesBeforeDescriptions() {
        let registry = SlashCommandRegistry()
        let names = registry.suggestedCommands(matching: "mo", limit: 3).map(\.name)
        XCTAssertEqual(names.first, "/model")
        XCTAssertTrue(names.contains("/monitor-pr") == false)
    }

    func testSuggestionsAcceptLeadingSlashAndLimit() {
        let registry = SlashCommandRegistry()
        let names = registry.suggestedCommands(matching: "/co", limit: 2).map(\.name)
        XCTAssertEqual(names.count, 2)
        XCTAssertTrue(names.contains("/compact") || names.contains("/services"))
    }

    func testRegisterCustomCommand() {
        let registry = SlashCommandRegistry()
        let command = SlashCommandRegistry.Command(
            name: "/custom",
            description: "Custom test command",
            usage: "/custom <args>",
            category: .project,
            dispatchClass: .instantRead
        )
        registry.register(command)
        XCTAssertEqual(registry.command(named: "/custom")?.description, "Custom test command")
        XCTAssertTrue(registry.commands().map(\.name).contains("/custom"))
    }

    func testInstallAndDispatchHandler() async {
        let registry = SlashCommandRegistry()
        actor Box { var value = "untouched"; func set(_ v: String) { value = v } }
        let box = Box()
        registry.installHandler(for: "/undo") { args in
            await box.set("ran /undo with '\(args)'")
        }

        let handled = await registry.dispatch("/undo some-args")
        XCTAssertTrue(handled)
        let result = await box.value
        XCTAssertEqual(result, "ran /undo with 'some-args'")
    }

    func testDispatchWithNoHandlerReturnsFalse() async {
        let registry = SlashCommandRegistry()
        let handled = await registry.dispatch("/model sonnet")
        XCTAssertFalse(handled, "Dispatch without handler should return false so the caller can decide what to do")
    }

    func testDispatchIgnoresNonSlashInput() async {
        let registry = SlashCommandRegistry()
        let handled = await registry.dispatch("regular message without slash")
        XCTAssertFalse(handled)
    }

    func testSplitCommandHandlesArgs() {
        let (name, args) = SlashCommandRegistry.splitCommand("/plan fix the bug")
        XCTAssertEqual(name, "/plan")
        XCTAssertEqual(args, "fix the bug")

        let bare = SlashCommandRegistry.splitCommand("/help")
        XCTAssertEqual(bare.name, "/help")
        XCTAssertEqual(bare.args, "")
    }

    func testGeneratedCommandsExposeDispatchClass() {
        let registry = SlashCommandRegistry()
        XCTAssertEqual(registry.command(named: "/model")?.dispatchClass, .conversationMutating)
        XCTAssertEqual(registry.command(named: "/help")?.dispatchClass, .instantRead)
        XCTAssertEqual(registry.command(named: "/clear")?.dispatchClass, .sessionLifecycle)
    }
}

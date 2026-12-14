import XCTest
import BurinCore
@testable import BurinApp

/// One label per command (#6365).
///
/// Four surfaces used to hand-write the same four strings and nothing compared
/// them. `scripts/check-documentation-contracts.mjs` now rejects a surface that
/// writes its own literal; these are the assertions that need a running app —
/// that the table the surfaces read actually answers for every command they
/// ask about, so the `?? rawValue` fallbacks at those call sites stay dead.
final class CommandLabelTests: XCTestCase {

    func testEveryActionWithADefaultBindingIsNamedByTheCatalog() {
        for binding in KeybindingsManager.defaults {
            let action = binding.action
            XCTAssertNotNil(
                CommandLabel.name(commandId: action.commandId),
                "\(action.commandId) ships a default binding and appears in Settings, so the catalog must name it"
            )
            XCTAssertNotEqual(
                action.displayName,
                action.commandId,
                "\(action.commandId) fell back to its id instead of reading the catalog"
            )
        }
    }

    func testEveryCataloguedPaletteEntryReadsItsTitleFromTheTable() {
        let catalogued = PaletteAction.allActions.filter {
            CommandLabel.name($0.notification) != nil
        }
        XCTAssertGreaterThan(catalogued.count, 20, "the palette should be projecting most of its commands")

        for action in catalogued {
            guard let name = CommandLabel.name(action.notification) else { continue }
            XCTAssertTrue(
                action.title == name || action.title.hasSuffix(": \(name)"),
                "palette entry \(action.id) shows \"\(action.title)\", which is not the catalog's \"\(name)\""
            )
        }
    }

    /// The Settings keybinding list and its conflict banner both render
    /// `displayName`; before #6365 they rendered the raw value, which was
    /// Title Case display copy that no gate compared to anything.
    func testSettingsShowsTheCatalogNameRatherThanTheIdentifier() {
        for action in [KeybindingAction.selectLine, .focusAIChat] {
            XCTAssertEqual(action.displayName, CommandLabel.name(commandId: action.commandId))
            XCTAssertNotEqual(action.displayName, action.commandId)
        }
    }

    /// The raw value is an identifier now, not a label, so a user's
    /// `keybindings.json` keeps round-tripping through it.
    func testRawValuesAreCommandIds() {
        for action in KeybindingAction.allCases {
            XCTAssertEqual(action.rawValue, action.commandId)
            XCTAssertTrue(action.rawValue.hasPrefix("burin."), "\(action) should be a burin.* id")
            XCTAssertEqual(KeybindingAction.from(commandId: action.rawValue), action)
        }
    }
}

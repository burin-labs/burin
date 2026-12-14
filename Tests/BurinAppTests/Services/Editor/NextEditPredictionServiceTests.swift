import XCTest
@testable import BurinApp
import AcceptanceSupport

@MainActor
final class NextEditPredictionServiceTests: XCTestCase {
    func testIdentifierRenameProducesOrderedSameBufferChain() throws {
        let defaults = isolatedDefaults()
        defer { defaults.teardown() }

        let before = """
        func render() {
            let userName = "Ada"
            print(userName)
            log(userName)
        }
        """
        let oldRange = (before as NSString).range(of: "userName")
        let seed = try XCTUnwrap(NextEditPredictionService.seed(
            beforeContent: before,
            affectedRange: oldRange,
            replacementString: "displayName",
            filePath: "/tmp/View.swift",
            projectRoot: "/tmp",
            defaults: defaults.value
        ))
        let after = (before as NSString).replacingCharacters(in: oldRange, with: "displayName")

        let chain = try XCTUnwrap(NextEditPredictionService.chain(from: seed, afterContent: after))

        XCTAssertEqual(chain.candidates.count, 2)
        XCTAssertEqual(chain.candidates.map(\.originalText), ["userName", "userName"])
        XCTAssertEqual(chain.candidates.map(\.replacementText), ["displayName", "displayName"])
        XCTAssertTrue(chain.candidates[0].range.location < chain.candidates[1].range.location)
        XCTAssertEqual(chain.candidates[0].line, 3)
        XCTAssertEqual((after as NSString).substring(with: chain.candidates[0].range), "userName")
    }

    func testOrderingWrapsToEarlierOccurrencesAfterLaterEdit() throws {
        let defaults = isolatedDefaults()
        defer { defaults.teardown() }
        let before = """
        let target = 1
        print(target)
        print(target)
        """
        let laterRange = (before as NSString).range(
            of: "target",
            options: [],
            range: NSRange(location: 20, length: (before as NSString).length - 20)
        )
        let seed = try XCTUnwrap(NextEditPredictionService.seed(
            beforeContent: before,
            affectedRange: laterRange,
            replacementString: "value",
            filePath: "/tmp/main.swift",
            projectRoot: "/tmp",
            defaults: defaults.value
        ))
        let after = (before as NSString).replacingCharacters(in: laterRange, with: "value")

        let chain = try XCTUnwrap(NextEditPredictionService.chain(from: seed, afterContent: after))

        XCTAssertEqual(chain.candidates.count, 2)
        XCTAssertGreaterThan(chain.candidates[0].range.location, seed.cursorAfterEdit)
        XCTAssertLessThan(chain.candidates[1].range.location, seed.cursorAfterEdit)
    }

    func testSeedRejectsPartialIdentifierReplacement() {
        let defaults = isolatedDefaults()
        defer { defaults.teardown() }
        let before = "let foobar = 1\n"
        let partial = (before as NSString).range(of: "foo")

        let seed = NextEditPredictionService.seed(
            beforeContent: before,
            affectedRange: partial,
            replacementString: "baz",
            filePath: "/tmp/main.swift",
            projectRoot: "/tmp",
            defaults: defaults.value
        )

        XCTAssertNil(seed)
    }

    func testSeedRespectsInlineCompletionLanguageGate() {
        let defaults = isolatedDefaults()
        defer { defaults.teardown() }
        CompletionModelSettings.saveDisabledLanguagesText("swift", defaults: defaults.value)
        let before = "let oldName = 1\nprint(oldName)\n"
        let range = (before as NSString).range(of: "oldName")

        let seed = NextEditPredictionService.seed(
            beforeContent: before,
            affectedRange: range,
            replacementString: "newName",
            filePath: "/tmp/main.swift",
            projectRoot: "/tmp",
            defaults: defaults.value
        )

        XCTAssertNil(seed)
    }

    private func isolatedDefaults(function: String = #function) -> (value: UserDefaults, teardown: () -> Void) {
        let suite = "burin.nextEdit.tests.\(function).\(UUID().uuidString)"
        let defaults = TestUserDefaults.suite(suite)!
        let teardown = { UserDefaults().removePersistentDomain(forName: suite) }
        return (defaults, teardown)
    }
}

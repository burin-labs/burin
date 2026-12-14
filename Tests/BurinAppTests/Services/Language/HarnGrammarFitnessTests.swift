import SwiftTreeSitter
import XCTest

@testable import BurinApp

final class HarnGrammarFitnessTests: XCTestCase {
    /// Falsifier for the tree-sitter-harn-spm 0.3.0 pin: the previously-pinned
    /// 0.2.0 grammar only accepted a plain identifier as the name of a
    /// `const` binding, so a destructuring pattern parsed as an ERROR node.
    /// Goes through `EditorASTHelper`'s own language dispatch (the ".harn"
    /// extension lookup, same as a real editor session), not a direct
    /// `TreeSitterHarn` import, so this proves the app's grammar table
    /// resolves the pinned package correctly.
    func testConstDestructureFixtureParsesCleanly() throws {
        let source = """
        pipeline extract(pair) {
          const {first, second} = pair
          return first
        }
        """

        let lang = try XCTUnwrap(TreeSitterLanguage.from(extension: "harn"))
        let parser = Parser()
        try parser.setLanguage(lang.tsLanguage)

        let tree = try XCTUnwrap(parser.parse(source))
        let root = try XCTUnwrap(tree.rootNode)
        XCTAssertFalse(root.hasError, "harn grammar rejected a const destructuring pattern")
    }
}

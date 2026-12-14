import SwiftTreeSitter
import TreeSitterSwift
import XCTest

final class SwiftGrammarFitnessTests: XCTestCase {
    func testOptionalChainCastAndCoalesceFixtureParsesCleanly() throws {
        let source = """
        import Foundation

        func message(from notification: Notification) -> String {
            notification.userInfo?["message"] as? String ?? "Collaboration error"
        }
        """
        let parser = Parser()
        try parser.setLanguage(Language(language: tree_sitter_swift()))

        let tree = try XCTUnwrap(parser.parse(source))
        let root = try XCTUnwrap(tree.rootNode)
        XCTAssertFalse(root.hasError)
    }
}

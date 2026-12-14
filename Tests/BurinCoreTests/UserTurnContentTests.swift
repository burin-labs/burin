import Foundation
import XCTest
@testable import BurinCore

final class UserTurnContentTests: XCTestCase {
    func testCanonicalResourceRestoresAuthoredBlocksWithoutGeneratedBriefs() throws {
        let resource = ACPValue.object([
            "type": .string("resource"),
            "resource": .object([
                "uri": .string("burin-attachment://s1/sketch"),
                "mimeType": .string("application/vnd.burin.sketch+json"),
                "text": .string("{\"label\":\"MIME type: text inside the drawing\"}")
            ])
        ])
        let image = HarnValue.dict([
            "type": .string("image"), "media_type": .string("image/png"), "base64": .string("AQID")
        ])
        let input = UserTurnContent(prompt: "[Loaded Skills]\nKeep evidence.\n\nKeep this through reopen.",
                                    attachments: [image, HarnValue.fromACPValue(resource)])
        let canonical = ACPValue.array([
            image.toACPValue(),
            .object(["type": .string("text"), "text": .string("Read the drawing."),
                     "_meta": .object(["burinAttachmentBrief": .bool(true)])]),
            .object(["type": .string("text"), "text": .string("Rendered resource prose"),
                     "_harn": .object(["source_content": resource])]),
            input.blocks.last!
        ])
        let reopened = try XCTUnwrap(UserTurnContent(canonicalContent: canonical))
        XCTAssertEqual(reopened, input)
        XCTAssertEqual(try JSONDecoder().decode(UserTurnContent.self, from: JSONEncoder().encode(reopened)), input)
        XCTAssertEqual(reopened.promptContent, input.promptContent)
        XCTAssertEqual(reopened.blocks.count, 3, "generated reading policy is expanded on send, not saved as authored input")
    }

    func testPlainProseDoesNotAcquireResourceIdentity() throws {
        let text = "Embedded resource: I am describing the label I wrote."
        let reopened = try XCTUnwrap(UserTurnContent(canonicalContent: .string(text)))
        XCTAssertEqual(reopened, UserTurnContent(prompt: text))
        XCTAssertNil(UserTurnContent(canonicalContent: .object([:])))
    }

    func testReplacingPromptRetainsResourceIdentityAndAttachments() throws {
        let identity = ACPValue.object([
            "type": .string("resource"),
            "resource": .object(["uri": .string("burin-request://submission-123")])
        ])
        let image = HarnValue.dict([
            "type": .string("image"), "media_type": .string("image/png"), "base64": .string("AQID")
        ]).toACPValue()
        let original = UserTurnContent(prompt: "Original request", attachments: [
            HarnValue.fromACPValue(identity), HarnValue.fromACPValue(image)
        ])

        let replacement = original.replacingPrompt("Corrected request")

        XCTAssertEqual(replacement.prompt, "Corrected request")
        XCTAssertEqual(replacement.blocks, [identity, image, .object([
            "type": .string("text"), "text": .string("Corrected request")
        ])])
        let historyBlocks = try XCTUnwrap(replacement.historyMessage["content"] as? [[String: Any]])
        let resource = try XCTUnwrap(historyBlocks.first?["resource"] as? [String: Any])
        XCTAssertEqual(resource["uri"] as? String, "burin-request://submission-123")
    }
}

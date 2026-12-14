import XCTest
@testable import BurinCompanionKit

final class PrototypeTests: XCTestCase {
    private let page = SketchPage(index: 0, width: 10, height: 10, png: Data(repeating: 7, count: 64), strokes: [], recognizedText: [])

    /// The agent writes where the manifest says and the IDE watches; a
    /// revision must name the same file, or the device would see a second
    /// prototype instead of the one it corrected.
    func testManifestNamesTheFileAndARevisionKeepsIt() throws {
        let fresh = PrototypeRequest(pages: [page])
        let revision = PrototypeRequest(pages: [page], previousPrototypeID: fresh.prototypeID)
        XCTAssertEqual(revision.path, fresh.path)
        XCTAssertEqual(fresh.path, ".burin/prototypes/\(fresh.prototypeID).html")

        let json = Attachment.prototypeRequest(revision).manifestJSON()
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(manifest["path"] as? String, fresh.path)
        XCTAssertEqual(manifest["previous_prototype_id"] as? String, fresh.prototypeID)
        XCTAssertFalse(json.contains("png"), "page renders travel as images")
        XCTAssertEqual(Submission(id: "w", note: nil, attachments: [.prototypeRequest(fresh)]).images.count, 1)
    }

    /// The policy must come before any markup the page controls, including
    /// a comment that mentions `<head>`, while a leading doctype stays first
    /// so the page keeps standards mode.
    func testPolicyLeadsThePage() {
        let policy = "<meta http-equiv=\"Content-Security-Policy\" content=\"\(PrototypeArtifact.contentSecurityPolicy)\">"
        func locked(_ html: String) -> String {
            PrototypeArtifact(projectID: nil, id: "p", title: "", html: html, updatedAt: Date()).lockedDownHTML
        }
        XCTAssertEqual(locked("\n<!DOCTYPE html><!-- <head> --><head></head>"), "<!DOCTYPE html>\(policy)<!-- <head> --><head></head>")
        XCTAssertEqual(locked("<!-- <!doctype html> --><p>hi</p>"), "\(policy)<!-- <!doctype html> --><p>hi</p>")
    }

    func testTitleComesFromThePage() {
        XCTAssertEqual(PrototypeArtifact.title(fromHTML: "<head><TITLE lang=en>  Plant tracker </TITLE>"), "Plant tracker")
        XCTAssertEqual(PrototypeArtifact.title(fromHTML: "<p>no title</p>"), "Prototype")
    }

    /// A request whose id could leave the prototype folder never decodes,
    /// so the agent is never told to write there.
    func testAnIDThatIsNotAPlainFileNameIsRefused() throws {
        func decode(_ id: String, previous: String? = nil) -> PrototypeRequest? {
            var body: [String: Any] = ["prototype_id": id, "pages": []]
            if let previous { body["previous_prototype_id"] = previous }
            guard let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
            return try? JSONDecoder().decode(PrototypeRequest.self, from: data)
        }
        XCTAssertNotNil(decode(PrototypeRequest(pages: []).prototypeID))
        XCTAssertNil(decode("../../outside"))
        XCTAssertNil(decode("a/b"))
        XCTAssertNil(decode(""))
        XCTAssertNil(decode("ok", previous: "../x"))
    }
}

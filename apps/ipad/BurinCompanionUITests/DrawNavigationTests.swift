import XCTest

@MainActor
final class DrawNavigationTests: XCTestCase {
    private func launch(width: Int? = nil) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-BurinSampleDiagram", "YES", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchEnvironment["BURIN_COMPANION_DEMO_HOSTS"] = ""
        if let width { app.launchEnvironment["BURIN_COMPANION_DEMO_WIDTH"] = String(width) }
        app.launch()
        XCTAssertTrue(app.buttons["notebook.expandDrawing"].firstMatch.waitForExistence(timeout: 15), app.debugDescription)
        capture(app, name: width == nil ? "Regular notebook" : "Compact notebook")
        return app
    }

    private func capture(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testRegularNotebookKeepsPrimaryActionsReachable() {
        let app = launch()
        XCTAssertTrue(app.buttons["Work shelf"].isHittable)
        XCTAssertTrue(app.buttons["Transcript, diffs, and source links"].isHittable)
        XCTAssertTrue(app.buttons["notebook.expandDrawing"].firstMatch.isHittable)
        let connection = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Connection:")).firstMatch
        for action in [app.buttons["Work shelf"], app.buttons["Transcript, diffs, and source links"], connection] {
            XCTAssertTrue(action.isHittable)
            let title = action.label
            action.tap()
            let done = app.buttons["Done"].firstMatch
            XCTAssertTrue(done.waitForExistence(timeout: 5), app.debugDescription)
            capture(app, name: "Presented \(title)")
            done.tap()
            XCTAssertTrue(app.buttons["notebook.expandDrawing"].firstMatch.waitForExistence(timeout: 5))
        }
    }

    func testCompactNotebookNavigationReturnsToSelectedNotebook() {
        let app = launch(width: 390)
        let title = app.staticTexts["notebook.title"].label
        let notebooks = app.navigationBars.buttons["Notebooks"].firstMatch
        XCTAssertTrue(notebooks.exists, app.debugDescription)
        notebooks.tap()
        XCTAssertTrue(app.buttons["New notebook"].waitForExistence(timeout: 5), app.debugDescription)
        app.staticTexts[title].firstMatch.tap()
        XCTAssertTrue(app.buttons["notebook.expandDrawing"].firstMatch.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(app.staticTexts["notebook.title"].label, title)
    }

    func testDrawingExpansionRetainsNoteAndOffersUsableTouchTargets() throws {
        let app = launch(width: 390)
        let action = app.buttons["notebook.submissionAction"].firstMatch
        let hint = app.descendants(matching: .any).matching(identifier: "notebook.submissionHelp").firstMatch
        XCTAssertTrue(action.exists)
        XCTAssertTrue(hint.exists)
        XCTAssertGreaterThanOrEqual(action.frame.width, 220, "The task action must not compress into a column of letters")
        XCTAssertLessThan(hint.frame.height, hint.frame.width * 2, "The connection explanation needs a readable line width")
        let ink = app.scrollViews.matching(identifier: "notebook.ink").firstMatch
        XCTAssertTrue(ink.exists)
        let originalInk = try strokeCount(ink)
        XCTAssertGreaterThan(originalInk, 0, "The preservation control must start with real sample ink")
        let start = ink.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.1))
        let end = ink.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.1))
        start.press(forDuration: 0.1, thenDragTo: end)
        // PencilKit publishes the stroke synchronously; the completed native
        // gesture already waits for the app. Read its value directly instead
        // of asking XCTest's predicate engine to repeatedly filter ink children.
        let authoredInk = try strokeCount(ink)
        XCTAssertGreaterThan(authoredInk, originalInk, "Real drawing changes must reach the notebook binding")
        let note = app.descendants(matching: .any).matching(identifier: "notebook.note").firstMatch
        XCTAssertTrue(note.waitForExistence(timeout: 5), app.debugDescription)
        note.tap()
        let text = "Keep this note when the drawing expands"
        note.typeText(text)
        let expand = app.buttons["notebook.expandDrawing"].firstMatch
        XCTAssertGreaterThanOrEqual(expand.frame.width, 44)
        XCTAssertGreaterThanOrEqual(expand.frame.height, 44)
        expand.tap()
        XCTAssertTrue(app.navigationBars["Drawing"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Stroke width"].exists)
        capture(app, name: "Expanded drawing")
        app.navigationBars.buttons["Done"].tap()
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        XCTAssertEqual(note.value as? String, text)
        XCTAssertEqual(try strokeCount(ink), authoredInk, "Drawing expansion must retain the authored strokes")
    }

    private func strokeCount(_ ink: XCUIElement) throws -> Int {
        let value = try XCTUnwrap(ink.value as? String)
        return try XCTUnwrap(Int(value.split(separator: " ").first ?? ""))
    }
}

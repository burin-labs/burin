import XCTest
@testable import BurinCore

final class MarkdownPlanTests: XCTestCase {
    func test_parserPreservesEditedStepOrderAndConstraints() {
        let markdown = """
        # Ship markdown plans

        ## Steps
        - [ ] Execute second because the user moved it up
        - [x] Research first

        ## Constraints
        - Use the existing PlanArtifact path.

        ## Verification
        - swift test --filter MarkdownPlanTests
        """

        let projection = MarkdownPlanParser.project(markdown: markdown)

        XCTAssertEqual(projection.title, "Ship markdown plans")
        XCTAssertEqual(projection.steps.map(\.content), [
            "Execute second because the user moved it up",
            "Research first"
        ])
        XCTAssertEqual(projection.steps.map(\.status), [.pending, .completed])
        XCTAssertEqual(projection.constraints, ["Use the existing PlanArtifact path."])
        XCTAssertEqual(projection.verificationCommands, ["swift test --filter MarkdownPlanTests"])
    }

    func test_markdownFromStructuredPlanDoesNotPromoteSidecarBulletsToSteps() {
        let plan = DayPlan(
            objective: "Ship structured plan",
            items: [
                DayPlanItem(
                    id: "one",
                    root: URL(fileURLWithPath: "/tmp/project", isDirectory: true),
                    fileScope: ["Sources/Foo.swift"],
                    riskClass: .medium,
                    dependencies: [],
                    estimatedCostClass: .standard,
                    summary: "Implement the editor"
                ),
                DayPlanItem(
                    id: "two",
                    root: URL(fileURLWithPath: "/tmp/project", isDirectory: true),
                    fileScope: [],
                    riskClass: .low,
                    dependencies: ["one"],
                    estimatedCostClass: .cheap,
                    summary: "Verify the handoff"
                )
            ],
            generatedAt: Date(timeIntervalSince1970: 42)
        )

        let projection = MarkdownPlanParser.project(markdown: MarkdownPlanParser.markdown(from: plan))

        XCTAssertEqual(projection.steps.map(\.content), [
            "Implement the editor",
            "Verify the handoff"
        ])
    }

    func test_reminderProjectsMarkdownIntoPlanArtifactAndPrompt() {
        let document = MarkdownPlanDocument(
            title: "Edited plan",
            bodyMarkdown: """
            # Edited plan

            ## Steps
            - [ ] Reordered step
            - [ ] Original first step

            ## Constraints
            - Must write a regression test.
            """,
            links: [
                MarkdownPlanLink(
                    kind: .ticket,
                    title: "Issue 1504",
                    uri: "burin://ticket/1504"
                )
            ]
        )

        guard case let .object(artifact) = MarkdownPlanReminder.planArtifact(
            markdown: document.bodyMarkdown,
            title: document.title,
            links: document.links
        ) else {
            return XCTFail("expected artifact object")
        }
        guard case let .array(steps)? = artifact["steps"],
              case let .object(firstStep) = steps.first else {
            return XCTFail("expected steps")
        }

        XCTAssertEqual(artifact["schema_version"], .string("harn.plan.v1"))
        XCTAssertEqual(firstStep["content"], .string("Reordered step"))
        XCTAssertEqual(artifact["assumptions"], .array([.string("Must write a regression test.")]))

        let body = MarkdownPlanReminder.reminderBody(document)
        XCTAssertTrue(body.contains("Reordered step"))
        XCTAssertTrue(body.contains("Must write a regression test."))
        XCTAssertTrue(body.contains("[Issue 1504](burin://ticket/1504)"))

        let spec = MarkdownPlanReminder.reminderSpec(document)
        XCTAssertEqual(spec.roleHint, .ephemeralCache, "volatile markdown plan state must not invalidate the stable provider prefix")

        let prompt = MarkdownPlanReminder.executionPrompt(document)
        XCTAssertTrue(prompt.contains("- [ ] Reordered step\n- [ ] Original first step"))
        XCTAssertTrue(prompt.contains("Respect the edited step order"))
    }

    func test_storePersistsLocalOnlyMarkdownPlanPage() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("MarkdownPlanStoreTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MarkdownPlanStore(projectRoot: root)
        let document = MarkdownPlanDocument(
            id: "issue-1504",
            title: "Issue 1504",
            bodyMarkdown: "# Issue 1504\n\n- [ ] Build it",
            updatedAt: Date(timeIntervalSince1970: 42)
        )

        try store.save(document)

        let saved = try XCTUnwrap(store.load(id: "issue-1504"))
        XCTAssertEqual(saved.id, document.id)
        XCTAssertEqual(saved.title, document.title)
        XCTAssertEqual(saved.bodyMarkdown, document.bodyMarkdown)
        XCTAssertEqual(saved.richness, document.richness)
        XCTAssertEqual(saved.links, document.links)
        XCTAssertEqual(saved.updatedAt.timeIntervalSince1970, document.updatedAt.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(store.list().map(\.id), ["issue-1504"])
    }

    func test_composerAcceptsStructuredMarkdownFromDriver() async throws {
        let composer = MarkdownPlanComposer(now: { Date(timeIntervalSince1970: 42) })
        let document = try await composer.infer(
            input: MarkdownPlanInferenceInput(
                title: "Ticket title",
                body: "Body",
                richness: .broad,
                links: [MarkdownPlanLink(kind: .page, title: "Existing", uri: "burin://plan/existing")]
            ),
            via: { prompt, schema in
                XCTAssertTrue(prompt.contains("Ticket title"))
                XCTAssertTrue(prompt.contains("broad product strokes"))
                guard case .object = schema else {
                    XCTFail("expected schema object")
                    return .null
                }
                return .object([
                    "title": .string("Inferred"),
                    "markdown": .string("# Inferred\n\n- [ ] Step")
                ])
            }
        )

        XCTAssertEqual(document.title, "Inferred")
        XCTAssertEqual(document.bodyMarkdown, "# Inferred\n\n- [ ] Step")
        XCTAssertEqual(document.richness, .broad)
        XCTAssertEqual(document.links.first?.uri, "burin://plan/existing")
        XCTAssertEqual(document.updatedAt, Date(timeIntervalSince1970: 42))
    }

}

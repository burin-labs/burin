import XCTest
import AcceptanceSupport
@testable import BurinCore

final class CrossSurfaceAcceptanceTests: XCTestCase {
    private let requiredScenarioIDs: Set<String> = [
        "simple_edit",
        "read_only_answer",
        "plan_approval",
        "mid_turn_steering",
        "cancellation",
        "long_running_tool_completion",
        "durable_resume",
        "approval_request",
        "first_run_demo",
        "provider_key_failure",
        "persona_supervision",
        "merge_captain_supervision"
    ]

    func testMatrixCoversIssue480ScenariosAndExplicitUnsupportedDecisions() throws {
        let spec = try CrossSurfaceAcceptanceSpec.load(anchorFilePath: #filePath)

        XCTAssertEqual(spec.schemaVersion, 2)
        XCTAssertEqual(Set(spec.surfaces), ["ide", "tui-interactive", "tui-headless"])
        XCTAssertEqual(Set(spec.scenarios.map(\.id)), requiredScenarioIDs)
        XCTAssertEqual(spec.launchGateCommand, "pnpm run test:acceptance:cross-surface")

        for scenario in spec.scenarios {
            XCTAssertFalse(scenario.behaviors.isEmpty, "\(scenario.id) must name at least one behavior")
            for surface in spec.surfaces {
                let decision = try XCTUnwrap(
                    scenario.support(surface: surface),
                    "\(scenario.id) must declare support for \(surface)"
                )
                switch decision.status {
                case .supported:
                    XCTAssertFalse(
                        decision.assertions.isEmpty,
                        "\(scenario.id) \(surface) support must cite the test seam being exercised"
                    )
                    if surface.hasPrefix("tui") {
                        for assertion in decision.assertions {
                            XCTAssertFalse(
                                assertion.contains("tui/src/") || assertion.contains("tui --headless"),
                                "\(scenario.id) \(surface) cites a deleted Node TUI seam: \(assertion)"
                            )
                        }
                    }
                case .unsupported:
                    XCTAssertFalse(
                        (decision.reason ?? "").isEmpty,
                        "\(scenario.id) \(surface) unsupported decision must explain the product gap"
                    )
                    XCTAssertFalse(
                        (decision.ownerIssue ?? "").isEmpty,
                        "\(scenario.id) \(surface) unsupported decision must point at the owner issue"
                    )
                case .nonGoal:
                    XCTAssertFalse(
                        (decision.reason ?? "").isEmpty,
                        "\(scenario.id) \(surface) non_goal decision must explain why it is out of scope"
                    )
                }
            }
        }
    }

    func testExecutionContractPinsOneEventTranscriptEvidenceAndDispatchVocabulary() throws {
        let spec = try CrossSurfaceAcceptanceSpec.load(anchorFilePath: #filePath)
        let contract = spec.executionContract

        XCTAssertEqual(contract.eventOwner.system, "Harn ACP")
        XCTAssertEqual(contract.transcriptOwner.type, "TranscriptStore")
        XCTAssertEqual(
            Set(contract.requiredEvidence),
            ["user_input", "assistant_output", "tool_lifecycle", "permission_decision", "terminal_outcome"]
        )
        XCTAssertEqual(Set(contract.terminalOutcomes), ["completed", "failed", "cancelled"])
        XCTAssertEqual(contract.dispatchTiming, [
            "instant_read": "immediate",
            "instant_config": "immediate",
            "conversation_mutating": "turn_boundary",
            "session_lifecycle": "lifecycle"
        ])
    }

    func testEveryLaunchPrimitiveHasReachableOwnerAndSubMinuteNativeSmoke() throws {
        let spec = try CrossSurfaceAcceptanceSpec.load(anchorFilePath: #filePath)
        let root = try repositoryRoot(anchorFilePath: #filePath)

        XCTAssertEqual(Set(spec.launchPrimitives.map(\.surface)), Set(spec.surfaces))
        XCTAssertEqual(Set(spec.launchPrimitives.map(\.id)).count, spec.launchPrimitives.count)

        for primitive in spec.launchPrimitives {
            XCTAssertFalse(primitive.userPath.isEmpty, primitive.id)
            XCTAssertFalse(primitive.livenessSignal.isEmpty, primitive.id)
            XCTAssertFalse(primitive.permissionBehavior.isEmpty, primitive.id)
            XCTAssertGreaterThan(primitive.demo.maxSeconds, 0, primitive.id)
            XCTAssertLessThanOrEqual(primitive.demo.maxSeconds, 60, primitive.id)
            XCTAssertFalse(primitive.demo.command.isEmpty, primitive.id)

            let scenario = try spec.scenario(id: primitive.demo.scenarioId)
            XCTAssertEqual(
                scenario.support(surface: primitive.surface)?.status,
                .supported,
                "\(primitive.id) demo must be supported on its launch surface"
            )

            for relativePath in [primitive.ownerPath, primitive.nativeSmoke.path] {
                let path = root.appendingPathComponent(relativePath).path
                XCTAssertTrue(FileManager.default.fileExists(atPath: path), "\(primitive.id): \(relativePath)")
            }
            let smokeSource = try String(
                contentsOf: root.appendingPathComponent(primitive.nativeSmoke.path),
                encoding: .utf8
            )
            let testName = primitive.nativeSmoke.test.split(separator: ".").last.map(String.init) ?? ""
            XCTAssertTrue(smokeSource.contains(testName), "\(primitive.id) smoke test must exist")
            if let declaration = smokeSource.range(of: "fn \(testName)") {
                let attributes = smokeSource[..<declaration.lowerBound]
                    .split(separator: "\n\n", omittingEmptySubsequences: false)
                    .last
                    .map(String.init) ?? ""
                XCTAssertFalse(
                    attributes.contains("#[ignore"),
                    "\(primitive.id) smoke test must run in the default gate"
                )
            }
        }
    }

    func testSupportedToolLifecycleScenariosRouteThroughSharedTranscriptStore() throws {
        let spec = try CrossSurfaceAcceptanceSpec.load(anchorFilePath: #filePath)
        let scenarios = spec.supportedScenarios(surface: "tui-interactive", behavior: "tool_lifecycle")

        XCTAssertFalse(scenarios.isEmpty)
        for scenario in scenarios {
            let store = TranscriptStore()
            let router = TranscriptACPRouter(store: store)

            for event in scenario.events where event.type.hasPrefix("tool_call") {
                router.route(updateType: event.type, envelope: try XCTUnwrap(event.envelope))
            }

            let expected = scenario.expected
            let toolCallID = try XCTUnwrap(expected.string("tool_call_id"), scenario.id)
            let entry = try XCTUnwrap(store.toolCall(for: toolCallID), scenario.id)
            XCTAssertEqual(entry.name, expected.string("tool_name"), scenario.id)
            XCTAssertEqual(entry.kind?.rawValue, expected.string("tool_kind"), scenario.id)

            if let terminalStatus = expected.string("terminal_status") {
                XCTAssertEqual(entry.lifecycle.rawValue, terminalStatus, scenario.id)
            }
            if let commandStatus = expected.string("command_status") {
                XCTAssertEqual(entry.command?.status, commandStatus, scenario.id)
            }
            if let handleID = expected.string("handle_id") {
                XCTAssertEqual(entry.command?.handleID, handleID, scenario.id)
            }
        }
    }

    func testReadOnlyAnswerScenarioHasAssistantTextAndNoToolCalls() throws {
        let scenario = try CrossSurfaceAcceptanceSpec
            .load(anchorFilePath: #filePath)
            .scenario(id: "read_only_answer")
        let store = TranscriptStore()
        let textID = UUID()

        for event in scenario.events where event.type == "assistant_text" {
            store.apply(.beginAssistantText(id: textID, initial: "", createdAt: Date()))
            store.apply(.appendAssistantText(id: textID, delta: event.text ?? ""))
            store.apply(.finishAssistantText(id: textID))
        }

        XCTAssertEqual(store.entries.compactMap(\.toolCall).count, 0)
        let assistantText = try XCTUnwrap(store.entries.compactMap(\.assistantText).first?.text)
        XCTAssertTrue(assistantText.contains(try XCTUnwrap(scenario.expected.string("assistant_text_contains"))))
    }

    func testApprovalRequestUsesCanonicalSupervisionTranscriptEntry() throws {
        let scenario = try CrossSurfaceAcceptanceSpec
            .load(anchorFilePath: #filePath)
            .scenario(id: "approval_request")
        let event = try XCTUnwrap(scenario.supervisionEvent)
        let store = TranscriptStore()

        store.apply(.appendSupervisionEvent(SupervisionEventEntry(
            rawKind: try XCTUnwrap(event.string("kind")),
            toolName: try XCTUnwrap(event.string("tool_name")),
            toolCallId: event.string("tool_call_id"),
            reason: try XCTUnwrap(event.string("reason")),
            labels: event.stringArray("labels")
        )))

        guard case .supervisionEvent(let stored) = store.entries.first else {
            return XCTFail("expected a supervision event")
        }
        XCTAssertEqual(stored.kind.rawValue, scenario.expected.string("supervision_kind"))
        XCTAssertEqual(stored.toolCallId, scenario.expected.string("tool_call_id"))
        XCTAssertTrue(stored.reason.contains(try XCTUnwrap(scenario.expected.string("reason_contains"))))
    }

    func testMidTurnSteeringAgentEventPreservesFeedbackMessage() throws {
        let scenario = try CrossSurfaceAcceptanceSpec
            .load(anchorFilePath: #filePath)
            .scenario(id: "mid_turn_steering")
        let eventPayload = try XCTUnwrap(scenario.agentEvent)
        let event = HarnAgentEventParams(.object(eventPayload))

        XCTAssertEqual(event?.kind.rawValue, scenario.expected.string("agent_event_kind"))
        XCTAssertTrue(event?.message?.contains(try XCTUnwrap(
            scenario.expected.string("agent_event_message_contains")
        )) == true)
        // The declared contract, restated after #6684. It used to be
        // `bannerMessage.contains("Judge nudged")`, which pinned a Harn wire
        // token inside a reader-facing sentence as though it were the
        // agreement between surfaces. What the surfaces actually owe each
        // other is this: the guidance reaches the reader, no wire token rides
        // along with it, and the typed field survives so a host can classify
        // from the field instead of parsing the prose back apart.
        let banner = try XCTUnwrap(event?.bannerMessage)
        let wireKind = try XCTUnwrap(scenario.agentEvent?.string("feedbackKind"))

        XCTAssertTrue(banner.contains(try XCTUnwrap(
            scenario.expected.string("agent_event_message_contains")
        )), "the reader must still get the guidance: \(banner)")
        XCTAssertFalse(
            banner.contains(wireKind),
            "banner '\(banner)' carries the wire token '\(wireKind)'"
        )
        XCTAssertEqual(event?.feedbackKind, wireKind, "the typed field must survive")
    }

    func testFirstRunDemoScenarioPinsAutomatedSmokeCoverage() throws {
        let scenario = try CrossSurfaceAcceptanceSpec
            .load(anchorFilePath: #filePath)
            .scenario(id: "first_run_demo")

        XCTAssertEqual(scenario.expected.string("wizard_marker"), "~/.config/burin/wizard-completed")
        XCTAssertEqual(scenario.expected.string("prompt_contains"), "parser.swift")
        XCTAssertEqual(scenario.expected["demo_bug_line"]?.intValue, 42)
        XCTAssertEqual(scenario.support(surface: "ide")?.status, .supported)
        XCTAssertEqual(scenario.support(surface: "tui-interactive")?.status, .nonGoal)
        XCTAssertEqual(scenario.support(surface: "tui-headless")?.status, .nonGoal)
    }
}

private func repositoryRoot(anchorFilePath: String) throws -> URL {
    var directory = URL(fileURLWithPath: anchorFilePath).deletingLastPathComponent()
    for _ in 0..<12 {
        if FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("spec/cross-surface-acceptance.json").path
        ) {
            return directory
        }
        let parent = directory.deletingLastPathComponent()
        if parent.path == directory.path { break }
        directory = parent
    }
    throw CrossSurfaceAcceptanceSpecError.specMissing
}

private extension TranscriptEntry {
    var toolCall: ToolCallEntry? {
        guard case .toolCall(let entry) = self else { return nil }
        return entry
    }

    var assistantText: AssistantTextEntry? {
        guard case .assistantText(let entry) = self else { return nil }
        return entry
    }
}

private extension Dictionary where Key == String, Value == ACPValue {
    func string(_ key: String) -> String? {
        self[key]?.stringValue
    }

    func stringArray(_ key: String) -> [String] {
        self[key]?.arrayValue?.compactMap(\.stringValue) ?? []
    }
}

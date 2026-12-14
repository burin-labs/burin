//
//  PlanHandoffTargetTests.swift
//  BurinAppTests
//
//  "Hand to agent" belongs to the window that composed the plan. Every
//  conversation observes the same process-wide notification, so a hand-off
//  that names no conversation started the plan in every open window,
//  including other projects' folders.
//

import Foundation
import XCTest

import BurinCore
@testable import BurinApp

@MainActor
final class PlanHandoffTargetTests: XCTestCase {
    private func manager() -> ConversationManager {
        let manager = ConversationManager(workspaceSideEffectsEnabled: false)
        manager.provider = LLMProviderInfo(providerName: "stub", modelId: "stub-model")
        return manager
    }

    private func stop(_ managers: [ConversationManager]) {
        for manager in managers {
            manager.agentTask?.cancel()
        }
    }

    /// FALSIFIER: post the hand-off with `object: nil`, or observe it with
    /// `object: nil`, and the other window's conversation starts the plan too.
    func testHandToAgentStartsThePlanOnlyInTheOwningConversation() {
        let owner = manager()
        let other = manager()
        defer { stop([owner, other]) }
        let panel = DayPlanPanelViewModel()
        panel.bind(to: owner)
        panel.markdownText = "# Ship it\n\n## Steps\n- [ ] First step\n- [ ] Second step"

        XCTAssertTrue(panel.handToAgent())

        XCTAssertEqual(owner.activeMarkdownPlan?.title, "Ship it")
        XCTAssertNil(other.activeMarkdownPlan, "another window's conversation must not start this plan")
        XCTAssertFalse(other.entries.contains { $0.kind == .userMessage })
    }

    /// An edit to one window's plan updates that window's running plan only.
    func testAPlanEditReachesOnlyTheOwningConversation() {
        let owner = manager()
        let other = manager()
        defer { stop([owner, other]) }
        let running = MarkdownPlanDocument(title: "Running", bodyMarkdown: "- [ ] Keep going", richness: .shovelReady)
        owner.activeMarkdownPlan = running
        other.activeMarkdownPlan = running
        let panel = DayPlanPanelViewModel()
        panel.bind(to: owner)
        panel.seedMarkdownIfEmpty(with: running)

        panel.markdownText = "# Edited\n\n- [ ] A new step"
        panel.markdownDidChange()

        XCTAssertTrue(owner.activeMarkdownPlan?.bodyMarkdown.contains("A new step") == true)
        XCTAssertEqual(other.activeMarkdownPlan?.bodyMarkdown, running.bodyMarkdown)
    }

    func testAnUnboundPanelHandsOffNothing() {
        let panel = DayPlanPanelViewModel()
        panel.markdownText = "# Ship it\n\n## Steps\n- [ ] First step"
        XCTAssertFalse(panel.handToAgent())
    }
}

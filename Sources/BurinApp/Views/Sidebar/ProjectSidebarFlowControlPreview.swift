//
//  ProjectSidebarFlowControlPreview.swift
//  burin
//
//  Preview data for the trigger flow-control card.
//

import SwiftUI

#Preview("Trigger Flow Control") {
    ScrollView {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(flowControlPreviewTriggers) { trigger in
                TriggerFlowControlCard(trigger: trigger)
            }
        }
        .padding()
        .frame(width: 420)
    }
}

let flowControlPreviewTriggers: [HarnTriggerSummary] = [
    HarnTriggerSummary(
        id: "flow-throttle",
        provider: "github",
        kind: "github.issue",
        state: "active",
        version: 3,
        handlerKind: "workflow",
        received: 14,
        dispatched: 11,
        failed: 1,
        dlq: 0,
        inFlight: 2,
        lastReceivedMs: 1_713_556_800_000,
        flowControl: HarnTriggerFlowControl(
            mode: "throttle",
            throttleExpression: "tenant.id",
            rateLimitExpression: nil,
            debounceExpression: nil,
            singletonExpression: nil,
            batchExpression: nil,
            priorityExpression: "payload.priority",
            maxConcurrent: 4,
            queueDepthByKey: [
                HarnTriggerQueueDepth(key: "tenant_a", depth: 3),
                HarnTriggerQueueDepth(key: "tenant_b", depth: 1),
                HarnTriggerQueueDepth(key: "tenant_c", depth: 1)
            ],
            rateLimitUtilization: HarnTriggerRateLimitUtilization(
                windowSeconds: 60,
                count: 42,
                limit: 100,
                isApproximate: false
            ),
            costBudget: nil,
            usesApproximation: false
        ),
        rawJSON: "{}"
    ),
    HarnTriggerSummary(
        id: "flow-singleton",
        provider: "slack",
        kind: "slack.message",
        state: "active",
        version: 1,
        handlerKind: "workflow",
        received: 8,
        dispatched: 8,
        failed: 0,
        dlq: 0,
        inFlight: 1,
        lastReceivedMs: 1_713_556_800_000,
        flowControl: HarnTriggerFlowControl(
            mode: "singleton",
            throttleExpression: nil,
            rateLimitExpression: nil,
            debounceExpression: nil,
            singletonExpression: "thread.id",
            batchExpression: nil,
            priorityExpression: nil,
            maxConcurrent: 2,
            queueDepthByKey: nil,
            rateLimitUtilization: nil,
            costBudget: nil,
            usesApproximation: false
        ),
        rawJSON: "{}"
    ),
    HarnTriggerSummary(
        id: "flow-batch",
        provider: "linear",
        kind: "linear.issue",
        state: "active",
        version: 2,
        handlerKind: "workflow",
        received: 21,
        dispatched: 15,
        failed: 1,
        dlq: 0,
        inFlight: 3,
        lastReceivedMs: 1_713_556_800_000,
        flowControl: HarnTriggerFlowControl(
            mode: "batch",
            throttleExpression: nil,
            rateLimitExpression: "workspace.id",
            debounceExpression: nil,
            singletonExpression: nil,
            batchExpression: "workspace.id",
            priorityExpression: "payload.severity",
            maxConcurrent: 6,
            queueDepthByKey: [
                HarnTriggerQueueDepth(key: "workspace_alpha", depth: 5),
                HarnTriggerQueueDepth(key: "workspace_beta", depth: 2),
                HarnTriggerQueueDepth(key: "workspace_gamma", depth: 1),
                HarnTriggerQueueDepth(key: "workspace_delta", depth: 1),
                HarnTriggerQueueDepth(key: "workspace_epsilon", depth: 1),
                HarnTriggerQueueDepth(key: "workspace_zeta", depth: 1)
            ],
            rateLimitUtilization: HarnTriggerRateLimitUtilization(
                windowSeconds: 60,
                count: 17,
                limit: 30,
                isApproximate: true
            ),
            costBudget: HarnTriggerCostBudget(
                limitUSD: 1.0,
                usedUSD: 0.42,
                isApproximate: true
            ),
            usesApproximation: true
        ),
        rawJSON: "{}"
    )
]

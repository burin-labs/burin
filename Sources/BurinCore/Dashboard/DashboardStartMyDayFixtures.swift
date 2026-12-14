import Foundation

public enum DashboardStartMyDayFixtures {
    public static func cards(now: Date) -> [DashboardCard] {
        let slackThread = DashboardExternalRef(
            id: "fixture-slack-release-thread",
            kind: .slack,
            label: "Release checklist thread",
            url: "https://slack.example.com/archives/C0123/p1800000000",
            externalID: "C0123:1800000000"
        )
        let localHarnRun = DashboardExternalRef(
            id: "fixture-harn-local-eval-run",
            kind: .harn,
            label: "Local eval run",
            externalID: "local-eval-1800000000"
        )
        let githubIssue = DashboardExternalRef(
            id: "fixture-github-issue-650",
            kind: .github,
            label: "Issue #650",
            url: "https://github.com/example-org/example-repo/issues/650",
            externalID: "example-repo#650"
        )

        return [
            slackReleaseCard(now: now, slackThread: slackThread),
            localHarnEvalCard(now: now, localHarnRun: localHarnRun),
            githubTriageCard(now: now, githubIssue: githubIssue)
        ]
    }

    private static func slackReleaseCard(now: Date, slackThread: DashboardExternalRef) -> DashboardCard {
        DashboardCard(
            id: "fixture-start-my-day-slack-release",
            createdAt: now,
            updatedAt: now,
            provenance: DashboardProvenance(
                source: .system,
                summary: "Local fixture normalized from a Slack triage event."
            ),
            sourceLinks: [slackThread],
            content: .inbox(InboxCard(
                source: .slack,
                feedOrigin: .localFixture,
                priority: .urgent,
                summary: "Release checklist thread needs an owner decision before the morning standup.",
                whyItMatters: "The launch note cannot be sent until the docs owner confirms the final checklist.",
                suggestedAction: "Reply with the owner and a target time.",
                confidence: 0.91,
                proposedActions: [
                    DashboardInboxAction(
                        id: "reply",
                        kind: .reply,
                        title: "Reply with owner",
                        target: slackThread
                    )
                ],
                relatedRefs: [
                    DashboardRelatedRef(id: "person-docs-owner", kind: .person, label: "Docs owner"),
                    DashboardRelatedRef(id: "profile-release-rhythm", kind: .profile, label: "Release rhythm")
                ]
            ))
        )
    }

    private static func localHarnEvalCard(now: Date, localHarnRun: DashboardExternalRef) -> DashboardCard {
        DashboardCard(
            id: "fixture-start-my-day-local-harn-eval",
            createdAt: now,
            updatedAt: now,
            provenance: DashboardProvenance(
                source: .harn,
                summary: "Local Harn triage fixture."
            ),
            sourceLinks: [localHarnRun],
            content: .inbox(InboxCard(
                source: .harn,
                feedOrigin: .localHarn,
                priority: .high,
                summary: "Local Harn flagged a failing dashboard fixture replay during overnight checks.",
                whyItMatters: "The same replay path persists Home feed events, so failures can hide stale inbox state.",
                suggestedAction: "Open the run notes and decide whether the replay fixture needs an update.",
                confidence: 0.84,
                proposedActions: [
                    DashboardInboxAction(id: "open-run", kind: .open, title: "Open run")
                ],
                relatedRefs: [
                    DashboardRelatedRef(id: "job-local-evals", kind: .job, label: "Local eval sweep"),
                    DashboardRelatedRef(id: "run-local-eval-1800000000", kind: .run, label: "local-eval-1800000000")
                ]
            ))
        )
    }

    private static func githubTriageCard(now: Date, githubIssue: DashboardExternalRef) -> DashboardCard {
        DashboardCard(
            id: "fixture-start-my-day-github-triage",
            createdAt: now,
            updatedAt: now,
            provenance: DashboardProvenance(
                source: .harn,
                summary: "Harn fixture normalized from GitHub triage."
            ),
            sourceLinks: [githubIssue],
            content: .inbox(InboxCard(
                source: .github,
                feedOrigin: .localHarn,
                priority: .high,
                summary: "Harn triage found Start My Day inbox work ready to convert into a Home task.",
                whyItMatters: "The native queue is the user-facing surface for normalized connector triage.",
                suggestedAction: "Convert this card to a task and open the task canvas.",
                confidence: 0.88,
                proposedActions: [
                    DashboardInboxAction(
                        id: "convert",
                        kind: .convertToTask,
                        title: "Convert to task",
                        target: githubIssue
                    )
                ],
                relatedRefs: [
                    DashboardRelatedRef(id: "task-start-my-day", kind: .task, label: "Start My Day inbox"),
                    DashboardRelatedRef(id: "workflow-github-triage", kind: .workflow, label: "GitHub triage")
                ]
            ))
        )
    }
}

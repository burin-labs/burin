import BurinCompanionKit
import SwiftUI

struct RepositoryEvidenceView: View {
    @Environment(CompanionSession.self) private var session

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Repository evidence").font(.headline)
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") { session.refreshRepositoryStatus() }
            }
            if let status = session.repositoryStatus, status.target == session.followedTarget {
                if let error = status.error { Label(error, systemImage: "exclamationmark.circle") }
                if let repository = status.repository, let head = status.headSHA {
                    Text("\(repository) · \(status.branch ?? "") · \(head.prefix(12))").font(.caption).textSelection(.enabled)
                    if status.dirty == true { Text("Uncommitted edits are not part of this PR head.").font(.caption) }
                }
                ForEach(status.pullRequests) { pull in
                    if let url = URL(string: pull.url) {
                        Link("\(pull.state == "MERGED" ? "Merged" : pull.state == "CLOSED" ? "Closed" : pull.isDraft ? "Draft PR" : "Open PR"): \(pull.title)", destination: url)
                    }
                }
                if status.pullRequests.isEmpty, status.error == nil { Text("No PR was verified for this branch and commit.").font(.caption) }
                if let checks = status.checks {
                    Text(checksLabel(checks.state)).font(.subheadline.weight(.semibold))
                    Text("\(checks.observed) checks read · \(checks.pending) pending\(checks.incomplete ? " · partial result" : "")").font(.caption)
                    if !checks.failingNames.isEmpty { Text("Failed: " + checks.failingNames.joined(separator: ", ")).font(.caption).textSelection(.enabled) }
                }
                Text("Read \(status.observedAt.formatted(date: .abbreviated, time: .shortened))").font(.caption2).foregroundStyle(.secondary)
            } else { Text(session.followedTarget == nil ? "Select a task to read its repository evidence." : "Reading the checked-out commit and its PRs…").font(.caption) }
        }
        .padding(16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .task(id: session.followedTarget) { session.refreshRepositoryStatus() }
    }

    private func checksLabel(_ state: String) -> String {
        switch state {
        case "SUCCESS": "GitHub reports checks passed"
        case "FAILURE", "ERROR": "GitHub reports failed checks"
        case "PENDING", "EXPECTED": "Checks are still pending"
        case "PARTIAL": "The check list is incomplete"
        default: "No complete check result was reported"
        }
    }
}

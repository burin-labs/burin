import SwiftUI
import BurinCore

/// Listens for `.composeDayPlan` (command palette → "Compose Day Plan") and
/// presents the editable markdown plan sheet. On first open it infers a
/// markdown plan from local workspace context; the `DayPlanFixture` seed is
/// kept behind `--debug-day-plan-fixture` so production opens are backed by
/// live workspace context or an editable fallback, never test data.
struct ComposeDayPlanObserverModifier: ViewModifier {
    let conversation: ConversationManager
    let projectRoot: String?
    let roots: [String]
    let openLedgerItems: ([String]) -> [DayPlanLedgerItem]
    @State private var isPresented = false
    @State private var isComposing = false
    @State private var viewModel = DayPlanPanelViewModel()

    private var useFixture: Bool {
        CommandLine.arguments.contains("--debug-day-plan-fixture")
    }

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .composeDayPlan)) { _ in
                viewModel.bind(to: conversation)
                viewModel.configure(projectRoot: projectRoot)
                isPresented = true
                composeIfNeeded()
            }
            .onReceive(NotificationCenter.default.publisher(for: .dayPlanStateDidChange, object: conversation)) { notification in
                guard let data = notification.userInfo?["plan"] as? Data,
                      let plan = Self.decodePlan(data) else {
                    return
                }
                viewModel.applyExternalPlan(plan)
            }
            .sheet(isPresented: $isPresented) {
                DayPlanPanelView(viewModel: viewModel)
            }
    }

    private func composeIfNeeded() {
        guard viewModel.markdownText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              viewModel.plan == nil,
              !isComposing else { return }
        guard !useFixture else {
            viewModel.seedIfEmpty(with: DayPlanFixture.threeRoot3Item())
            return
        }
        guard let projectRoot else {
            viewModel.seedMarkdownIfEmpty(with: MarkdownPlanLiveCompose.fallbackDocument(
                title: "Plan",
                body: "",
                richness: viewModel.markdownRichness
            ))
            return
        }
        isComposing = true
        Task { @MainActor in
            let title = "Plan work across \(workspaceName(projectRoot))"
            let body = ledgerBody(roots: roots.isEmpty ? [projectRoot] : roots)
            await viewModel.inferMarkdown(title: title, body: body)
            if viewModel.markdownText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                viewModel.seedMarkdownIfEmpty(with: MarkdownPlanLiveCompose.fallbackDocument(
                    title: title,
                    body: body,
                    richness: viewModel.markdownRichness
                ))
            }
            isComposing = false
        }
    }

    private func workspaceName(_ projectRoot: String) -> String {
        URL(fileURLWithPath: projectRoot, isDirectory: true).lastPathComponent
    }

    private func ledgerBody(roots: [String]) -> String {
        var lines: [String] = []
        if !roots.isEmpty {
            lines.append("Workspace roots:")
            lines.append(contentsOf: roots.map { "- \($0)" })
        }
        let openItems = openLedgerItems(self.roots)
        if !openItems.isEmpty {
            lines.append("")
            lines.append("Open work:")
            for item in openItems {
                var line = "- \(item.id): \(item.title)"
                if let scope = item.scope { line += " [scope=\(scope)]" }
                if let kind = item.kind { line += " [kind=\(kind)]" }
                if let summary = item.summary { line += " - \(summary)" }
                lines.append(line)
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func decodePlan(_ data: Data) -> DayPlan? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(DayPlan.self, from: data)
    }
}

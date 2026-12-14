import BurinCompanionKit
import SwiftUI

struct SavedConversationView: View {
    @Environment(CompanionSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [CompanionEntry] = []
    @State private var loading = true

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if let page = session.historyPage {
                        if let error = page.error { Label(error, systemImage: "exclamationmark.circle") }
                        if page.sourceTruncated { Text("The saved source exceeds this read's limit. Open the task on your Mac for its full history.").font(.caption) }
                        if page.hasMore { Button("Earlier saved entries") { loading = true; session.requestSavedHistory(beforeID: entries.first?.id) }.disabled(loading) }
                        if entries.isEmpty, page.error == nil, !loading { Text("This saved task has no conversation entries.") }
                    }
                    if loading { ProgressView("Reading saved history") }
                    ForEach(entries) { entry in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(entry.label ?? entry.kind.rawValue.capitalized).font(.caption).foregroundStyle(.secondary)
                            Text(.init(entry.text)).textSelection(.enabled)
                        }
                    }
                }.padding(24)
            }
            .navigationTitle("Saved conversation")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
            .task { session.requestSavedHistory() }
            .onChange(of: session.historyPage) {
                guard let page = session.historyPage else { return }
                let existing = Set(entries.map(\.id))
                entries = Array((page.entries.filter { !existing.contains($0.id) } + entries).prefix(240))
                loading = false
            }
        }
    }
}

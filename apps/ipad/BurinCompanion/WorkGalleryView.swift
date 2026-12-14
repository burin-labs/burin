import BurinCompanionKit
import SwiftUI

/// A doorway into existing source work, never a second ticket database.
struct WorkGalleryView: View {
    @Environment(CompanionSession.self) private var session
    @Environment(SketchLibrary.self) private var library
    @Environment(Dictation.self) private var dictation
    @State private var phrase = ""
    let onOpen: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    HStack {
                        TextField("What was that task?", text: $phrase).onSubmit { session.searchGallery(phrase) }
                        DictationButton(field: "workSearch", text: $phrase)
                        Button("Search") { session.searchGallery(phrase) }
                    }.themedField()
                    if let page = session.gallery {
                        if let error = page.error { Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.secondary) }
                        if page.incomplete { Text("This is a partial source page. More work may be available.").font(.caption).foregroundStyle(.secondary) }
                        if page.items.isEmpty, page.error == nil {
                            Text("No source work matched. Open a local draft to explore the idea.")
                        }
                        ForEach(page.items) { item in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(item.title).font(.headline)
                                Text(item.matchReason).font(.subheadline).foregroundStyle(.secondary)
                                HStack {
                                    Text(state(item.state)).font(.caption)
                                    Spacer()
                                    if let link = item.sourceURL, let url = URL(string: link) { Link("Source", destination: url) }
                                    Button(item.target == nil ? "Open notebook" : "Continue") {
                                        let notebook = library.openNotebook(for: item.target, notebookID: item.notebookID, title: item.title)
                                        session.openWorkItem(item, notebookID: notebook.id)
                                        onOpen()
                                    }.buttonStyle(.borderedProminent)
                                        .disabled(item.target == nil && (item.state == .inFlight || item.state == .unknown))
                                }
                                Text("Read \(item.observedAt.formatted(date: .abbreviated, time: .shortened))").font(.caption2).foregroundStyle(.secondary)
                            }
                            .padding(16).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                        }
                    } else {
                        Text(session.isConnected ? "Reading work from its sources…" : "Reconnect your Mac to read the work shelf.").foregroundStyle(.secondary)
                    }
                    Button("Open a new local draft", systemImage: "square.and.pencil") {
                        let notebook = library.newSketch(title: phrase.isEmpty ? nil : phrase)
                        session.openWorkItem(nil, notebookID: notebook.id)
                        onOpen()
                    }.buttonStyle(.bordered)
                }
                .padding(24)
            }
            .navigationTitle("Work shelf")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done", action: onOpen) } }
            .task { session.searchGallery() }
        }
    }

    private func state(_ state: CompanionWorkItem.State) -> String {
        switch state {
        case .available: "Ready to open"
        case .inFlight: "An open PR already owns this issue"
        case .needsDecision: "Needs your decision"
        case .continuation: "Continue the saved task"
        case .unknown: "Ownership is not fully known"
        }
    }
}

import PencilKit
import SwiftUI

/// The sidebar: the project this iPad follows, then one list of everything
/// the main pane can show (the atlas, prototypes, and sketches, newest
/// first), each sketch with where it stands with the agent.
struct SketchListView: View {
    @Environment(SketchLibrary.self) private var library
    @Environment(CompanionSession.self) private var session
    /// The atlas or a prototype replaces the canvas while shown; picking a
    /// sketch returns.
    @Binding var pane: WorkbenchPane
    var onOpen: () -> Void = {}
    @State private var renaming: SketchDocument?
    @State private var deleting: SketchDocument?
    @State private var draftTitle = ""

    /// One selection across every section, so each row highlights the same way.
    private enum Item: Hashable {
        case atlas, prototype(String), sketch(UUID)
    }

    private var selection: Binding<Item?> {
        Binding {
            switch pane {
            case .atlas: .atlas
            case .prototype(let id): .prototype(id)
            case .sketch: .sketch(library.selectedID)
            }
        } set: { item in
            switch item {
            case .atlas?: withAnimation(.snappy) { pane = .atlas }
            case .prototype(let id)?: withAnimation(.snappy) { pane = .prototype(id) }
            case .sketch(let id)?:
                library.selectedID = id
                pane = .sketch
            case nil: break
            }
            if item != nil { onOpen() }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            List(selection: selection) {
                Label(L10n.Atlas.title, systemImage: "map")
                    .font(Theme.controlFont)
                    .tag(Item.atlas)
                    .accessibilityHint(L10n.Atlas.rowHint)
                prototypeSection
                Section {
                    ForEach(library.sketches) { sketch in
                        SketchRow(sketch: sketch, status: status(of: sketch), isSelected: pane == .sketch && sketch.id == library.selectedID)
                            .tag(Item.sketch(sketch.id))
                            .contextMenu {
                                Button(L10n.Common.rename, systemImage: "pencil") {
                                    draftTitle = sketch.title
                                    renaming = sketch
                                }
                                Button(L10n.Common.delete, systemImage: "trash", role: .destructive) { deleting = sketch }
                            }
                    }
                } header: {
                    HStack {
                        Text(L10n.Sidebar.sketches)
                        Spacer()
                        HeaderIconButton(symbol: "square.and.pencil", label: L10n.Sidebar.newSketch) {
                            library.newSketch()
                            pane = .sketch
                            onOpen()
                        }
                    }
                }
            }
            .listStyle(.sidebar)
        }
        .background(Color(.secondarySystemBackground))
        .alert(L10n.Sidebar.renameSketch, isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField(L10n.Sidebar.namePlaceholder, text: $draftTitle)
            Button(L10n.Common.cancel, role: .cancel) {}
            Button(L10n.Common.rename) { if let sketch = renaming { library.rename(sketch.id, to: draftTitle) } }
        }
        .confirmationDialog("Delete notebook?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible, presenting: deleting) { sketch in
            Button(L10n.Common.delete, role: .destructive) { library.delete(sketch.id) }
            Button(L10n.Common.cancel, role: .cancel) {}
        } message: { _ in
            Text("This removes the notebook’s ink and notes from this iPad. It does not cancel work already queued or running on your Mac.")
        }
    }

    /// Project choice belongs to the notebook list. The navigation system owns
    /// sidebar presentation on both compact and regular windows.
    private var header: some View {
        HStack(spacing: 6) {
            projectPicker
        }
        .padding(.horizontal, Theme.gutter)
        .frame(minHeight: Theme.headerHeight)
    }

    /// Which project on the Mac this iPad follows.
    private var projectPicker: some View {
        Menu {
            ForEach(session.projects.projects) { project in
                Button {
                    session.selectProject(project.id)
                } label: {
                    if project.id == session.followedProjectID {
                        Label(project.name, systemImage: "checkmark")
                    } else {
                        Text(project.isBusy ? L10n.Sidebar.projectWorking(project.name) : project.name)
                    }
                }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "folder.fill").font(Theme.iconFont).foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(selectedProjectName).font(Theme.titleFont).lineLimit(1)
                    Text(projectCountText).font(Theme.captionFont).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                if session.projects.projects.count > 1 {
                    Image(systemName: "chevron.up.chevron.down").font(Theme.captionFont).foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(session.projects.projects.isEmpty)
    }

    private var selectedProjectName: String {
        session.projects.projects.first { $0.id == session.followedProjectID }?.name ?? L10n.Sidebar.noProject
    }

    private var projectCountText: String {
        let count = session.projects.projects.count
        return count == 1 ? L10n.Sidebar.openOnMac : L10n.Sidebar.openProjects(count)
    }

    /// Working prototypes the agent built from sketches, newest first.
    @ViewBuilder
    private var prototypeSection: some View {
        let building = session.buildingPrototypeIDs.subtracting(session.prototypes.map(\.id))
        if !session.prototypes.isEmpty || !building.isEmpty {
            Section(L10n.Sidebar.prototypes) {
                if !building.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(L10n.Sidebar.building).font(Theme.controlFont).foregroundStyle(.secondary)
                    }
                    .selectionDisabled()
                }
                ForEach(session.prototypes) { prototype in
                    Label(prototype.title, systemImage: session.buildingPrototypeIDs.contains(prototype.id) ? "circle.dotted" : "sparkles.rectangle.stack")
                        .font(Theme.controlFont)
                        .lineLimit(1)
                        .tag(Item.prototype(prototype.id))
                }
            }
        }
    }

    private func status(of sketch: SketchDocument) -> SketchStatus {
        if session.isQueued(sourceID: sketch.id.uuidString) { return .queued }
        if session.transcript.isRunning && session.lastAcceptedSourceID == sketch.id.uuidString { return .working }
        guard sketch.sentAt != nil else { return sketch.isEmpty ? .empty : .draft }
        return sketch.regions.contains(where: { !$0.committed && $0.hasInk }) ? .changed : .sent
    }
}
/// Where a sketch stands with the agent.
enum SketchStatus {
    case empty, draft, changed, queued, sent, working

    var label: String {
        switch self {
        case .empty: L10n.SketchStatus.empty
        case .draft: L10n.SketchStatus.draft
        case .changed: L10n.SketchStatus.changed
        case .queued: L10n.SketchStatus.queued
        case .sent: L10n.SketchStatus.sent
        case .working: L10n.SketchStatus.working
        }
    }

    var symbol: String {
        switch self {
        case .empty: "circle.dashed"
        case .draft: "circle"
        case .changed: "pencil.circle"
        case .queued: "clock"
        case .sent: "checkmark.circle"
        case .working: "circle.dotted"
        }
    }

    var tint: Color {
        switch self {
        case .working, .queued: Theme.accent
        case .changed: .orange
        default: .secondary
        }
    }
}

private struct SketchRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let sketch: SketchDocument
    let status: SketchStatus
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 10) {
            if !dynamicTypeSize.isAccessibilitySize {
                thumbnail
                .frame(width: 56, height: 42)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(.separator), lineWidth: 0.5))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(sketch.title).font(Theme.controlFont).lineLimit(1)
                Label(status.label, systemImage: status.symbol)
                    .font(Theme.captionFont)
                    .lineLimit(1)
                    // On the selection highlight, tinted secondary text loses contrast.
                    .foregroundStyle(isSelected ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(status.tint))
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var thumbnail: some View {
        Image(systemName: sketch.isEmpty ? "scribble" : "pencil.and.outline").foregroundStyle(.secondary)
    }
}

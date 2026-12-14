import BurinCompanionKit
import PencilKit
import SwiftUI

enum WorkbenchPane: Hashable { case sketch, atlas, prototype(String) }

/// One notebook projection, with the existing atlas, prototypes, and detailed
/// transcript one action away. New replies append without moving earlier ink.
struct WorkbenchView: View {
    @Environment(CompanionSession.self) private var session
    @Environment(SketchLibrary.self) private var library
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var pane: WorkbenchPane = .sketch
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic
    @State private var compactColumn: NavigationSplitViewColumn = .detail
    @State private var showDetails = false
    @State private var showGallery = false
    @State private var showConnection = false
    @State private var tool: InkTool = .pen
    @State private var color: Color = .black
    @AppStorage("companion.penWidth") private var penWidth = InkTool.defaultPenWidth
    @AppStorage("companion.markerWidth") private var markerWidth = InkTool.defaultMarkerWidth
    @State private var activePaperIDs = Set<UUID>()
    @State private var heldRegions: [NotebookRegion]?

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility, preferredCompactColumn: $compactColumn) {
            SketchListView(pane: $pane) { compactColumn = .detail }
                .navigationTitle("Notebooks")
                .navigationBarTitleDisplayMode(.inline)
                .navigationSplitViewColumnWidth(min: Theme.sketchListWidth, ideal: dynamicTypeSize.isAccessibilitySize ? 400 : Theme.sketchListWidth, max: 480)
        } detail: {
            VStack(spacing: 0) {
                switch pane {
                case .atlas: AtlasView()
                case .prototype(let id): PrototypeView(prototypeID: id)
                case .sketch: notebook
                }
            }
            .navigationTitle("Burin Draw")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { workbenchToolbar }
        }
        .navigationSplitViewStyle(.prominentDetail)
        .onChange(of: dynamicTypeSize, initial: true) {
            columnVisibility = dynamicTypeSize.isAccessibilitySize ? .detailOnly : .automatic
        }
        .sheet(isPresented: $showDetails) { ConversationPane().presentationDetents([.large]) }
        .sheet(isPresented: $showGallery) { WorkGalleryView { showGallery = false } }
        .sheet(isPresented: $showConnection) {
            NavigationStack {
                Form {
                    Section("Mac connection") {
                        Label(session.link.status, systemImage: session.isConnected ? "wifi" : "wifi.slash")
                        Button("Reconnect now") { session.reconnect() }.disabled(session.reconnectHost == nil)
                        if !session.isConnected { Text("Your notebook stays on this iPad while the connection recovers.") }
                    }
                    Section("Project") {
                        if session.projects.projects.isEmpty {
                            Text("No project is available. Open a project in Burin Code on your Mac.")
                        } else {
                            ForEach(session.projects.projects) { project in
                                Button { session.selectProject(project.id) } label: {
                                    Label(project.name, systemImage: project.id == session.followedProjectID ? "checkmark" : "folder")
                                }
                            }
                        }
                    }
                }
                .navigationTitle("Connection")
                .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { showConnection = false } } }
            }
            .presentationDetents([.medium, .large])
        }
        .onChange(of: library.selectedID) {
            heldRegions = nil
            activePaperIDs.removeAll()
            if let target = library.selected.target, !session.isAwaitingBinding(for: library.selectedID) { session.selectSession(target) }
        }
    }

    @ToolbarContentBuilder
    private var workbenchToolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            Button { showConnection = true } label: {
                VStack(spacing: 2) {
                    Text("Burin Draw").font(Theme.titleFont)
                    Label(session.connectionSummary, systemImage: session.isConnected ? "wifi" : "wifi.slash")
                        .font(Theme.captionFont).lineLimit(1)
                }
            }
            .accessibilityLabel("Connection: \(session.connectionSummary)")
            .accessibilityHint("Shows Mac connection and project settings")
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button("Work shelf", systemImage: "square.grid.2x2") { showGallery = true }.labelStyle(.iconOnly)
            taskPicker
                .labelStyle(.iconOnly)
            Button("Transcript, diffs, and source links", systemImage: "text.bubble") { showDetails = true }.labelStyle(.iconOnly)
            if (session.transcript.isRunning && library.selected.target == session.followedTarget) || session.hasPendingWork(for: library.selected.target) {
                Button(role: .destructive) {
                    library.setAutomaticCorrections(library.selectedID, enabled: false)
                    if let target = library.selected.target { session.stop(target) }
                } label: { Label("Stop", systemImage: "stop.circle.fill") }
                .tint(.red)
                .accessibilityHint("Requests cancellation of this task immediately")
            }
        }
    }

    private var taskPicker: some View {
        Menu {
            Button("New task in this project") {
                session.newTask()
            }.disabled(!session.isConnected || session.followedProjectID == nil)
            if library.selected.target != nil {
                Button("Use this notebook in a new task") { session.newTask(reusingNotebook: true) }
                    .disabled(!session.isConnected || !session.canReuseNotebookForNewTask)
            }
            ForEach(session.sessions.sessions.filter { $0.target.projectID == session.followedProjectID }) { task in
                Button(task.title) {
                    library.openNotebook(for: task.target, title: task.title)
                    session.selectSession(task.target)
                }
            }
        } label: { Label("Task", systemImage: "bookmark") }
            .accessibilityLabel("Choose the exact task this notebook directs")
    }

    private var notebook: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                HStack {
                    Text(library.selected.title).font(.title2.weight(.semibold)).lineLimit(1)
                        .accessibilityIdentifier("notebook.title")
                    Spacer()
                    if library.selected.automaticCorrections {
                        Button("Pause corrections", systemImage: "pause.circle") { library.setAutomaticCorrections(library.selectedID, enabled: false) }
                    } else if library.selected.sentAt != nil {
                        Button("Resume corrections", systemImage: "play.circle") { library.setAutomaticCorrections(library.selectedID, enabled: true) }
                    }
                }
                if let error = library.saveError ?? session.notice {
                    Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                }
                ForEach(heldRegions ?? library.selected.regions) { region in
                    if region.kind == .question, let question = region.question {
                        NotebookQuestionPaper(documentID: library.selectedID, region: region, question: question, onDrawingActivity: { active in
                            paperActivity(region.id, active: active)
                        })
                    } else {
                        NotebookPaper(documentID: library.selectedID, region: region, tool: $tool, color: $color, penWidth: $penWidth, markerWidth: $markerWidth, onDrawingActivity: { active in
                            paperActivity(region.id, active: active)
                        })
                    }
                }
                .id(library.selectedID)
                Button("Add paper region", systemImage: "plus") { library.addRegion(documentID: library.selectedID) }
                    .buttonStyle(.bordered).frame(maxWidth: .infinity)
            }
            .padding(24)
        }
        .scrollDisabled(!activePaperIDs.isEmpty)
        .background(Color(.systemGroupedBackground))
    }

    private func paperActivity(_ id: UUID, active: Bool) {
        if active {
            if activePaperIDs.isEmpty { heldRegions = library.selected.regions }
            activePaperIDs.insert(id)
        } else {
            activePaperIDs.remove(id)
            if activePaperIDs.isEmpty { heldRegions = nil }
        }
    }
}

private struct NotebookPaper: View {
    @Environment(CompanionSession.self) private var session
    @Environment(SketchLibrary.self) private var library
    @Environment(Dictation.self) private var dictation
    let documentID: UUID
    let region: NotebookRegion
    @Binding var tool: InkTool
    @Binding var color: Color
    @Binding var penWidth: Double
    @Binding var markerWidth: Double
    var onDrawingActivity: (Bool) -> Void = { _ in }
    @State private var drawing = PKDrawing()
    @State private var note = ""
    @State private var controller = CanvasController()
    @State private var visible = false
    @State private var isDrawing = false
    @State private var error: String?
    @State private var preparing = false
    @State private var expanded = false
    @State private var showWidth = false
    @State private var correctionPending = false
    @State private var lastLocalInk: Data?
    @State private var lastLocalNote = ""
    private static let size = CGSize(width: 800, height: 520)

    private var document: SketchDocument? { library.sketches.first { $0.id == documentID } }
    private var target: CompanionTarget? { document?.target }
    private var changeIdentity: String {
        "\(region.revision):\(target.debugDescription):\(document?.automaticCorrections == true):\(session.question?.id ?? ""):\(visible):\(isDrawing)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    paperTitle
                    Spacer()
                    if !region.committed || isDrawing { drawingTools }
                    expandButton
                }
                VStack(alignment: .leading) {
                    HStack { paperTitle; Spacer(); expandButton }
                    if !region.committed || isDrawing { drawingTools }
                }
            }
            if expanded {
                Color.clear.aspectRatio(Self.size.width / Self.size.height, contentMode: .fit)
            } else {
                paper
            }
            if let error { Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red) }
            if region.kind == .reply, let reply = region.background {
                Text(reply.drawing.summary).textSelection(.enabled)
                if let evidence = reply.evidence {
                    Text("Saved task state: \(evidence.state) · \(evidence.observedTools) tool results · \(evidence.pending) pending records · \(evidence.unassigned) unassigned\(evidence.truncated ? " · partial history" : "")").font(Theme.captionFont)
                    if !evidence.failedTools.isEmpty {
                        Text("Saved failed tool results: " + evidence.failedTools.joined(separator: ", ")).font(Theme.captionFont).foregroundStyle(.red)
                    }
                    if !evidence.verifiedPaths.isEmpty {
                        Text("Verification reported for: " + evidence.verifiedPaths.joined(separator: ", ")).font(Theme.captionFont).textSelection(.enabled)
                    } else {
                        Text("No path verification was reported.").font(Theme.captionFont)
                    }
                    Text("Source \(reply.sourceHash.prefix(12)) · \(reply.sourceEventIDs.count) saved events").font(Theme.captionFont).foregroundStyle(.secondary)
                }
                HStack {
                    Text("Reply to paper \(reply.regionID.uuidString.prefix(8)) · \(reply.model)").font(Theme.captionFont).foregroundStyle(.secondary)
                    Spacer()
                    Button("Annotate this reply", systemImage: "pencil.and.outline") { library.addRegion(documentID: documentID, background: reply) }
                }
            } else if !region.committed || isDrawing {
                HStack {
                    TextField("A few words, or dictate", text: $note, axis: .vertical).lineLimit(1...3)
                        .accessibilityIdentifier("notebook.note")
                    DictationButton(field: region.id.uuidString, text: $note)
                }.themedField()
                ViewThatFits(in: .horizontal) {
                    HStack {
                        submissionHint.fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 16)
                        submissionAction.fixedSize(horizontal: true, vertical: false)
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        submissionHint
                        submissionAction.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .padding(16).background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
        .fullScreenCover(isPresented: $expanded) {
            NavigationStack {
                GeometryReader { geometry in
                    let width = min(max(1, geometry.size.width - 24), max(1, geometry.size.height - 24) * Self.size.width / Self.size.height)
                    paper.frame(width: width)
                        .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
                }
                .background(Color(.systemGroupedBackground))
                .navigationTitle("Drawing")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItemGroup(placement: .bottomBar) {
                        if !region.committed || isDrawing { drawingTools }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { expanded = false }.disabled(isDrawing)
                    }
                }
            }
            .interactiveDismissDisabled(isDrawing)
        }
        .onAppear(perform: load)
        .onDisappear {
            guard !expanded else { return }
            let finalInk = controller.canvas?.drawing ?? drawing
            if document?.regions.first(where: { $0.id == region.id })?.committed == true {
                library.retainLateInk(documentID: documentID, sourceRegionID: region.id, drawing: finalInk, note: note)
            } else if visible, error == nil {
                library.updateRegion(documentID: documentID, regionID: region.id, drawing: finalInk, note: note)
            }
            onDrawingActivity(false)
            visible = false
            drawing = PKDrawing()
            controller.canvas = nil
        }
        .onChange(of: drawing) { save() }
        .onChange(of: note) { save() }
        .onChange(of: region.committed) { if !isDrawing { load() } }
        .onChange(of: region.revision) {
            if !isDrawing, let incoming = try? library.drawing(for: region), incoming != drawing { load() }
        }
        .onChange(of: isDrawing) { if !isDrawing, region.committed {
            library.retainLateInk(documentID: documentID, sourceRegionID: region.id, drawing: drawing, note: note)
            load()
        } }
        .task(id: changeIdentity) { await previewAndCorrect() }
    }

    private var paper: some View {
        PinnedPaperSurface(size: Self.size, isDrawing: isDrawing) {
            ZStack(alignment: .topLeading) {
                if let reply = region.background {
                    DiagramView(diagram: reply.drawing.diagram, strokes: [], onShowInk: {}, showControls: false)
                }
                PencilCanvas(drawing: $drawing, tool: tool.pkTool(color: UIColor(color), width: tool == .marker ? markerWidth : penWidth), controller: controller,
                             transparent: region.background != nil, allowsDrawing: !region.committed || isDrawing, scrolls: false,
                             drawingLabel: region.kind == .reply ? "Agent relationship diagram" : "Notebook ink region", drawingIdentifier: "notebook.ink",
                             onDrawingActivity: { active in
                                 if !active, document?.regions.first(where: { $0.id == region.id })?.committed == true {
                                     library.retainLateInk(documentID: documentID, sourceRegionID: region.id, drawing: controller.canvas?.drawing ?? drawing, note: note)
                                 }
                                 isDrawing = active
                                 onDrawingActivity(active)
                             }, onSizeChange: { _ in })
            }
        }
        .clipped().overlay(Rectangle().stroke(.black.opacity(0.08)))
    }

    @ViewBuilder
    private var submissionHint: some View {
        Group {
            if !session.isConnected {
                Text("Reconnect your Mac to start work. Your notebook stays on this iPad.")
            } else if session.followedProjectID == nil {
                Text("Open a project on your Mac to choose where this drawing goes.")
            } else if correctionPending {
                VStack(alignment: .leading) {
                    Text("Correction will send after the quiet gap")
                    Button("Keep exploring") { library.setAutomaticCorrections(documentID, enabled: false) }
                }
            } else {
                Text("Pause to preview; idle ink does not start work").foregroundStyle(.secondary)
            }
        }
        .font(Theme.captionFont)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("notebook.submissionHelp")
    }

    @ViewBuilder
    private var submissionAction: some View {
        Group {
            if target == nil {
                Button(session.isAwaitingBinding(for: documentID) ? "Preparing your task…" : "Use drawing in a new task", systemImage: "bookmark") { session.newTask() }
                    .disabled(!session.isConnected || session.followedProjectID == nil || session.isAwaitingBinding(for: documentID))
            } else {
                Button(document?.sentAt == nil ? "Start task" : "Send correction", systemImage: "paperplane") { commit() }
                    .disabled(error != nil || preparing || session.submitting || session.isAwaitingBinding(for: documentID) || (drawing.strokes.isEmpty && note.isEmpty))
            }
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.roundedRectangle(radius: Theme.fieldRadius))
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("notebook.submissionAction")
    }

    private var drawingTools: some View {
        HStack {
            Menu {
                Picker("Drawing tool", selection: $tool) {
                    ForEach(InkTool.allCases) { Text($0.label).tag($0) }
                }
            } label: { HeaderIcon(symbol: tool.symbol) }
                .accessibilityLabel("Drawing tool")
                .accessibilityValue(tool.label)
            ColorPicker("Ink color", selection: $color).labelsHidden()
                .frame(minWidth: Theme.controlSize, minHeight: Theme.controlSize)
            if tool == .pen || tool == .marker {
                HeaderIconButton(symbol: "lineweight", label: "Stroke width") { showWidth = true }
                    .popover(isPresented: $showWidth) {
                        VStack(alignment: .leading, spacing: 16) {
                            Text("Stroke width").font(.headline)
                            Slider(value: tool == .marker ? $markerWidth : $penWidth, in: 1...30, step: 1)
                                .accessibilityLabel("Stroke width")
                            HStack {
                                Text("\(Int(tool == .marker ? markerWidth : penWidth)) pt")
                                    .monospacedDigit()
                                Spacer()
                                Circle().fill(color).frame(width: tool == .marker ? markerWidth : penWidth, height: tool == .marker ? markerWidth : penWidth)
                            }
                        }
                        .padding(24).frame(width: 280)
                        .presentationCompactAdaptation(.popover)
                    }
            }
            HeaderIconButton(symbol: "arrow.uturn.backward", label: L10n.Common.undo) { controller.undo() }
        }
    }

    private var paperTitle: some View {
        Label(region.kind == .reply ? "Agent drawing" : (region.committed ? "Your saved ink" : "Your ink"), systemImage: region.kind == .reply ? "sparkles" : "pencil.tip")
            .font(Theme.captionFont.weight(.semibold))
    }

    private var expandButton: some View {
        HeaderIconButton(symbol: "arrow.up.left.and.arrow.down.right", label: "Full-screen drawing") { expanded = true }
            .disabled(isDrawing)
            .accessibilityIdentifier("notebook.expandDrawing")
    }

    private func load() {
        visible = false
        do {
            drawing = try library.drawing(for: region)
            note = region.note
            lastLocalInk = drawing.dataRepresentation()
            lastLocalNote = note
            error = nil
        } catch { self.error = "This region's original ink is unavailable or changed. It has not been regenerated." }
        visible = true
    }

    private func save() {
        guard visible, !region.committed, error == nil else { return }
        let bytes = drawing.dataRepresentation()
        guard bytes != lastLocalInk || note != lastLocalNote else { return }
        lastLocalInk = bytes
        lastLocalNote = note
        library.updateRegion(documentID: documentID, regionID: region.id, drawing: drawing, note: note)
    }

    private func capture(mode: WorkIntent.Mode, ink: PKDrawing, text: String, current: NotebookRegion, target: CompanionTarget) async -> Submission {
        var anchors: [WorkIntent.Anchor] = document?.anchors ?? []
        if let document { anchors.append(.init(kind: "notebook", id: document.id.uuidString)) }
        let background = current.background.map {
            ImageRenderer(content: DiagramView(diagram: $0.drawing.diagram, strokes: [], onShowInk: {}, showControls: false).frame(width: Self.size.width, height: Self.size.height)).uiImage
        } ?? nil
        let pages = await SketchRenderer.sketchPages([ink], pageSize: Self.size, background: background)
        if let reply = current.background { anchors.append(.init(kind: "illustration", id: reply.id, revision: reply.sourceHash)) }
        if let parent = current.parentRegionID { anchors.append(.init(kind: "paper", id: parent.uuidString)) }
        let intent = WorkIntent(regionID: current.id, revision: current.revision, mode: mode, anchors: anchors)
        return Submission(id: mode == .explore ? "preview:\(current.id):\(current.revision)" : UUID().uuidString, note: text.isEmpty ? nil : text, projectID: target.projectID, target: target, attachments: [.sketch(Sketch(pages: pages)), .workIntent(intent)])
    }

    private func previewAndCorrect() async {
        guard visible, !region.committed, !isDrawing, error == nil, session.question == nil,
              !drawing.strokes.isEmpty || !note.isEmpty else { return }
        let revision = region.revision
        let bound = target
        correctionPending = document?.automaticCorrections == true
        defer { correctionPending = false }
        do { try await Task.sleep(for: .milliseconds(1100)) } catch { return }
        guard let bound, let current = document?.regions.first(where: { $0.id == region.id }) else { return }
        let preview = await capture(mode: .explore, ink: drawing, text: note, current: current, target: bound)
        guard !Task.isCancelled, target == bound,
              document?.regions.first(where: { $0.id == region.id })?.revision == revision else { return }
        if let target = preview.target { library.bind(documentID, to: target) }
        session.send(.interpret(preview))
        guard document?.automaticCorrections == true else { return }
        do { try await Task.sleep(for: .milliseconds(900)) } catch { return }
        guard !Task.isCancelled, !session.submitting,
              !library.outbox.contains(where: { $0.submission.workIntent?.regionID == region.id && $0.submission.workIntent?.revision == revision }) else { return }
        commit(userInitiated: false)
    }

    private func commit(userInitiated: Bool = true) {
        guard error == nil, !preparing, !session.isAwaitingBinding(for: documentID), let target, let current = document?.regions.first(where: { $0.id == region.id }) else { return }
        preparing = true
        let snapshot = drawing
        let ink = snapshot.dataRepresentation()
        let text = note
        let mode: WorkIntent.Mode = document?.sentAt == nil ? .execute : .correct
        let stopEpoch = session.stopEpoch(for: target)
        Task {
            defer { preparing = false }
            let submission = await capture(mode: mode, ink: snapshot, text: text, current: current, target: target)
            guard session.stopEpoch(for: target) == stopEpoch, document?.target == target else { return }
            if !userInitiated {
                guard document?.automaticCorrections == true,
                      document?.regions.first(where: { $0.id == current.id })?.revision == current.revision else { return }
            }
            library.bind(documentID, to: target)
            library.setAutomaticCorrections(documentID, enabled: true)
            session.submit(.init(submission: submission, sourceID: documentID.uuidString, ink: ink))
        }
    }
}

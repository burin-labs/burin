import BurinCompanionKit
import SwiftUI

/// The selected project's architecture, one folder at a time: what each part
/// is, what imports what, and a tray that turns a selection into agent work.
struct AtlasView: View {
    @Environment(CompanionSession.self) private var session
    @Environment(Dictation.self) private var dictation
    @State private var focus: String? = Self.demoFocus
    @State private var selection: Set<String> = []
    @State private var request = ""
    @State private var zoom: CGFloat = 1

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .background(Color(.systemBackground))
        .onAppear { if session.atlas == nil { session.requestAtlas() } }
        .onChange(of: session.followedProjectID) {
            focus = nil
            selection = []
            session.requestAtlas()
        }
    }

    /// A demo launch can open a deeper folder (`BURIN_COMPANION_DEMO_FOCUS`).
    private static var demoFocus: String? {
        #if DEBUG
        ProcessInfo.processInfo.environment["BURIN_COMPANION_DEMO_FOCUS"]
        #else
        nil
        #endif
    }

    private var atlas: Atlas? { session.atlas?.atlas }
    private var currentFocus: String { focus ?? atlas?.startingFocus ?? "." }

    // MARK: Header

    private var header: some View {
        PaneHeader {
            if let atlas {
                breadcrumbs(atlas)
            } else {
                Text(L10n.Atlas.title).font(Theme.titleFont)
            }
            Spacer(minLength: 8)
            HStack(spacing: 2) {
                HeaderIconButton(symbol: "minus.magnifyingglass", label: L10n.Atlas.zoomOut) { zoom = max(0.5, zoom - 0.15) }
                HeaderIconButton(symbol: "plus.magnifyingglass", label: L10n.Atlas.zoomIn) { zoom = min(1.6, zoom + 0.15) }
                HeaderIconButton(symbol: "arrow.clockwise", label: L10n.Atlas.reload) { session.requestAtlas(refresh: true) }
            }
            .fixedSize()
        }
    }

    private func breadcrumbs(_ atlas: Atlas) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                let path = atlas.ancestry(of: currentFocus)
                ForEach(Array(path.enumerated()), id: \.element.id) { index, node in
                    if index > 0 {
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                    }
                    Button(node.label) { open(node.id) }
                        .font(index == path.count - 1 ? Theme.titleFont : Theme.controlFont)
                        .foregroundStyle(index == path.count - 1 ? Color.primary : Theme.accent)
                        .buttonStyle(.plain)
                        .padding(.horizontal, 4)
                }
            }
        }
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        switch session.atlas?.state {
        case .ready?:
            if let atlas {
                ZStack(alignment: .bottomTrailing) {
                    map(atlas)
                    if !selection.isEmpty {
                        tray(atlas)
                            .padding(Theme.gutter * 2)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
            }
        case .building?:
            placeholder(symbol: "map", title: L10n.Atlas.mappingTitle, detail: session.atlas?.detail ?? L10n.Atlas.mappingDetail, busy: true)
        case .unavailable?:
            placeholder(symbol: "map", title: L10n.Atlas.unavailableTitle, detail: session.atlas?.detail ?? L10n.Atlas.unavailableDetail, busy: false)
        case nil:
            placeholder(symbol: "map", title: L10n.Atlas.loading, detail: nil, busy: true)
        }
    }

    private func placeholder(symbol: String, title: String, detail: String?, busy: Bool) -> some View {
        VStack(spacing: 12) {
            if busy { ProgressView() } else { Image(systemName: symbol).font(.largeTitle).foregroundStyle(.tertiary) }
            Text(title).font(.headline)
            if let detail {
                Text(detail).font(Theme.controlFont).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func map(_ atlas: Atlas) -> some View {
        VStack(spacing: 0) {
            if !atlas.layers.isEmpty {
                legend(atlas.layers)
                Divider()
            }
            GeometryReader { geometry in
                mapContent(atlas, width: geometry.size.width, height: geometry.size.height)
            }
        }
    }

    private func mapContent(_ atlas: Atlas, width: CGFloat, height: CGFloat) -> some View {
        let margin: CGFloat = 40
        // As many columns as fit the column at full size, so labels stay
        // readable; zoom is the person's choice on top of that.
        var metrics = AtlasLayout.Metrics()
        metrics.maxColumns = max(2, Int((width / zoom - margin * 2 + metrics.columnGap) / (metrics.boxWidth + metrics.columnGap)))
        let layout = AtlasLayout.layout(atlas, focus: currentFocus, metrics: metrics)
        let nodes = Dictionary(atlas.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let layerIndex = Dictionary(uniqueKeysWithValues: atlas.layers.enumerated().map { ($1.id, $0) })
        let scale = zoom
        return ScrollView([.horizontal, .vertical]) {
            ZStack(alignment: .topLeading) {
                AtlasLines(lines: layout.lines, highlighted: selection)
                    .frame(width: layout.size.width, height: layout.size.height)
                ForEach(layout.boxes) { box in
                    if let node = nodes[box.id] {
                        AtlasBox(
                            node: node,
                            layerTint: node.layer.flatMap { layerIndex[$0] }.map(AtlasPalette.color),
                            isSelected: selection.contains(node.id),
                            canOpen: atlas.nodes.contains { $0.parent == node.id }
                        ) {
                            toggle(node.id)
                        } onOpen: {
                            open(node.id)
                        }
                        .frame(width: box.frame.width, height: box.frame.height)
                        .offset(x: box.frame.x, y: box.frame.y)
                    }
                }
            }
            .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
            .scaleEffect(scale, anchor: .topLeading)
            .frame(width: layout.size.width * scale, height: layout.size.height * scale, alignment: .topLeading)
            .padding(margin)
            .frame(minWidth: width, minHeight: height, alignment: .top)
        }
        .overlay {
            if layout.boxes.isEmpty {
                placeholder(symbol: "folder", title: L10n.Atlas.emptyFolderTitle, detail: L10n.Atlas.emptyFolderDetail, busy: false)
            }
        }
        .animation(.snappy, value: currentFocus)
    }

    private func legend(_ layers: [AtlasLayer]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 14) {
                ForEach(Array(layers.enumerated()), id: \.element.id) { index, layer in
                    Label {
                        Text(layer.label).font(Theme.captionFont).foregroundStyle(.secondary)
                    } icon: {
                        RoundedRectangle(cornerRadius: 2).fill(AtlasPalette.color(index)).frame(width: 10, height: 10)
                    }
                }
            }
            .padding(.horizontal, Theme.gutter)
            .padding(.vertical, 8)
        }
    }

    // MARK: Selection tray

    private static let quickRequests = L10n.Atlas.quickRequests

    private func tray(_ atlas: Atlas) -> some View {
        VStack(alignment: .trailing, spacing: 10) {
            // One row when it fits, two rows of two in a narrow column.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { quickRequestButtons(Self.quickRequests[...]) }
                VStack(alignment: .trailing, spacing: 6) {
                    HStack(spacing: 6) { quickRequestButtons(Self.quickRequests.prefix(2)) }
                    HStack(spacing: 6) { quickRequestButtons(Self.quickRequests.suffix(2)) }
                }
            }
            HStack(alignment: .top, spacing: 4) {
                TextField(L10n.Atlas.requestPlaceholder(selectionTitle(atlas)), text: $request, axis: .vertical)
                    .lineLimit(2...5)
                DictationButton(field: "atlasRequest", text: $request)
            }
                .themedField()
            HStack(spacing: 10) {
                Button(L10n.Atlas.clearSelection) { selection = [] }
                    .font(Theme.controlFont)
                PaneActionButton(title: session.transcript.isRunning ? L10n.Common.sendWhenAgentFinishes : L10n.Atlas.sendToAgent, symbol: "paperplane.fill") {
                    send(atlas)
                }
                .disabled(session.submitting || !isConnected || request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .frame(maxWidth: Theme.fieldWidth, alignment: .trailing)
    }

    private func quickRequestButtons(_ requests: ArraySlice<(title: String, request: String)>) -> some View {
        ForEach(requests, id: \.title) { title, text in
            Button(title) {
                dictation.cancel(field: "atlasRequest")
                request = text
            }
                .font(Theme.captionFont)
                .buttonStyle(.bordered)
                .background(Color(.systemBackground), in: Capsule())
                .clipShape(Capsule())
        }
    }

    private func selectionTitle(_ atlas: Atlas) -> String {
        let labels = atlas.nodes.filter { selection.contains($0.id) }.map(\.label).sorted()
        switch labels.count {
        case 1: return labels[0]
        case 2: return L10n.Atlas.pair(labels[0], labels[1])
        default: return L10n.Atlas.parts(labels.count)
        }
    }

    // MARK: Actions

    private var isConnected: Bool {
        if case .connected = session.link { return true }
        return false
    }

    private func toggle(_ id: String) {
        if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
    }

    private func open(_ id: String) {
        guard let atlas, atlas.nodes.contains(where: { $0.parent == id }) || id == atlas.ancestry(of: currentFocus).first?.id else { return }
        focus = id
        selection = []
    }

    private func send(_ atlas: Atlas) {
        dictation.cancel(field: "atlasRequest")
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
        let nodes = atlas.nodes.filter { selection.contains($0.id) }.sorted { $0.id < $1.id }
        // The heaviest imports touching the selection or anything inside it,
        // capped so a large folder still sends a readable focus.
        let inside = atlas.descendants(of: selection)
        let edges = Array(atlas.edges(touching: inside).sorted { $0.weight > $1.weight }.prefix(120))
        let focus = AtlasFocus(projectName: atlas.project.name, request: text, nodes: nodes, edges: edges)
        let submission = Submission(id: UUID().uuidString, note: text, attachments: [.atlasFocus(focus)])
        // Each request is its own work, so it never replaces another queued
        // one; the request and selection stay until the Mac accepts it.
        session.submit(.init(submission: submission, thumbnail: nil, sourceID: "atlas:\(submission.id)") {
            request = ""
            selection = []
        })
    }
}

/// One part of the codebase: its name, size, and what it does.
private struct AtlasBox: View {
    let node: AtlasNode
    let layerTint: Color?
    let isSelected: Bool
    let canOpen: Bool
    let onTap: () -> Void
    let onOpen: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Rectangle().fill(layerTint ?? Color(.tertiarySystemFill)).frame(width: 5)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Image(systemName: node.kind == .group ? "folder" : "shippingbox")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(node.label).font(Theme.controlFont.weight(.semibold)).lineLimit(1)
                    Spacer(minLength: 0)
                    if canOpen {
                        Button(action: onOpen) {
                            Image(systemName: "chevron.right.circle.fill")
                                .font(.caption.weight(.semibold))
                                .frame(width: 24, height: 24)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Theme.accent)
                        .accessibilityLabel(L10n.Atlas.open(node.label))
                    }
                }
                if let summary = node.summary {
                    Text(summary)
                        .font(.caption2)
                        .foregroundStyle(node.summaryStale ? .tertiary : .secondary)
                        .lineLimit(2)
                }
                HStack(spacing: 6) {
                    Text(L10n.Atlas.files(node.files))
                    if let language = node.languages.first { Text(language) }
                    if node.summaryStale {
                        Label(L10n.Atlas.outdated, systemImage: "clock.badge.exclamationmark")
                            .labelStyle(.titleAndIcon)
                            .foregroundStyle(.orange)
                    }
                }
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(isSelected ? Theme.accent : Color(.separator), lineWidth: isSelected ? 2.5 : 0.5))
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .onTapGesture(count: 2) { if canOpen { onOpen() } }
        .onTapGesture(perform: onTap)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

/// Import lines, thicker for more imports; a line that closes a cycle is
/// dashed and drawn against the page's direction.
private struct AtlasLines: View {
    let lines: [AtlasLayout.Line]
    let highlighted: Set<String>

    var body: some View {
        Canvas { context, _ in
            for line in lines {
                let start = CGPoint(x: line.start.x, y: line.start.y)
                let end = CGPoint(x: line.end.x, y: line.end.y)
                var path = Path()
                path.move(to: start)
                let bend = max(abs(end.y - start.y) / 2, 24)
                let direction: CGFloat = end.y >= start.y ? 1 : -1
                path.addCurve(
                    to: end,
                    control1: CGPoint(x: start.x, y: start.y + bend * direction),
                    control2: CGPoint(x: end.x, y: end.y - bend * direction)
                )
                let touched = highlighted.contains(line.from) || highlighted.contains(line.to)
                let color: Color = line.upward ? .orange : (touched ? Theme.accent : Color(.systemGray3))
                let width = 1 + log2(Double(max(line.weight, 1))) * 0.6
                context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round, dash: line.upward ? [6, 5] : []))
                var head = Path()
                head.move(to: end)
                head.addLine(to: CGPoint(x: end.x - 5, y: end.y - 8 * direction))
                head.addLine(to: CGPoint(x: end.x + 5, y: end.y - 8 * direction))
                head.closeSubpath()
                context.fill(head, with: .color(color))
            }
        }
        .allowsHitTesting(false)
    }
}

enum AtlasPalette {
    private static let colors: [Color] = [.blue, .teal, .purple, .orange, .pink, .green, .indigo, .brown]
    static func color(_ index: Int) -> Color { colors[index % colors.count].opacity(0.85) }
}

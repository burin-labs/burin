import BurinCompanionKit
import PencilKit
import SwiftUI
import WebKit

/// One prototype the agent built, running live, with a Revise mode that
/// takes Pencil corrections drawn straight onto it.
struct PrototypeView: View {
    let prototypeID: String
    @Environment(CompanionSession.self) private var session
    @State private var web = PrototypeWebController()
    @State private var revising = false
    @State private var drawing = PKDrawing()
    @State private var controller = CanvasController()
    @State private var canvasSize = CGSize(width: 800, height: 1000)
    @State private var note = ""
    @State private var tool: InkTool = .pen

    private var page: PrototypeArtifact? { session.prototypePages[prototypeID] }
    private var summary: PrototypeSummary? { session.prototypes.first { $0.id == prototypeID } }
    private var isBuilding: Bool { session.buildingPrototypeIDs.contains(prototypeID) }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ZStack(alignment: .bottomTrailing) {
                content
                if revising {
                    PencilCanvas(drawing: $drawing, tool: tool.pkTool(color: .systemRed), controller: controller, transparent: true) { size in
                        if size.width > 0, size != canvasSize { canvasSize = size }
                    }
                    reviseCluster.padding(Theme.gutter * 2)
                }
            }
        }
        .background(Color(.systemBackground))
        .onChange(of: prototypeID) { endRevision() }
    }

    // MARK: Header

    private var header: some View {
        PaneHeader {
            VStack(alignment: .leading, spacing: 2) {
                Text(summary?.title ?? page?.title ?? L10n.Prototype.title)
                    .font(Theme.titleFont)
                    .lineLimit(1)
                Text(statusText)
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if revising {
                ForEach([InkTool.pen, .eraser]) { candidate in
                    HeaderIconButton(symbol: candidate.symbol, label: candidate.label, isSelected: tool == candidate) { tool = candidate }
                }
                HeaderIconButton(symbol: "arrow.uturn.backward", label: L10n.Common.undo) { controller.undo() }
                HeaderIconButton(symbol: "trash", label: L10n.Prototype.clearCorrections, role: .destructive) { drawing = PKDrawing() }
                Button(L10n.Common.done) { endRevision() }
                    .font(Theme.controlFont)
                    .padding(.leading, 6)
            } else {
                HeaderIconButton(symbol: "arrow.counterclockwise", label: L10n.Prototype.startOver) {
                    if let page { web.load(page.lockedDownHTML, force: true) }
                }
                Button {
                    revising = true
                } label: {
                    Label(L10n.Prototype.revise, systemImage: "pencil.tip.crop.circle")
                        .font(Theme.controlFont)
                }
                .buttonStyle(.bordered)
                .tint(Theme.accent)
                .disabled(page == nil)
                .accessibilityHint(L10n.Prototype.reviseHint)
            }
        }
    }

    private var statusText: String {
        if isBuilding { return session.transcript.isRunning ? L10n.Prototype.agentUpdating : L10n.Prototype.waitingForAgent }
        guard let updated = summary?.updatedAt ?? page?.updatedAt else { return "" }
        return L10n.Prototype.updated(updated.formatted(.relative(presentation: .named)))
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if let page {
            PrototypeWebView(controller: web, html: page.lockedDownHTML)
        } else {
            VStack(spacing: 10) {
                ProgressView()
                Text(isBuilding ? L10n.Prototype.agentBuilding : L10n.Prototype.loading)
                    .font(Theme.controlFont)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var reviseCluster: some View {
        VStack(alignment: .trailing, spacing: 10) {
            if drawing.strokes.isEmpty {
                Label(L10n.Prototype.drawHint, systemImage: "pencil.tip")
                    .font(Theme.captionFont)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
            }
            TextField(L10n.Prototype.notePlaceholder, text: $note, axis: .vertical)
                .lineLimit(1...4)
                .themedField()
            PaneActionButton(title: session.transcript.isRunning ? L10n.Common.sendWhenAgentFinishes : L10n.Prototype.sendCorrections, symbol: "paperplane.fill") {
                sendRevision()
            }
            .disabled(session.submitting || !session.isConnected || (drawing.strokes.isEmpty && note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
        }
        .frame(maxWidth: Theme.fieldWidth, alignment: .trailing)
    }

    private func endRevision() {
        revising = false
        drawing = PKDrawing()
        note = ""
    }

    /// Sends the corrections drawn over a screenshot of the prototype as it
    /// looks now, so the agent sees exactly what was marked.
    private func sendRevision() {
        let corrections = drawing
        let size = canvasSize
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = prototypeID
        guard let target = session.followedTarget else { return }
        Task {
            let screenshot = await web.snapshot()
            // A note with no ink still sends the screenshot as the page.
            var pages = await SketchRenderer.sketchPages([corrections], pageSize: size, background: screenshot)
            if pages.isEmpty, let screenshot, let png = screenshot.pngData() {
                pages = [SketchPage(index: 0, width: size.width, height: size.height, png: png, strokes: [], recognizedText: [])]
            }
            let request = PrototypeRequest(pages: pages, previousPrototypeID: id)
            let submission = Submission(id: UUID().uuidString, note: trimmed.isEmpty ? nil : trimmed, projectID: target.projectID, target: target, attachments: [.prototypeRequest(request)])
            let thumbnail = pages.first.flatMap { UIImage(data: $0.png) }
            // Each round of corrections is its own work: a second round
            // queued behind the first must not replace it.
            session.submit(.init(submission: submission, thumbnail: thumbnail, sourceID: "revision:\(submission.id)"))
            endRevision()
        }
    }
}

/// Owns the web view that runs a prototype, locked down: nothing persists,
/// no navigation leaves the page, no script can reach the app, and the
/// page's policy (see `PrototypeArtifact.lockedDownHTML`) blocks the network.
@MainActor
final class PrototypeWebController: NSObject, WKNavigationDelegate {
    let webView: WKWebView
    private var loadedHTML: String?
    private var expectingLoad = false

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.dataDetectorTypes = []
        configuration.allowsInlineMediaPlayback = true
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false
        webView.isInspectable = false
    }

    /// Loads `html` unless it is already showing; `force` restarts it.
    func load(_ html: String, force: Bool = false) {
        guard force || html != loadedHTML else { return }
        loadedHTML = html
        expectingLoad = true
        webView.loadHTMLString(html, baseURL: nil)
    }

    func snapshot() async -> UIImage? {
        try? await webView.takeSnapshot(configuration: nil)
    }

    /// Only the load this controller started, and in-page `about:` moves such
    /// as `#section` links and `srcdoc` frames, are allowed.
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        if expectingLoad, navigationAction.targetFrame?.isMainFrame == true {
            expectingLoad = false
            return .allow
        }
        return navigationAction.request.url?.scheme == "about" ? .allow : .cancel
    }
}

private struct PrototypeWebView: UIViewRepresentable {
    let controller: PrototypeWebController
    let html: String

    func makeUIView(context: Context) -> WKWebView {
        controller.load(html)
        return controller.webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        controller.load(html)
    }
}

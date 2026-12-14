//
//  ReportProblemView.swift
//  burin
//
//  Help > Report a Problem… and `/report [message]`. The sheet shows every
//  field the saved report holds; attachments are off until the person turns
//  them on, and each shows exactly what would be attached. The report is a
//  local file the person attaches to a GitHub issue.
//

import SwiftUI
import AppKit
import BurinCore

extension Notification.Name {
    /// Opens the Report a Problem sheet in the key window. `object` may be the
    /// `ConversationManager` whose transcript is offered; `userInfo["message"]`
    /// prefills the description.
    static let reportProblem = Notification.Name("burin.reportProblem")
}

/// What the sheet starts from, gathered before the sheet covers the window.
struct ReportProblemContext: Identifiable {
    let id = UUID()
    var message: String
    var sessionId: String?
    /// The redacted conversation text, or nil when there is none.
    var transcript: String?
    /// PNG of the window's content, or nil when it could not be captured.
    var screenshotPNG: Data?
}

struct ReportProblemView: View {
    let context: ReportProblemContext
    let host: SupportReportHostFacts
    let onSave: (SupportReportDraft) throws -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var message: String
    @State private var includeTranscript = false
    @State private var showTranscript = false
    @State private var includeScreenshot = false
    @State private var error: String?

    init(
        context: ReportProblemContext,
        host: SupportReportHostFacts,
        onSave: @escaping (SupportReportDraft) throws -> Void
    ) {
        self.context = context
        self.host = host
        self.onSave = onSave
        _message = State(initialValue: context.message)
    }

    private var screenshotBytes: Int {
        includeScreenshot ? (context.screenshotPNG?.count ?? 0) : 0
    }

    /// The transcript exactly as it would be attached, truncation included.
    private var attachedTranscript: String? {
        context.transcript.flatMap {
            SupportReport.fittedTranscript($0, screenshotBytes: screenshotBytes)
        }
    }

    private var canSave: Bool {
        !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.ReportProblem.title).font(.title2.weight(.semibold))
            Text(L10n.ReportProblem.intro).foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.ReportProblem.messageLabel).font(.headline)
                TextEditor(text: $message)
                    .font(.body)
                    .frame(minHeight: 110)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator))
                    .accessibilityLabel(L10n.ReportProblem.messageLabel)
                    .accessibilityHint(L10n.ReportProblem.messagePlaceholder)
            }

            transcriptSection
            screenshotSection
            summarySection

            if let error {
                Text(error)
                    .foregroundStyle(.red)
                    .accessibilityLabel(error)
            }

            HStack {
                Spacer()
                Button(L10n.Common.cancel) { dismiss() }
                    .buttonStyle(.burinStandard)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel(L10n.Common.cancel)
                Button(L10n.ReportProblem.save) { save() }
                    .buttonStyle(.burinPrimary)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
                    .accessibilityLabel(L10n.ReportProblem.save)
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    @ViewBuilder
    private var transcriptSection: some View {
        if let transcript = attachedTranscript {
            VStack(alignment: .leading, spacing: 4) {
                Toggle(
                    L10n.ReportProblem.includeTranscript(Self.size(transcript.utf8.count)),
                    isOn: $includeTranscript
                )
                .accessibilityLabel(L10n.ReportProblem.includeTranscript(Self.size(transcript.utf8.count)))
                DisclosureGroup(L10n.ReportProblem.showTranscript, isExpanded: $showTranscript) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L10n.ReportProblem.transcriptRedactedNote)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ScrollView {
                            Text(transcript)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(height: 140)
                        .accessibilityLabel(L10n.ReportProblem.showTranscript)
                    }
                }
                .accessibilityLabel(L10n.ReportProblem.showTranscript)
            }
        } else {
            Text(L10n.ReportProblem.noTranscript).font(.callout).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var screenshotSection: some View {
        if let png = context.screenshotPNG, let image = NSImage(data: png) {
            // The thumbnail sits beside its toggle at the image's own aspect,
            // so no letterboxed frame or spacer opens a gap between them.
            HStack(alignment: .center, spacing: 10) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 96, maxHeight: 60)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(.separator))
                    .opacity(includeScreenshot ? 1 : 0.4)
                    .accessibilityLabel(L10n.ReportProblem.screenshotThumbnail)
                Toggle(L10n.ReportProblem.includeScreenshot, isOn: $includeScreenshot)
                    .accessibilityLabel(L10n.ReportProblem.includeScreenshot)
                Spacer(minLength: 0)
            }
        } else {
            Text(L10n.ReportProblem.noScreenshot).font(.callout).foregroundStyle(.secondary)
        }
    }

    private var summarySection: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(L10n.ReportProblem.summaryHeading).font(.headline)
            summaryRow(L10n.ReportProblem.summaryAppVersion, host.build.map { "\(host.appVersion) (\($0))" } ?? host.appVersion)
            summaryRow(L10n.ReportProblem.summaryOS, host.os)
            summaryRow(L10n.ReportProblem.summarySurface, L10n.ReportProblem.summarySurfaceValue)
            summaryRow(L10n.ReportProblem.summarySession, context.sessionId ?? L10n.ReportProblem.none)
            summaryRow(L10n.ReportProblem.summaryAttachments, attachmentSummary)
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }

    private var attachmentSummary: String {
        var parts: [String] = []
        if includeTranscript, let transcript = attachedTranscript {
            parts.append("\(SupportReportContract.AttachmentKind.transcript.filename) (\(Self.size(transcript.utf8.count)))")
        }
        if includeScreenshot, let png = context.screenshotPNG {
            parts.append("\(SupportReportContract.AttachmentKind.screenshot.filename) (\(Self.size(png.count)))")
        }
        return parts.isEmpty ? L10n.ReportProblem.none : parts.joined(separator: ", ")
    }

    private func summaryRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary).frame(width: 110, alignment: .leading)
            Text(value).textSelection(.enabled)
        }
    }

    private func save() {
        let draft = SupportReportDraft(
            message: message,
            sessionId: context.sessionId,
            transcript: includeTranscript ? context.transcript : nil,
            screenshotPNG: includeScreenshot ? context.screenshotPNG : nil
        )
        do {
            try onSave(draft)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }

    static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

// MARK: - Presentation

/// Presents the sheet in the window that should own it: the window whose
/// conversation typed `/report`, otherwise the key window.
struct ReportProblemObserverModifier: ViewModifier {
    @ObservedObject var conversation: ConversationManager
    @State private var hostWindow = HostWindowBox()
    @State private var context: ReportProblemContext?

    func body(content: Content) -> some View {
        content
            .background(HostWindowReader(box: hostWindow))
            .onReceive(NotificationCenter.default.publisher(for: .reportProblem)) { notification in
                present(notification)
            }
            .sheet(item: $context) { context in
                ReportProblemView(
                    context: context,
                    host: SupportReportService.hostFacts,
                    onSave: { try SupportReportService.save($0) }
                )
            }
    }

    private func present(_ notification: Notification) {
        guard context == nil, let window = hostWindow.window else { return }
        let source = notification.object as? ConversationManager
        let ownsSource = source === conversation
        let keyWindow = NSApp.keyWindow
        let isKey = keyWindow === window || keyWindow?.sheetParent === window
        // A `/report` from a secondary agent pane carries a conversation no
        // window's primary owns; the key window, where it was typed, takes it.
        guard ownsSource || isKey else { return }
        let reporting = source ?? conversation
        let history = ChatHistoryService.shared
        let transcript = ConversationExporter.exportMarkdown(entries: reporting.entries, includeDebug: false)
        let hasTurns = reporting.entries.contains { !$0.isInternalStep }
        // Capture now: once the sheet is up it would cover the window.
        context = ReportProblemContext(
            message: notification.userInfo?["message"] as? String ?? "",
            sessionId: history.activeCanonicalSessionID() ?? history.activeConversationId?.uuidString,
            transcript: hasTurns ? CredentialSecretValueRedactor.redactValues(in: transcript) : nil,
            screenshotPNG: WindowSnapshot.png(of: window, maxBytes: WindowSnapshot.maxBytes)
        )
    }
}

@MainActor
final class HostWindowBox {
    weak var window: NSWindow?
}

private struct HostWindowReader: NSViewRepresentable {
    let box: HostWindowBox

    func makeNSView(context: Context) -> NSView {
        let view = ReaderView()
        view.box = box
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class ReaderView: NSView {
        weak var box: HostWindowBox?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            box?.window = window
        }
    }
}

/// Renders a window's own content into a PNG. Drawing the view hierarchy
/// needs no Screen Recording permission, unlike a screen capture.
@MainActor
enum WindowSnapshot {
    /// Leaves room under the report's total for a large transcript.
    static let maxBytes = 2_000_000

    static func png(of window: NSWindow, maxBytes: Int) -> Data? {
        guard let view = window.contentView, view.bounds.width > 0, view.bounds.height > 0,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            return nil
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard var png = rep.representation(using: .png, properties: [:]) else { return nil }
        var scale = 1.0
        while png.count > maxBytes, scale > 0.2 {
            scale *= 0.7
            guard let smaller = scaled(rep, by: scale) else { return nil }
            png = smaller
        }
        return png.count <= maxBytes ? png : nil
    }

    private static func scaled(_ rep: NSBitmapImageRep, by scale: Double) -> Data? {
        let width = max(1, Int(Double(rep.pixelsWide) * scale))
        let height = max(1, Int(Double(rep.pixelsHigh) * scale))
        guard let output = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let graphics = NSGraphicsContext(bitmapImageRep: output) else {
            return nil
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        rep.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.restoreGraphicsState()
        return output.representation(using: .png, properties: [:])
    }
}

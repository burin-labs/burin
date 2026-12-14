//
//  ArtifactRendererView.swift
//  burin
//
//  Renders an agent-emitted artifact (chart / diagram / table / file reference) emitted by
//  Harn's artifact lifecycle via the canonical `artifact` session/update.
//  Dispatches on the artifact `kind`:
//
//    * mermaid    → reuse `MermaidRendererView` (sandboxed WKWebView,
//                   bundled mermaid.js, no network fetch).
//    * table      → reuse `TableBlockView`, decoding the
//                   `application/vnd.harn.table+json` `{ columns, rows }`
//                   spec into headers + string rows.
//    * vega-lite  → live Vega-Lite v5 rendering via `VegaLiteRendererView`
//                   (sandboxed WKWebView, bundled vega/vega-lite/vega-embed
//                   JS, no network). On any render failure it degrades to
//                   the `fallback` text. Never fetches from a CDN (#1509).
//    * file       → compact file metadata with local open/reveal actions.
//    * unknown    → degraded `fallback` text.
//
//  On any decode/render failure the view shows the Harn-supplied
//  `fallback` so the artifact is never silently dropped.
//

import AppKit
import SwiftUI
import BurinCore

struct ArtifactRendererView: View {
    let artifact: ArtifactEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            content
        }
        .padding(8)
        .background(Color(nsColor: .controlBackgroundColor))
        .continuousCornerRadius(BurinCornerRadius.md)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(BurinColors.accent.opacity(0.15), lineWidth: 0.5)
        )
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: iconName)
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(BurinColors.accent)
            Text(artifact.title ?? defaultTitle)
                .font(.burin(BurinFontSize.caption, weight: .medium))
                .foregroundColor(BurinColors.accent)
            Spacer()
        }
    }

    @ViewBuilder
    private var content: some View {
        switch artifact.kind {
        case .mermaid:
            if let code = artifact.mermaidCode, !code.isEmpty {
                MermaidRendererView(diagram: code)
            } else {
                fallbackView
            }
        case .table:
            if let table = ArtifactTableModel(spec: artifact.spec) {
                TableBlockView(headers: table.headers, rows: table.rows)
            } else {
                fallbackView
            }
        case .vegaLite:
            if VegaLiteRendererView.specJSON(artifact.spec) != nil {
                VegaLiteArtifactView(spec: artifact.spec, fallback: fallbackView)
            } else {
                fallbackView
            }
        case .file:
            fileArtifactView
        case .unknown:
            // Degrade an unrecognized kind to the Harn-supplied plain-text
            // form rather than reaching for a CDN.
            fallbackView
        }
    }

    private var fallbackView: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Text(artifact.fallback.isEmpty ? "(no preview available)" : artifact.fallback)
                .font(.burin(BurinFontSize.body, design: .monospaced))
                .textSelection(.enabled)
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private var fileArtifactView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: fileIconName)
                    .font(.burin(BurinFontSize.iconAction))
                    .foregroundColor(BurinColors.accent)
                    .frame(width: 24, height: 24)

                VStack(alignment: .leading, spacing: 2) {
                    Text(artifact.fileName ?? artifact.title ?? "File artifact")
                        .font(.burin(BurinFontSize.body, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(fileSubtitle)
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)
                fileActionButtons
            }

            if let description = artifact.fileDescription {
                Text(description)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
            }

            if let reference = fileReferenceText {
                Text(reference)
                    .font(.burin(BurinFontSize.caption, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }

            if let sha256 = artifact.fileSHA256 {
                HStack(spacing: 6) {
                    Text("SHA-256")
                        .font(.burin(BurinFontSize.caption, weight: .medium))
                        .foregroundColor(.secondary)
                    Text(sha256)
                        .font(.burin(BurinFontSize.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private var fileActionButtons: some View {
        HStack(spacing: 4) {
            if let reference = fileReferenceText {
                Button(
                    action: { copyToPasteboard(reference) },
                    label: {
                        Image(systemName: "doc.on.doc")
                            .frame(width: 18, height: 18)
                    }
                )
                .buttonStyle(.plain)
                .help("Copy file reference")
            }

            if let url = localFileURL {
                Button(
                    action: { revealFile(url) },
                    label: {
                        Image(systemName: "folder")
                            .frame(width: 18, height: 18)
                    }
                )
                .buttonStyle(.plain)
                .disabled(!localFileExists)
                .help("Reveal in Finder")

                Button(
                    action: { openFile(url) },
                    label: {
                        Image(systemName: "arrow.up.right.square")
                            .frame(width: 18, height: 18)
                    }
                )
                .buttonStyle(.plain)
                .disabled(!localFileExists)
                .help("Open file")
            }
        }
    }

    private var iconName: String {
        switch artifact.kind {
        case .mermaid: return "chart.bar.doc.horizontal"
        case .table: return "tablecells"
        case .vegaLite: return "chart.xyaxis.line"
        case .file: return fileIconName
        case .unknown: return "doc.text"
        }
    }

    private var defaultTitle: String {
        switch artifact.kind {
        case .mermaid: return "Diagram"
        case .table: return "Table"
        case .vegaLite: return "Chart"
        case .file: return "File"
        case .unknown: return "Artifact"
        }
    }

    private var fileIconName: String {
        let mimeType = artifact.mimeType.lowercased()
        if mimeType == "application/pdf" {
            return "doc.richtext"
        }
        if mimeType.contains("presentation") || mimeType.contains("powerpoint") {
            return "play.rectangle"
        }
        if mimeType.contains("spreadsheet") || mimeType.contains("excel") {
            return "tablecells"
        }
        if mimeType.contains("word") || mimeType == "application/rtf" {
            return "doc.text"
        }
        return "doc"
    }

    private var fileSubtitle: String {
        [artifact.mimeType, formattedFileSize].compactMap { value in
            guard let value, !value.isEmpty else { return nil }
            return value
        }.joined(separator: " - ")
    }

    private var formattedFileSize: String? {
        guard let sizeBytes = artifact.fileSizeBytes else { return nil }
        return ByteCountFormatter.string(fromByteCount: Int64(sizeBytes), countStyle: .file)
    }

    private var fileReferenceText: String? {
        artifact.filePath ?? artifact.fileURI
    }

    private var localFileURL: URL? {
        guard let path = artifact.filePath else { return nil }
        return URL(fileURLWithPath: path)
    }

    private var localFileExists: Bool {
        guard let path = artifact.filePath else { return false }
        return FileManager.default.fileExists(atPath: path)
    }

    private func copyToPasteboard(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    private func revealFile(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func openFile(_ url: URL) {
        NSWorkspace.shared.open(url)
    }
}

/// Wraps the live `VegaLiteRendererView` with the failure-to-fallback
/// transition. Owns the `@State` flag that flips to the degraded text form
/// when the embedded chart reports a render failure (or times out), so the
/// vega-lite artifact is never left as a blank/broken view.
private struct VegaLiteArtifactView<Fallback: View>: View {
    let spec: ACPValue
    let fallback: Fallback
    @State private var renderFailed = false

    var body: some View {
        if renderFailed {
            fallback
        } else {
            VegaLiteRendererView(spec: spec, onRenderFailed: { renderFailed = true })
        }
    }
}

/// Decoded form of a `application/vnd.harn.table+json` artifact spec. The
/// spec shape is `{ columns: [...], rows: [[...], ...] }`; `columns` may be
/// bare strings or `{ name }` objects. Every cell is rendered as a string
/// so non-string scalars (numbers, bools) survive without a force-cast.
struct ArtifactTableModel {
    let headers: [String]
    let rows: [[String]]

    init?(spec: ACPValue) {
        guard let object = spec.objectValue else { return nil }
        let columnValues = object["columns"]?.arrayValue
            ?? object["headers"]?.arrayValue
            ?? []
        let headers = columnValues.map { column -> String in
            if let name = column.stringValue { return name }
            if let name = column["name"]?.stringValue { return name }
            if let label = column["label"]?.stringValue { return label }
            return column.displayString
        }
        let rowValues = object["rows"]?.arrayValue ?? []
        let rows = rowValues.map { row -> [String] in
            (row.arrayValue ?? []).map(Self.cellString)
        }
        // Require at least a header or a row so a malformed empty spec
        // falls back to the degraded text form rather than rendering a
        // blank table shell.
        guard !headers.isEmpty || !rows.isEmpty else { return nil }
        self.headers = headers
        self.rows = rows
    }

    private static func cellString(_ value: ACPValue) -> String {
        if let string = value.stringValue { return string }
        return value.displayString
    }
}
